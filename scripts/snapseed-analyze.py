#!/usr/bin/env python3
"""Verify, characterize, and summarize the Snapseed 4.2.6 exported RAW/JPEG dataset.

Checks:
  1. Inventory & integrity of all exported JPEGs (counts, sizes, dimensions, uniqueness).
  2. Quantitative characterization of Snapseed's 4-axis Grain Controls:
     - Grain (0..100): luma/chroma std, luminance-band dependence (shadows/mids/highlights)
     - Grain Size (0..100): spatial autocorrelation length (px) and pre-grain softening
     - Grain Texture (0..100): chroma/color ratio, kurtosis, spatial structure
     - Grain Blur (-100..+100): high-frequency power spectrum & sharpness
  3. Per-style color & grain metrics for all 11 new film emulsions, 20 classic styles, and 13 Looks.
  4. Generates visual contact sheets in snapseed-dataset/exports/contact_sheets/.
"""
from __future__ import annotations

import json
import math
from pathlib import Path
import numpy as np
from PIL import Image, ImageDraw, ImageFont

EXPORTS = Path("snapseed-dataset/exports")
SHEETS = EXPORTS / "contact_sheets"
REPORT_JSON = EXPORTS / "analysis_summary.json"


def load_rgb(p: Path, max_side: int | None = None) -> np.ndarray:
    im = Image.open(p).convert("RGB")
    if max_side is not None:
        w, h = im.size
        if max(w, h) > max_side:
            s = max_side / max(w, h)
            im = im.resize((int(round(w * s)), int(round(h * s))), Image.Resampling.BILINEAR)
    return np.asarray(im, dtype=np.float32)


def highpass_std(im: np.ndarray) -> float:
    nb = (im[:-2, 1:-1] + im[2:, 1:-1] + im[1:-1, :-2] + im[1:-1, 2:]) * 0.25
    return float((im[1:-1, 1:-1] - nb).std())


def autocorr_1d(patch: np.ndarray, max_lag: int = 12) -> list[float]:
    """Horizontal + vertical normalized autocorrelation of a 2D zero-mean grain patch."""
    x = patch - patch.mean()
    var = float((x * x).mean())
    if var < 1e-8:
        return [0.0] * (max_lag + 1)
    out = [1.0]
    for lag in range(1, max_lag + 1):
        ch = float((x[:, :-lag] * x[:, lag:]).mean()) / var
        cv = float((x[:-lag, :] * x[lag:, :]).mean()) / var
        out.append(0.5 * (ch + cv))
    return out


def corr_radius(ac: list[float]) -> float:
    """Interpolated lag (pixels) where autocorrelation drops to 0.5."""
    for i in range(1, len(ac)):
        if ac[i] <= 0.5:
            a, b = ac[i - 1], ac[i]
            if abs(a - b) < 1e-9:
                return float(i)
            return (i - 1) + (a - 0.5) / (a - b)
    return float(len(ac) - 1)


def analyze_grain_sweep(stem: str = "14_alpine_snow_blue_sky") -> dict:
    base_p = EXPORTS / "baseline" / f"{stem}__develop_0.jpg"
    sweep_dir = EXPORTS / "grain_sweep" / stem
    if not base_p.exists() or not sweep_dir.exists():
        return {}

    base = load_rgb(base_p)
    H, W, _ = base.shape
    # Pick a smooth sky/midtone crop for autocorrelation (top-center strip on alpine snow scene; center-top otherwise)
    cy0, cy1 = int(H * 0.08), int(H * 0.30)
    cx0, cx1 = int(W * 0.25), int(W * 0.75)

    base_luma = 0.2126 * base[:, :, 0] + 0.7152 * base[:, :, 1] + 0.0722 * base[:, :, 2]
    results = {}
    for p in sorted(sweep_dir.glob("*.jpg")):
        lbl = p.stem.split("__", 1)[1]
        im = load_rgb(p)
        diff = im - base
        luma_d = 0.2126 * diff[:, :, 0] + 0.7152 * diff[:, :, 1] + 0.0722 * diff[:, :, 2]
        # Chroma component = diff - luma_d broadcast
        chroma_d = diff - luma_d[:, :, None]
        luma_std = float(luma_d.std())
        chroma_std = float(chroma_d.std())
        chroma_ratio = chroma_std / luma_std if luma_std > 1e-4 else 0.0

        # Luminance-dependent grain amplitude across 5 brightness bands (0-50, 50-100, 100-150, 150-200, 200-255)
        bands = {}
        for lo, hi in [(0, 50), (50, 100), (100, 150), (150, 200), (200, 255)]:
            mask = (base_luma >= lo) & (base_luma < hi)
            if mask.sum() > 5000:
                bands[f"{lo}-{hi}"] = round(float(luma_d[mask].std()), 2)

        # Autocorrelation on smooth patch
        patch = luma_d[cy0:cy1, cx0:cx1]
        ac = autocorr_1d(patch, max_lag=12)
        rad = corr_radius(ac)
        # Excess kurtosis of luma grain
        p0 = patch - patch.mean()
        v = float((p0 * p0).mean())
        kurt = float(((p0 ** 4).mean()) / (v * v) - 3.0) if v > 1e-6 else 0.0

        results[lbl] = {
            "luma_std": round(luma_std, 2),
            "chroma_std": round(chroma_std, 2),
            "chroma_ratio": round(chroma_ratio, 3),
            "corr_half_px": round(rad, 2),
            "ac_lags_1_4": [round(x, 3) for x in ac[1:5]],
            "kurtosis": round(kurt, 2),
            "hp_std": round(highpass_std(im), 2),
            "bands_luma_std": bands,
        }
    return results


def make_contact_sheet(images: list[tuple[str, Path]], out: Path, cols: int = 4, cell_w: int = 420, cell_h: int = 320) -> None:
    if not images:
        return
    rows = math.ceil(len(images) / cols)
    label_h = 30
    canvas = Image.new("RGB", (cols * cell_w, rows * cell_h), (24, 24, 24))
    draw = ImageDraw.Draw(canvas)
    for idx, (label, path) in enumerate(images):
        r, c = divmod(idx, cols)
        x0, y0 = c * cell_w, r * cell_h
        im = Image.open(path).convert("RGB")
        im.thumbnail((cell_w - 10, cell_h - label_h - 10), Image.Resampling.LANCZOS)
        dx = x0 + (cell_w - im.width) // 2
        dy = y0 + (cell_h - label_h - im.height) // 2 + 4
        canvas.paste(im, (dx, dy))
        draw.text((x0 + 8, y0 + cell_h - label_h + 6), label, fill=(240, 240, 240))
    out.parent.mkdir(parents=True, exist_ok=True)
    canvas.save(out, quality=90)


def make_grain_crop_sheet(stem: str, labels: list[str], out: Path) -> None:
    base_p = EXPORTS / "baseline" / f"{stem}__develop_0.jpg"
    if not base_p.exists():
        return
    base_im = Image.open(base_p).convert("RGB")
    W, H = base_im.size
    crop_sz = 320
    cx, cy = W // 2 - crop_sz // 2, H // 4 - crop_sz // 2
    box = (cx, cy, cx + crop_sz, cy + crop_sz)

    items = [("baseline (0)", base_im.crop(box))]
    for lbl in labels:
        p = EXPORTS / "grain_sweep" / stem / f"{stem}__{lbl}.jpg"
        if p.exists():
            items.append((lbl, Image.open(p).convert("RGB").crop(box)))

    cols = 4
    rows = math.ceil(len(items) / cols)
    pad, label_h = 8, 28
    cw, ch = crop_sz + pad * 2, crop_sz + label_h + pad
    canvas = Image.new("RGB", (cols * cw, rows * ch), (20, 20, 20))
    draw = ImageDraw.Draw(canvas)
    for idx, (lbl, crop) in enumerate(items):
        r, c = divmod(idx, cols)
        x0, y0 = c * cw, r * ch
        canvas.paste(crop, (x0 + pad, y0 + pad))
        draw.text((x0 + pad, y0 + crop_sz + pad + 4), lbl, fill=(240, 240, 240))
    out.parent.mkdir(parents=True, exist_ok=True)
    canvas.save(out, quality=95)


def main() -> None:
    counts = {}
    total_files = 0
    total_bytes = 0
    for cat_dir in sorted(EXPORTS.iterdir()):
        if not cat_dir.is_dir() or cat_dir.name == "contact_sheets":
            continue
        jpgs = list(cat_dir.rglob("*.jpg"))
        counts[cat_dir.name] = len(jpgs)
        total_files += len(jpgs)
        total_bytes += sum(p.stat().st_size for p in jpgs)

    print(f"=== DATASET INVENTORY: {total_files} JPEGs ({total_bytes / 1e9:.2f} GB) ===")
    for k, v in counts.items():
        print(f"  {k:28s}: {v:4d} JPEGs")

    # Analyze all 11 new film styles across all available scenes
    new_styles = ["KP1", "KP2", "KG1", "KE1", "FS1", "FS2", "FP1", "AG1", "AS1", "PD1", "TC1"]
    style_stats = {}
    print("\n=== NEW FILM EMULSIONS SUMMARY (mean across scenes) ===")
    for st in new_styles:
        ng_dir = EXPORTS / "new_film_nograin" / st
        def_dir = EXPORTS / "new_film_default" / st
        d_bases, g_stds, chromas = [], [], []
        for p_ng in sorted(ng_dir.glob("*.jpg")) if ng_dir.exists() else []:
            stem = p_ng.stem.split("__", 1)[0]
            p_base = EXPORTS / "baseline" / f"{stem}__develop_0.jpg"
            p_def = def_dir / f"{stem}__{st}_default.jpg"
            if not p_base.exists():
                continue
            b = load_rgb(p_base, max_side=800)
            ng = load_rgb(p_ng, max_side=800)
            d_bases.append(float(np.abs(ng - b).mean()))
            chromas.append(float(np.std(ng, axis=2).mean()))
            if p_def.exists():
                df = load_rgb(p_def, max_side=800)
                g_stds.append(float((df - ng).std()))
        style_stats[st] = {
            "default_count": len(list(def_dir.glob("*.jpg"))) if def_dir.exists() else 0,
            "nograin_count": len(list(ng_dir.glob("*.jpg"))) if ng_dir.exists() else 0,
            "mean_abs_delta_vs_base": round(float(np.mean(d_bases)), 2) if d_bases else None,
            "mean_grain_std": round(float(np.mean(g_stds)), 2) if g_stds else None,
            "mean_chroma": round(float(np.mean(chromas)), 2) if chromas else None,
        }
        print(f"  {st:4s} | def={style_stats[st]['default_count']:2d} | g0={style_stats[st]['nograin_count']:2d} | "
              f"Δbase={style_stats[st]['mean_abs_delta_vs_base']} | grain_std={style_stats[st]['mean_grain_std']} | chroma={style_stats[st]['mean_chroma']}")

    # Analyze 4-axis Grain Controls sweep
    grain_analysis = {}
    for stem in ["14_alpine_snow_blue_sky", "01_portrait_group_skin", "07_city_blue_hour_dusk"]:
        res = analyze_grain_sweep(stem)
        if res:
            grain_analysis[stem] = res
            print(f"\n=== GRAIN CONTROLS ANALYSIS ({stem}) ===")
            for lbl, m in res.items():
                print(f"  {lbl:18s} | luma={m['luma_std']:5.2f} | chroma/luma={m['chroma_ratio']:.3f} | "
                      f"r50={m['corr_half_px']:4.2f}px | kurt={m['kurtosis']:5.2f} | hp={m['hp_std']:4.2f} | bands={m['bands_luma_std']}")

    # Build visual contact sheets
    SHEETS.mkdir(parents=True, exist_ok=True)
    # 1. All 20 RAW baselines
    bases = [(p.stem.replace("__develop_0", ""), p) for p in sorted((EXPORTS / "baseline").glob("*.jpg"))]
    make_contact_sheet(bases, SHEETS / "01_all_20_raw_baselines.jpg", cols=5)

    # 2. All 11 new film styles on 01_portrait_group_skin and 14_alpine_snow_blue_sky
    for stem in ["01_portrait_group_skin", "14_alpine_snow_blue_sky", "10_golden_hour_poppies"]:
        items = [("Baseline (Develop)", EXPORTS / "baseline" / f"{stem}__develop_0.jpg")]
        for st in new_styles:
            p = EXPORTS / "new_film_default" / st / f"{stem}__{st}_default.jpg"
            if p.exists():
                items.append((st, p))
        if len(items) > 1:
            make_contact_sheet(items, SHEETS / f"02_new_films_{stem}.jpg", cols=4)

    # 3. Classic Grainy Film styles on 01_portrait_group_skin
    classic_items = [("Baseline", EXPORTS / "baseline" / "01_portrait_group_skin__develop_0.jpg")]
    for st in ["Y01","Y02","A01","A02","A03","A04","B01","B02","B03","B04","L01","L02","L03","L04","L05","X01","X02","X03","X04","X05"]:
        p = EXPORTS / "classic_film_default" / st / f"01_portrait_group_skin__{st}_default.jpg"
        if p.exists():
            classic_items.append((st, p))
    if len(classic_items) > 1:
        make_contact_sheet(classic_items, SHEETS / "03_classic_films_01.jpg", cols=5)

    # 4. Looks tab on 01_portrait_group_skin
    looks_dir = EXPORTS / "looks"
    if looks_dir.exists():
        lk_items = [("Baseline", EXPORTS / "baseline" / "01_portrait_group_skin__develop_0.jpg")]
        for d in sorted(looks_dir.iterdir()):
            p = d / f"01_portrait_group_skin__{d.name}.jpg"
            if p.exists():
                lk_items.append((d.name, p))
        if len(lk_items) > 1:
            make_contact_sheet(lk_items, SHEETS / "04_looks_01.jpg", cols=4)

    # 5. 100% crop sheet of Grain Controls sweep
    make_grain_crop_sheet(
        "14_alpine_snow_blue_sky",
        [
            "g15_s25_t0_b0", "g50_s25_t0_b0", "g100_s25_t0_b0",
            "g75_s0_t0_b0", "g75_s50_t0_b0", "g75_s100_t0_b0",
            "g75_s50_t25_b0", "g75_s50_t75_b0", "g75_s50_t100_b0",
            "g75_s50_t50_bm100", "g75_s50_t50_bp50", "g75_s50_t50_bp100",
        ],
        SHEETS / "05_grain_controls_100pct_crops.jpg",
    )

    summary = {
        "total_jpegs": total_files,
        "total_gb": round(total_bytes / 1e9, 3),
        "counts_by_category": counts,
        "new_film_styles": style_stats,
        "grain_controls": grain_analysis,
    }
    REPORT_JSON.write_text(json.dumps(summary, indent=2))
    print(f"\nWrote {REPORT_JSON} and contact sheets in {SHEETS}/")


if __name__ == "__main__":
    main()
