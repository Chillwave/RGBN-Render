#!/usr/bin/env python3
"""
rgbn_render.py v1.2 - Render 4-band RGBN aerial TIFFs (R,G,B,NIR) to viewable JPEGs.

Per-tile mode (default) - for each *_RGBN.tif (or .zip containing one):
  <name>_TrueColor.jpg      + .jgw   (R,G,B)
  <name>_ColorInfrared.jpg  + .jgw   (NIR,R,G - vegetation shows red)

Mosaic mode (--mosaic [NAME]) - stitch all inputs into one image per band combo,
placed by their .tfw world files, with one shared contrast stretch (no seams):
  <NAME>_TrueColor.jpg      + .jgw
  <NAME>_ColorInfrared.jpg  + .jgw

Usage:
  python rgbn_render.py <file-or-folder> [more ...] [-o OUTDIR] [--no-cir] [--png] [--zip]
                        [--mosaic [NAME]] [--scale F]

Setup (once):
  pip install tifffile opencv-python-headless numpy
"""
import argparse, math, shutil, sys, tempfile, zipfile
from pathlib import Path

import cv2
import numpy as np
import tifffile

__version__ = "1.2"
JPEG_MAX = 65500
COMBOS = [("TrueColor", [0, 1, 2]), ("ColorInfrared", [3, 0, 1])]


# ---------- helpers ----------

def to_uint8(a):
    if a.dtype == np.uint8:
        return a
    a = a.astype(np.float32)
    lo, hi = np.percentile(a, [0.1, 99.9])
    return np.clip((a - lo) * 255.0 / max(hi - lo, 1), 0, 255).astype(np.uint8)


def load(tif: Path):
    """Return HxWxB uint8 array, or None if not multi-band."""
    a = tifffile.imread(tif)
    if a.ndim == 3 and a.shape[0] in (3, 4) and a.shape[-1] not in (3, 4):
        a = np.moveaxis(a, 0, -1)
    if a.ndim != 3 or a.shape[2] < 3:
        return None
    return np.ascontiguousarray(to_uint8(a))


def find_tfw(tif: Path):
    return next((p for p in (tif.with_suffix(".tfw"), tif.with_suffix(".tifw")) if p.exists()), None)


def read_tfw(p: Path):
    v = [float(x) for x in p.read_text().split()[:6]]
    return v  # A, D, B, E, C, F


def write_tfw(p: Path, A, E, C, F):
    p.write_text(f"{A:.10f}\n0.0000000000\n0.0000000000\n{E:.10f}\n{C:.10f}\n{F:.10f}\n")


def lut_from_hist(hist, lo_q=0.003, hi_q=0.997):
    cdf = np.cumsum(hist) / max(hist.sum(), 1)
    lo = int(np.searchsorted(cdf, lo_q, side="right"))
    hi = int(np.searchsorted(cdf, hi_q, side="right"))
    hi = max(hi, lo + 1)
    return np.clip((np.arange(256) - lo) * 255.0 / (hi - lo), 0, 255).astype(np.uint8)


def band_hists(a, step=4):
    s = a[::step, ::step]
    return [np.bincount(s[..., i].ravel(), minlength=256) for i in range(a.shape[2])]


def apply_luts(a, bands, luts):
    out = np.empty(a.shape[:2] + (3,), np.uint8)
    for c, b in enumerate(bands):
        out[..., c] = cv2.LUT(a[..., b], luts[b])
    return out


def save(img, out: Path, png):
    params = [] if png else [cv2.IMWRITE_JPEG_QUALITY, 95]
    if not cv2.imwrite(str(out), img[..., ::-1], params):
        raise RuntimeError(f"failed to write {out}")


# ---------- per-tile mode ----------

def render_tile(tif: Path, outdir: Path, cir, png):
    a = load(tif)
    if a is None:
        print(f"  skip {tif.name}: not multi-band")
        return []
    luts = [lut_from_hist(h) for h in band_hists(a)]
    stem = tif.stem.removesuffix("_RGBN")
    ext, wext = (".png", ".pgw") if png else (".jpg", ".jgw")
    tfw = find_tfw(tif)
    written = []
    for label, bands in COMBOS:
        if label == "ColorInfrared" and (not cir or a.shape[2] < 4):
            continue
        out = outdir / f"{stem}_{label}{ext}"
        save(apply_luts(a, bands, luts), out, png)
        written.append(out)
        if tfw:
            shutil.copyfile(tfw, out.with_suffix(wext))
            written.append(out.with_suffix(wext))
        print(f"  wrote {out.name}")
    return written


# ---------- mosaic mode ----------

def render_mosaic(tifs, outdir: Path, name, cir, png, scale):
    # Pass 1: georef + global histograms
    tiles, hists, nb = [], None, 99
    A0 = E0 = None
    for tif in tifs:
        tfw = find_tfw(tif)
        if not tfw:
            print(f"  skip {tif.name}: no .tfw (needed for placement)")
            continue
        A, D, B, E, C, F = read_tfw(tfw)
        if D or B:
            print(f"  skip {tif.name}: rotated world file not supported")
            continue
        if A0 is None:
            A0, E0 = A, E
        elif not (math.isclose(A, A0, rel_tol=1e-6) and math.isclose(E, E0, rel_tol=1e-6)):
            print(f"  skip {tif.name}: pixel size {A} differs from {A0}")
            continue
        a = load(tif)
        if a is None:
            print(f"  skip {tif.name}: not multi-band")
            continue
        h = band_hists(a)
        hists = h if hists is None else [x + y for x, y in zip(hists, h[:len(hists)])]
        nb = min(nb, a.shape[2])
        tiles.append((tif, C, F, a.shape[1], a.shape[0]))
        print(f"  scanned {tif.name}")
    if not tiles:
        sys.exit("no usable tiles for mosaic")
    luts = [lut_from_hist(h) for h in hists]

    # Grid (C,F = center of upper-left pixel)
    minC = min(t[1] for t in tiles)
    maxF = max(t[2] for t in tiles)
    place = []
    W = H = 0
    for tif, C, F, w, h in tiles:
        col = round((C - minC) / A0)
        row = round((F - maxF) / E0)
        x0, y0 = int(round(col * scale)), int(round(row * scale))
        sw, sh = max(1, int(round(w * scale))), max(1, int(round(h * scale)))
        place.append((tif, x0, y0, sw, sh))
        W, H = max(W, x0 + sw), max(H, y0 + sh)

    gb = W * H * 3 / 1e9
    print(f"  mosaic {W} x {H} px from {len(tiles)} tiles (~{gb:.1f} GB in RAM per image)")
    cover = sum(p[3] * p[4] for p in place) / (W * H)
    if cover < 0.5:
        print(f"  WARNING: tiles cover only {cover:.0%} of the mosaic - they aren't adjacent; gaps will be black")
    if not png and max(W, H) > JPEG_MAX:
        s = JPEG_MAX / max(W, H) * scale
        sys.exit(f"  too large for JPEG ({JPEG_MAX}px max). Re-run with --scale {s:.3f} or lower, or --png.")

    ext, wext = (".png", ".pgw") if png else (".jpg", ".jgw")
    A1, E1 = A0 / scale, E0 / scale
    C1 = minC - A0 / 2 + A1 / 2
    F1 = maxF - E0 / 2 + E1 / 2
    written = []
    for label, bands in COMBOS:
        if label == "ColorInfrared" and (not cir or nb < 4):
            continue
        canvas = np.zeros((H, W, 3), np.uint8)
        for tif, x0, y0, sw, sh in place:
            img = apply_luts(load(tif), bands, luts)
            if scale != 1:
                img = cv2.resize(img, (sw, sh), interpolation=cv2.INTER_AREA)
            canvas[y0:y0 + sh, x0:x0 + sw] = img[:sh, :sw]
        out = outdir / f"{name}_{label}{ext}"
        save(canvas, out, png)
        del canvas
        write_tfw(out.with_suffix(wext), A1, E1, C1, F1)
        written += [out, out.with_suffix(wext)]
        print(f"  wrote {out.name}")
    return written


# ---------- input collection ----------

def collect(paths, tmp: Path):
    tifs = []
    for p in map(Path, paths):
        if p.is_dir():
            for z in sorted(p.rglob("*.zip")):
                tifs += collect([z], tmp)
            tifs += sorted(x for x in p.rglob("*") if x.suffix.lower() in (".tif", ".tiff"))
        elif p.suffix.lower() == ".zip":
            dest = tmp / p.stem
            with zipfile.ZipFile(p) as zf:
                zf.extractall(dest)
            tifs += sorted(x for x in dest.rglob("*") if x.suffix.lower() in (".tif", ".tiff"))
        elif p.suffix.lower() in (".tif", ".tiff"):
            tifs.append(p)
        else:
            print(f"ignoring {p}")
    return tifs


def bundle(files, zp: Path):
    with zipfile.ZipFile(zp, "w", zipfile.ZIP_STORED, allowZip64=True) as zf:
        for f in files:
            zf.write(f, f.name)
    print(f"  zipped {zp.name}")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("inputs", nargs="+", help="TIFFs, zips, or folders")
    ap.add_argument("-o", "--outdir", default="renders")
    ap.add_argument("--no-cir", action="store_true", help="skip color-infrared output")
    ap.add_argument("--png", action="store_true", help="lossless PNG instead of JPEG")
    ap.add_argument("--zip", action="store_true", help="also bundle outputs into a zip")
    ap.add_argument("--mosaic", nargs="?", const="mosaic", metavar="NAME",
                    help="stitch all inputs into one image (default name: mosaic)")
    ap.add_argument("--scale", type=float, default=1.0,
                    help="mosaic downscale factor, e.g. 0.5 = half resolution (default 1.0)")
    ap.add_argument("--version", action="version", version=f"%(prog)s {__version__}")
    args = ap.parse_args()
    if not 0 < args.scale <= 1:
        sys.exit("--scale must be in (0, 1]")

    outdir = Path(args.outdir)
    outdir.mkdir(parents=True, exist_ok=True)
    print(f"rgbn_render v{__version__}")
    with tempfile.TemporaryDirectory() as t:
        tifs = collect(args.inputs, Path(t))
        if not tifs:
            sys.exit("no TIFFs found")
        if args.mosaic:
            files = render_mosaic(tifs, outdir, args.mosaic, not args.no_cir, args.png, args.scale)
            if args.zip:
                bundle(files, outdir / f"{args.mosaic}_Renders.zip")
            return
        for tif in tifs:
            print(tif.name)
            files = render_tile(tif, outdir, not args.no_cir, args.png)
            if args.zip and files:
                bundle(files, outdir / f"{tif.stem.removesuffix('_RGBN')}_Renders.zip")


if __name__ == "__main__":
    main()
