#!/usr/bin/env python3
"""Match a look to a roll of film when all you have is the scans (no RAWs, no pairs).

`print-look.py fit` needs the same scene twice (a DNG and the reference render). A lab
scan of a film roll has no RAW behind it, so this matches *statistics* instead: the roll's
signature, measured on its scans, against the look rendered on our own DNGs of similar
scenes (pick ones like the roll: sunny streets for a sunny roll).

The signature (Oklab, sRGB scans; our renders converted from Display P3):
  - tone: luminance percentiles 2/10/25/50/75/90/98 (key and contrast);
  - the neutral axis: mean a/b of near-grey pixels in five lightness bands (shadow and
    highlight casts, i.e. printer lights and crossover);
  - colourfulness: median and 90th-percentile chroma;
  - per hue family (red, skin/orange, yellow, foliage, cyan, sky, purple): share of pixels,
    chroma, lightness and mean hue. Scene-dependent: read these, don't fit to them.

  roll-match.py stats SCANS_DIR DNG [...] [--looks id,id,...] [--spec SPEC.json]
      Print the roll's signature and each look's (from film-looks.json, or a spec file).

  roll-match.py fit SCANS_DIR DNG [...] --spec SPEC.json --out OUT.json [--evals 400]
      Fit a spec's tone (grey, slope, shoulder, white, floor), printer lights, crossover
      and interlayer to the roll's tone, neutral axis and chroma (Powell). Hue twists, dye
      saturation and the rest stay as given: design those by eye from `stats` and the
      scans. Copy the result into film-looks.json, then export-swift and parity.

DNGs are developed with scripts/raw-develop.swift (CIRAWFilter, exactly as the app does;
macOS only, and rawpy can't read ProRAW) and exposed like `spread` (median 0.7 × 18% grey),
so keys compare with the other looks'. Used for Golden 200 (docs/film-looks.md §1⅞).
Needs: numpy scipy pillow opencv-python-headless.
"""
from __future__ import annotations

import argparse
import glob
import json
import os
import subprocess
import sys
import tempfile

import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import filmmodel as F  # noqa: E402
import filmlooks as FL  # noqa: E402

WORK = os.path.join(tempfile.gettempdir(), "roll-match")
LUM709 = np.array([0.2126, 0.7152, 0.0722])
P3_TO_SRGB = np.linalg.inv(np.array([[0.822462, 0.177538, 0.0], [0.033194, 0.966806, 0.0],
                                     [0.017083, 0.072397, 0.910520]]))
HUES = {"red": (0, 30), "skin/orange": (30, 70), "yellow": (70, 100), "foliage": (100, 150),
        "cyan": (150, 220), "sky": (220, 270), "purple": (270, 360)}
BANDS = [(0, .35), (.35, .55), (.55, .75), (.75, .9), (.9, 1.01)]


def oklab_srgb(rgb):
    M1 = np.array([[0.4122214708, 0.5363325363, 0.0514459929], [0.2119034982, 0.6806995451, 0.1073969566],
                   [0.0883024619, 0.2817188376, 0.6299787005]])
    M2 = np.array([[0.2104542553, 0.7936177850, -0.0040720468], [1.9779984951, -2.4285922050, 0.4505937099],
                   [0.0259040371, 0.7827717662, -0.8086757660]])
    return np.cbrt(np.maximum(rgb @ M1.T, 0)) @ M2.T


def scans(d, side=400):
    from PIL import Image
    out = []
    for p in sorted(glob.glob(os.path.join(d, "*"))):
        if not p.lower().endswith((".jpg", ".jpeg", ".png", ".tif", ".tiff")):
            continue
        im = Image.open(p).convert("RGB")
        im.thumbnail((side, side))
        lin = F.decode_srgb(np.asarray(im) / 255.0)
        h, w = lin.shape[:2]
        out.append(oklab_srgb(lin[int(h * .03):int(h * .97), int(w * .03):int(w * .97)]))   # no scan borders
    if not out:
        sys.exit(f"no scans in {d}")
    return out


def dngs(paths, side=480):
    exe = os.path.join(WORK, "raw-develop")
    os.makedirs(WORK, exist_ok=True)
    if not os.path.exists(exe):
        subprocess.run(["swiftc", "-O", "-o", exe, os.path.join(HERE, "raw-develop.swift")], check=True)
    dev = os.path.join(WORK, "dev")
    subprocess.run([exe, dev, str(side / 4032)] + list(paths), check=True, stdout=subprocess.DEVNULL)
    out = []
    for p in paths:
        b = open(os.path.join(dev, os.path.splitext(os.path.basename(p))[0] + ".f32"), "rb").read()
        w, h = np.frombuffer(b[:8], "<u4")
        lin = np.maximum(np.frombuffer(b[8:], "<f4").reshape(h, w, 3).astype(np.float64), 0)
        out.append(lin * (0.18 * 0.7 / max(float(np.median(lin @ LUM709)), 1e-6)))
    return out


def render(lin, stock):
    out = np.clip(F.render(lin, stock, grain_amount=0, source="sceneLinear"), 0, 1)
    return oklab_srgb(np.clip(out @ P3_TO_SRGB.T, 0, 1))


def signature(labs):
    L, a, b = (np.concatenate([x[..., i].ravel() for x in labs]) for i in range(3))
    C, h = np.hypot(a, b), np.degrees(np.arctan2(b, a)) % 360
    sig = {"L": np.percentile(L, [2, 10, 25, 50, 75, 90, 98]), "C": np.array([np.median(C), np.percentile(C, 90)])}
    nb = []
    for lo, hi in BANDS:
        m = (C < 0.04) & (L >= lo) & (L < hi)
        nb.append((a[m].mean(), b[m].mean()) if m.sum() > 50 else (np.nan, np.nan))
    sig["neutral"] = np.array(nb)
    sig["hues"] = {}
    for k, (lo, hi) in HUES.items():
        m = (h >= lo) & (h < hi) & (C > 0.05)
        if m.sum() >= 200:
            sig["hues"][k] = (m.mean(), np.median(C[m]), np.median(L[m]),
                              np.degrees(np.angle(np.mean(np.exp(1j * np.radians(h[m]))))) % 360)
    return sig


def show(name, s):
    print(f"== {name}\n   L pct   " + " ".join(f"{v:.3f}" for v in s["L"]) + f"   chroma med {s['C'][0]:.3f}, p90 {s['C'][1]:.3f}")
    print("   neutral " + " ".join(f"({a:+.3f},{b:+.3f})" for a, b in s["neutral"]) + "   (a,b by lightness band)")
    for k, (fr, c, l, hue) in s["hues"].items():
        print(f"   {k:<12} {fr:6.1%} of pixels  chroma {c:.3f}  L {l:.2f}  hue {hue:.0f}°")


def loss(s, ref):
    e = np.sum((s["L"] - ref["L"]) ** 2)
    e += 60 * np.sum(np.nan_to_num(s["neutral"] - ref["neutral"]) ** 2)
    return e + 20 * np.sum((s["C"] - ref["C"]) ** 2)


FIT = [("grey", .15, .32), ("slope", .9, 1.9), ("shoulder", 1.2, 3.0), ("white", .88, .98), ("floor", 0, .025),
       ("printer.0", -.12, .12), ("printer.1", -.08, .08), ("printer.2", -.12, .2),
       ("crossover.0", -.12, .12), ("crossover.1", -.15, .2), ("interlayer", 0, 1.6)]


def fit(ref, imgs, spec, evals):
    from scipy.optimize import minimize
    base = F.load_stock(os.path.join(HERE, "print-stock.json"))
    spec = json.loads(json.dumps(spec))
    spec["printer"] = list(spec.get("printer", [0, 0, 0])) + [0] * (3 - len(spec.get("printer", [0, 0, 0])))
    spec.setdefault("crossover", [0, 0])
    lo, hi = np.array([f[1] for f in FIT]), np.array([f[2] for f in FIT])

    def get(k):
        n, _, i = k.partition(".")
        return spec[n][int(i)] if i else spec.get(n, {"grey": .2, "slope": 1.4, "shoulder": 2, "white": .97,
                                                        "floor": 0, "interlayer": 0.3}[n])

    def put(v):
        s = json.loads(json.dumps(spec))
        for (k, _, _), x in zip(FIT, np.clip(v, lo, hi)):
            n, _, i = k.partition(".")
            if i:
                s[n][int(i)] = round(float(x), 4)
            else:
                s[n] = round(float(x), 4)
        return s
    best = [np.inf, spec]

    def f(v):
        s = put(v)
        try:
            st = FL.build_stock("fit", s, base)
        except ValueError:
            return 10.0
        e = loss(signature([render(x, st) for x in imgs]), ref) + 10 * np.sum(np.maximum(0, lo - v) ** 2 + np.maximum(0, v - hi) ** 2)
        if e < best[0]:
            best[:] = [e, s]
            print(f"{e:.5f}  " + " ".join(f"{k}={get_v:.3f}" for (k, _, _), get_v in zip(FIT, np.clip(v, lo, hi))), flush=True)
        return e
    minimize(f, np.array([get(k) for k, _, _ in FIT]), method="Powell",
             options={"maxfev": evals, "xtol": 1e-3, "ftol": 1e-5})
    return best[1]


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    for name in ("stats", "fit"):
        p = sub.add_parser(name)
        p.add_argument("scans")
        p.add_argument("dngs", nargs="+")
        p.add_argument("--spec")
        if name == "stats":
            p.add_argument("--looks", default="")
        else:
            p.add_argument("--out", required=True)
            p.add_argument("--evals", type=int, default=400)
    a = ap.parse_args()
    ref = signature(scans(a.scans))
    imgs = dngs(a.dngs)
    show("the roll (scans)", ref)
    if a.cmd == "stats":
        stocks = FL.all_stocks(F.load_stock(os.path.join(HERE, "print-stock.json")))
        if a.spec:
            stocks["spec"] = FL.build_stock("spec", json.load(open(a.spec)), stocks["print"])
        for sid in [x for x in a.looks.split(",") if x] + (["spec"] if a.spec else []):
            s = signature([render(x, stocks[sid]) for x in imgs])
            show(f"{sid}  (loss {loss(s, ref):.4f})", s)
    else:
        out = fit(ref, imgs, json.load(open(a.spec)), a.evals)
        json.dump(out, open(a.out, "w"), indent=1)
        print("wrote", a.out)


if __name__ == "__main__":
    main()
