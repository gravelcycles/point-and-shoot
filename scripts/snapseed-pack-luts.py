#!/usr/bin/env python3
"""Extract, validate, and pack all 83 Snapseed 4.2.6 17x17x17 3D LUTs into SnapseedLUTs.bin.

Reads Hald CLUT exports from `snapseed-dataset/exports/hald/` (and real RAW exports from
`snapseed-dataset/exports/` for cross-validation and adaptive Look fitting), removes any
built-in radial vignette measured via the 81 grey anchors, validates zero-shot Oklab ΔE on
real RAW photographs, and writes:
  - PointAndShoot/Editor/SnapseedLUTs.bin  (raw RFC-1951 deflate "PSLT" pack for ColorLUT.swift)
  - snapseed-dataset/work/snapseed-lut-report.json
  - snapseed-dataset/exports/contact_sheets/07_lut_vs_snapseed_flagship.jpg
  - snapseed-dataset/exports/contact_sheets/08_lut_vs_snapseed_classic.jpg
  - snapseed-dataset/exports/contact_sheets/09_lut_all_83_gallery.jpg
"""
from __future__ import annotations

import json
import struct
import zlib
from pathlib import Path

import numpy as np
from PIL import Image, ImageDraw
from scipy.interpolate import RegularGridInterpolator
from scipy.ndimage import uniform_filter
from scipy.sparse import csr_matrix, vstack
from scipy.sparse.linalg import lsqr

EXPORTS = Path("snapseed-dataset/exports")
HALD_DIR = EXPORTS / "hald"
META_PATH = Path("snapseed-dataset/work/hald17_meta.json")
PACK_OUT = Path("PointAndShoot/Editor/SnapseedLUTs.bin")
REPORT_OUT = Path("snapseed-dataset/work/snapseed-lut-report.json")
SHEETS_DIR = EXPORTS / "contact_sheets"

SRGB_TO_P3 = np.array([
    [0.822462, 0.177538, 0.0],
    [0.033194, 0.966806, 0.0],
    [0.017083, 0.072397, 0.910520],
])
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


def decode_srgb(x: np.ndarray) -> np.ndarray:
    x = np.clip(x, 0.0, 1.0)
    return np.where(x <= 0.04045, x / 12.92, ((x + 0.055) / 1.055) ** 2.4)


def srgb_to_oklab(srgb: np.ndarray) -> np.ndarray:
    lin = decode_srgb(srgb)
    p3 = np.clip(lin @ SRGB_TO_P3.T, 0.0, None)
    return np.cbrt(np.maximum(p3 @ P3_TO_XYZ.T @ OK1.T, 0.0)) @ OK2.T


def load_rgb(path: Path, max_side: int | None = None) -> np.ndarray:
    im = Image.open(path).convert("RGB")
    if max_side is not None:
        w, h = im.size
        if max(w, h) > max_side:
            s = max_side / max(w, h)
            im = im.resize((int(round(w * s)), int(round(h * s))), Image.Resampling.BOX)
    return np.asarray(im, dtype=np.float64) / 255.0


def extract_hald_lut(img_path: Path, meta: dict) -> tuple[np.ndarray, dict]:
    """Return (lut[r,g,b,3] in 0..1, diagnostics dict). Corrects spatial vignette if present."""
    N, P = meta["N"], meta["patch"]
    anchors, lut_slots = meta["anchors"], meta["lut_slots"]
    arr = np.asarray(Image.open(img_path).convert("RGB"), dtype=np.float64) / 255.0
    assert arr.shape[:2] == (meta["height"], meta["width"]), f"Bad shape {arr.shape} for {img_path}"

    # Read 9x9 grey anchors to detect spatial vignette / wash
    anc_vals = np.array([
        np.median(arr[r * P + 8:(r + 1) * P - 8, c * P + 8:(c + 1) * P - 8].reshape(-1, 3), axis=0)
        for r, c in anchors
    ])
    anc_grid = anc_vals.reshape(9, 9, 3)
    anc_luma = anc_grid @ np.array([0.2126, 0.7152, 0.0722])
    center_rgb = anc_grid[4, 4]
    center_luma = float(anc_luma[4, 4])
    corner_luma = float(np.mean([anc_luma[0, 0], anc_luma[0, 8], anc_luma[8, 0], anc_luma[8, 8]]))
    anc_std = float(anc_vals.std(axis=0).max())

    # Estimate vignette strength if corners are measurably darker than center (> 2/255)
    vig_drop = center_luma - corner_luma
    has_vignette = anc_std > (2.0 / 255.0) and abs(vig_drop) > (3.0 / 255.0)

    # Build spatial ratio field (anchor / center) to de-vignette patches cleanly when present
    if has_vignette and center_luma > 0.05:
        grey_rows = np.linspace(1, meta["rows"] - 2, 9).round().astype(int)
        grey_cols = np.linspace(1, meta["cols"] - 2, 9).round().astype(int)
        ratio = np.clip(anc_luma / max(center_luma, 1e-4), 0.25, 2.0)
        interp = RegularGridInterpolator((grey_rows, grey_cols), ratio, bounds_error=False, fill_value=None)
    else:
        interp = None

    lut = np.empty((N, N, N, 3), dtype=np.float64)
    k = 0
    for ri in range(N):
        for gi in range(N):
            for bi in range(N):
                r, c = lut_slots[k]
                rgb = np.median(arr[r * P + 8:(r + 1) * P - 8, c * P + 8:(c + 1) * P - 8].reshape(-1, 3), axis=0)
                if interp is not None:
                    g_loc = float(interp([[r, c]])[0])
                    if g_loc > 0.25:
                        rgb = np.clip(rgb / g_loc, 0.0, 1.0)
                lut[ri, gi, bi] = rgb
                k += 1

    # Map measured corner brightness drop to Point & Shoot's CIVignetteEffect slider (0..100)
    # CIVignetteEffect intensity = slider/100 * 0.9; empirical ~0.40 luma drop at slider=50
    est_vig_slider = 0
    if has_vignette and center_luma > 0.05:
        rel_drop = vig_drop / center_luma
        est_vig_slider = int(round(np.clip(rel_drop * 65.0, -60, 75)))

    return lut, {
        "anchor_std_255": round(anc_std * 255.0, 3),
        "center_luma": round(center_luma, 4),
        "corner_luma": round(corner_luma, 4),
        "estimated_vignette": est_vig_slider,
    }


def apply_lut(rgb: np.ndarray, lut: np.ndarray, strength: float = 1.0) -> np.ndarray:
    N = lut.shape[0]
    sc = np.clip(rgb, 0.0, 1.0) * (N - 1)
    i0 = np.minimum(np.floor(sc).astype(np.int32), N - 2)
    f = sc - i0
    out = np.zeros_like(rgb)
    for dr in (0, 1):
        wr = f[..., 0:1] if dr else (1.0 - f[..., 0:1])
        for dg in (0, 1):
            wg = f[..., 1:2] if dg else (1.0 - f[..., 1:2])
            for db in (0, 1):
                wb = f[..., 2:3] if db else (1.0 - f[..., 2:3])
                out += (wr * wg * wb) * lut[i0[..., 0] + dr, i0[..., 1] + dg, i0[..., 2] + db]
    out = np.clip(out, 0.0, 1.0)
    if strength < 1.0:
        out = strength * out + (1.0 - strength) * np.clip(rgb, 0.0, 1.0)
    return np.clip(out, 0.0, 1.0)


def fit_lut_from_pairs(pairs: list[tuple[np.ndarray, np.ndarray]], N: int = 17, reg: float = 1.0) -> np.ndarray:
    """Fallback smooth 17^3 LUT fit from paired real images (for adaptive Snapseed Looks)."""
    rows, cols, vals = [], [], []
    row = 0
    idx = lambda r, g, b: (r * N + g) * N + b
    for r in range(N):
        for g in range(N):
            for b in range(N):
                for dr, dg, db in ((1, 0, 0), (0, 1, 0), (0, 0, 1)):
                    r0, g0, b0 = r - dr, g - dg, b - db
                    r2, g2, b2 = r + dr, g + dg, b + db
                    if 0 <= r0 and r2 < N and 0 <= g0 and g2 < N and 0 <= b0 and b2 < N:
                        rows.extend([row, row, row])
                        cols.extend([idx(r0, g0, b0), idx(r, g, b), idx(r2, g2, b2)])
                        vals.extend([1.0, -2.0, 1.0])
                        row += 1
                    r1, g1, b1 = r + dr, g + dg, b + db
                    if r1 < N and g1 < N and b1 < N:
                        rows.extend([row, row])
                        cols.extend([idx(r, g, b), idx(r1, g1, b1)])
                        vals.extend([0.15, -0.15])
                        row += 1
    L = csr_matrix((vals, (rows, cols)), shape=(row, N**3))

    rng = np.random.default_rng(7)
    xs, ys = [], []
    for bx, ty in pairs:
        b = bx.reshape(-1, 3)
        t = ty.reshape(-1, 3)
        sel = rng.choice(len(b), min(len(b), 5000), replace=False)
        xs.append(b[sel])
        ys.append(t[sel])
    x_all = np.concatenate(xs, axis=0)
    y_all = np.concatenate(ys, axis=0)

    M = len(x_all)
    sc = np.clip(x_all, 0.0, 1.0) * (N - 1)
    i0 = np.minimum(np.floor(sc).astype(np.int32), N - 2)
    f = sc - i0
    r_m = np.repeat(np.arange(M), 8)
    c_m = np.empty(M * 8, dtype=np.int32)
    v_m = np.empty(M * 8, dtype=np.float64)
    k = 0
    for dr in (0, 1):
        wr = f[:, 0] if dr else (1.0 - f[:, 0])
        for dg in (0, 1):
            wg = f[:, 1] if dg else (1.0 - f[:, 1])
            for db in (0, 1):
                wb = f[:, 2] if db else (1.0 - f[:, 2])
                c_m[k::8] = ((i0[:, 0] + dr) * N + (i0[:, 1] + dg)) * N + (i0[:, 2] + db)
                v_m[k::8] = wr * wg * wb
                k += 1
    A = vstack([csr_matrix((v_m, (r_m, c_m)), shape=(M, N**3)), L * reg], format="csr")
    grid = np.linspace(0, 1, N)
    rr, gg, bb = np.meshgrid(grid, grid, grid, indexing="ij")
    ident = np.stack([rr, gg, bb], axis=-1).reshape(-1, 3)
    dt = y_all - x_all
    lut = np.empty((N**3, 3), dtype=np.float64)
    z = np.zeros(L.shape[0])
    for ch in range(3):
        sol = lsqr(A, np.concatenate([dt[:, ch], z]), atol=1e-6, btol=1e-6, iter_lim=300)[0]
        lut[:, ch] = np.clip(ident[:, ch] + sol, 0.0, 1.0)
    return lut.reshape(N, N, N, 3)


def lut_to_cicube_bytes(lut_rgb: np.ndarray) -> bytes:
    """Convert lut[r,g,b,3] in 0..1 to UInt8 bytes in CIColorCube order (b outer, g middle, r inner)."""
    # Transpose (r,g,b,3) -> (b,g,r,3) so r varies fastest!
    u8 = np.round(np.clip(lut_rgb, 0.0, 1.0) * 255.0).astype(np.uint8)
    return np.ascontiguousarray(u8.transpose(2, 1, 0, 3)).tobytes()


def write_pslt_pack(entries: list[tuple[str, np.ndarray]], out_path: Path) -> int:
    N = entries[0][1].shape[0]
    buf = bytearray()
    buf += b"PSLT"
    buf += struct.pack("<HHH", 1, N, len(entries))
    for lut_id, lut in entries:
        id_b = lut_id.encode("utf-8")
        assert len(id_b) < 256
        buf.append(len(id_b))
        buf += id_b
        buf += lut_to_cicube_bytes(lut)
    # Raw RFC 1951 deflate (wbits=-15) matches Apple's NSData.decompressed(using: .zlib)!
    comp = zlib.compressobj(level=9, wbits=-15)
    compressed = comp.compress(bytes(buf)) + comp.flush()
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_bytes(compressed)
    return len(compressed)


def slug(s: str) -> str:
    import re
    return re.sub(r"[^a-zA-Z0-9]+", "_", s).strip("_").lower()


def main() -> None:
    meta = json.loads(META_PATH.read_text())
    style_defaults = json.loads((EXPORTS / "style_defaults.json").read_text())
    tool_defaults_p = HALD_DIR / "tool_defaults.json"
    tool_defaults = json.loads(tool_defaults_p.read_text()) if tool_defaults_p.exists() else {}

    NEW_STYLES = ["KP1", "KP2", "KG1", "KE1", "FS1", "FS2", "FP1", "AG1", "AS1", "PD1", "TC1"]
    CLASSIC_STYLES = [
        "Y01", "Y02", "A01", "A02", "A03", "A04", "B01", "B02", "B03", "B04",
        "L01", "L02", "L03", "L04", "L05", "X01", "X02", "X03", "X04", "X05",
    ]
    NOIR_STYLES = ["S01", "S02", "S03", "S04", "C01", "C02", "C03", "F01", "F02", "F03", "F04", "H01", "H02", "H03"]
    VINTAGE_STYLES = [str(i) for i in range(1, 13)]
    RETROLUX_STYLES = [str(i) for i in range(1, 14)]
    BW_STYLES = ["Neutral", "Contrast", "Bright", "Dark", "Film", "Darken Sky"]
    CLEAN_LOOKS = ["Pop", "Accentuate", "Morning", "Fine Art", "Push", "Structure", "Silhouette"]

    packed: list[tuple[str, np.ndarray]] = []
    report: dict[str, dict] = {}

    VAL_SCENES_NEW = ["01_portrait_group_skin", "10_golden_hour_poppies", "11_night_architecture_neon", "14_alpine_snow_blue_sky", "17_vivid_crimson_tulips"]
    VAL_SCENES_CLASSIC = ["01_portrait_group_skin", "14_alpine_snow_blue_sky"]

    # 1. Grainy Film New Emulsions (11)
    print("=== 1. Packing Grainy Film New Emulsions (11) ===", flush=True)
    for st in NEW_STYLES:
        lut_id = f"snap_{st.lower()}"
        hp = HALD_DIR / "grainy_new" / f"hald__{slug(st)}.jpg"
        lut, diag = extract_hald_lut(hp, meta)
        # Cross-validate zero-shot at 80% against real RAW nograin exports
        des = []
        for sc in VAL_SCENES_NEW:
            b = load_rgb(EXPORTS / "baseline" / f"{sc}__develop_0.jpg", 260)
            t = load_rgb(EXPORTS / "new_film_nograin" / st / f"{sc}__{st}_grain0.jpg", 260)
            p = apply_lut(b, lut, strength=0.80)
            des.append(float(np.linalg.norm(srgb_to_oklab(p.reshape(-1, 3)) - srgb_to_oklab(t.reshape(-1, 3)), axis=1).mean()))
        diag["zero_shot_de_str80"] = round(float(np.mean(des)), 5)
        diag["snapseed_defaults"] = style_defaults.get(st, {})
        packed.append((lut_id, lut))
        report[lut_id] = diag
        print(f"  {lut_id:16s} | anc_std={diag['anchor_std_255']:.2f} | 5-scene ΔE={diag['zero_shot_de_str80']:.5f}", flush=True)

    # 2. Grainy Film Classic (20)
    print("=== 2. Packing Grainy Film Classic (20) ===", flush=True)
    for st in CLASSIC_STYLES:
        lut_id = f"snap_{st.lower()}"
        hp = HALD_DIR / "grainy_classic" / f"hald__{slug(st)}.jpg"
        lut, diag = extract_hald_lut(hp, meta)
        des = []
        for sc in VAL_SCENES_CLASSIC:
            b = load_rgb(EXPORTS / "baseline" / f"{sc}__develop_0.jpg", 260)
            t = load_rgb(EXPORTS / "classic_film_nograin" / st / f"{sc}__{st}_grain0.jpg", 260)
            p = apply_lut(b, lut, strength=0.80)
            des.append(float(np.linalg.norm(srgb_to_oklab(p.reshape(-1, 3)) - srgb_to_oklab(t.reshape(-1, 3)), axis=1).mean()))
        diag["zero_shot_de_str80"] = round(float(np.mean(des)), 5)
        packed.append((lut_id, lut))
        report[lut_id] = diag
        print(f"  {lut_id:16s} | anc_std={diag['anchor_std_255']:.2f} | 2-scene ΔE={diag['zero_shot_de_str80']:.5f}", flush=True)

    # 3. Noir (14)
    print("=== 3. Packing Noir (14) ===", flush=True)
    for st in NOIR_STYLES:
        lut_id = f"snap_noir_{st.lower()}"
        hp = HALD_DIR / "noir" / f"hald__{slug(st)}.jpg"
        lut, diag = extract_hald_lut(hp, meta)
        diag["tool_defaults"] = tool_defaults.get(f"noir:{st}", {})
        packed.append((lut_id, lut))
        report[lut_id] = diag
        print(f"  {lut_id:16s} | anc_std={diag['anchor_std_255']:.2f} | est_vig={diag['estimated_vignette']:+d} | def={diag['tool_defaults']}", flush=True)

    # 4. Vintage (12)
    print("=== 4. Packing Vintage (12) ===", flush=True)
    for st in VINTAGE_STYLES:
        lut_id = f"snap_vintage_{int(st):02d}"
        hp = HALD_DIR / "vintage" / f"hald__{slug(st)}.jpg"
        lut, diag = extract_hald_lut(hp, meta)
        diag["tool_defaults"] = tool_defaults.get(f"vintage:{st}", {})
        packed.append((lut_id, lut))
        report[lut_id] = diag
        print(f"  {lut_id:16s} | anc_std={diag['anchor_std_255']:.2f} | def={diag['tool_defaults']}", flush=True)

    # 5. Retrolux (13)
    print("=== 5. Packing Retrolux (13) ===", flush=True)
    for st in RETROLUX_STYLES:
        lut_id = f"snap_retrolux_{int(st):02d}"
        hp = HALD_DIR / "retrolux" / f"hald__{slug(st)}.jpg"
        lut, diag = extract_hald_lut(hp, meta)
        diag["tool_defaults"] = tool_defaults.get(f"retrolux:{st}", {})
        packed.append((lut_id, lut))
        report[lut_id] = diag
        print(f"  {lut_id:16s} | anc_std={diag['anchor_std_255']:.2f} | est_vig={diag['estimated_vignette']:+d} | def={diag['tool_defaults']}", flush=True)

    # 6. Black & White (6)
    print("=== 6. Packing Black & White (6) ===", flush=True)
    for st in BW_STYLES:
        lut_id = f"snap_bw_{slug(st)}"
        hp = HALD_DIR / "bw" / f"hald__{slug(st)}.jpg"
        lut, diag = extract_hald_lut(hp, meta)
        diag["tool_defaults"] = tool_defaults.get(f"bw:{st}", {})
        packed.append((lut_id, lut))
        report[lut_id] = diag
        print(f"  {lut_id:16s} | anc_std={diag['anchor_std_255']:.2f} | def={diag['tool_defaults']}", flush=True)

    # 7. Clean Looks (7): compare Hald LUT vs real-photo fitted LUT on held-out real photos, pick winner!
    print("=== 7. Packing Clean Looks (7) ===", flush=True)
    for lk in CLEAN_LOOKS:
        sl = slug(lk)
        lut_id = f"snap_look_{sl}"
        hp = HALD_DIR / "looks" / f"hald__{sl}.jpg"
        hald_lut, diag = extract_hald_lut(hp, meta)

        # Evaluate Hald LUT vs 4-scene real-photo fitted LUT across our 4 real RAW exports
        real_files = sorted((EXPORTS / "looks" / sl).glob("*.jpg"))
        pairs = []
        for f in real_files:
            sc = f.name.split("__")[0]
            pairs.append((load_rgb(EXPORTS / "baseline" / f"{sc}__develop_0.jpg", 240), load_rgb(f, 240)))

        # Test Hald LUT across all 4 scenes
        hald_des, hps = [], []
        for b, t in pairs:
            p = apply_lut(b, hald_lut, 1.0)
            hald_des.append(float(np.linalg.norm(srgb_to_oklab(p.reshape(-1, 3)) - srgb_to_oklab(t.reshape(-1, 3)), axis=1).mean()))
            lt = t @ np.array([0.2126, 0.7152, 0.0722])
            lp = p @ np.array([0.2126, 0.7152, 0.0722])
            hps.append(float((lt - uniform_filter(lt, 7)).std() / max((lp - uniform_filter(lp, 7)).std(), 1e-6)))
        hald_mean = float(np.mean(hald_des))

        # Test real-photo LUT (train 3 -> test 1) to see if Look is adaptive on Hald chart
        real_lut_cv = fit_lut_from_pairs(pairs[:-1], N=17, reg=1.0)
        b_te, t_te = pairs[-1]
        p_te = apply_lut(b_te, real_lut_cv, 1.0)
        real_te_de = float(np.linalg.norm(srgb_to_oklab(p_te.reshape(-1, 3)) - srgb_to_oklab(t_te.reshape(-1, 3)), axis=1).mean())
        hald_te_de = hald_des[-1]

        if real_te_de < hald_te_de * 0.85:
            # Adaptive Look (e.g. Auto / Ambiance): fit on all 4 real scenes for best real-photo fidelity
            chosen = fit_lut_from_pairs(pairs, N=17, reg=1.0)
            source = "real_4scene_fit"
        else:
            chosen = hald_lut
            source = "hald_exact"

        hp_gain = float(np.mean(hps))
        # Approximate Structure slider from local contrast HP gain
        est_struct = int(round(np.clip((hp_gain - 1.0) * 180.0, -30, 50)))
        if abs(est_struct) < 8:
            est_struct = 0

        diag["source"] = source
        diag["hald_4scene_de"] = round(hald_mean, 5)
        diag["hald_test_de"] = round(hald_te_de, 5)
        diag["real_cv_test_de"] = round(real_te_de, 5)
        diag["hp_gain"] = round(hp_gain, 3)
        diag["estimated_structure"] = est_struct
        packed.append((lut_id, chosen))
        report[lut_id] = diag
        print(f"  {lut_id:18s} | {source:15s} | hald_te={hald_te_de:.4f} real_te={real_te_de:.4f} | HP={hp_gain:.3f} -> struct={est_struct:+d}", flush=True)

    # 7b. Glow & Community Looks (8): Faded Glow, Golden Glow, Vintage Glow, Venice '76,
    # Cinematic Film, Bright, Portrait, Smooth — extracted with Glamour Glow/Bloom/Halation/
    # Vignette/Frames stripped in Snapseed's View Edits so their exact color LUTs are clean
    # (and their Glow/Vignette/Grain parameters live in glow_recipes.json / EditRecipe.swift).
    GLOW_LOOKS = [
        ("faded_glow", "Faded Glow"),
        ("golden_glow", "Golden Glow"),
        ("vintage_glow", "Vintage Glow"),
        ("venice_76", "Venice ‘76"),
        ("cinematic_film", "Cinematic Film"),
        ("bright", "Bright"),
        ("portrait", "Portrait"),
        ("smooth", "Smooth"),
    ]
    glow_dir = HALD_DIR / "looks_glow"
    glow_recipes_p = glow_dir / "glow_recipes.json"
    glow_recipes = json.loads(glow_recipes_p.read_text()) if glow_recipes_p.exists() else {}
    if glow_dir.exists():
        print("=== 7b. Packing Glow & Community Looks (8) ===", flush=True)
        for sl, label in GLOW_LOOKS:
            hp = glow_dir / f"hald__{sl}.jpg"
            if not hp.exists():
                print(f"  !! Missing {hp}, skipping", flush=True)
                continue
            lut_id = f"snap_look_{sl}"
            lut, diag = extract_hald_lut(hp, meta)
            diag["source"] = "hald_glow_stripped"
            diag["glow_recipe"] = glow_recipes.get(sl, {})
            packed.append((lut_id, lut))
            report[lut_id] = diag
            print(f"  {lut_id:24s} | anc_std={diag['anchor_std_255']:.2f} | est_vig={diag['estimated_vignette']:+d}", flush=True)

    # 8. Optional Snapseed RAW Develop base normalization LUT (Apple CIRAWFilter -> Snapseed Develop 0)
    # Kept OFF by default so all 83 styles preserve iPhone Camera / Apple RAW colors; users can
    # toggle "Snapseed RAW" on to approximate Snapseed's flatter, ~10% calmer RAW Develop base.
    apple_dir = Path("snapseed-dataset/work/ciraw_apple_default")
    if apple_dir.exists():
        print("=== 8. Packing Optional Snapseed RAW Base Normalization LUT ===", flush=True)
        raw_pairs = []
        for ap in sorted(apple_dir.glob("*__apple.jpg")):
            sc = ap.name.replace("__apple.jpg", "")
            sp_p = EXPORTS / "baseline" / f"{sc}__develop_0.jpg"
            if sp_p.exists():
                raw_pairs.append((load_rgb(ap, 200), load_rgb(sp_p, 200)))
        if raw_pairs:
            raw_base_lut = fit_lut_from_pairs(raw_pairs, N=17, reg=3.0)
            packed.append(("snap_raw_base", raw_base_lut))
            report["snap_raw_base"] = {"source": f"apple_to_snapseed_{len(raw_pairs)}raws", "reg": 3.0}
            print(f"  snap_raw_base      | fitted from {len(raw_pairs)} paired Apple->Snapseed RAWs", flush=True)

    # Pack into SnapseedLUTs.bin!
    sz = write_pslt_pack(packed, PACK_OUT)
    REPORT_OUT.write_text(json.dumps(report, indent=2, sort_keys=True))
    print(f"\nWrote {PACK_OUT}: {len(packed)} LUTs, {sz / 1024:.1f} KB compressed!", flush=True)
    print(f"Wrote {REPORT_OUT}", flush=True)

    # Generate visual comparison contact sheets!
    lut_map = dict(packed)
    SHEETS_DIR.mkdir(parents=True, exist_ok=True)

    # Sheet 07: Flagship KP1..TC1 — Snapseed Real vs ColorLUT17 (on unseen scene 11 & 17 + portrait 01)
    tile_w, tile_h = 260, 174
    scenes_07 = ["01_portrait_group_skin", "11_night_architecture_neon", "17_vivid_crimson_tulips"]
    canvas = Image.new("RGB", (len(scenes_07) * 2 * tile_w + 130, len(NEW_STYLES) * tile_h + 44), (20, 20, 20))
    draw = ImageDraw.Draw(canvas)
    for si, sc in enumerate(scenes_07):
        draw.text((130 + si * 2 * tile_w + 8, 12), f"{sc[:16]} — Snapseed", fill=(230, 230, 230))
        draw.text((130 + (si * 2 + 1) * tile_w + 8, 12), "ColorLUT (Model 2)", fill=(160, 240, 180))
    for ri, st in enumerate(NEW_STYLES):
        y = 44 + ri * tile_h
        lut_id = f"snap_{st.lower()}"
        de = report[lut_id]["zero_shot_de_str80"]
        draw.text((10, y + 65), f"{st}\nΔE={de:.4f}", fill=(240, 240, 240))
        for si, sc in enumerate(scenes_07):
            b = load_rgb(EXPORTS / "baseline" / f"{sc}__develop_0.jpg", 420)
            t = load_rgb(EXPORTS / "new_film_nograin" / st / f"{sc}__{st}_grain0.jpg", 420)
            p = apply_lut(b, lut_map[lut_id], 0.80)
            im_t = Image.fromarray(np.round(t * 255).astype(np.uint8)).resize((tile_w - 4, tile_h - 4))
            im_p = Image.fromarray(np.round(p * 255).astype(np.uint8)).resize((tile_w - 4, tile_h - 4))
            canvas.paste(im_t, (130 + si * 2 * tile_w + 2, y + 2))
            canvas.paste(im_p, (130 + (si * 2 + 1) * tile_w + 2, y + 2))
    canvas.save(SHEETS_DIR / "07_lut_vs_snapseed_flagship.jpg", quality=92)

    # Sheet 08: Classic Y01..X05 — Snapseed Real vs ColorLUT17 on 01 & 14
    canvas8 = Image.new("RGB", (4 * tile_w + 130, len(CLASSIC_STYLES) * tile_h + 44), (20, 20, 20))
    draw8 = ImageDraw.Draw(canvas8)
    for si, sc in enumerate(VAL_SCENES_CLASSIC):
        draw8.text((130 + si * 2 * tile_w + 8, 12), f"{sc[:16]} — Snapseed", fill=(230, 230, 230))
        draw8.text((130 + (si * 2 + 1) * tile_w + 8, 12), "ColorLUT (Model 2)", fill=(160, 240, 180))
    for ri, st in enumerate(CLASSIC_STYLES):
        y = 44 + ri * tile_h
        lut_id = f"snap_{st.lower()}"
        de = report[lut_id]["zero_shot_de_str80"]
        draw8.text((10, y + 65), f"{st}\nΔE={de:.4f}", fill=(240, 240, 240))
        for si, sc in enumerate(VAL_SCENES_CLASSIC):
            b = load_rgb(EXPORTS / "baseline" / f"{sc}__develop_0.jpg", 420)
            t = load_rgb(EXPORTS / "classic_film_nograin" / st / f"{sc}__{st}_grain0.jpg", 420)
            p = apply_lut(b, lut_map[lut_id], 0.80)
            im_t = Image.fromarray(np.round(t * 255).astype(np.uint8)).resize((tile_w - 4, tile_h - 4))
            im_p = Image.fromarray(np.round(p * 255).astype(np.uint8)).resize((tile_w - 4, tile_h - 4))
            canvas8.paste(im_t, (130 + si * 2 * tile_w + 2, y + 2))
            canvas8.paste(im_p, (130 + (si * 2 + 1) * tile_w + 2, y + 2))
    canvas8.save(SHEETS_DIR / "08_lut_vs_snapseed_classic.jpg", quality=92)

    # Sheet 09: Gallery of all 83 packed styles rendered on 01_portrait_group_skin
    cols_g = 9
    rows_g = (len(packed) + cols_g - 1) // cols_g
    gw, gh = 220, 175
    b_gal = load_rgb(EXPORTS / "baseline" / "01_portrait_group_skin__develop_0.jpg", 320)
    canvas9 = Image.new("RGB", (cols_g * gw, rows_g * gh), (18, 18, 18))
    draw9 = ImageDraw.Draw(canvas9)
    for i, (lut_id, lut) in enumerate(packed):
        r_g, c_g = divmod(i, cols_g)
        strength = 0.80 if lut_id.startswith("snap_") and len(lut_id) == 8 else 1.0
        p = apply_lut(b_gal, lut, strength)
        im_p = Image.fromarray(np.round(p * 255).astype(np.uint8)).resize((gw - 8, gh - 28))
        canvas9.paste(im_p, (c_g * gw + 4, r_g * gh + 4))
        draw9.text((c_g * gw + 6, r_g * gh + gh - 20), lut_id.replace("snap_", ""), fill=(235, 235, 235))
    canvas9.save(SHEETS_DIR / "09_lut_all_83_gallery.jpg", quality=90)
    print("Generated contact sheets 07, 08, 09!", flush=True)


if __name__ == "__main__":
    main()
