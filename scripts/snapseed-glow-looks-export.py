#!/usr/bin/env python3
"""Extract Snapseed 4.2.6 Glow & Community Looks via View Edits stack stripping.

Snapseed's Glamour Glow, Bloom, Halation, Vignette, and Frames passes can render black
under headless software/host GPU emulation. This script applies each of the 8 Glow &
Community Looks to the 17x17x17 Hald calibration chart (`hald17_calib.png`), opens
`View edits`, reads the exact Glamour Glow / Grainy Film layer parameters into
`snapseed-dataset/exports/hald/looks_glow/glow_recipes.json`, deletes the glow/vignette/
frame layers from the stack, and exports clean Hald CLUTs for `scripts/snapseed-pack-luts.py`.
"""
from __future__ import annotations

import importlib.util
import json
import re
import time
from pathlib import Path

import numpy as np
from PIL import Image

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("sh", HERE / "snapseed-hald-export.py")
sh = importlib.util.module_from_spec(spec)
spec.loader.exec_module(sh)
se = sh.se

OUT_DIR = Path("snapseed-dataset/exports/hald/looks_glow")
RECIPES_OUT = OUT_DIR / "glow_recipes.json"

GLOW_LOOKS = [
    "Faded Glow",
    "Golden Glow",
    "Vintage Glow",
    "Venice ‘76",
    "Portrait",
    "Smooth",
    "Bright",
    "Cinematic Film",
]
STRIP_TOOLS = {"Glamour Glow", "Bloom", "Halation", "Frames", "Vignette"}


def apply_look_by_name(lk: str) -> None:
    se.tap(180, 2220, wait=0.9)
    for _ in range(6):
        se.swipe(150, 2000, 950, 2000, dur_ms=160, wait=0.15)
    for _ in range(18):
        root = se.dump_ui()
        dis = se.find_node(root, text="DISMISS")
        if dis:
            se.tap(dis[0], dis[1], wait=0.35)
            root = se.dump_ui()
        pt = se.find_node(root, text=lk)
        if pt and 80 <= pt[0] <= 1000:
            se.tap(pt[0], pt[1] - 60, wait=3.0 if lk == "Cinematic Film" else 1.2)
            se.tap(945, 2243, wait=1.5 if lk == "Cinematic Film" else 0.9)
            return
        se.swipe(860, 2000, 280, 2000, dur_ms=420, wait=0.3)
    raise RuntimeError(f"Look {lk!r} not found")


def open_edit_stack() -> None:
    for _ in range(10):
        root = se.dump_ui()
        pt = se.find_node(root, desc="Edit stack") or se.find_node(root, desc="View edits")
        if pt:
            se.tap(pt[0], pt[1], wait=0.9)
            return
        time.sleep(0.6)
    raise RuntimeError("Edit stack button not found")


def expand_layer(tool_d: str):
    r = se.dump_ui()
    for _ in range(3):
        pt = se.find_node(r, desc=tool_d)
        if not pt:
            return r
        for n in r.iter("node"):
            if n.attrib.get("text") == "Delete":
                c = se.bounds_center(n.attrib.get("bounds", ""))
                if c and abs(c[1] - pt[1]) < 150:
                    return r
        se.tap(pt[0], pt[1], wait=0.5)
        r = se.dump_ui()
    return r


def read_classic_params() -> dict[str, int]:
    """Read all numeric parameters from a classic Snapseed tool (Glamour Glow, Grainy Film)."""
    vals: dict[str, int] = {}
    root = se.dump_ui()
    p0, v0, _ = sh.read_tool_param(root)
    if p0:
        vals[p0] = v0
    adj = se.find_node(root, desc="Adjust")
    if adj:
        for step in (1, 2, 3, 4):
            se.tap(adj[0], adj[1], wait=0.35)
            se.tap(540, 872 + step * 100, wait=0.4)
            p, v, _ = sh.read_tool_param(se.dump_ui())
            if p and p not in vals:
                vals[p] = v
                se.tap(adj[0], adj[1], wait=0.35)
                se.tap(540, 872 - step * 100, wait=0.35)
            else:
                break
    return vals


def main() -> None:
    OUT_DIR.mkdir(parents=True, exist_ok=True)
    recipes = json.loads(RECIPES_OUT.read_text()) if RECIPES_OUT.exists() else {}
    item = sh.find_hald_mediastore()
    sh.open_hald(item)

    for lk in GLOW_LOOKS:
        sl = se.slug(lk)
        dest = OUT_DIR / f"hald__{sl}.jpg"
        if dest.exists() and dest.stat().st_size > 40_000 and sl in recipes:
            print(f"Skipping {lk} (already extracted)", flush=True)
            continue
        print(f"\n=== Extracting {lk} ===", flush=True)
        apply_look_by_name(lk)
        open_edit_stack()
        info = recipes.get(sl, {"name": lk, "steps": []})
        info["steps"] = []
        read_done: set[str] = set()

        for _ in range(16):
            root = se.dump_ui()
            layers = []
            for n in root.iter("node"):
                d = n.attrib.get("content-desc", "")
                pt = se.bounds_center(n.attrib.get("bounds", ""))
                if d and d not in ("Open edit menu.", "Image preview", "Original") and len(d) < 30 and pt and 1250 <= pt[1] <= 2200:
                    layers.append((d, pt))
                    if d not in info["steps"]:
                        info["steps"].append(d)

            strip_hit = next((d for d, _ in layers if d in STRIP_TOOLS), None)
            if strip_hit:
                if strip_hit == "Glamour Glow" and strip_hit not in read_done:
                    r2 = expand_layer(strip_hit)
                    ed = se.find_node(r2, text="Edit")
                    if ed:
                        se.tap(ed[0], ed[1], wait=0.7)
                        info["glow_params"] = read_classic_params()
                        print(f"    Glamour Glow params: {info['glow_params']}", flush=True)
                        se.tap(84, 2243, wait=0.65)
                    read_done.add(strip_hit)
                r2 = expand_layer(strip_hit)
                del_pt = se.find_node(r2, text="Delete")
                if not del_pt:
                    raise RuntimeError(f"Delete not found for {strip_hit}")
                se.tap(del_pt[0], del_pt[1], wait=0.65)
                print(f"    Deleted {strip_hit}", flush=True)
                continue

            if any(d == "Grainy Film" for d, _ in layers) and "Grainy Film" not in read_done:
                r2 = expand_layer("Grainy Film")
                ed = se.find_node(r2, text="Edit")
                if ed:
                    se.tap(ed[0], ed[1], wait=0.7)
                    info["grainy_film_params"] = read_classic_params()
                    print(f"    Grainy Film params: {info['grainy_film_params']}", flush=True)
                    se.tap(84, 2243, wait=0.65)
                read_done.add("Grainy Film")
                continue

            if not se.find_node(root, desc="Original"):
                se.swipe(540, 2000, 540, 1550, dur_ms=400, wait=0.45)
                continue
            break

        done_pt = se.find_node(se.dump_ui(), text="DONE")
        if done_pt:
            se.tap(done_pt[0], done_pt[1], wait=0.65)
        else:
            se.adb("shell", "input", "keyevent", "4")
            time.sleep(0.65)

        sz = sh.export_hald(dest)
        arr = np.asarray(Image.open(dest).convert("RGB"), dtype=np.float32) / 255.0
        mean_v, std_v = float(arr.mean()), float(arr.std())
        print(f"    Exported {dest.name}: {sz // 1024} KB | mean={mean_v:.4f} std={std_v:.4f}", flush=True)
        info["export_mean"] = round(mean_v, 4)
        info["export_std"] = round(std_v, 4)
        recipes[sl] = info
        RECIPES_OUT.write_text(json.dumps(recipes, indent=2, sort_keys=True))
        sh.undo_to_zero()


if __name__ == "__main__":
    main()
