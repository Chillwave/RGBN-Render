# RGBN-Render

Turn 4-band **RGBN** aerial orthoimagery tiles (Red, Green, Blue, Near-Infrared) into normal, viewable images. You can render single tiles or stitch many into one georeferenced mosaic.

There are two versions with the same features:

| | `rgbn_render.py` (Python) | `RGBN-Render.ps1` (PowerShell) |
|---|---|---|
| Platforms | Linux, macOS, Windows | Windows |
| Dependencies | `tifffile`, `opencv-python-headless`, `numpy` | None (embedded C# + `System.Drawing`) |
| TIFF support | Anything `tifffile` reads (compressed, 16-bit, planar) | Uncompressed 8-bit (strips or tiles) |
| Mosaic limit | RAM, and 65,500 px per side for JPEG | ~1.9 GB in-memory image (~25k × 25k px) |

## The problem

RGBN tiles are usually 8-bit, 4-band, uncompressed GeoTIFFs. The 4th band (NIR) is tagged as an *unspecified extra sample*, so most image viewers treat it as an alpha channel and the photo looks faded or see-through. RGBN-Render splits the bands into proper 3-band images and keeps the georeferencing.

## Output

| File | Bands | Use |
|---|---|---|
| `<name>_TrueColor.jpg` | R, G, B | Normal photo |
| `<name>_ColorInfrared.jpg` | NIR, R, G | False color: healthy vegetation is bright red. Separates canopy, turf, and hardscape. |
| `.jgw` / `.pgw` | — | World file so the image lines up in QGIS/ArcGIS |

- Native resolution, with no resampling unless you ask for it.
- Each band gets a light 0.3–99.7 percentile contrast stretch.
- JPEG quality 95 by default, or lossless PNG.
- About 2 s per tile, with one tile in memory at a time.

## Input

Any mix of:
- `.tif` / `.tiff` files, with the matching `.tfw` alongside
- `.zip` files as delivered by your imagery source, extracted automatically to a temp folder
- Folders, searched recursively for TIFFs and zips

## Quick start

```bash
# Python
pip install -r requirements.txt
python3 rgbn_render.py tileA_RGBN.zip tileB_RGBN.zip --mosaic site --zip
```

```powershell
# PowerShell
.\RGBN-Render.ps1 .\tileA_RGBN.zip, .\tileB_RGBN.zip -Mosaic site -Zip
```

The results go to `./renders`.

---

## Python — `rgbn_render.py`

Requires Python 3.9+.

### Install

```bash
pip install -r requirements.txt
```

**Debian/Ubuntu** blocks system-wide `pip` (PEP 668, "externally-managed-environment"). Use either:

```bash
# system packages
sudo apt install python3-numpy python3-opencv python3-tifffile

# or a venv
python3 -m venv .venv
.venv/bin/pip install -r requirements.txt
.venv/bin/python rgbn_render.py --help
```

### Usage

```
python3 rgbn_render.py INPUT [INPUT ...] [-o OUTDIR] [--no-cir] [--png] [--zip]
                       [--mosaic [NAME]] [--scale F] [--version]
```

| Option | Default | Description |
|---|---|---|
| `-o`, `--outdir` | `renders` | Output folder |
| `--no-cir` | off | Skip the color-infrared image |
| `--png` | off | Lossless PNG (+ `.pgw`) instead of JPEG |
| `--zip` | off | Also bundle outputs into `<name>_Renders.zip` |
| `--mosaic [NAME]` | off | Stitch all inputs into one image (default name `mosaic`) |
| `--scale F` | `1.0` | Mosaic downscale factor, e.g. `0.5` = half resolution |

### Examples

```bash
python3 rgbn_render.py tileA_RGBN.zip --zip
python3 rgbn_render.py ./tiles -o ./tiles/renders
python3 rgbn_render.py tile1.tif tile2.tif --png --no-cir
python3 rgbn_render.py ./tiles/*.zip --mosaic site --zip
python3 rgbn_render.py ./tiles --mosaic overview --scale 0.25
```

---

## PowerShell — `RGBN-Render.ps1`

Runs on Windows PowerShell 5.1 or PowerShell 7 on Windows. Nothing to install.

If script execution is blocked:
```powershell
Unblock-File .\RGBN-Render.ps1
# or
powershell -ExecutionPolicy Bypass -File .\RGBN-Render.ps1 <args>
```

### Usage

```
.\RGBN-Render.ps1 [-Path] <file|zip|folder>[,...] [-OutDir DIR] [-NoCIR] [-Png] [-Zip]
                  [-Quality 1-100] [-Mosaic NAME] [-Scale 0.01-1]
```

| Parameter | Default | Description |
|---|---|---|
| `-Path` (positional, pipeline) | — | Files, zips, or folders |
| `-OutDir` | `.\renders` | Output folder |
| `-NoCIR` | off | Skip the color-infrared image |
| `-Png` | off | Lossless PNG (+ `.pgw`) instead of JPEG |
| `-Zip` | off | Also bundle outputs into `<name>_Renders.zip` |
| `-Quality` | `95` | JPEG quality |
| `-Mosaic NAME` | off | Stitch all inputs into one image |
| `-Scale F` | `1.0` | Mosaic downscale factor |

PowerShell parameters take a single dash: use `-Mosaic`, not `--mosaic`.

### Examples

```powershell
.\RGBN-Render.ps1 C:\Tiles -Zip
.\RGBN-Render.ps1 .\tileA_RGBN.zip, .\tileB_RGBN.tif -OutDir D:\out -Png
Get-ChildItem C:\Tiles\*.zip | .\RGBN-Render.ps1 -NoCIR
.\RGBN-Render.ps1 .\tileA_RGBN.zip, .\tileB_RGBN.zip -Mosaic site
.\RGBN-Render.ps1 C:\Tiles -Mosaic overview -Scale 0.25
```

Compressed (LZW/Deflate/JPEG), 16-bit and BigTIFF files are skipped with a warning; use the Python version for those.

---

## Mosaic mode

With `--mosaic` / `-Mosaic`, every tile is placed on one canvas from its world file, and **one shared contrast stretch** is applied across all tiles so the seams don't show. The output gets a new world file covering the full extent.

- Every tile needs a `.tfw`, all tiles must share the same pixel size, and rotated world files aren't supported.
- Gaps between non-adjacent tiles are black. Both versions warn when tiles cover less than 50% of the canvas.
- The canvas size and RAM estimate are printed before rendering. If the result would exceed a limit, the script stops and tells you what scale to use.
- Downscaling uses box averaging, not nearest-neighbor.

## Using the output in GIS

World files store pixel size and position but **not** the coordinate system. If QGIS/ArcGIS doesn't place the image correctly, set the layer CRS to the one your imagery provider documents.

When sharing images, keep in mind that a `.jgw`/`.pgw` gives the image's exact location. Send the JPEG alone if location shouldn't be shared.

## Repository

```
RGBN-Render/
├── rgbn_render.py      Python version
├── RGBN-Render.ps1     PowerShell version
├── requirements.txt    Python dependencies
├── LICENSE             MIT
└── README.md
```

## Changelog

- **v1.2**: PowerShell: fixed `-Mosaic` failing on the second image (a variable collision, since PowerShell names are case-insensitive). Version numbers aligned across both scripts.
- **v1.1**: Mosaic stitching (`--mosaic` / `-Mosaic`) via world files with a shared stretch, `--scale` / `-Scale`, coverage warning, locale-safe world-file parsing in PowerShell, `--version`.
- **v1.0**: Initial release: true color + color-infrared output, world files, zip/folder input, per-tile zip, PNG mode.

## License

MIT. See [LICENSE](LICENSE).
