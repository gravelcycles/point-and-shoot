#!/usr/bin/env python3
"""Tools for the Print look (see PointAndShoot/Editor/FilmModel.swift).

  print-look.py export-swift
      Regenerate PointAndShoot/Editor/FilmStock+Stocks.swift from scripts/print-stock.json
      (Print), scripts/phromagraph-stock.json (Phromagraph, from scripts/phromagraph.py) and
      scripts/film-looks.json (the other looks, built by filmlooks.py).

  print-look.py preview IMG.dng [...] [--ev 0.0] [--out DIR]
      Render DNGs through the reference model (scene-linear develop, like the app).

  print-look.py parity
      Compile FilmModel.swift with swiftc (any platform) and check it computes exactly
      what filmmodel.py does. Run after any change to either.

  print-look.py fit PAIRS_DIR [--same-raw] [--out scripts/print-stock.json]
      Tune the look to reference renders. PAIRS_DIR holds NAME.dng + NAME.jpg (or .heic /
      .png) pairs of the same scene: the DNG from Point & Shoot (Zero or RAW, DNG kept),
      the JPEG/HEIC from the app you're matching. Best: the reference app's own export of
      the *same* RAW (pixel-aligned). Otherwise shoot both from a tripod, same lens.
      Fits the look's tone, balance, crossover and color (plus per-pair exposure and white
      balance, or with --same-raw one shared exposure offset); writes a new stock JSON.
      Then run export-swift.

  print-look.py spread IMG [...] [--side 300] [--cssgram] [--sheet OUT.jpg] [--looks JSON]
      Render every look (Print included) on DNGs (developed scene-linear) and JPEG/HEIC/PNG
      (display-referred, like processed photos) and print how far apart the looks are:
      brightness, contrast, chroma, shadow and highlight tint, and each look's nearest
      neighbour in mean ΔE (Oklab), one table per named set (`set`; each with the essentials).
      Keep every nearest-neighbour ΔE >= 0.06 within a set when tuning
      (film only: the recipe's vignette and structure come on top). --cssgram adds the
      same table for the 26 Instagram-style CSSgram filters (scripts/cssgram.py) as a
      yardstick; --sheet writes a contact sheet to look at.

  print-look.py scope OUT.jpg [--looks JSON] [--ids a,b,...]
      Vectorscope of every look (or --ids): how each moves the 24 ColorChecker patches
      in Oklab a/b. A tint shows as every arrow pointing the same way, or colours
      collapsing to one blob; film shows greys staying put and each hue moving its own
      way. The quickest check that a look is film and not a filter (docs/film-looks.md §4).

Needs: numpy scipy pillow rawpy opencv-python-headless (pillow-heif for .heic).
"""
from __future__ import annotations

import argparse
import json
import os
import sys

import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import filmmodel as F  # noqa: E402

STOCK = os.path.join(HERE, "print-stock.json")
SWIFT = os.path.join(HERE, "..", "PointAndShoot", "Editor", "FilmStock+Stocks.swift")


# --- export-swift ----------------------------------------------------------------------

def _arr(v, per_line=8, indent="            "):
    items = [f"{float(x):.6g}" for x in v]
    lines = [", ".join(items[i:i + per_line]) for i in range(0, len(items), per_line)]
    return "[\n" + ",\n".join(indent + l for l in lines) + ",\n" + indent[:-4] + "]"


LOOKS_SWIFT = os.path.join(HERE, "..", "PointAndShoot", "Editor", "EditRecipe.swift")


def check_look_sets(specs, swift_path=LOOKS_SWIFT):
    """Every look's set in film-looks.json must match its `Look.all` entry's `set:` in the
    app (missing = essentials), and every film look in the app must have a stock: the two
    lists are kept by hand, so catch drift here rather than on the phone."""
    import re
    src = open(swift_path).read()
    app = {}
    unreadable = []
    for block in re.split(r"\n        Look\(", src)[1:]:
        head = block.split("),\n")[0]
        mid = re.match(r'id: "(\w+)"', head)
        if not mid:
            continue
        mset = re.search(r"set: \.(\w+)", head)
        mfilm = re.search(r'film\("(\w+)"', head)
        app[mid.group(1)] = (mset.group(1) if mset else "essentials", mfilm.group(1) if mfilm else None)
        # Refuse what this parse can't read, rather than silently calling it Essentials.
        if "set:" in head and not mset:
            unreadable.append(f"{mid.group(1)}: write its set as `set: .name`")
        if "film(" in head and not mfilm:
            unreadable.append(f'{mid.group(1)}: write its stock as film("id")')
    problems = list(unreadable)
    # Retired looks (`"retired": true`): out of Look.all, named in Look.retired, so their
    # photos keep their name and a saved camera choice moves on.
    block = re.search(r"static let retired: \[String: .*?\n    \]", src, re.S)
    retired_app = set(re.findall(r'"(\w+)": \("', block.group(0))) if block else set()
    for lid, spec in specs.items():
        want = spec.get("set", "essentials")
        if spec.get("retired"):
            if lid in app:
                problems.append(f"{lid}: retired in film-looks.json but still in Look.all")
            if lid not in retired_app:
                problems.append(f"{lid}: retired in film-looks.json but missing from Look.retired")
            continue
        if lid not in app:
            problems.append(f"{lid}: in film-looks.json but not in Look.all")
        elif app[lid][0] != want:
            problems.append(f"{lid}: set {want!r} in film-looks.json, {app[lid][0]!r} in Look.all")
    for lid, (_, stock) in app.items():
        if stock and stock not in specs and stock not in ("print", "phromagraph"):
            problems.append(f"Look {lid!r} uses stock {stock!r}, which no JSON defines")
    if problems:
        sys.exit("film-looks.json and Look.all disagree:\n  " + "\n  ".join(problems))


def export_swift(stock_path=STOCK, out=SWIFT):
    """Writes every film stock (Print + the looks in film-looks.json) to Swift."""
    import filmlooks
    check_look_sets(filmlooks.load_looks()["looks"])
    stocks = filmlooks.all_stocks(F.load_stock(stock_path), retired=True)
    retired = filmlooks.retired_ids()
    ind = "                "

    def curve(c, pad="            "):
        return (f"FilmCurve(\n{pad}x: {_arr(c['x'], indent=pad + '    ')},\n"
                f"{pad}y: {_arr(c['y'], indent=pad + '    ')})")

    negatives = {json.dumps(st["negative"][0], sort_keys=True) for st in stocks.values()}
    shared_neg = None
    if len(negatives) == 1 and all(all(c == st["negative"][0] for c in st["negative"]) for st in stocks.values()):
        shared_neg = stocks["print"]["negative"][0]

    def ident(sid):
        return "printLook" if sid == "print" else f"{sid}Stock"

    lines = [
        "// GENERATED by scripts/print-look.py export-swift from scripts/print-stock.json,",
        "// scripts/phromagraph-stock.json and scripts/film-looks.json. Don't edit by hand: change",
        "// the JSON and regenerate.",
        "",
        "extension FilmStock {",
        "    /// Every stock offered as a look, by id (retired stocks: `retiredStocks`, FilmStock.Legacy).",
        "    static let all: [String: FilmStock] = Dictionary(uniqueKeysWithValues: [",
        "        " + ", ".join(ident(k) for k in stocks if k not in retired) + ",",
        "    ].map { ($0.id, $0) })",
        "",
    ]
    if retired:
        lines += [
            "    /// Stocks of retired looks (`retired` in film-looks.json), as they last shipped. Never",
            "    /// offered, prewarmed or counted in the table caches: kept so a photo made with one can",
            "    /// fill fields its pinned tuning lacks (`FilmStock.namedOrRetired`).",
            "    static let retiredStocks: [String: FilmStock] = Dictionary(uniqueKeysWithValues: [",
            "        " + ", ".join(ident(k) for k in stocks if k in retired) + ",",
            "    ].map { ($0.id, $0) })",
            "",
        ]
    else:
        lines += ["    /// Stocks of retired looks, as they last shipped (none at the moment).",
                  "    static let retiredStocks: [String: FilmStock] = [:]", ""]
    lines += [
        "    /// The stock for a recipe's id (nil = Print, which predates stock ids). A retired id",
        "    /// gives Print here: render recipes through `FilmStock.resolved(for:)`, which knows them.",
        "    static func named(_ id: String?) -> FilmStock { all[id ?? \"print\"] ?? printLook }",
        "",
    ]
    if shared_neg:
        lines += ["    /// Vision3 5219-style negative curve (Kodak H-1-5219), shared by every stock.",
                  f"    private static let sharedNegative = {curve(shared_neg, '        ')}", ""]
    for sid, st in stocks.items():
        hs = st["halation_spread"]
        same_prn = all(c == st["print"][0] for c in st["print"])
        about = (st.get("about") or st["name"]).replace("\n", " ")
        lines += [f"    /// {st['name']}: {about}", f"    static let {ident(sid)}: FilmStock = {{"]
        if same_prn:
            lines.append(f"        let printCurve = {curve(st['print'][0])}")
        neg = "[sharedNegative, sharedNegative, sharedNegative]" if shared_neg else \
            "[" + ", ".join(curve(c) for c in st["negative"]) + "]"
        prn = "[printCurve, printCurve, printCurve]" if same_prn else "[" + ", ".join(curve(c) for c in st["print"]) + "]"
        lines += [
            "        return FilmStock(",
            f"            id: \"{sid}\",",
            f"            exposure: {float(st.get('exposure', 0.0))},",
            f"            sensitivity: {_arr(st['sensitivity'], 3, ind)},",
            f"            negative: {neg},",
            f"            print: {prn},",
            f"            printer: {[float(v) for v in st['printer']]},",
            f"            crossover: {[float(v) for v in st['crossover']]},",
            f"            crosstalk: {_arr(st['crosstalk'], 3, ind)},",
            f"            display: {_arr(st['display'], 3, ind)},",
            f"            halation: {[float(v) for v in st['halation']]},",
            "            halationSpread: .init(",
            f"                threshold: {float(hs['threshold'])}, boost: {float(hs['boost'])},",
            f"                displayThreshold: {float(hs['display_threshold'])}, displayBoost: {float(hs['display_boost'])},",
            f"                sigmas: {[float(v) for v in hs['sigmas']]}, weights: {[float(v) for v in hs['weights']]}),",
            f"            grainDensity: {float(st['grainDensity'])},",
            f"            grainChroma: {float(st['grainChroma'])},",
            f"            grainSize: {float(st['grain_size'])},",
            f"            huePreserve: {float(st.get('huePreserve', 0.0))},",
            f"            monoTone: {[float(v) for v in st.get('monoTone', [1.0, 1.0, 1.0])]},",
            f"            shadowTint: {[float(v) for v in st.get('shadowTint', [0.0, 0.0, 0.0])]},",
            f"            highlightTint: {[float(v) for v in st.get('highlightTint', [0.0, 0.0, 0.0])]}"
            + ("," if st.get("hueTwists") or st.get("dyeSaturation") else ")"),
        ]
        if st.get("hueTwists"):      # only stocks that use them: the others stay byte-identical
            tw = [f"{ind}.init(hue: {float(h)}, width: {float(w)}, rotation: {float(r)}, saturation: {float(sa)}, stops: {float(sp)})"
                  for h, w, r, sa, sp in st["hueTwists"]]
            lines.append("            hueTwists: [\n" + ",\n".join(tw) + ",\n            ]"
                         + ("," if st.get("dyeSaturation") else ")"))
        if st.get("dyeSaturation"):
            lines.append(f"            dyeSaturation: {float(st['dyeSaturation'])})")
        lines += [
            "    }()",
            "",
        ]
    lines += ["}", ""]
    with open(out, "w") as f:
        f.write("\n".join(lines))
    print("wrote", os.path.relpath(out), f"({len(stocks)} stocks)")


# --- DNG develop (like CIRAWFilter with no tone curve) ---------------------------------

def develop_linear(path, max_side=None):
    import rawpy
    from PIL import Image
    with rawpy.imread(path) as r:
        rgb = r.postprocess(gamma=(1, 1), no_auto_bright=True, output_bps=16, use_camera_wb=True,
                            output_color=rawpy.ColorSpace.sRGB, highlight_mode=rawpy.HighlightMode.Blend)
    img = rgb.astype(np.float32) / 65535.0
    try:  # DNG BaselineExposure, which CIRAWFilter applies by default
        from PIL import Image as _I
        be = _I.open(path).tag_v2.get(50730)
        if be is not None:
            img *= 2.0 ** float(be)
    except Exception:
        pass
    if max_side and max(img.shape[:2]) > max_side:
        s = max_side / max(img.shape[:2])
        h, w = int(img.shape[0] * s), int(img.shape[1] * s)
        img = np.stack([np.asarray(Image.fromarray(img[..., c]).resize((w, h), Image.BOX)) for c in range(3)], -1)
    return img.astype(np.float64)


def save_p3(img_lin_p3, path):
    from PIL import Image
    Image.fromarray((F.encode_srgb(img_lin_p3) * 255 + 0.5).astype(np.uint8)).save(path, quality=93)


def preview(paths, ev, out_dir, stock_path=STOCK):
    st = F.load_stock(stock_path)
    os.makedirs(out_dir, exist_ok=True)
    for p in paths:
        lin = develop_linear(p, max_side=2400)
        out = F.render(lin, st, exposure_ev=ev)
        name = os.path.splitext(os.path.basename(p))[0]
        save_p3(out, os.path.join(out_dir, f"{name}-print.jpg"))
        print("wrote", os.path.join(out_dir, f"{name}-print.jpg"))


# --- fit -------------------------------------------------------------------------------

P3_TO_XYZ = np.array([[0.4865709, 0.2656677, 0.1982173], [0.2289746, 0.6917385, 0.0792869],
                      [0.0, 0.0451134, 1.0439444]])


def oklab_p3(rgb):
    M1 = np.array([[0.8189330101, 0.3618667424, -0.1288597137], [0.0329845436, 0.9293118715, 0.0361456387],
                   [0.0482003018, 0.2643662691, 0.6338517070]])
    M2 = np.array([[0.2104542553, 0.7936177850, -0.0040720468], [1.9779984951, -2.4285922050, 0.4505937099],
                   [0.0259040371, 0.7827717662, -0.8086757660]])
    return np.cbrt(np.maximum(rgb @ P3_TO_XYZ.T @ M1.T, 0)) @ M2.T


def load_reference(path, long_side):
    """Reference render → linear Display P3 (honours an embedded ICC profile)."""
    from PIL import Image, ImageCms
    if path.lower().endswith((".heic", ".heif")):
        import pillow_heif
        pillow_heif.register_heif_opener()
    im = Image.open(path)
    icc = im.info.get("icc_profile")
    im = im.convert("RGB")
    if icc:
        import io
        src = ImageCms.ImageCmsProfile(io.BytesIO(icc))
        name = ImageCms.getProfileDescription(src).strip().lower()
        if "p3" not in name:
            # Convert sRGB-family (or anything else) to P3 through littleCMS.
            p3 = ImageCms.createProfile("sRGB")  # fallback: treat as sRGB primaries
            im = ImageCms.profileToProfile(im, src, p3)
            arr = F.decode_srgb(np.asarray(im).astype(np.float64) / 255)
            srgb_to_p3 = np.array([[0.822462, 0.177538, 0.0], [0.033194, 0.966806, 0.0],
                                   [0.017083, 0.072397, 0.910520]])
            lin = arr @ srgb_to_p3.T
            return _resize(lin, long_side)
    return _resize(F.decode_srgb(np.asarray(im).astype(np.float64) / 255), long_side)


def _resize(img, long_side):
    import cv2
    s = long_side / max(img.shape[:2])
    return cv2.resize(img.astype(np.float32), (int(img.shape[1] * s), int(img.shape[0] * s)),
                      interpolation=cv2.INTER_AREA).astype(np.float64)


def align_to(src, dst):
    """Warp src (linear) onto dst (linear) with a SIFT homography; identity if they
    already line up. Returns warped src and a validity mask."""
    import cv2
    def gray(x):
        g = F.encode_srgb(x @ np.array([0.2126, 0.7152, 0.0722]))
        return cv2.createCLAHE(2.0, (8, 8)).apply((g * 255).astype(np.uint8))
    if src.shape == dst.shape:
        diff = np.mean(np.abs(gray(src).astype(float) - gray(dst).astype(float)))
        if diff < 25:
            return src, np.ones(dst.shape[:2], bool)
    sift = cv2.SIFT_create(6000)
    k1, d1 = sift.detectAndCompute(gray(src), None)
    k2, d2 = sift.detectAndCompute(gray(dst), None)
    m = cv2.BFMatcher().knnMatch(d1, d2, k=2)
    good = [a for a, b in m if a.distance < 0.75 * b.distance]
    if len(good) < 30:
        raise RuntimeError("couldn't align pair (too few matches)")
    p1 = np.float32([k1[a.queryIdx].pt for a in good])
    p2 = np.float32([k2[a.trainIdx].pt for a in good])
    H, _ = cv2.findHomography(p1, p2, cv2.RANSAC, 3.0)
    h, w = dst.shape[:2]
    out = cv2.warpPerspective(src.astype(np.float32), H, (w, h), flags=cv2.INTER_LINEAR).astype(np.float64)
    mask = cv2.warpPerspective(np.ones(src.shape[:2], np.float32), H, (w, h)) > 0.99
    return out, mask


def fit(pairs_dir, out_path, stock_path=STOCK, long_side=900, same_raw=False):
    import cv2
    from scipy.optimize import least_squares
    base = F.load_stock(stock_path)
    pairs = []
    for f in sorted(os.listdir(pairs_dir)):
        name, ext = os.path.splitext(f)
        if ext.lower() != ".dng":
            continue
        ref = next((os.path.join(pairs_dir, name + e) for e in (".jpg", ".jpeg", ".heic", ".png", ".JPG", ".HEIC")
                    if os.path.exists(os.path.join(pairs_dir, name + e))), None)
        if not ref:
            print("no reference for", f)
            continue
        target = load_reference(ref, long_side)
        lin = _resize(develop_linear(os.path.join(pairs_dir, f), max_side=2 * long_side), long_side)
        lin, mask = align_to(lin, target)
        # Ignore edges (misregistration), clipped and near-black pixels; blur away grain.
        g = cv2.GaussianBlur(target.astype(np.float32), (0, 0), 2.0).astype(np.float64)
        lin = cv2.GaussianBlur(lin.astype(np.float32), (0, 0), 2.0).astype(np.float64)
        y = g @ P3_TO_XYZ[1]
        gy = cv2.Sobel(F.encode_srgb(y).astype(np.float32), cv2.CV_32F, 1, 0) ** 2 + \
            cv2.Sobel(F.encode_srgb(y).astype(np.float32), cv2.CV_32F, 0, 1) ** 2
        ok = mask & (np.sqrt(gy) < 0.15) & (y > 0.002) & (g.max(-1) < 0.98)
        idx = np.flatnonzero(ok)
        idx = np.random.default_rng(1).choice(idx, min(len(idx), 6000), replace=False)
        pairs.append((lin.reshape(-1, 3)[idx], oklab_p3(g.reshape(-1, 3)[idx])))
        print(f"{name}: {len(idx)} samples")
    if not pairs:
        sys.exit("no pairs found")

    knobs = ["printer_r", "printer_b", "crossover_r", "crossover_b", "interlayer", "contrast", "white"]
    lum2020 = np.array([0.2627, 0.6780, 0.0593])

    def stock_from(p):
        st = json.loads(json.dumps(base))
        pr_r, pr_b, x_r, x_b, k, c, w = p[:7]
        st["printer"] = [pr_r, 0.0, pr_b]
        st["crossover"] = [x_r, 0.0, x_b]
        st["sensitivity"] = list((np.eye(3) * (1 + k) - k * lum2020[None, :]).ravel())
        for cv in st["print"]:
            cv["gamma"] = c
        st["display"] = [w, 0, 0, 0, w, 0, 0, 0, w]
        return st

    k0 = -(base["sensitivity"][1]) / lum2020[1]
    p0 = [base["printer"][0], base["printer"][2], base["crossover"][0], base["crossover"][2], k0, 1.0,
          base["display"][0]]
    lo = [-0.3, -0.3, -0.5, -0.5, 0.0, 0.6, 0.6]
    hi = [0.3, 0.3, 0.5, 0.5, 1.5, 1.6, 1.0]
    if same_raw:
        # Same capture on both sides: white balance is shared and one exposure offset
        # (where the reference puts 18% grey) applies to every pair.
        p0 += [base.get("exposure", 0.0)]; lo += [-4]; hi += [4]
    else:
        p0 += [0.0, 0.0, 0.0] * len(pairs)   # per pair: ev, temperature (r/b), tint (g)
        lo += [-4, -0.3, -0.3] * len(pairs)
        hi += [4, 0.3, 0.3] * len(pairs)

    def pair_params(p, i):
        if same_raw:
            return p[7], 0.0, 0.0
        return p[7 + 3 * i: 10 + 3 * i]

    def resid(p):
        st = stock_from(p)
        out = []
        for i, (lin, lab_t) in enumerate(pairs):
            ev, t, tint = pair_params(p, i)
            wb = np.array([2 ** t, 2 ** tint, 2 ** -t])
            x = np.clip(lin * wb * 2 ** ev @ F.SRGB_TO_REC2020.T, 0, F.SHAPER_SCALE)
            lab = oklab_p3(np.clip(F.display(F.negative_density(x, st), st), 0, 1))
            out.append(((lab - lab_t) * np.array([1.0, 1.5, 1.5])).ravel())
        return np.concatenate(out)

    r = least_squares(resid, p0, bounds=(lo, hi), x_scale="jac", max_nfev=200, verbose=1)
    for k, v in zip(knobs, r.x[:7]):
        print(f"  {k:12s} {v:+.4f}")
    rms = np.sqrt(np.mean(r.fun.reshape(-1, 3) ** 2, axis=0))
    print(f"  residual (Oklab L, a, b weighted) {rms.round(4)}")
    st = stock_from(r.x)
    if same_raw:
        st["exposure"] = float(r.x[7])
        print(f"  exposure     {r.x[7]:+.4f} stops (stored in the stock)")
    else:
        print("  per-pair exposure:", ", ".join(f"{pair_params(r.x, i)[0]:+.2f}" for i in range(len(pairs))))
    # bake the contrast multiplier into the print tables so the app's gamma stays 1
    for cv in st["print"]:
        g = cv.pop("gamma", 1.0)
        cv["x"] = [float(v) / g for v in cv["x"]]
    st["about"] = base.get("about", "") + f" Refit to {len(pairs)} reference pairs."
    st = json.loads(json.dumps(st, default=float))
    with open(out_path, "w") as f:
        json.dump(st, f, indent=1)
    print("wrote", out_path, "- now run: scripts/print-look.py export-swift")


# --- spread ----------------------------------------------------------------------------

P3_TO_SRGB = np.linalg.inv(np.array([[0.822462, 0.177538, 0.0], [0.033194, 0.966806, 0.0],
                                     [0.017083, 0.072397, 0.910520]]))
MONO_MIX = np.array([0.34, 0.56, 0.10])


def _phone_render(lin):
    """Apple's rendering of scene light as engine 2 models it (the inverse of
    FilmLUT.sceneFromDisplay), so DNGs can stand in for processed photos (the Original
    row, CSSgram). sRGB primaries in and out."""
    return np.clip(F.display_from_scene_rgb(lin @ F.SRGB_TO_REC2020.T) @ np.linalg.inv(F.SRGB_TO_REC2020).T, 0, 1)


def _spread_table(title, labs):
    ids = list(labs)
    D = np.array([[np.mean([np.linalg.norm(x - y, axis=-1).mean() for x, y in zip(labs[a], labs[b])])
                   for b in ids] for a in ids])
    print(f"\n{title}: {'look':10s} {'L':>6s} {'L sd':>6s} {'chroma':>7s} {'shadow a,b':>15s} {'hilite a,b':>15s}  nearest")
    nn = []
    for i, sid in enumerate(ids):
        px = np.concatenate([x.reshape(-1, 3) for x in labs[sid]])
        sh, hi = px[px[:, 0] < 0.4], px[px[:, 0] > 0.7]
        tint = lambda q: f"({q[:, 1].mean():+.3f},{q[:, 2].mean():+.3f})" if len(q) else "      -      "
        d = D[i].copy()
        d[i] = np.inf
        j = int(d.argmin())
        nn.append(d[j])
        print(f"{'':{len(title) + 2}s}{sid:10s} {px[:, 0].mean():6.3f} {px[:, 0].std():6.3f} "
              f"{np.hypot(px[:, 1], px[:, 2]).mean():7.3f} {tint(sh):>15s} {tint(hi):>15s}  {ids[j]} {d[j]:.3f}"
              + ("   < 0.06: too close" if d[j] < 0.06 and not title.startswith("CSSgram") else ""))
    print(f"{'':{len(title) + 2}s}nearest-neighbour ΔE: min {min(nn):.3f}, median {np.median(nn):.3f}")


def spread(paths, side=300, cssgram=False, sheet=None, looks_path=None):
    import filmlooks
    looks_path = looks_path or filmlooks.LOOKS
    stocks = filmlooks.all_stocks(F.load_stock(STOCK), looks_path)
    specs = filmlooks.load_looks(looks_path)["looks"]
    inputs = []   # (source, image for the film, display-referred sRGB for Original / CSSgram)
    for p in paths:
        if p.lower().endswith(".dng"):
            lin = _resize(develop_linear(p, max_side=4 * side), side)
            # Expose like a camera meter (median ≈ 0.7 × 18% grey): sample DNGs are often
            # dark as shot, and a dark frame measures mostly shadows.
            lin = lin * (0.18 * 0.7 / max(float(np.median(lin @ np.array([0.2126, 0.7152, 0.0722]))), 1e-6))
            inputs.append(("sceneLinear", lin, _phone_render(lin)))
        else:
            disp = np.clip(load_reference(p, side) @ P3_TO_SRGB.T, 0, 1)
            inputs.append(("displayReferred", disp, disp))
    # Every look in one table, Print included, black and white rendered as the app does
    # (colour stock → mono mix → mono tone): a B&W look must be as distinct as any other.
    renders = {}   # id -> [linear P3 per input]
    labs = {}
    for sid, st in stocks.items():
        mono = "mono_tone" in specs.get(sid, {})
        outs = []
        for src, img, _ in inputs:
            out = F.render(img, st, grain_amount=0, source=src)
            if mono:
                out = (out @ MONO_MIX)[..., None] * np.array(st["monoTone"])
            outs.append(np.clip(out, 0, 1))
        renders[sid] = outs
        labs[sid] = [oklab_p3(o) for o in outs]
    # Looks come in named sets (`set` in film-looks.json, Look.set in the app) and the
    # pickers show one set at a time, so the rule applies within a set: each set is
    # measured with the essentials (Print, Phromagraph and every look without a set).
    sets = {}
    for sid in labs:
        sets.setdefault(specs.get(sid, {}).get("set", "essentials"), []).append(sid)
    essentials = sets.pop("essentials", [])
    if not sets:
        _spread_table("looks", labs)
    for name, ids in sets.items():
        _spread_table(f"{name} + essentials", {k: labs[k] for k in essentials + ids})
    if cssgram:
        import cssgram as CG
        srgb_to_p3 = np.linalg.inv(P3_TO_SRGB)
        labs = {n: [oklab_p3(np.clip(CG.render(n, d), 0, 1) @ srgb_to_p3.T) for _, _, d in inputs]
                for n in CG.RECIPES if n not in CG.MONO}
        _spread_table("CSSgram (Instagram-style), for reference", labs)
    if sheet:
        _spread_sheet(sheet, inputs, renders, stocks)


def _spread_sheet(path, inputs, renders, stocks):
    from PIL import Image, ImageDraw
    srgb_to_p3 = np.linalg.inv(P3_TO_SRGB)
    rows = [("Original", [d @ srgb_to_p3.T for _, _, d in inputs])] + \
           [(stocks[k]["name"], v) for k, v in renders.items()]
    h = max(im.shape[0] for im in rows[0][1])
    W = 110 + sum(im.shape[1] + 6 for im in rows[0][1])
    sheet = Image.new("RGB", (W, len(rows) * (h + 6) + 6), (22, 22, 22))
    draw = ImageDraw.Draw(sheet)
    y = 6
    for name, tiles in rows:
        draw.text((8, y + h // 2 - 6), name, fill=(255, 255, 255))
        x = 110
        for t in tiles:
            sheet.paste(Image.fromarray((F.encode_srgb(np.clip(t, 0, 1)) * 255 + 0.5).astype(np.uint8)), (x, y))
            x += t.shape[1] + 6
        y += h + 6
    sheet.save(path, quality=90)   # Display P3 values; fine for judging differences
    print("wrote", path)


def parity():
    import subprocess
    import tempfile
    import filmlooks
    editor = os.path.join(HERE, "..", "PointAndShoot", "Editor")
    with tempfile.TemporaryDirectory() as tmp:
        exe, out = os.path.join(tmp, "parity"), os.path.join(tmp, "out.json")
        subprocess.run(["swiftc", "-O", "-swift-version", "5", "-o", exe, os.path.join(HERE, "film-parity", "main.swift"),
                        os.path.join(editor, "FilmModel.swift"), os.path.join(editor, "FilmStock+Stocks.swift")], check=True)
        subprocess.run([exe, out], check=True)
        sw = json.load(open(out))
    stocks = filmlooks.all_stocks(F.load_stock(STOCK))
    stops = np.arange(-6, 6.01, 0.5)
    ctl = dict(contrast=0.4, saturation=0.5, crossover=-0.5, highlights=0.3, shadows=-0.4)
    ctl2 = dict(ctl, subtractive=True)    # engine 3's Saturation slider
    ctl4 = dict(ctl2, strongTone=True)    # engine 4's Highlights/Shadows
    ctl5 = dict(ctl4, toneRegions=True, highlights=0.8, shadows=0.6, pivot=-1.5)   # engine 5
    ctl5b = dict(ctl5, highlights=-1, shadows=1, contrast=-0.6, pivot=2)
    ctl6 = dict(ctl5, printer=F.printer_lights(0.6, -0.4), push=1.5, flash=0.03, silver=0.7)   # the Film tool
    ctl6b = dict(printer=F.printer_lights(-0.5, 0.8), push=-1.2, flash=0.05)
    ctl7, ctl7b = dict(ctl5b, recovery=1.0), dict(recovery=0.6)   # Highlight Recovery
    i_neg = [(0, 0, 0), (10, 20, 30), (40, 40, 40), (47, 47, 47), (44, 12, 33), (21, 22, 23), (5, 46, 31)]
    i_pr = [(0, 0, 0), (10, 20, 30), (24, 24, 24), (47, 47, 47), (40, 9, 25), (16, 17, 18), (3, 45, 23), (12, 30, 8)]
    colors = np.array([(0.9, 0.55, 0.3), (1.6, 0.4, 0.2), (0.2, 0.5, 1.2), (0.05, 0.3, 0.06)])
    worst = 0.0
    for sid in ("print", "phromagraph", "punch", "portrait400", "golden200", "glow800", "threestrip", "blockbuster", "night800", "bleachbypass", "bleach", "noir"):
        st, s = stocks[sid], sw[sid]
        neg, negd = F.negative_cube(st, "sceneLinear", 48), F.negative_cube(st, "displayReferred", 48)
        negd1 = F.negative_cube(st, "displayReferred", 48, engine=1)
        negde = F.negative_cube(st, "displayReferred", 48, exposure=0.7)
        pc, pcc, pcc2 = F.print_cube(st, None, 48), F.print_cube(st, ctl, 48), F.print_cube(st, ctl2, 48)
        pcc4 = F.print_cube(st, ctl4, 48)
        pcc5, pcc5b = F.print_cube(st, ctl5, 48), F.print_cube(st, ctl5b, 48)
        pcc6, pcc6b = F.print_cube(st, ctl6, 48), F.print_cube(st, ctl6b, 48)
        pcc7, pcc7b = F.print_cube(st, ctl7, 48), F.print_cube(st, ctl7b, 48)
        checks = {
            "neutral": (s["neutral"], F.neutral_response(stops, st)),
            "neutral_ctl": (s["neutral_ctl"], F.neutral_response(stops, st, ctl)),
            "colors": (s["colors"], F.display(F.negative_density(colors, st), st)),
            "neg": (s["neg"], [neg[b, g, r] for r, g, b in i_neg]),
            "negD": (s["negD"], [negd[b, g, r] for r, g, b in i_neg]),
            "negD_v1": (s["negD_v1"], [negd1[b, g, r] for r, g, b in i_neg]),
            "negD_ev": (s["negD_ev"], [negde[b, g, r] for r, g, b in i_neg]),
            "print": (s["print"], [pc[b, g, r] for r, g, b in i_pr]),
            "print_ctl": (s["print_ctl"], [pcc[b, g, r] for r, g, b in i_pr]),
            "print_ctl2": (s["print_ctl2"], [pcc2[b, g, r] for r, g, b in i_pr]),
            "print_ctl4": (s["print_ctl4"], [pcc4[b, g, r] for r, g, b in i_pr]),
            "neutral_ctl4": (s["neutral_ctl4"], F.neutral_response(stops, st, ctl4)),
            "print_ctl5": (s["print_ctl5"], [pcc5[b, g, r] for r, g, b in i_pr]),
            "print_ctl5b": (s["print_ctl5b"], [pcc5b[b, g, r] for r, g, b in i_pr]),
            "neutral_ctl5": (s["neutral_ctl5"], F.neutral_response(stops, st, ctl5)),
            "neutral_ctl5b": (s["neutral_ctl5b"], F.neutral_response(stops, st, ctl5b)),
            "print_ctl6": (s["print_ctl6"], [pcc6[b, g, r] for r, g, b in i_pr]),
            "print_ctl6b": (s["print_ctl6b"], [pcc6b[b, g, r] for r, g, b in i_pr]),
            "neutral_ctl6": (s["neutral_ctl6"], F.neutral_response(stops, st, ctl6)),
            "print_ctl7": (s["print_ctl7"], [pcc7[b, g, r] for r, g, b in i_pr]),
            "print_ctl7b": (s["print_ctl7b"], [pcc7b[b, g, r] for r, g, b in i_pr]),
            "neutral_ctl7": (s["neutral_ctl7"], F.neutral_response(stops, st, ctl7)),
            "neutral_ctl7b": (s["neutral_ctl7b"], F.neutral_response(stops, st, ctl7b)),
            "neutral_ctl6b": (s["neutral_ctl6b"], F.neutral_response(stops, st, ctl6b)),
            "colors_ctl2": (s["colors_ctl2"], F.display(F.negative_density(colors, st), st, ctl2)),
            "grain_gains": (s["grain_gains"], F.grain_layer_gains(st)),
            "grain_jacobian": (s["grain_jacobian"], F.grain_jacobian(st).ravel()),
        }
        for k, (a, b) in checks.items():
            d = float(np.abs(np.array(a) - np.array(b)).max())
            worst = max(worst, d)
            print(f"  {sid:8s} {k:12s} max diff {d:.2e}")
    g = sw["grain"]
    for k, (a, b) in {
        "kernels": (g["kernels"], [F.grain_kernel(c) for c in (0.0, 1.0, 1.2, 1.735, 2.5)]),
        "strength": (g["strength"], [F.grain_strength(x) for x in (0.25, 0.5, 1.0, 2.0, 3.0)]),
        "cells": (g["cells"], [F.grain_cell_pixels(x, u) for x, u in ((0.25, 2.88), (1.0, 2.88), (3.0, 2.88), (1.0, 4.032), (3.0, 1.2))]),
    }.items():
        d = float(np.abs(np.array(a) - np.array(b)).max())
        worst = max(worst, d)
        print(f"  grain    {k:12s} max diff {d:.2e}")
    if worst > 1e-5:
        sys.exit("Swift and Python disagree")
    print("parity OK")


# --- scope (vectorscope of the ColorChecker) --------------------------------------------

COLORCHECKER = [(115, 82, 68), (194, 150, 130), (98, 122, 157), (87, 108, 67), (133, 128, 177), (103, 189, 170),
                (214, 126, 44), (80, 91, 166), (193, 90, 99), (94, 60, 108), (157, 188, 64), (224, 163, 46),
                (56, 61, 150), (70, 148, 73), (175, 54, 60), (231, 199, 31), (187, 86, 149), (8, 133, 161),
                (243, 243, 242), (200, 200, 200), (160, 160, 160), (122, 122, 121), (85, 85, 85), (52, 52, 52)]


def scope(out_path, looks_path=None, ids=None):
    """Small multiples, one per look: each ColorChecker patch (sRGB, through the
    display-referred path like a processed photo) from where it starts to where the look
    puts it, in Oklab a/b. Greys are ringed in white."""
    import math
    import filmlooks
    from PIL import Image, ImageDraw
    looks_path = looks_path or filmlooks.LOOKS
    stocks = filmlooks.all_stocks(F.load_stock(STOCK), looks_path)
    specs = filmlooks.load_looks(looks_path)["looks"]
    ids = ids or [k for k in stocks if "mono_tone" not in specs.get(k, {})]
    src = F.decode_srgb(np.array(COLORCHECKER, dtype=np.float64)[None] / 255.0)
    srgb_to_p3 = np.linalg.inv(P3_TO_SRGB)
    orig = oklab_p3(src @ srgb_to_p3.T)[0]
    S, cols = 300, 4
    rows = math.ceil(len(ids) / cols)
    img = Image.new("RGB", (cols * S, rows * (S + 26)), (18, 18, 18))
    d = ImageDraw.Draw(img)
    scale = S / 2 / 0.22
    for n, sid in enumerate(ids):
        st = stocks[sid]
        lab = oklab_p3(np.clip(F.render(src, st, grain_amount=0, halation_amount=0, source="displayReferred"), 0, 1))[0]
        ox, oy = (n % cols) * S, (n // cols) * (S + 26) + 26
        cx, cy, R = ox + S / 2, oy + S / 2, S * 0.45
        d.text((ox + 8, oy - 20), st["name"], fill=(235, 235, 235))
        d.ellipse([cx - R, cy - R, cx + R, cy + R], outline=(60, 60, 60))
        d.line([cx - R, cy, cx + R, cy], fill=(45, 45, 45))
        d.line([cx, cy - R, cx, cy + R], fill=(45, 45, 45))
        for i, c in enumerate(COLORCHECKER):
            p0 = (cx + orig[i, 1] * scale, cy - orig[i, 2] * scale)
            p1 = (cx + lab[i, 1] * scale, cy - lab[i, 2] * scale)
            d.line([p0, p1], fill=(150, 150, 150))
            d.ellipse([p0[0] - 2, p0[1] - 2, p0[0] + 2, p0[1] + 2], outline=(110, 110, 110))
            r = 5 if i < 18 else 4
            d.ellipse([p1[0] - r, p1[1] - r, p1[0] + r, p1[1] + r], fill=c,
                      outline=(255, 255, 255) if i >= 18 else None)
    img.save(out_path, quality=92)
    print("wrote", out_path)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    sub.add_parser("export-swift")
    pv = sub.add_parser("preview")
    pv.add_argument("dngs", nargs="+")
    pv.add_argument("--ev", type=float, default=0.0)
    pv.add_argument("--out", default=".")
    sub.add_parser("parity")
    sp = sub.add_parser("spread")
    sp.add_argument("images", nargs="+")
    sp.add_argument("--side", type=int, default=300)
    sp.add_argument("--cssgram", action="store_true", help="also print CSSgram's spread on the same images")
    sp.add_argument("--sheet", help="write a contact sheet (looks x images) to this JPEG")
    sp.add_argument("--looks", help="another looks JSON (default scripts/film-looks.json), e.g. an older one to compare")
    sc = sub.add_parser("scope")
    sc.add_argument("out")
    sc.add_argument("--looks", help="another looks JSON (default scripts/film-looks.json)")
    sc.add_argument("--ids", help="comma-separated look ids (default: every color look)")
    ft = sub.add_parser("fit")
    ft.add_argument("pairs_dir")
    ft.add_argument("--out", default=STOCK)
    ft.add_argument("--same-raw", action="store_true",
                    help="each reference was rendered from the very same DNG (shared white balance and exposure)")
    a = ap.parse_args()
    if a.cmd == "export-swift":
        export_swift()
    elif a.cmd == "preview":
        preview(a.dngs, a.ev, a.out)
    elif a.cmd == "parity":
        parity()
    elif a.cmd == "spread":
        spread(a.images, a.side, a.cssgram, a.sheet, a.looks)
    elif a.cmd == "scope":
        scope(a.out, a.looks, a.ids.split(",") if a.ids else None)
    elif a.cmd == "fit":
        fit(a.pairs_dir, a.out, same_raw=a.same_raw)


if __name__ == "__main__":
    main()
