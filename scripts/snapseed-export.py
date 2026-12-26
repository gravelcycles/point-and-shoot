#!/usr/bin/env python3
"""Headless Android emulator automation for exporting Snapseed 4.2.6 looks and grain sweeps.

Drives Snapseed (com.niksoftware.snapseed v4.2.6) on a Pixel 7 (1080x2400) Android 15 ARM64
emulator via adb intents, input taps/swipes, and UIAutomator XML verification.

Outputs full-resolution JPG 100% exports into snapseed-dataset/exports/ alongside manifest.json.
Fully resumable: existing non-empty JPEGs are skipped automatically.

Usage:
  python3 scripts/snapseed-export.py --phase baseline
  python3 scripts/snapseed-export.py --phase new-film-default
  python3 scripts/snapseed-export.py --phase new-film-nograin
  python3 scripts/snapseed-export.py --phase grain-sweep
  python3 scripts/snapseed-export.py --phase classic-film
  python3 scripts/snapseed-export.py --phase looks
  python3 scripts/snapseed-export.py --phase all
"""
from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
import time
import xml.etree.ElementTree as ET
from pathlib import Path

ADB = "/opt/homebrew/share/android-commandlinetools/platform-tools/adb"
PKG = "com.niksoftware.snapseed"
REMOTE_EXPORT_DIR = "/sdcard/Pictures/Snapseed"
WORK_DIR = Path("snapseed-dataset/work")
EXPORTS_DIR = Path("snapseed-dataset/exports")
RAWS_DIR = Path("snapseed-dataset/raws")
MANIFEST_PATH = EXPORTS_DIR / "manifest.json"
DEFAULTS_PATH = EXPORTS_DIR / "style_defaults.json"

# Snapseed 4.2.6 Grainy Film styles in exact left-to-right order
NEW_FILM_STYLES = ["KP1", "KP2", "KG1", "KE1", "FS1", "FS2", "FP1", "AG1", "AS1", "PD1", "TC1"]
CLASSIC_FILM_STYLES = [
    "Y01", "Y02",
    "A01", "A02", "A03", "A04",
    "B01", "B02", "B03", "B04",
    "L01", "L02", "L03", "L04", "L05",
    "X01", "X02", "X03", "X04", "X05",
]
ALL_GRAINY_STYLES = NEW_FILM_STYLES + CLASSIC_FILM_STYLES + ["Original"]

LOOKS_CLEAN = [
    "Pop", "Accentuate", "Morning",
    "Fine Art", "Push", "Structure", "Silhouette",
]
LOOKS_GLOW = [
    "Golden Glow", "Vintage Glow", "Venice \u201876", "Cinematic Film",
    "Portrait", "Faded Glow",
]
LOOKS_TAB_STYLES = LOOKS_CLEAN + LOOKS_GLOW

GRAINY_PARAMS = ["Style Strength", "Grain", "Grain Size", "Grain Texture", "Grain Blur"]
PARAM_RANGES = {
    "Style Strength": (0, 100),
    "Grain": (0, 100),
    "Grain Size": (0, 100),
    "Grain Texture": (0, 100),
    "Grain Blur": (-100, 100),
}

# Diverse subsets of the 20 RAWs for secondary sweeps
SUBSET_8 = {
    "01_portrait_group_skin",
    "02_night_tungsten_tower",
    "03_forest_green_canopy",
    "06_macro_pink_flower",
    "10_golden_hour_poppies",
    "11_night_architecture_neon",
    "14_alpine_snow_blue_sky",
    "17_vivid_crimson_tulips",
}
SUBSET_4 = {
    "01_portrait_group_skin",
    "03_forest_green_canopy",
    "10_golden_hour_poppies",
    "14_alpine_snow_blue_sky",
}
SUBSET_3_GRAIN = {
    "01_portrait_group_skin",
    "07_city_blue_hour_dusk",
    "14_alpine_snow_blue_sky",
}
SUBSET_2 = {
    "01_portrait_group_skin",
    "14_alpine_snow_blue_sky",
}
SUBSET_1 = {
    "01_portrait_group_skin",
}

# Comprehensive 4-axis Grain Controls sweep on Grainy Film -> Original (pure grain, zero color grade)
# Format: (label, {param: value})
GRAIN_SWEEP_CONFIGS = [
    # 1. Grain intensity sweep (Size=25, Texture=0, Blur=0 — Original defaults)
    ("g0_s25_t0_b0",     {"Grain": 0,   "Grain Size": 25, "Grain Texture": 0,   "Grain Blur": 0}),
    ("g15_s25_t0_b0",    {"Grain": 15,  "Grain Size": 25, "Grain Texture": 0,   "Grain Blur": 0}),
    ("g30_s25_t0_b0",    {"Grain": 30,  "Grain Size": 25, "Grain Texture": 0,   "Grain Blur": 0}),
    ("g50_s25_t0_b0",    {"Grain": 50,  "Grain Size": 25, "Grain Texture": 0,   "Grain Blur": 0}),
    ("g75_s25_t0_b0",    {"Grain": 75,  "Grain Size": 25, "Grain Texture": 0,   "Grain Blur": 0}),
    ("g100_s25_t0_b0",   {"Grain": 100, "Grain Size": 25, "Grain Texture": 0,   "Grain Blur": 0}),
    # 2. Grain Size sweep (at Grain=75, Texture=0, Blur=0)
    ("g75_s0_t0_b0",     {"Grain": 75,  "Grain Size": 0,   "Grain Texture": 0,  "Grain Blur": 0}),
    ("g75_s50_t0_b0",    {"Grain": 75,  "Grain Size": 50,  "Grain Texture": 0,  "Grain Blur": 0}),
    ("g75_s75_t0_b0",    {"Grain": 75,  "Grain Size": 75,  "Grain Texture": 0,  "Grain Blur": 0}),
    ("g75_s100_t0_b0",   {"Grain": 75,  "Grain Size": 100, "Grain Texture": 0,  "Grain Blur": 0}),
    # 3. Grain Texture sweep (at Grain=75, Size=50, Blur=0)
    ("g75_s50_t25_b0",   {"Grain": 75,  "Grain Size": 50,  "Grain Texture": 25,  "Grain Blur": 0}),
    ("g75_s50_t50_b0",   {"Grain": 75,  "Grain Size": 50,  "Grain Texture": 50,  "Grain Blur": 0}),
    ("g75_s50_t75_b0",   {"Grain": 75,  "Grain Size": 50,  "Grain Texture": 75,  "Grain Blur": 0}),
    ("g75_s50_t100_b0",  {"Grain": 75,  "Grain Size": 50,  "Grain Texture": 100, "Grain Blur": 0}),
    # 4. Grain Blur sweep (at Grain=75, Size=50, Texture=50)
    ("g75_s50_t50_bm100", {"Grain": 75, "Grain Size": 50,  "Grain Texture": 50,  "Grain Blur": -100}),
    ("g75_s50_t50_bm50",  {"Grain": 75, "Grain Size": 50,  "Grain Texture": 50,  "Grain Blur": -50}),
    ("g75_s50_t50_bp50",  {"Grain": 75, "Grain Size": 50,  "Grain Texture": 50,  "Grain Blur": 50}),
    ("g75_s50_t50_bp100", {"Grain": 75, "Grain Size": 50,  "Grain Texture": 50,  "Grain Blur": 100}),
    # 5. Cross-interaction corners (Size x Texture x Blur x Grain)
    ("g75_s0_t100_b0",    {"Grain": 75,  "Grain Size": 0,   "Grain Texture": 100, "Grain Blur": 0}),
    ("g75_s100_t100_b0",  {"Grain": 75,  "Grain Size": 100, "Grain Texture": 100, "Grain Blur": 0}),
    ("g75_s100_t50_bp100",{"Grain": 75,  "Grain Size": 100, "Grain Texture": 50,  "Grain Blur": 100}),
    ("g75_s100_t50_bm100",{"Grain": 75,  "Grain Size": 100, "Grain Texture": 50,  "Grain Blur": -100}),
    ("g100_s100_t100_b0", {"Grain": 100, "Grain Size": 100, "Grain Texture": 100, "Grain Blur": 0}),
    ("g50_s45_t50_b0",    {"Grain": 50,  "Grain Size": 45,  "Grain Texture": 50,  "Grain Blur": 0}),
]


def adb(*args: str, check: bool = True) -> str:
    r = subprocess.run([ADB, *args], capture_output=True, text=True)
    if check and r.returncode != 0:
        raise RuntimeError(f"adb {' '.join(args)} failed ({r.returncode}): {r.stderr.strip()}")
    return r.stdout


def tap(x: int, y: int, wait: float = 0.35) -> None:
    subprocess.run([ADB, "shell", "input", "tap", str(x), str(y)], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    if wait > 0:
        time.sleep(wait)


def swipe(x1: int, y1: int, x2: int, y2: int, dur_ms: int = 220, wait: float = 0.35) -> None:
    subprocess.run(
        [ADB, "shell", "input", "swipe", str(x1), str(y1), str(x2), str(y2), str(dur_ms)],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    if wait > 0:
        time.sleep(wait)


def dump_ui() -> ET.Element:
    local = WORK_DIR / "ui_auto.xml"
    for _ in range(3):
        subprocess.run([ADB, "shell", "uiautomator", "dump", "/sdcard/ui_auto.xml"],
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        r = subprocess.run([ADB, "pull", "/sdcard/ui_auto.xml", str(local)],
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        if r.returncode == 0 and local.exists() and local.stat().st_size > 100:
            try:
                return ET.parse(local).getroot()
            except ET.ParseError:
                pass
        time.sleep(0.4)
    raise RuntimeError("Failed to dump UI hierarchy after 3 attempts")


def bounds_center(b: str) -> tuple[int, int] | None:
    m = re.findall(r"\d+", b)
    if len(m) != 4:
        return None
    return ((int(m[0]) + int(m[2])) // 2, (int(m[1]) + int(m[3])) // 2)


def find_node(root: ET.Element, *, text: str | None = None, desc: str | None = None) -> tuple[int, int] | None:
    for n in root.iter("node"):
        if text is not None and n.attrib.get("text") == text:
            pt = bounds_center(n.attrib.get("bounds", ""))
            if pt:
                return pt
        if desc is not None and n.attrib.get("content-desc") == desc:
            pt = bounds_center(n.attrib.get("bounds", ""))
            if pt:
                return pt
    return None


def get_mediastore_raws() -> list[dict]:
    out = adb("shell", "content", "query",
              "--uri", "content://media/external/images/media",
              "--projection", "_id:_display_name:mime_type")
    items = []
    for line in out.splitlines():
        m = re.search(r"_id=(\d+),\s*_display_name=([^,]+),\s*mime_type=(\S+)", line)
        if m and m.group(2).lower().endswith(".dng"):
            name = m.group(2).strip()
            items.append({
                "id": m.group(1),
                "filename": name,
                "stem": Path(name).stem,
                "mime": m.group(3).strip(),
            })
    items.sort(key=lambda x: x["filename"])
    return items


def clear_remote_exports() -> None:
    adb("shell", f"mkdir -p {REMOTE_EXPORT_DIR} && rm -rf {REMOTE_EXPORT_DIR}/*", check=False)


def list_remote_exports() -> list[tuple[str, int]]:
    out = adb(
        "shell",
        f"for f in {REMOTE_EXPORT_DIR}/*.jpeg {REMOTE_EXPORT_DIR}/*.jpg; do "
        f"[ -f \"$f\" ] && printf '%s\\t%s\\n' \"$(stat -c %s \"$f\")\" \"$f\"; done",
        check=False,
    )
    files = []
    for line in out.splitlines():
        if "\t" not in line:
            continue
        sz_s, path = line.split("\t", 1)
        try:
            sz = int(sz_s.strip())
        except ValueError:
            sz = 0
        files.append((path.strip(), sz))
    return files


def open_raw_in_snapseed(raw: dict) -> None:
    """Force-stop Snapseed, open DNG via ACTION_EDIT, accept default RAW Develop."""
    adb("shell", "am", "force-stop", PKG, check=False)
    time.sleep(0.4)
    uri = f"content://media/external/images/media/{raw['id']}"
    adb("shell", "am", "start",
        "-a", "android.intent.action.EDIT",
        "-d", uri,
        "-t", raw["mime"],
        "-p", PKG)

    # Wait for Develop screen (Apply checkmark) — larger DNGs can take up to ~12s
    deadline = time.time() + 25.0
    while time.time() < deadline:
        time.sleep(1.0)
        root = dump_ui()
        if find_node(root, text="Develop") and find_node(root, desc="Apply"):
            tap(996, 2243, wait=1.0)
            break
        if find_node(root, text="Export") and find_node(root, text="Looks"):
            return
    else:
        raise RuntimeError(f"Timed out waiting for Develop screen on {raw['filename']}")

    # Wait for main editor (Export + Grainy Film)
    deadline = time.time() + 20.0
    while time.time() < deadline:
        root = dump_ui()
        if find_node(root, text="Export") and find_node(root, text="Looks"):
            return
        time.sleep(0.7)
    raise RuntimeError(f"Timed out waiting for main editor after Develop on {raw['filename']}")


def export_current_to(dest: Path) -> int:
    """Trigger Export -> Export in Snapseed main editor, wait for JPEG, pull to dest."""
    dest.parent.mkdir(parents=True, exist_ok=True)
    clear_remote_exports()

    # Tap Export tab at bottom right (900, 2220)
    tap(900, 2220, wait=0.45)
    # Tap "Export" ("Create a copy with permanent changes.") at (300, 1566)
    tap(300, 1566, wait=0.35)

    # Poll /sdcard/Pictures/Snapseed/ until a JPEG appears and stops growing
    deadline = time.time() + 35.0
    found_name = None
    last_sz = -1
    stable = 0
    while time.time() < deadline:
        files = list_remote_exports()
        if files:
            name, sz = files[0]
            if sz > 50_000 and sz == last_sz:
                stable += 1
                if stable >= 2:
                    found_name = name
                    break
            else:
                last_sz = sz
                stable = 0
        time.sleep(0.25)

    if not found_name:
        # Check if Export menu didn't register the tap; retry once via UI dump
        root = dump_ui()
        pt = find_node(root, text="Create a copy with permanent changes.")
        if pt:
            tap(pt[0], pt[1], wait=0.5)
            for _ in range(40):
                files = list_remote_exports()
                if files and files[0][1] > 50_000:
                    time.sleep(0.7)
                    found_name = files[0][0]
                    break
                time.sleep(0.4)

    if not found_name:
        raise RuntimeError(f"Export timed out waiting for JPEG for {dest}")

    tmp = dest.with_suffix(".tmp.jpg")
    adb("pull", found_name, str(tmp))
    clear_remote_exports()
    sz = tmp.stat().st_size
    if sz < 500_000:
        tmp.unlink(missing_ok=True)
        raise RuntimeError(f"Exported JPEG too small/black ({sz} bytes) for {dest}")
    tmp.replace(dest)

    # Brief settle before next action
    time.sleep(0.15)
    return sz


def undo_last_edit() -> None:
    """Tap Undo in main editor and verify Edit Stack returns to depth 1 (Develop only)."""
    depth = None
    for _ in range(12):
        tap(414, 138, wait=0.35)
        root = dump_ui()
        # Edit stack depth badge sits near [540..580, 90..150]
        depth = None
        for n in root.iter("node"):
            t = n.attrib.get("text", "")
            if t.isdigit():
                m = re.findall(r"\d+", n.attrib.get("bounds", ""))
                if len(m) == 4 and 500 <= int(m[0]) <= 620 and 70 <= int(m[1]) <= 180:
                    depth = int(t)
                    break
        if depth == 1:
            return
    raise RuntimeError(f"Undo failed to return Edit Stack to depth 1 (depth={depth})")


def open_grainy_film() -> None:
    """Tap Grainy Film on the main editor favorites bar and verify it opened."""
    for _ in range(3):
        tap(230, 2030, wait=0.55)
        root = dump_ui()
        if find_node(root, text="Grainy Film") and find_node(root, desc="Apply"):
            return
    raise RuntimeError("Failed to open Grainy Film tool")


def read_current_param(root: ET.Element) -> tuple[str, int]:
    name, val_s = "", ""
    for n in root.iter("node"):
        m = re.findall(r"\d+", n.attrib.get("bounds", ""))
        if len(m) == 4 and 1710 <= int(m[1]) <= 1830 and n.attrib.get("text"):
            if int(m[0]) < 460:
                name = n.attrib["text"]
            else:
                val_s = n.attrib["text"]
    val = int(val_s.replace("+", "")) if val_s else 0
    return name, val


def select_grainy_param(target: str) -> tuple[str, int]:
    """Always verify the active parameter name before & after tapping the Adjust popup."""
    for _ in range(4):
        cur_name, cur_val = read_current_param(dump_ui())
        if cur_name == target:
            return cur_name, cur_val
        if cur_name not in GRAINY_PARAMS:
            time.sleep(0.4)
            continue
        ci = GRAINY_PARAMS.index(cur_name)
        ti = GRAINY_PARAMS.index(target)
        tap(260, 1775, wait=0.45)
        tap(540, 872 + (ti - ci) * 100, wait=0.45)
    cur_name, cur_val = read_current_param(dump_ui())
    if cur_name != target:
        raise RuntimeError(f"Failed to select parameter {target!r} (stuck on {cur_name!r})")
    return cur_name, cur_val


def set_grainy_param(target: str, value: int) -> int:
    """Select Grainy Film parameter and set its slider to value, verifying the resulting value."""
    _, cur_val = select_grainy_param(target)
    if abs(cur_val - value) <= 1:
        return cur_val
    lo, hi = PARAM_RANGES[target]
    px_per_unit = 996.0 / (hi - lo)

    if value <= lo:
        x = 42
    elif value >= hi:
        x = 1038
    elif value == (lo + hi) // 2:
        x = 540
    else:
        frac = (value - lo) / (hi - lo)
        x = int(round(42 + frac * 996))

    for _ in range(4):
        tap(x, 1852, wait=0.3)
        read_name, read_val = read_current_param(dump_ui())
        if read_name != target:
            select_grainy_param(target)
            continue
        if abs(read_val - value) <= 1 or (value <= lo and read_val == lo) or (value >= hi and read_val == hi):
            return read_val
        # Closed-loop proportional correction
        delta_px = int(round((value - read_val) * px_per_unit))
        if delta_px == 0:
            delta_px = 4 if value > read_val else -4
        x = max(42, min(1038, x + delta_px))

    _, read_val = read_current_param(dump_ui())
    if abs(read_val - value) > 2:
        raise RuntimeError(f"Failed to set {target}={value} (got {read_val})")
    return read_val


def select_grainy_style(style: str) -> None:
    """In Grainy Film, always verify the exact visible Style <name> node before tapping."""
    idx = ALL_GRAINY_STYLES.index(style)

    for _ in range(20):
        root = dump_ui()
        pt = find_node(root, desc=f"Style {style}")
        if pt and 60 <= pt[0] <= 1020:
            tap(pt[0], pt[1], wait=0.55)
            return
        visible_idxs = []
        for n in root.iter("node"):
            d = n.attrib.get("content-desc", "")
            if d.startswith("Style ") and d[6:] in ALL_GRAINY_STYLES:
                visible_idxs.append(ALL_GRAINY_STYLES.index(d[6:]))
        if not visible_idxs:
            raise RuntimeError(f"Not on Grainy Film screen while looking for {style}")
        # Use slow drags (dur_ms=450) to eliminate fling overshoot; tile width is 179px
        if max(visible_idxs) < idx:
            gap = idx - max(visible_idxs)
            dx = min(650, max(260, gap * 179 + 120))
            swipe(880, 2020, 880 - dx, 2020, dur_ms=450, wait=0.35)
        elif min(visible_idxs) > idx:
            gap = min(visible_idxs) - idx
            dx = min(650, max(260, gap * 179 + 120))
            swipe(200, 2020, 200 + dx, 2020, dur_ms=450, wait=0.35)
        else:
            if pt and pt[0] < 60:
                swipe(300, 2020, 620, 2020, dur_ms=450, wait=0.35)
            else:
                swipe(780, 2020, 460, 2020, dur_ms=450, wait=0.35)
    raise RuntimeError(f"Could not find Grainy Film style {style}")


def apply_and_export_grainy(style: str, dest: Path, params: dict[str, int] | None = None,
                            verify_params: bool = False) -> tuple[int, dict[str, int]]:
    open_grainy_film()
    select_grainy_style(style)
    actual_params: dict[str, int] = {}
    if params:
        for p_name, p_val in params.items():
            actual = set_grainy_param(p_name, p_val)
            actual_params[p_name] = actual
    # Apply Grainy Film (996, 2243)
    tap(996, 2243, wait=0.7)
    sz = export_current_to(dest)
    undo_last_edit()
    return sz, actual_params


def apply_and_export_look(look_name: str, dest: Path) -> int:
    """Open Looks tab -> find look_name -> Apply -> Export -> Undo."""
    tap(180, 2220, wait=1.0)
    # Scroll to far left first
    for _ in range(4):
        swipe(150, 2000, 950, 2000, dur_ms=180, wait=0.2)

    found = False
    for _ in range(14):
        root = dump_ui()
        # Dismiss community banner if present
        dis = find_node(root, text="DISMISS")
        if dis:
            tap(dis[0], dis[1], wait=0.4)
            root = dump_ui()
        pt = find_node(root, text=look_name)
        if pt and 80 <= pt[0] <= 1000:
            tap(pt[0], pt[1] - 60, wait=1.2)
            found = True
            break
        swipe(860, 2000, 300, 2000, dur_ms=450, wait=0.4)

    if not found:
        tap(135, 2243, wait=0.5)  # Cancel Looks
        raise RuntimeError(f"Could not find Look {look_name!r}")

    # Tap Apply (945, 2243)
    tap(945, 2243, wait=1.0)
    sz = export_current_to(dest)
    undo_last_edit()
    return sz


def capture_style_defaults(raw: dict) -> None:
    """Record exact default (Style Strength, Grain, Grain Size, Grain Texture, Grain Blur) for all 11 new styles + Original."""
    if DEFAULTS_PATH.exists():
        return
    print("Capturing exact default parameters for all 11 new film styles + Original...", flush=True)
    open_raw_in_snapseed(raw)
    open_grainy_film()
    defaults = {}
    styles_to_read = NEW_FILM_STYLES + ["Y01", "A01", "B01", "L01", "X01", "Original"]
    for style in styles_to_read:
        select_grainy_style(style)
        vals = {}
        for p in GRAINY_PARAMS:
            _, v = select_grainy_param(p)
            vals[p] = v
        select_grainy_param("Style Strength")
        defaults[style] = vals
        print(f"  {style:8s}: {vals}", flush=True)
        # Re-open cleanly if needed so scrolling starts deterministically
        tap(84, 2243, wait=0.5)  # Cancel
        open_grainy_film()
    tap(84, 2243, wait=0.5)
    DEFAULTS_PATH.parent.mkdir(parents=True, exist_ok=True)
    DEFAULTS_PATH.write_text(json.dumps(defaults, indent=2))
    print(f"Saved style defaults to {DEFAULTS_PATH}", flush=True)


def load_manifest() -> dict:
    if MANIFEST_PATH.exists():
        return json.loads(MANIFEST_PATH.read_text())
    return {"snapseed_version": "4.2.6.1046503647", "raws": [], "exports": {}}


def save_manifest(m: dict) -> None:
    MANIFEST_PATH.parent.mkdir(parents=True, exist_ok=True)
    MANIFEST_PATH.write_text(json.dumps(m, indent=2, sort_keys=True))


def is_done(path: Path) -> bool:
    return path.exists() and path.stat().st_size > 500_000


def slug(s: str) -> str:
    return re.sub(r"[^a-zA-Z0-9]+", "_", s).strip("_").lower()


def build_jobs(raws: list[dict], phases: list[str]) -> dict[str, list[dict]]:
    """Group jobs by RAW stem so each RAW is opened ONCE per run."""
    by_raw: dict[str, list[dict]] = {r["stem"]: [] for r in raws}

    for r in raws:
        stem = r["stem"]
        jobs = by_raw[stem]

        if "baseline" in phases:
            jobs.append({
                "kind": "baseline",
                "label": "develop_0",
                "dest": EXPORTS_DIR / "baseline" / f"{stem}__develop_0.jpg",
            })

        if "new-film-default" in phases:
            for st in NEW_FILM_STYLES:
                jobs.append({
                    "kind": "grainy",
                    "style": st,
                    "params": None,
                    "verify": False,
                    "label": f"{st}_default",
                    "dest": EXPORTS_DIR / "new_film_default" / st / f"{stem}__{st}_default.jpg",
                })

        if "new-film-nograin" in phases:
            if stem in SUBSET_8:
                for st in NEW_FILM_STYLES:
                    jobs.append({
                        "kind": "grainy",
                        "style": st,
                        "params": {"Grain": 0},
                        "verify": False,
                        "label": f"{st}_grain0",
                        "dest": EXPORTS_DIR / "new_film_nograin" / st / f"{stem}__{st}_grain0.jpg",
                    })
            if stem in SUBSET_1:
                for st in NEW_FILM_STYLES:
                    jobs.append({
                        "kind": "grainy",
                        "style": st,
                        "params": {"Style Strength": 100, "Grain": 0},
                        "verify": False,
                        "label": f"{st}_str100_grain0",
                        "dest": EXPORTS_DIR / "new_film_str100_nograin" / st / f"{stem}__{st}_str100_grain0.jpg",
                    })

        if "grain-sweep" in phases and stem in SUBSET_3_GRAIN:
            for label, params in GRAIN_SWEEP_CONFIGS:
                jobs.append({
                    "kind": "grainy",
                    "style": "Original",
                    "params": params,
                    "verify": True,
                    "label": label,
                    "dest": EXPORTS_DIR / "grain_sweep" / stem / f"{stem}__{label}.jpg",
                })

        if "classic-film" in phases:
            if stem in SUBSET_4:
                for st in CLASSIC_FILM_STYLES:
                    jobs.append({
                        "kind": "grainy",
                        "style": st,
                        "params": None,
                        "verify": False,
                        "label": f"{st}_default",
                        "dest": EXPORTS_DIR / "classic_film_default" / st / f"{stem}__{st}_default.jpg",
                    })
            if stem in SUBSET_2:
                for st in CLASSIC_FILM_STYLES:
                    jobs.append({
                        "kind": "grainy",
                        "style": st,
                        "params": {"Grain": 0},
                        "verify": False,
                        "label": f"{st}_grain0",
                        "dest": EXPORTS_DIR / "classic_film_nograin" / st / f"{stem}__{st}_grain0.jpg",
                    })

        if "looks" in phases and stem in SUBSET_4:
            for lk in LOOKS_CLEAN:
                s = slug(lk)
                jobs.append({
                    "kind": "look",
                    "look": lk,
                    "label": s,
                    "dest": EXPORTS_DIR / "looks" / s / f"{stem}__{s}.jpg",
                })

        if "looks-glow" in phases and stem in SUBSET_4:
            for lk in LOOKS_GLOW:
                s = slug(lk)
                jobs.append({
                    "kind": "look",
                    "look": lk,
                    "label": s,
                    "dest": EXPORTS_DIR / "looks" / s / f"{stem}__{s}.jpg",
                })

    return by_raw


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--phase", required=True,
                    choices=["defaults", "baseline", "new-film-default", "new-film-nograin",
                             "grain-sweep", "classic-film", "looks", "looks-glow", "all"])
    ap.add_argument("--only-raw", help="Optional comma-separated RAW stems to process")
    args = ap.parse_args()

    WORK_DIR.mkdir(parents=True, exist_ok=True)
    EXPORTS_DIR.mkdir(parents=True, exist_ok=True)

    raws = get_mediastore_raws()
    if len(raws) != 20:
        print(f"WARNING: expected 20 DNGs in MediaStore, found {len(raws)}", flush=True)
    if args.only_raw:
        want = set(args.only_raw.split(","))
        raws = [r for r in raws if r["stem"] in want]

    if args.phase == "defaults":
        capture_style_defaults(raws[0])
        return

    all_phases = ["baseline", "new-film-default", "new-film-nograin", "grain-sweep", "classic-film", "looks"]
    phases = all_phases if args.phase == "all" else [args.phase]

    manifest = load_manifest()
    manifest["raws"] = [r["filename"] for r in raws]
    by_raw = build_jobs(raws, phases)

    total = sum(len(v) for v in by_raw.values())
    pending = sum(1 for v in by_raw.values() for j in v if not is_done(j["dest"]))
    print(f"Phases={phases} | Total jobs={total} | Remaining={pending} | Already done={total - pending}", flush=True)

    done_now = 0
    t_start = time.time()

    for r in raws:
        stem = r["stem"]
        todo = [j for j in by_raw[stem] if not is_done(j["dest"])]
        if not todo:
            continue

        print(f"\n=== Opening {r['filename']} ({len(todo)} exports remaining) ===", flush=True)
        open_raw_in_snapseed(r)

        for job in todo:
            dest: Path = job["dest"]
            rel = str(dest)
            for attempt in range(1, 4):
                try:
                    t0 = time.time()
                    if job["kind"] == "baseline":
                        sz = export_current_to(dest)
                        actual = {}
                    elif job["kind"] == "grainy":
                        sz, actual = apply_and_export_grainy(
                            job["style"], dest, params=job["params"], verify_params=job["verify"]
                        )
                    elif job["kind"] == "look":
                        sz = apply_and_export_look(job["look"], dest)
                        actual = {}
                    else:
                        raise ValueError(job["kind"])

                    dt = time.time() - t0
                    done_now += 1
                    avg = (time.time() - t_start) / done_now
                    eta_m = (pending - done_now) * avg / 60.0
                    manifest["exports"][rel] = {
                        "raw": r["filename"],
                        "kind": job["kind"],
                        "style": job.get("style") or job.get("look") or "develop_0",
                        "requested_params": job.get("params"),
                        "actual_params": actual or job.get("params"),
                        "bytes": sz,
                    }
                    if done_now % 5 == 0:
                        save_manifest(manifest)
                    print(f"  [{done_now:3d}/{pending}] {stem} | {job['label']:20s} | {sz/1e6:5.2f}MB | {dt:4.1f}s | ETA {eta_m:4.1f}m", flush=True)
                    break
                except Exception as e:
                    print(f"  ERROR (attempt {attempt}) on {stem}/{job['label']}: {e}", flush=True)
                    if attempt == 3:
                        raise
                    open_raw_in_snapseed(r)

    save_manifest(manifest)
    print(f"\nCOMPLETED {done_now} exports in {(time.time()-t_start)/60:.1f} min!", flush=True)


if __name__ == "__main__":
    main()
