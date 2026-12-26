#!/usr/bin/env python3
"""Batch-export a 17x17x17 padded Hald CLUT through every Snapseed 4.2.6 film style & look.

Exports full-resolution JPEGs of `snapseed-dataset/work/hald17_calib.png` (2304x2240,
4,913 shuffled RGB grid patches + 81 neutral grey vignette anchors) into
`snapseed-dataset/exports/hald/` for:
  - Grainy Film New Emulsions (11): KP1..TC1 (Style Strength=100, Grain=0)
  - Grainy Film Classic (20):       Y01..X05 (Style Strength=100, Grain=0)
  - Noir (14):                      S01..H03 (Grain=0)
  - Vintage (12):                   1..12    (Vignette Strength=0)
  - Retrolux (13):                  1..13    (Scratches=0, Light Leaks=0)
  - Black & White (6):              Neutral..Darken Sky (Grain=0)
  - Clean Looks (7):                Pop, Accentuate, Morning, Fine Art, Push, Structure, Silhouette

Resumable: existing files > 30 KB are skipped automatically.
"""
from __future__ import annotations

import argparse
import importlib.util
import json
import re
import sys
import time
import xml.etree.ElementTree as ET
from pathlib import Path

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("se", HERE / "snapseed-export.py")
se = importlib.util.module_from_spec(spec)
spec.loader.exec_module(se)

HALD_EXPORT_DIR = Path("snapseed-dataset/exports/hald")
HALD_DEFAULTS_PATH = HALD_EXPORT_DIR / "tool_defaults.json"

NOIR_STYLES = ["S01", "S02", "S03", "S04", "C01", "C02", "C03", "F01", "F02", "F03", "F04", "H01", "H02", "H03"]
VINTAGE_STYLES = [str(i) for i in range(1, 13)]
RETROLUX_STYLES = [str(i) for i in range(1, 14)]
BW_STYLES = ["Neutral", "Contrast", "Bright", "Dark", "Film", "Darken Sky"]

TOOL_PARAMS = {
    "Grainy Film": (
        ["Style Strength", "Grain", "Grain Size", "Grain Texture", "Grain Blur"],
        {"Style Strength": (0, 100), "Grain": (0, 100), "Grain Size": (0, 100), "Grain Texture": (0, 100), "Grain Blur": (-100, 100)},
    ),
    "Noir": (
        ["Brightness", "Wash", "Grain", "Filter Strength"],
        {"Brightness": (-100, 100), "Wash": (0, 100), "Grain": (0, 100), "Filter Strength": (0, 100)},
    ),
    "Vintage": (
        ["Brightness", "Saturation", "Style Strength", "Vignette Strength"],
        {"Brightness": (-100, 100), "Saturation": (-100, 100), "Style Strength": (0, 100), "Vignette Strength": (0, 100)},
    ),
    "Retrolux": (
        ["Brightness", "Contrast", "Saturation", "Style Strength", "Scratches", "Light Leaks"],
        {"Brightness": (-100, 100), "Contrast": (-100, 100), "Saturation": (-100, 100),
         "Style Strength": (0, 100), "Scratches": (0, 100), "Light Leaks": (0, 100)},
    ),
    "Black & White": (
        ["Brightness", "Contrast", "Grain"],
        {"Brightness": (-100, 100), "Contrast": (-100, 100), "Grain": (0, 100)},
    ),
}


def find_hald_mediastore() -> dict:
    out = se.adb("shell", "content", "query",
                 "--uri", "content://media/external/images/media",
                 "--projection", "_id:_display_name:mime_type")
    for line in out.splitlines():
        if "hald17_calib.png" in line:
            m = re.search(r"_id=(\d+),\s*_display_name=([^,]+),\s*mime_type=(\S+)", line)
            if m:
                return {"id": m.group(1), "name": m.group(2).strip(), "mime": m.group(3).strip()}
    raise RuntimeError("hald17_calib.png not found in MediaStore")


def open_hald(item: dict) -> None:
    se.adb("shell", "am", "force-stop", se.PKG, check=False)
    time.sleep(0.4)
    uri = f"content://media/external/images/media/{item['id']}"
    se.adb("shell", "am", "start", "-a", "android.intent.action.EDIT",
           "-d", uri, "-t", item["mime"], "-p", se.PKG)
    for _ in range(25):
        time.sleep(0.6)
        root = se.dump_ui()
        if se.find_node(root, text="Export") and se.find_node(root, text="Looks"):
            return
    raise RuntimeError("Timed out opening hald17_calib.png in Snapseed")


def undo_to_zero() -> None:
    depth = -1
    for _ in range(10):
        se.tap(414, 138, wait=0.3)
        root = se.dump_ui()
        depth = 0
        for n in root.iter("node"):
            t = n.attrib.get("text", "")
            if t.isdigit():
                m = re.findall(r"\d+", n.attrib.get("bounds", ""))
                if len(m) == 4 and 500 <= int(m[0]) <= 620 and 70 <= int(m[1]) <= 180:
                    depth = int(t)
                    break
        if depth == 0:
            return
    raise RuntimeError(f"Undo failed to reach depth 0 (depth={depth})")


def export_hald(dest: Path) -> int:
    dest.parent.mkdir(parents=True, exist_ok=True)
    se.clear_remote_exports()
    se.tap(900, 2220, wait=0.45)
    se.tap(300, 1566, wait=0.35)
    deadline = time.time() + 25.0
    found = None
    last_sz = -1
    stable = 0
    while time.time() < deadline:
        files = se.list_remote_exports()
        if files:
            name, sz = files[0]
            if sz > 25_000 and sz == last_sz:
                stable += 1
                if stable >= 2:
                    found = name
                    break
            else:
                last_sz = sz
                stable = 0
        time.sleep(0.2)
    if not found:
        root = se.dump_ui()
        pt = se.find_node(root, text="Create a copy with permanent changes.")
        if pt:
            se.tap(pt[0], pt[1], wait=0.5)
            for _ in range(30):
                files = se.list_remote_exports()
                if files and files[0][1] > 25_000:
                    time.sleep(0.5)
                    found = files[0][0]
                    break
                time.sleep(0.3)
    if not found:
        raise RuntimeError(f"Export timed out for {dest}")
    tmp = dest.with_suffix(".tmp.jpg")
    se.adb("pull", found, str(tmp))
    se.clear_remote_exports()
    sz = tmp.stat().st_size
    if sz < 25_000:
        tmp.unlink(missing_ok=True)
        raise RuntimeError(f"Exported JPEG too small ({sz} bytes) for {dest}")
    tmp.replace(dest)
    time.sleep(0.12)
    return sz


def open_style_tool(tool_name: str) -> None:
    if tool_name == "Grainy Film":
        se.open_grainy_film()
        return
    for _ in range(3):
        root = se.dump_ui()
        if not se.find_node(root, text="STYLE"):
            tpt = se.find_node(root, text="Tools")
            if tpt:
                se.tap(tpt[0], tpt[1], wait=0.55)
            se.tap(935, 890, wait=0.45)
        root = se.dump_ui()
        pt = se.find_node(root, text=tool_name)
        if pt:
            se.tap(pt[0], pt[1] - 40, wait=0.65)
            r = se.dump_ui()
            if se.find_node(r, text=tool_name) and se.find_node(r, desc="Apply"):
                return
    raise RuntimeError(f"Failed to open tool {tool_name}")


def read_tool_param(root: ET.Element) -> tuple[str, int, int]:
    """Return (param_name, value, slider_y)."""
    name, val_s = "", ""
    slider_y = 1852
    for n in root.iter("node"):
        m = re.findall(r"\d+", n.attrib.get("bounds", ""))
        d = n.attrib.get("content-desc", "")
        if d.startswith("Parameter slider") and len(m) == 4:
            slider_y = (int(m[1]) + int(m[3])) // 2
        if len(m) == 4 and 1700 <= int(m[1]) <= 1830 and n.attrib.get("text"):
            if int(m[0]) < 460:
                name = n.attrib["text"]
            else:
                val_s = n.attrib["text"]
    val = int(val_s.replace("+", "")) if val_s else 0
    return name, val, slider_y


def select_tool_param(tool_name: str, target: str) -> tuple[str, int, int]:
    params, _ = TOOL_PARAMS[tool_name]
    for _ in range(5):
        root = se.dump_ui()
        cur_name, cur_val, sy = read_tool_param(root)
        if cur_name == target:
            return cur_name, cur_val, sy
        if cur_name not in params:
            time.sleep(0.35)
            continue
        ci = params.index(cur_name)
        ti = params.index(target)
        adj = se.find_node(root, desc="Adjust") or (260, 1775)
        se.tap(adj[0], adj[1], wait=0.4)
        se.tap(540, 872 + (ti - ci) * 100, wait=0.4)
    cur_name, cur_val, sy = read_tool_param(se.dump_ui())
    if cur_name != target:
        raise RuntimeError(f"[{tool_name}] Failed to select {target!r} (got {cur_name!r})")
    return cur_name, cur_val, sy


def set_tool_param(tool_name: str, target: str, value: int) -> int:
    _, ranges = TOOL_PARAMS[tool_name]
    _, cur_val, sy = select_tool_param(tool_name, target)
    if abs(cur_val - value) <= 1:
        return cur_val
    lo, hi = ranges[target]
    px_per_unit = 996.0 / (hi - lo)
    if value <= lo:
        x = 42
    elif value >= hi:
        x = 1038
    elif value == (lo + hi) // 2:
        x = 540
    else:
        x = int(round(42 + ((value - lo) / (hi - lo)) * 996))
    for _ in range(4):
        se.tap(x, sy, wait=0.28)
        read_name, read_val, sy = read_tool_param(se.dump_ui())
        if read_name != target:
            select_tool_param(tool_name, target)
            continue
        if abs(read_val - value) <= 1 or (value <= lo and read_val == lo) or (value >= hi and read_val == hi):
            return read_val
        delta_px = int(round((value - read_val) * px_per_unit))
        if delta_px == 0:
            delta_px = 4 if value > read_val else -4
        x = max(42, min(1038, x + delta_px))
    _, read_val, _ = read_tool_param(se.dump_ui())
    if abs(read_val - value) > 2:
        raise RuntimeError(f"[{tool_name}] Failed to set {target}={value} (got {read_val})")
    return read_val


def select_tool_style(all_styles: list[str], style: str) -> None:
    idx = all_styles.index(style)
    for _ in range(20):
        root = se.dump_ui()
        pt = se.find_node(root, desc=f"Style {style}")
        if pt and 60 <= pt[0] <= 1020:
            se.tap(pt[0], pt[1], wait=0.5)
            return
        visible_idxs = []
        for n in root.iter("node"):
            d = n.attrib.get("content-desc", "")
            if d.startswith("Style ") and d[6:] in all_styles:
                visible_idxs.append(all_styles.index(d[6:]))
        if not visible_idxs:
            raise RuntimeError(f"Style strip not visible while looking for {style}")
        if max(visible_idxs) < idx:
            gap = idx - max(visible_idxs)
            dx = min(650, max(260, gap * 179 + 120))
            se.swipe(880, 2020, 880 - dx, 2020, dur_ms=450, wait=0.3)
        elif min(visible_idxs) > idx:
            gap = min(visible_idxs) - idx
            dx = min(650, max(260, gap * 179 + 120))
            se.swipe(200, 2020, 200 + dx, 2020, dur_ms=450, wait=0.3)
        else:
            if pt and pt[0] < 60:
                se.swipe(300, 2020, 620, 2020, dur_ms=450, wait=0.3)
            else:
                se.swipe(780, 2020, 460, 2020, dur_ms=450, wait=0.3)
    raise RuntimeError(f"Could not find style {style}")


def run_tool_batch(tool_name: str, folder: str, styles: list[str], set_params: dict[str, int],
                   read_defaults: list[str], defaults_db: dict, item: dict) -> None:
    out_dir = HALD_EXPORT_DIR / folder
    out_dir.mkdir(parents=True, exist_ok=True)
    todo = [s for s in styles if not ((out_dir / f"hald__{se.slug(s)}.jpg").exists()
                                      and (out_dir / f"hald__{se.slug(s)}.jpg").stat().st_size > 25_000)]
    if not todo:
        print(f"[{tool_name}] All {len(styles)} already exported.", flush=True)
        return
    print(f"[{tool_name}] Exporting {len(todo)}/{len(styles)} Hald CLUTs...", flush=True)
    for idx_i, st in enumerate(todo, 1):
        dest = out_dir / f"hald__{se.slug(st)}.jpg"
        for attempt in range(2):
            try:
                open_style_tool(tool_name)
                select_tool_style(styles if tool_name != "Grainy Film" else se.ALL_GRAINY_STYLES, st)
                # Read default values before zeroing grain/vignette/scratches
                key = f"{folder}:{st}"
                if read_defaults and key not in defaults_db:
                    dvals = {}
                    for p in read_defaults:
                        _, v, _ = select_tool_param(tool_name, p)
                        dvals[p] = v
                    defaults_db[key] = dvals
                    HALD_DEFAULTS_PATH.write_text(json.dumps(defaults_db, indent=2, sort_keys=True))
                for p_name, p_val in set_params.items():
                    set_tool_param(tool_name, p_name, p_val)
                se.tap(996, 2243, wait=0.65)
                sz = export_hald(dest)
                undo_to_zero()
                print(f"  [{tool_name} {idx_i:2d}/{len(todo)}] {st:12s} -> {sz//1024:3d} KB", flush=True)
                break
            except Exception as e:
                print(f"  !! [{tool_name} {st}] attempt {attempt+1} failed: {e}", flush=True)
                open_hald(item)
                if attempt == 1:
                    raise


def run_looks_batch(item: dict) -> None:
    out_dir = HALD_EXPORT_DIR / "looks"
    out_dir.mkdir(parents=True, exist_ok=True)
    todo = [lk for lk in se.LOOKS_CLEAN if not ((out_dir / f"hald__{se.slug(lk)}.jpg").exists()
                                                and (out_dir / f"hald__{se.slug(lk)}.jpg").stat().st_size > 25_000)]
    if not todo:
        print(f"[Looks] All {len(se.LOOKS_CLEAN)} already exported.", flush=True)
        return
    print(f"[Looks] Exporting {len(todo)}/{len(se.LOOKS_CLEAN)} Hald CLUTs...", flush=True)
    for i, lk in enumerate(todo, 1):
        dest = out_dir / f"hald__{se.slug(lk)}.jpg"
        for attempt in range(2):
            try:
                se.tap(180, 2220, wait=0.9)
                for _ in range(4):
                    se.swipe(150, 2000, 950, 2000, dur_ms=180, wait=0.2)
                found = False
                for _ in range(14):
                    root = se.dump_ui()
                    dis = se.find_node(root, text="DISMISS")
                    if dis:
                        se.tap(dis[0], dis[1], wait=0.35)
                        root = se.dump_ui()
                    pt = se.find_node(root, text=lk)
                    if pt and 80 <= pt[0] <= 1000:
                        se.tap(pt[0], pt[1] - 60, wait=1.0)
                        found = True
                        break
                    se.swipe(860, 2000, 300, 2000, dur_ms=450, wait=0.35)
                if not found:
                    raise RuntimeError(f"Look {lk!r} not found")
                se.tap(945, 2243, wait=0.8)
                sz = export_hald(dest)
                undo_to_zero()
                print(f"  [Looks {i}/{len(todo)}] {lk:14s} -> {sz//1024:3d} KB", flush=True)
                break
            except Exception as e:
                print(f"  !! [Looks {lk}] attempt {attempt+1} failed: {e}", flush=True)
                open_hald(item)
                if attempt == 1:
                    raise


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--only", choices=["all", "new", "classic", "noir", "vintage", "retrolux", "bw", "looks"], default="all")
    args = ap.parse_args()

    HALD_EXPORT_DIR.mkdir(parents=True, exist_ok=True)
    defaults_db = json.loads(HALD_DEFAULTS_PATH.read_text()) if HALD_DEFAULTS_PATH.exists() else {}
    item = find_hald_mediastore()
    open_hald(item)

    # Reuse the 4 already-validated test exports if present
    test_dir = Path("snapseed-dataset/exports/hald_test")
    if test_dir.exists():
        new_dir = HALD_EXPORT_DIR / "grainy_new"
        new_dir.mkdir(parents=True, exist_ok=True)
        for st in ["KP1", "PD1", "TC1", "AS1"]:
            src = test_dir / f"hald__{st}_str100_g0.jpg"
            dst = new_dir / f"hald__{se.slug(st)}.jpg"
            if src.exists() and not dst.exists():
                dst.write_bytes(src.read_bytes())

    if args.only in ("all", "new"):
        run_tool_batch("Grainy Film", "grainy_new", se.NEW_FILM_STYLES,
                       {"Style Strength": 100, "Grain": 0}, [], defaults_db, item)
    if args.only in ("all", "classic"):
        run_tool_batch("Grainy Film", "grainy_classic", se.CLASSIC_FILM_STYLES,
                       {"Style Strength": 100, "Grain": 0}, [], defaults_db, item)
    if args.only in ("all", "noir"):
        run_tool_batch("Noir", "noir", NOIR_STYLES,
                       {"Grain": 0}, ["Brightness", "Wash", "Grain", "Filter Strength"], defaults_db, item)
    if args.only in ("all", "vintage"):
        run_tool_batch("Vintage", "vintage", VINTAGE_STYLES,
                       {"Vignette Strength": 0}, ["Brightness", "Saturation", "Style Strength", "Vignette Strength"], defaults_db, item)
    if args.only in ("all", "retrolux"):
        run_tool_batch("Retrolux", "retrolux", RETROLUX_STYLES,
                       {"Scratches": 0, "Light Leaks": 0}, ["Brightness", "Contrast", "Saturation", "Style Strength", "Scratches", "Light Leaks"], defaults_db, item)
    if args.only in ("all", "bw"):
        run_tool_batch("Black & White", "bw", BW_STYLES,
                       {"Grain": 0}, ["Brightness", "Contrast", "Grain"], defaults_db, item)
    if args.only in ("all", "looks"):
        run_looks_batch(item)

    print("ALL HALD EXPORTS COMPLETE!", flush=True)


if __name__ == "__main__":
    main()
