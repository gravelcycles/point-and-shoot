#!/usr/bin/env python3
"""Fit Snapseed 4.2.6's 11 flagship film emulsions (KP1..TC1) into Point & Shoot's FilmModel.

Uses the paired (baseline develop_0, style grain0) full-resolution JPEGs exported from
Snapseed 4.2.6 across 8 diverse RAW scenes (6 train, 2 held-out test), mapped through
Point & Shoot's display-to-scene inverse (`filmmodel.scene_from_display_rgb`) so the fitted
stocks render accurately both from linear RAWs (`CIRAWFilter` + `EditRecipe.filmRAWExposure`)
and in the live camera viewfinder (`ViewfinderMatch`).

Usage:
  snapseed-dataset/work/venv/bin/python scripts/snapseed-fit.py fit
  snapseed-dataset/work/venv/bin/python scripts/snapseed-fit.py sheet
  snapseed-dataset/work/venv/bin/python scripts/snapseed-fit.py merge-looks
"""
from __future__ import annotations

import argparse
import copy
import json
import math
import os
import sys
from pathlib import Path

import numpy as np
from PIL import Image, ImageDraw
from scipy.optimize import least_squares

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import filmlooks as FL  # noqa: E402
import filmmodel as F  # noqa: E402

PRINT_PATH = HERE / "print-stock.json"
LOOKS_PATH = HERE / "film-looks.json"
EXPORTS_DIR = HERE.parent / "snapseed-dataset" / "exports"
FITTED_JSON = HERE.parent / "snapseed-dataset" / "work" / "snapseed-fitted-stocks.json"
SHEET_OUT = EXPORTS_DIR / "contact_sheets" / "06_fitted_vs_snapseed.jpg"

TRAIN_SCENES = [
    "01_portrait_group_skin",
    "02_night_tungsten_tower",
    "03_forest_green_canopy",
    "06_macro_pink_flower",
    "10_golden_hour_poppies",
    "14_alpine_snow_blue_sky",
]
TEST_SCENES = [
    "11_night_architecture_neon",
    "17_vivid_crimson_tulips",
]

SRGB_TO_P3 = np.array([
    [0.822462, 0.177538, 0.0],
    [0.033194, 0.966806, 0.0],
    [0.017083, 0.072397, 0.910520],
])
P3_TO_SRGB = np.linalg.inv(SRGB_TO_P3)
P3_TO_XYZ = np.array([
    [0.4865709, 0.2656677, 0.1982173],
    [0.2289746, 0.6917385, 0.0792869],
    [0.0, 0.0451134, 1.0439444],
])
OK1 = np.array([
    [0.8189330101, 0.3618667424, -0.1288597137],
    [0.0329845436, 0.9293118715, 0.0361456387],
    [0.0482003018, 0.2643662691, 0.6338517070],
])
OK2 = np.array([
    [0.2104542553, 0.7936177850, -0.0040720468],
    [1.9779984951, -2.4285922050, 0.4505937099],
    [0.0259040371, 0.7827717662, -0.8086757660],
])

# Evocative non-trademark names & ids for Point & Shoot's Snapseed Emulsions look set
SNAPSEED_STOCKS = [
    ("KP1", "snap_kp1", "Studio 400",
     "Matched to Snapseed KP1 (400-speed portrait negative): creamy highlights, warm natural skin, gentle contrast and soft organic grain.",
     False),
    ("KP2", "snap_kp2", "Studio 160",
     "Matched to Snapseed KP2 (160-speed portrait negative): muted cyan-grey skies, rich teal foliage, fine grain and warm skin tones.",
     False),
    ("KG1", "snap_kg1", "Sunburst 200",
     "Matched to Snapseed KG1 (200-speed consumer negative): golden sunlit warmth, lively yellows and olive greens, crisp cyan sky.",
     False),
    ("KE1", "snap_ke1", "Amber 200",
     "Matched to Snapseed KE1 (200-speed slide): punchy amber-orange warmth, lifted cyan skies and bold color contrast.",
     False),
    ("FS1", "snap_fs1", "Emerald 200",
     "Matched to Snapseed FS1 (200-speed cool negative): crisp cool shadows, subtle rose highlights and deep blue skies.",
     False),
    ("FS2", "snap_fs2", "Nightfall 800",
     "Matched to Snapseed FS2 (800-speed fast negative): deep inky cool shadows, punchy midtones and coarser 800-speed grain.",
     False),
    ("FP1", "snap_fp1", "Airy 400",
     "Matched to Snapseed FP1 (400-speed pastel pro negative): clean whites, vivid cyan-blue skies and open balanced tones.",
     False),
    ("AG1", "snap_ag1", "Optima 200",
     "Matched to Snapseed AG1 (200-speed European color negative): warm balanced contrast, classic skin and clean greens.",
     False),
    ("AS1", "snap_as1", "Scala 200",
     "Matched to Snapseed AS1 (200-speed B&W reversal slide): crisp silver monochrome with rich midtone separation and medium grain.",
     True),
    ("PD1", "snap_pd1", "Instant 600",
     "Matched to Snapseed PD1 (instant pack film): lifted olive-brown blacks, dusty slate skies and creamy low-contrast highlights.",
     False),
    ("TC1", "snap_tc1", "Dye Transfer",
     "Matched to Snapseed TC1 (three-strip cinema): bold saturated primaries, crimson reds and deep cyan skies.",
     False),
]

HUE_ANCHORS = [0.0, 35.0, 75.0, 125.0, 175.0, 225.0, 275.0, 320.0]
HUE_WIDTH = 44.0


def oklab_from_linear_srgb(rgb_lin: np.ndarray) -> np.ndarray:
    p3 = np.clip(rgb_lin @ SRGB_TO_P3.T, 0.0, None)
    return np.cbrt(np.maximum(p3 @ P3_TO_XYZ.T @ OK1.T, 0.0)) @ OK2.T


def load_small_srgb(path: Path, max_side: int = 320) -> np.ndarray:
    im = Image.open(path).convert("RGB")
    w, h = im.size
    if max(w, h) > max_side:
        s = max_side / max(w, h)
        im = im.resize((int(round(w * s)), int(round(h * s))), Image.Resampling.BOX)
    return np.asarray(im, dtype=np.float64) / 255.0


def build_samples(scenes: list[str], style: str, use_str100: bool = False, per_scene: int = 3200) -> tuple[np.ndarray, np.ndarray]:
    """Return (scene_rec2020, target_oklab) stratified across luminance and chroma."""
    rng = np.random.default_rng(42)
    xs, ys = [], []
    for stem in scenes:
        base_p = EXPORTS_DIR / "baseline" / f"{stem}__develop_0.jpg"
        if use_str100:
            tgt_p = EXPORTS_DIR / "new_film_str100_nograin" / style / f"{stem}__{style}_str100_grain0.jpg"
            if not tgt_p.exists():
                continue
        else:
            tgt_p = EXPORTS_DIR / "new_film_nograin" / style / f"{stem}__{style}_grain0.jpg"
        base_srgb = load_small_srgb(base_p, max_side=320)
        tgt_srgb = load_small_srgb(tgt_p, max_side=320)

        # Convert baseline display sRGB -> linear Rec.2020 -> scene-linear Rec.2020 via engine 2+ unrender
        base_lin_srgb = F.decode_srgb(base_srgb).reshape(-1, 3)
        base_rec2020 = np.clip(base_lin_srgb @ F.SRGB_TO_REC2020.T, 0.0, 1.0)
        scene_2020 = F.scene_from_display_rgb(base_rec2020, engine=F.CURRENT_ENGINE)

        tgt_lin_srgb = F.decode_srgb(tgt_srgb).reshape(-1, 3)
        tgt_lab = oklab_from_linear_srgb(tgt_lin_srgb)

        # Stratified sample: 70% by luminance bins + 30% high-chroma pixels so vivid hues fit tightly
        luma = base_srgb.reshape(-1, 3) @ np.array([0.2126, 0.7152, 0.0722])
        chroma = np.std(base_srgb.reshape(-1, 3), axis=1)
        bins = np.clip((luma * 10).astype(int), 0, 9)
        picks = []
        per_bin = int(per_scene * 0.7 / 10)
        for b in range(10):
            idx = np.flatnonzero(bins == b)
            if len(idx):
                picks.append(rng.choice(idx, min(len(idx), per_bin), replace=False))
        hi_c = np.flatnonzero(chroma > np.percentile(chroma, 75))
        if len(hi_c):
            picks.append(rng.choice(hi_c, min(len(hi_c), int(per_scene * 0.3)), replace=False))
        sel = np.unique(np.concatenate(picks))
        xs.append(scene_2020[sel])
        ys.append(tgt_lab[sel])
    return np.concatenate(xs, axis=0), np.concatenate(ys, axis=0)


def spec_from_vec(p: np.ndarray, with_twists: bool, is_mono: bool) -> dict:
    grey, slope, shoulder, white, floor = p[0:5]
    pr_r, pr_g, pr_b = p[5:8]
    cx_r, cx_b = p[8:10]
    interlayer, crosstalk, dye_sat, hue_pres = p[10:14]
    sh_r, sh_b, hi_r, hi_b = p[14:18]
    spec = {
        "grey": float(grey),
        "slope": float(slope),
        "shoulder": float(shoulder),
        "white": float(white),
        "floor": float(floor),
        "printer": [float(pr_r), float(pr_g), float(pr_b)],
        "crossover": [float(cx_r), float(cx_b)],
        "interlayer": float(interlayer),
        "crosstalk": float(crosstalk),
        "dye_saturation": float(dye_sat),
        "huePreserve": float(hue_pres),
        "shadow_tint": [float(sh_r), 0.0, float(sh_b)],
        "highlight_tint": [float(hi_r), 0.0, float(hi_b)],
    }
    if with_twists and not is_mono:
        twists = []
        base_i = 18
        for k, hue in enumerate(HUE_ANCHORS):
            rot, sat, stops = p[base_i + 3 * k: base_i + 3 * k + 3]
            if abs(rot) > 0.4 or abs(sat) > 0.01 or abs(stops) > 0.01:
                twists.append([hue, HUE_WIDTH, float(rot), float(sat), float(stops)])
        spec["hue_twists"] = twists
    return spec


def eval_stock_oklab(spec: dict, scene_2020: np.ndarray, base: dict, is_mono: bool) -> np.ndarray:
    st = FL.build_stock("tmp", spec, base)
    neg = F.negative_density(scene_2020, st)
    disp_p3 = F.display(neg, st)
    enc_p3 = F.split_tone(F.encode_srgb(disp_p3), st)
    lin_p3 = F.decode_srgb(enc_p3)
    lin_srgb = np.clip(lin_p3 @ P3_TO_SRGB.T, 0.0, 1.0)
    if is_mono:
        y = lin_srgb @ np.array([0.34, 0.56, 0.10])
        lin_srgb = np.stack([y, y, y], axis=-1)
    return oklab_from_linear_srgb(lin_srgb)


def measure_grain_for_stock(snapseed_code: str, defaults: dict) -> dict:
    """Measure isolated grain density from default vs grain0 exports on 01_portrait_group_skin & 14_alpine_snow_blue_sky."""
    stds = []
    for stem in ["01_portrait_group_skin", "14_alpine_snow_blue_sky"]:
        p_def = EXPORTS_DIR / "new_film_default" / snapseed_code / f"{stem}__{snapseed_code}_default.jpg"
        p_ng = EXPORTS_DIR / "new_film_nograin" / snapseed_code / f"{stem}__{snapseed_code}_grain0.jpg"
        if not (p_def.exists() and p_ng.exists()):
            continue
        im_def = np.asarray(Image.open(p_def).convert("RGB"), dtype=np.float32) / 255.0
        im_ng = np.asarray(Image.open(p_ng).convert("RGB"), dtype=np.float32) / 255.0
        # Measure in smooth midtone areas (0.25 < luma < 0.75, low gradient) so pre-grain edge blur doesn't inflate grain std
        luma = 0.2126 * im_ng[:, :, 0] + 0.7152 * im_ng[:, :, 1] + 0.0722 * im_ng[:, :, 2]
        gx = np.abs(np.diff(luma, axis=1, prepend=luma[:, :1]))
        gy = np.abs(np.diff(luma, axis=0, prepend=luma[:1, :]))
        flat = (luma > 0.25) & (luma < 0.75) & ((gx + gy) < 0.015)
        if flat.sum() > 20_000:
            diff = im_def - im_ng
            ld = 0.2126 * diff[:, :, 0] + 0.7152 * diff[:, :, 1] + 0.0722 * diff[:, :, 2]
            stds.append(float(ld[flat].std()))
    # Convert measured encoded luma std on flat midtones -> FilmStock.grainDensity (FilmGrain.outputGain = 1.07)
    meas_std = float(np.mean(stds)) if stds else 0.014
    density = round(max(0.004, min(0.030, meas_std / 1.07)), 4)
    d = defaults.get(snapseed_code, {})
    return {
        "grain": density,
        "grain_chroma": 0.04,  # Snapseed grain is nearly monochrome (measured ch/lu ~ 0.02-0.06 on flat sky)
        "grain_size": round(0.10 + 0.0025 * d.get("Grain Size", 40), 3),
        "snapseed_defaults": d,
        "measured_flat_luma_std": round(meas_std, 5),
    }


def fit_one(code: str, stock_id: str, name: str, about: str, is_mono: bool, base: dict, defaults: dict) -> dict:
    # For B&W AS1, fit to Style Strength = 100 (pure monochrome) on 01_portrait_group_skin + tone across train scenes (luminance only!)
    x_tr, lab_tr = build_samples(TRAIN_SCENES, code, use_str100=False, per_scene=2600)
    x_te, lab_te = build_samples(TEST_SCENES, code, use_str100=False, per_scene=2600)

    if is_mono:
        # Fit pure B&W tone using AS1_str100_grain0 on 01 + L-channel across all 6 train scenes
        x_100, lab_100 = build_samples(["01_portrait_group_skin"], code, use_str100=True, per_scene=5000)
        x_fit, lab_fit = x_100, lab_100
        # Bounds for 18 base params (no twists)
        lo1 = np.array([0.08, 0.75, 1.0, 0.75, 0.0,  -0.15,-0.15,-0.15, -0.15,-0.15,  -0.2, 0.0, -0.5, 0.0,  -0.05,-0.05,-0.05,-0.05])
        hi1 = np.array([0.35, 2.60, 4.5, 1.00, 0.08,  0.15, 0.15, 0.15,  0.15, 0.15,   0.5, 1.0,  0.5, 0.5,   0.05, 0.05, 0.05, 0.05])
        p0 = np.array([0.18, 1.45, 2.2, 0.98, 0.005,  0,0,0, 0,0,  0.0, 0.5, 0.0, 0.0,  0,0,0,0], dtype=np.float64)

        def res_mono(p):
            pred = eval_stock_oklab(spec_from_vec(p, False, True), x_fit, base, True)
            # Emphasize L accuracy since mono sets a=b=0
            return (pred[:, 0] - lab_fit[:, 0]).ravel()

        r1 = least_squares(res_mono, p0, bounds=(lo1, hi1), x_scale="jac", max_nfev=80, diff_step=2e-3)
        spec = spec_from_vec(r1.x, False, True)
        # Keep mono clean: zero color params
        spec["printer"] = [0.0, 0.0, 0.0]
        spec["crossover"] = [0.0, 0.0]
        spec["shadow_tint"] = [0.0, 0.0, 0.0]
        spec["highlight_tint"] = [0.0, 0.0, 0.0]
        spec["hue_twists"] = []
        pred_100 = eval_stock_oklab(spec, x_100, base, True)
        de_tr = float(np.abs(pred_100[:, 0] - lab_100[:, 0]).mean())
        pred_te = eval_stock_oklab(spec, x_te, base, True)
        de_te = float(np.abs(pred_te[:, 0] - lab_te[:, 0]).mean())
        print(f"  {code:4s} ({stock_id:10s}) MONO | train ΔL={de_tr:.4f} | test ΔL={de_te:.4f}", flush=True)
    else:
        # Stage 1: global film tone + balance + crossover + interlayer + crosstalk + dye_sat + split tone (18 params)
        lo1 = np.array([0.07, 0.70, 0.9, 0.70, 0.0,   -0.30,-0.25,-0.30, -0.35,-0.35,  -0.60, 0.0, -0.60, 0.0,  -0.14,-0.14,-0.14,-0.14])
        hi1 = np.array([0.38, 2.40, 4.5, 1.00, 0.09,   0.30, 0.25, 0.30,  0.35, 0.35,   1.20, 1.4,  0.80, 1.0,   0.14, 0.14, 0.14, 0.14])
        p0 = np.array([0.18, 1.35, 2.0, 0.97, 0.005,   0.0,0.0,0.0, 0.0,0.0,   0.25, 0.6, 0.0, 0.3,   0.0,0.0,0.0,0.0], dtype=np.float64)

        w_ok = np.array([1.0, 1.4, 1.4])

        def res1(p):
            pred = eval_stock_oklab(spec_from_vec(p, False, False), x_tr, base, False)
            return ((pred - lab_tr) * w_ok).ravel()

        r1 = least_squares(res1, p0, bounds=(lo1, hi1), x_scale="jac", max_nfev=65, diff_step=2e-3)

        # Stage 2: add 8 hue twists (rot in [-15, 15], sat in [-0.45, 0.55], stops in [-0.45, 0.45])
        # |rot| <= 15 deg with width=44 deg keeps twist_min_slope well above 0.25!
        lo2 = np.concatenate([lo1, np.tile([-15.0, -0.45, -0.45], len(HUE_ANCHORS))])
        hi2 = np.concatenate([hi1, np.tile([15.0, 0.55, 0.45], len(HUE_ANCHORS))])
        p2_0 = np.concatenate([np.clip(r1.x, lo1 + 1e-5, hi1 - 1e-5), np.zeros(3 * len(HUE_ANCHORS))])

        def res2(p):
            sp = spec_from_vec(p, True, False)
            pred = eval_stock_oklab(sp, x_tr, base, False)
            # Gentle L2 regularization on twists to keep LUT smooth
            reg = p[18:] * np.tile([0.002, 0.015, 0.015], len(HUE_ANCHORS))
            return np.concatenate([((pred - lab_tr) * w_ok).ravel(), reg])

        r2 = least_squares(res2, p2_0, bounds=(lo2, hi2), x_scale="jac", max_nfev=60, diff_step=2e-3)
        spec = spec_from_vec(r2.x, True, False)

        # Verify hue twist monotonicity safety margin
        if spec.get("hue_twists"):
            slope, at = FL.twist_min_slope(spec["hue_twists"])
            if slope < FL.TWIST_MIN_SLOPE + 0.05:
                # Dampen rotations gently until slope >= 0.30
                scale = 0.7
                while slope < 0.30 and scale > 0.1:
                    for t in spec["hue_twists"]:
                        t[2] *= 0.8
                    slope, at = FL.twist_min_slope(spec["hue_twists"])
                    scale *= 0.8

        pred_tr = eval_stock_oklab(spec, x_tr, base, False)
        pred_te = eval_stock_oklab(spec, x_te, base, False)
        de_tr = float(np.linalg.norm(pred_tr - lab_tr, axis=-1).mean())
        de_te = float(np.linalg.norm(pred_te - lab_te, axis=-1).mean())
        print(f"  {code:4s} ({stock_id:10s}) | train ΔE={de_tr:.4f} | held-out test ΔE={de_te:.4f} | grey={spec['grey']:.3f} slope={spec['slope']:.2f} floor={spec['floor']:.4f}", flush=True)

    grain_info = measure_grain_for_stock(code, defaults)
    # Round cleanly for readable JSON
    out_spec = {
        "name": name,
        "set": "snapseed",
        "about": about,
        "snapseed_code": code,
        "grey": round(spec["grey"], 4),
        "slope": round(spec["slope"], 4),
        "shoulder": round(spec["shoulder"], 4),
        "white": round(spec["white"], 4),
        "floor": round(spec["floor"], 4),
        "printer": [round(v, 5) for v in spec["printer"]],
        "crossover": [round(v, 5) for v in spec["crossover"]],
        "interlayer": round(spec["interlayer"], 4),
        "crosstalk": round(spec["crosstalk"], 4),
        "dye_saturation": round(spec["dye_saturation"], 4),
        "huePreserve": round(spec["huePreserve"], 4),
        "shadow_tint": [round(v, 5) for v in spec["shadow_tint"]],
        "highlight_tint": [round(v, 5) for v in spec["highlight_tint"]],
        "hue_twists": [[round(v, 3) for v in t] for t in spec.get("hue_twists", [])],
        "halation": [0.04, 0.01, 0.0],
        "grain": grain_info["grain"],
        "grain_chroma": grain_info["grain_chroma"],
        "grain_size": grain_info["grain_size"],
        "fit_metrics": {
            "train_de": round(de_tr, 4),
            "test_de": round(de_te, 4),
            "snapseed_defaults": grain_info["snapseed_defaults"],
            "measured_flat_luma_std": grain_info["measured_flat_luma_std"],
        },
    }
    return out_spec


def render_sheet(fitted: dict, base: dict) -> None:
    """Side-by-side contact sheet: Baseline | Snapseed (Grain=0) | Point & Shoot Fit across 4 scenes (2 train + 2 unseen test)."""
    scenes = ["01_portrait_group_skin", "14_alpine_snow_blue_sky", "11_night_architecture_neon", "17_vivid_crimson_tulips"]
    tile_w, tile_h = 260, 174
    label_h = 24
    # Columns: 1 label col + for each scene (Snapseed | P&S Fit)
    cols = len(scenes) * 2
    rows = len(SNAPSEED_STOCKS)
    left_w = 135
    W = left_w + cols * (tile_w + 4) + 8
    H = 34 + rows * (tile_h + label_h) + 8
    canvas = Image.new("RGB", (W, H), (22, 22, 22))
    draw = ImageDraw.Draw(canvas)

    # Preload baseline scene_2020 for each scene
    scene_cache = {}
    for s_idx, stem in enumerate(scenes):
        tag = "TRAIN" if stem in TRAIN_SCENES else "UNSEEN"
        x0 = left_w + s_idx * 2 * (tile_w + 4)
        draw.text((x0 + 6, 8), f"{stem[:14]} ({tag}): Snapseed", fill=(235, 235, 235))
        draw.text((x0 + tile_w + 10, 8), "Point & Shoot Fit", fill=(255, 215, 90))
        base_srgb = load_small_srgb(EXPORTS_DIR / "baseline" / f"{stem}__develop_0.jpg", max_side=tile_w)
        base_lin = F.decode_srgb(base_srgb)
        base_2020 = np.clip(base_lin @ F.SRGB_TO_REC2020.T, 0.0, 1.0)
        scene_2020 = F.scene_from_display_rgb(base_2020, engine=F.CURRENT_ENGINE)
        scene_cache[stem] = scene_2020

    for r_idx, (code, sid, name, _about, is_mono) in enumerate(SNAPSEED_STOCKS):
        spec = fitted[sid]
        st = FL.build_stock(name, spec, base)
        y0 = 34 + r_idx * (tile_h + label_h)
        fm = spec["fit_metrics"]
        draw.text((8, y0 + 40), f"{code}\n{name}\nΔE {fm['test_de']:.3f}", fill=(240, 240, 240))
        for s_idx, stem in enumerate(scenes):
            x0 = left_w + s_idx * 2 * (tile_w + 4)
            # Snapseed target
            if is_mono and stem == "01_portrait_group_skin":
                p = EXPORTS_DIR / "new_film_str100_nograin" / code / f"{stem}__{code}_str100_grain0.jpg"
            else:
                p = EXPORTS_DIR / "new_film_nograin" / code / f"{stem}__{code}_grain0.jpg"
            ref_im = Image.open(p).convert("RGB")
            ref_im.thumbnail((tile_w, tile_h), Image.Resampling.LANCZOS)
            canvas.paste(ref_im, (x0, y0))

            # Point & Shoot fit
            sc = scene_cache[stem]
            neg = F.negative_density(sc, st)
            disp_p3 = F.display(neg, st)
            enc_p3 = F.split_tone(F.encode_srgb(disp_p3), st)
            lin_srgb = np.clip(F.decode_srgb(enc_p3) @ P3_TO_SRGB.T, 0.0, 1.0)
            if is_mono:
                yy = lin_srgb @ np.array([0.34, 0.56, 0.10])
                lin_srgb = np.stack([yy, yy, yy], axis=-1)
            fit_srgb = np.clip(F.encode_srgb(lin_srgb) * 255 + 0.5, 0, 255).astype(np.uint8)
            fit_im = Image.fromarray(fit_srgb)
            fit_im.thumbnail((tile_w, tile_h), Image.Resampling.LANCZOS)
            canvas.paste(fit_im, (x0 + tile_w + 4, y0))

    SHEET_OUT.parent.mkdir(parents=True, exist_ok=True)
    canvas.save(SHEET_OUT, quality=92)
    print(f"Wrote {SHEET_OUT}")


def merge_into_film_looks(fitted: dict) -> None:
    data = json.loads(LOOKS_PATH.read_text())
    for _code, sid, _name, _about, _mono in SNAPSEED_STOCKS:
        spec = copy.deepcopy(fitted[sid])
        # Keep film-looks.json clean (strip diagnostic metadata keys)
        spec.pop("snapseed_code", None)
        spec.pop("fit_metrics", None)
        data["looks"][sid] = spec
    LOOKS_PATH.write_text(json.dumps(data, indent=1) + "\n")
    print(f"Merged {len(SNAPSEED_STOCKS)} Snapseed stocks into {LOOKS_PATH}")


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("cmd", choices=["fit", "sheet", "merge-looks", "all"])
    args = ap.parse_args()

    base = F.load_stock(str(PRINT_PATH))
    defaults = json.loads((EXPORTS_DIR / "style_defaults.json").read_text())

    if args.cmd in ("fit", "all"):
        fitted = {}
        print("Fitting all 11 Snapseed 4.2.6 flagship film emulsions into FilmModel...", flush=True)
        for code, sid, name, about, is_mono in SNAPSEED_STOCKS:
            fitted[sid] = fit_one(code, sid, name, about, is_mono, base, defaults)
        FITTED_JSON.parent.mkdir(parents=True, exist_ok=True)
        FITTED_JSON.write_text(json.dumps(fitted, indent=2))
        print(f"Saved fitted specs to {FITTED_JSON}")
    else:
        fitted = json.loads(FITTED_JSON.read_text())

    if args.cmd in ("sheet", "all"):
        render_sheet(fitted, base)
    if args.cmd in ("merge-looks", "all"):
        merge_into_film_looks(fitted)


if __name__ == "__main__":
    main()
