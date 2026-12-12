<#
.SYNOPSIS
    RGBN-Render v1.2 - Render 4-band RGBN aerial TIFFs (R,G,B,NIR) to viewable JPEGs/PNGs.

.DESCRIPTION
    Per-tile mode (default) - for each *_RGBN.tif (loose, in a folder, or inside a .zip):
      <name>_TrueColor.jpg      + .jgw   (R,G,B)
      <name>_ColorInfrared.jpg  + .jgw   (NIR,R,G - vegetation shows red)

    Mosaic mode (-Mosaic NAME) - stitch all inputs into one image per band combo,
    placed by their .tfw world files, with one shared contrast stretch (no seams):
      <NAME>_TrueColor.jpg      + .jgw
      <NAME>_ColorInfrared.jpg  + .jgw

    No dependencies: embedded C# reader for uncompressed 8-bit TIFFs, System.Drawing
    for encoding. Windows PowerShell 5.1 or PowerShell 7 on Windows.

.PARAMETER Path
    One or more .tif / .zip files or folders (folders are searched recursively).

.PARAMETER OutDir
    Output folder. Default: .\renders

.PARAMETER Mosaic
    Stitch all inputs into one image with this base name.

.PARAMETER Scale
    Mosaic downscale factor (0-1], e.g. 0.5 = half resolution. Default 1.

.PARAMETER NoCIR
    Skip the color-infrared output.

.PARAMETER Png
    Write lossless PNG (+ .pgw) instead of JPEG.

.PARAMETER Zip
    Also bundle outputs into <name>_Renders.zip.

.PARAMETER Quality
    JPEG quality 1-100. Default 95.

.EXAMPLE
    .\RGBN-Render.ps1 C:\Aerials -Zip
.EXAMPLE
    .\RGBN-Render.ps1 .\tileA_RGBN.zip, .\tileB_RGBN.zip -Mosaic site
.EXAMPLE
    .\RGBN-Render.ps1 C:\Aerials -Mosaic overview -Scale 0.25 -NoCIR
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory, Position = 0, ValueFromPipeline)]
    [string[]]$Path,
    [string]$OutDir = ".\renders",
    [string]$Mosaic,
    [ValidateRange(0.01, 1.0)][double]$Scale = 1.0,
    [switch]$NoCIR,
    [switch]$Png,
    [switch]$Zip,
    [ValidateRange(1, 100)][int]$Quality = 95
)

begin {
    $ScriptVersion = '1.2'
    $ErrorActionPreference = 'Stop'
    $Inv = [Globalization.CultureInfo]::InvariantCulture
    Add-Type -AssemblyName System.Drawing

    if (-not ('RgbnTiff11' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.IO;

public class RgbnTiff11
{
    public int Width, Height, Bands;
    public byte[] Pix;   // interleaved, Width*Height*Bands

    bool le;
    byte[] f;

    ushort U16(long o) { return le ? (ushort)(f[o] | f[o+1] << 8) : (ushort)(f[o] << 8 | f[o+1]); }
    uint   U32(long o) { return le ? (uint)(f[o] | f[o+1] << 8 | f[o+2] << 16 | f[o+3] << 24)
                                   : (uint)(f[o] << 24 | f[o+1] << 16 | f[o+2] << 8 | f[o+3]); }

    uint[] Vals(ushort type, uint count, long valOff)
    {
        int sz = type == 3 ? 2 : 4;
        long p = (sz * count <= 4) ? valOff : U32(valOff);
        var r = new uint[count];
        for (int i = 0; i < count; i++) r[i] = sz == 2 ? U16(p + i * 2) : U32(p + i * 4);
        return r;
    }

    public static RgbnTiff11 Load(string path)
    {
        var t = new RgbnTiff11();
        t.f = File.ReadAllBytes(path);
        var f = t.f;
        if (f[0] == 'I' && f[1] == 'I') t.le = true;
        else if (f[0] == 'M' && f[1] == 'M') t.le = false;
        else throw new Exception("Not a TIFF");
        if (t.U16(2) == 43) throw new Exception("BigTIFF not supported");

        long ifd = t.U32(4);
        int n = t.U16(ifd);
        uint[] stripOff = null, stripCnt = null, tileOff = null;
        uint rps = 0, comp = 1, planar = 1, tw = 0, th = 0;
        uint[] bps = { 8 };
        t.Bands = 1;

        for (int i = 0; i < n; i++)
        {
            long e = ifd + 2 + i * 12;
            ushort tag = t.U16(e), type = t.U16(e + 2);
            uint cnt = t.U32(e + 4);
            if (type != 3 && type != 4) continue;
            uint[] v = t.Vals(type, cnt, e + 8);
            switch (tag)
            {
                case 256: t.Width = (int)v[0]; break;
                case 257: t.Height = (int)v[0]; break;
                case 258: bps = v; break;
                case 259: comp = v[0]; break;
                case 273: stripOff = v; break;
                case 277: t.Bands = (int)v[0]; break;
                case 278: rps = v[0]; break;
                case 279: stripCnt = v; break;
                case 284: planar = v[0]; break;
                case 322: tw = v[0]; break;
                case 323: th = v[0]; break;
                case 324: tileOff = v; break;
            }
        }
        if (comp != 1) throw new Exception("Compressed TIFF (compression=" + comp + ") not supported");
        foreach (var b in bps) if (b != 8) throw new Exception("Only 8-bit samples supported (got " + b + ")");
        if (t.Bands < 3) throw new Exception("Need 3+ bands (got " + t.Bands + ")");

        int W = t.Width, H = t.Height, B = t.Bands;
        t.Pix = new byte[(long)W * H * B];

        if (tileOff != null)
        {
            if (planar != 1) throw new Exception("Planar tiled TIFF not supported");
            int across = (int)((W + tw - 1) / tw);
            for (int k = 0; k < tileOff.Length; k++)
            {
                int tx = (k % across) * (int)tw, ty = (k / across) * (int)th;
                long src = tileOff[k];
                for (int y = 0; y < th && ty + y < H; y++)
                {
                    int cols = Math.Min((int)tw, W - tx);
                    Buffer.BlockCopy(f, (int)(src + (long)y * tw * B), t.Pix,
                                     (int)(((long)(ty + y) * W + tx) * B), cols * B);
                }
            }
        }
        else if (planar == 1)
        {
            long dst = 0;
            for (int s = 0; s < stripOff.Length; s++)
            {
                int len = (int)Math.Min(stripCnt[s], t.Pix.Length - dst);
                Buffer.BlockCopy(f, (int)stripOff[s], t.Pix, (int)dst, len);
                dst += len;
            }
        }
        else
        {
            if (rps == 0) rps = (uint)H;
            int perBand = (int)((H + rps - 1) / rps);
            for (int b = 0; b < B; b++)
            {
                int row = 0;
                for (int s = 0; s < perBand; s++)
                {
                    long src = stripOff[b * perBand + s];
                    for (int y = 0; y < rps && row < H; y++, row++)
                    {
                        long o = (long)row * W * B + b;
                        for (int x = 0; x < W; x++) t.Pix[o + (long)x * B] = f[src++];
                    }
                }
            }
        }
        t.f = null;
        return t;
    }

    // ---- histograms / LUTs (0.3-99.7 percentile stretch) ----

    public static long[][] NewHist(int bands)
    {
        var h = new long[bands][];
        for (int b = 0; b < bands; b++) h[b] = new long[256];
        return h;
    }

    public void AddHist(long[][] h)
    {
        for (int b = 0; b < Bands && b < h.Length; b++)
        {
            var hb = h[b];
            for (long i = b; i < Pix.LongLength; i += (long)Bands * 7) hb[Pix[i]]++;
        }
    }

    public static byte[][] MakeLuts(long[][] h)
    {
        var luts = new byte[h.Length][];
        for (int b = 0; b < h.Length; b++)
        {
            long total = 0;
            foreach (var c in h[b]) total += c;
            int lo = Pct(h[b], total, 0.003), hi = Pct(h[b], total, 0.997);
            if (hi <= lo) hi = lo + 1;
            var lut = new byte[256];
            for (int v = 0; v < 256; v++)
                lut[v] = (byte)Math.Max(0, Math.Min(255, (v - lo) * 255.0 / (hi - lo) + 0.5));
            luts[b] = lut;
        }
        return luts;
    }

    static int Pct(long[] h, long total, double q)
    {
        long target = (long)(total * q), acc = 0;
        for (int i = 0; i < 256; i++) { acc += h[i]; if (acc > target) return i; }
        return 255;
    }

    // ---- output ----

    // Draw this tile (bands -> R,G,B through luts[band]) into a BGR canvas at (x0,y0),
    // resized to sw x sh with box averaging when smaller than native.
    public void Paste(byte[] canvas, int cStride, int cW, int cH,
                      int x0, int y0, int sw, int sh, int[] bands, byte[][] luts)
    {
        int W = Width, H = Height, B = Bands;
        int br = bands[0], bg = bands[1], bb = bands[2];
        byte[] lr = luts[br], lg = luts[bg], lb = luts[bb];
        bool native = (sw == W && sh == H);

        for (int dy = 0; dy < sh; dy++)
        {
            int Y = y0 + dy;
            if (Y < 0 || Y >= cH) continue;
            int sy0 = (int)((long)dy * H / sh), sy1 = (int)((long)(dy + 1) * H / sh);
            if (sy1 <= sy0) sy1 = sy0 + 1;
            long drow = (long)Y * cStride;

            for (int dx = 0; dx < sw; dx++)
            {
                int X = x0 + dx;
                if (X < 0 || X >= cW) continue;
                long d = drow + (long)X * 3;
                if (native)
                {
                    long s = ((long)dy * W + dx) * B;
                    canvas[d]     = lb[Pix[s + bb]];
                    canvas[d + 1] = lg[Pix[s + bg]];
                    canvas[d + 2] = lr[Pix[s + br]];
                    continue;
                }
                int sx0 = (int)((long)dx * W / sw), sx1 = (int)((long)(dx + 1) * W / sw);
                if (sx1 <= sx0) sx1 = sx0 + 1;
                long sr = 0, sg = 0, sb = 0; int cnt = 0;
                for (int sy = sy0; sy < sy1; sy++)
                {
                    long s = ((long)sy * W + sx0) * B;
                    for (int sx = sx0; sx < sx1; sx++, s += B)
                    {
                        sr += Pix[s + br]; sg += Pix[s + bg]; sb += Pix[s + bb]; cnt++;
                    }
                }
                canvas[d]     = lb[(int)(sb / cnt)];
                canvas[d + 1] = lg[(int)(sg / cnt)];
                canvas[d + 2] = lr[(int)(sr / cnt)];
            }
        }
    }

    // Single tile, own stretch. Returns stride-padded BGR.
    public byte[] Render(int[] bands, int stride)
    {
        var h = NewHist(Bands);
        AddHist(h);
        var luts = MakeLuts(h);
        var outp = new byte[(long)stride * Height];
        Paste(outp, stride, Width, Height, 0, 0, Width, Height, bands, luts);
        return outp;
    }
}
'@
    }

    function Get-Stride([int]$w) { [int]([math]::Floor(($w * 3 + 3) / 4) * 4) }

    function Save-Buffer([byte[]]$buf, [int]$w, [int]$h, [int]$stride, [string]$file) {
        $bmp = New-Object System.Drawing.Bitmap($w, $h, [System.Drawing.Imaging.PixelFormat]::Format24bppRgb)
        try {
            $rect = New-Object System.Drawing.Rectangle(0, 0, $w, $h)
            $data = $bmp.LockBits($rect, [System.Drawing.Imaging.ImageLockMode]::WriteOnly, $bmp.PixelFormat)
            if ($data.Stride -eq $stride) {
                [System.Runtime.InteropServices.Marshal]::Copy($buf, 0, $data.Scan0, $buf.Length)
            } else {
                $base = $data.Scan0.ToInt64()
                for ($y = 0; $y -lt $h; $y++) {
                    [System.Runtime.InteropServices.Marshal]::Copy($buf, $y * $stride, [IntPtr]($base + [long]$y * $data.Stride), $w * 3)
                }
            }
            $bmp.UnlockBits($data)
            if ($Png) {
                $bmp.Save($file, [System.Drawing.Imaging.ImageFormat]::Png)
            } else {
                $codec = [System.Drawing.Imaging.ImageCodecInfo]::GetImageEncoders() | Where-Object MimeType -eq 'image/jpeg'
                $ep = New-Object System.Drawing.Imaging.EncoderParameters(1)
                $ep.Param[0] = New-Object System.Drawing.Imaging.EncoderParameter([System.Drawing.Imaging.Encoder]::Quality, [long]$Quality)
                $bmp.Save($file, $codec, $ep)
            }
        } finally { $bmp.Dispose() }
    }

    function Find-Tfw([string]$tif) {
        @('.tfw', '.tifw') | ForEach-Object { [IO.Path]::ChangeExtension($tif, $_) } |
            Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
    }

    function Read-Tfw([string]$p) {
        $v = (Get-Content -LiteralPath $p -Raw) -split '\s+' | Where-Object { $_ -ne '' } |
            Select-Object -First 6 | ForEach-Object { [double]::Parse($_, $Inv) }
        , @($v)
    }

    function Load-Tile([string]$tif) {
        try { return [RgbnTiff11]::Load($tif) } catch {
            $ex = $_.Exception; if ($ex.InnerException) { $ex = $ex.InnerException }
            Write-Warning "  skip $([IO.Path]::GetFileName($tif)): $($ex.Message)"
            return $null
        }
    }

    function Write-Bundle([string[]]$files, [string]$zp) {
        Compress-Archive -LiteralPath $files -DestinationPath $zp -CompressionLevel NoCompression -Force
        Write-Host "  zipped $([IO.Path]::GetFileName($zp))"
    }

    $OutDir = (New-Item -ItemType Directory -Force -Path $OutDir).FullName
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ("rgbn_" + [guid]::NewGuid().ToString('N'))
    $tifs = New-Object System.Collections.Generic.List[string]
    Write-Host "RGBN-Render v$ScriptVersion" -ForegroundColor Cyan
}

process {
    foreach ($p in $Path) {
        $item = Get-Item -LiteralPath $p
        $zips = @(); $loose = @()
        if ($item.PSIsContainer) {
            $zips  = Get-ChildItem -LiteralPath $item.FullName -Recurse -File -Filter *.zip
            $loose = Get-ChildItem -LiteralPath $item.FullName -Recurse -File | Where-Object Extension -in '.tif', '.tiff'
        } elseif ($item.Extension -eq '.zip') { $zips = @($item) }
        elseif ($item.Extension -in '.tif', '.tiff') { $loose = @($item) }
        else { Write-Warning "Ignoring $p"; continue }

        foreach ($z in $zips) {
            $dest = Join-Path $tmp $z.BaseName
            Expand-Archive -LiteralPath $z.FullName -DestinationPath $dest -Force
            Get-ChildItem -LiteralPath $dest -Recurse -File | Where-Object Extension -in '.tif', '.tiff' |
                ForEach-Object { $tifs.Add($_.FullName) }
        }
        $loose | ForEach-Object { $tifs.Add($_.FullName) }
    }
}

end {
    try {
        if ($tifs.Count -eq 0) { throw "No TIFFs found." }
        $ext  = if ($Png) { '.png' } else { '.jpg' }
        $wext = if ($Png) { '.pgw' } else { '.jgw' }
        $jobs = @(@{ Label = 'TrueColor'; Bands = [int[]](0, 1, 2) })
        if (-not $NoCIR) { $jobs += @{ Label = 'ColorInfrared'; Bands = [int[]](3, 0, 1) } }

        # ================= MOSAIC MODE =================
        if ($Mosaic) {
            Write-Host "Mosaic '$Mosaic' from $($tifs.Count) tile(s)"
            $hist = [RgbnTiff11]::NewHist(4)
            $tiles = New-Object System.Collections.Generic.List[object]
            $A0 = $null; $E0 = $null; $minBands = 99

            # Pass 1: georef + shared histogram
            foreach ($tif in $tifs) {
                $name = [IO.Path]::GetFileName($tif)
                $tfw = Find-Tfw $tif
                if (-not $tfw) { Write-Warning "  skip ${name}: no .tfw (needed for placement)"; continue }
                $v = Read-Tfw $tfw
                if ($v.Count -lt 6) { Write-Warning "  skip ${name}: bad .tfw"; continue }
                if ($v[1] -ne 0 -or $v[2] -ne 0) { Write-Warning "  skip ${name}: rotated world file not supported"; continue }
                if ($null -eq $A0) { $A0 = $v[0]; $E0 = $v[3] }
                elseif ([math]::Abs($v[0] - $A0) -gt 1e-6 * [math]::Abs($A0) -or [math]::Abs($v[3] - $E0) -gt 1e-6 * [math]::Abs($E0)) {
                    Write-Warning "  skip ${name}: pixel size $($v[0]) differs from $A0"; continue
                }
                $t = Load-Tile $tif
                if (-not $t) { continue }
                $t.AddHist($hist)
                $minBands = [math]::Min($minBands, $t.Bands)
                $tiles.Add([pscustomobject]@{ Path = $tif; C = $v[4]; F = $v[5]; W = $t.Width; H = $t.Height })
                $t = $null; [GC]::Collect()
                Write-Host "  scanned $name"
            }
            if ($tiles.Count -eq 0) { throw "No usable tiles for mosaic." }
            $luts = [RgbnTiff11]::MakeLuts($hist)

            # Layout (C,F = center of upper-left pixel)
            $minC = ($tiles | Measure-Object C -Minimum).Minimum
            $maxF = ($tiles | Measure-Object F -Maximum).Maximum
            $W = 0; $H = 0; $area = [double]0
            foreach ($tl in $tiles) {
                $col = [math]::Round(($tl.C - $minC) / $A0)
                $row = [math]::Round(($tl.F - $maxF) / $E0)
                $x0 = [int][math]::Round($col * $Scale); $y0 = [int][math]::Round($row * $Scale)
                $sw = [math]::Max(1, [int][math]::Round($tl.W * $Scale)); $sh = [math]::Max(1, [int][math]::Round($tl.H * $Scale))
                $tl | Add-Member X0 $x0; $tl | Add-Member Y0 $y0; $tl | Add-Member SW $sw; $tl | Add-Member SH $sh
                $W = [math]::Max($W, $x0 + $sw); $H = [math]::Max($H, $y0 + $sh)
                $area += [double]$sw * $sh
            }
            $stride = Get-Stride $W
            $bytes = [long]$stride * $H
            Write-Host ("  mosaic {0} x {1} px from {2} tiles (~{3:N2} GB RAM per image)" -f $W, $H, $tiles.Count, ($bytes / 1e9))
            $cover = $area / ([double]$W * $H)
            if ($cover -lt 0.5) { Write-Warning ("  tiles cover only {0:P0} of the mosaic - they aren't adjacent; gaps will be black" -f $cover) }

            $limit = 1900000000L
            if ($bytes -gt $limit) {
                $s = [math]::Floor([math]::Sqrt($limit / [double]$bytes) * $Scale * 1000) / 1000
                throw "Mosaic too large for one in-memory image (.NET 2 GB limit). Re-run with -Scale $s or lower."
            }
            if (-not $Png -and [math]::Max($W, $H) -gt 65500) {
                $s = [math]::Floor(65500 / [double][math]::Max($W, $H) * $Scale * 1000) / 1000
                throw "Mosaic too large for JPEG (65,500 px max). Re-run with -Scale $s or lower, or use -Png."
            }

            $A1 = $A0 / $Scale; $E1 = $E0 / $Scale
            $C1 = $minC - $A0 / 2 + $A1 / 2
            $F1 = $maxF - $E0 / 2 + $E1 / 2
            $tfwText = (@($A1, 0, 0, $E1, $C1, $F1) | ForEach-Object { ([double]$_).ToString('F10', $Inv) }) -join "`r`n"

            $written = @()
            foreach ($j in $jobs) {
                if ($j.Label -eq 'ColorInfrared' -and $minBands -lt 4) { continue }
                $canvas = New-Object byte[] ([int]$bytes)
                foreach ($tl in $tiles) {
                    $t = Load-Tile $tl.Path
                    if (-not $t) { continue }
                    $t.Paste($canvas, $stride, $W, $H, $tl.X0, $tl.Y0, $tl.SW, $tl.SH, $j.Bands, $luts)
                    $t = $null; [GC]::Collect()
                }
                $out = Join-Path $OutDir "$Mosaic`_$($j.Label)$ext"
                Save-Buffer $canvas $W $H $stride $out
                $canvas = $null; [GC]::Collect()
                $wf = [IO.Path]::ChangeExtension($out, $wext)
                [IO.File]::WriteAllText($wf, $tfwText + "`r`n")
                $written += $out, $wf
                Write-Host "  wrote $([IO.Path]::GetFileName($out))"
            }
            if ($Zip -and $written) { Write-Bundle $written (Join-Path $OutDir "$Mosaic`_Renders.zip") }
            Write-Host "Done -> $OutDir" -ForegroundColor Green
            return
        }

        # ================= PER-TILE MODE =================
        $i = 0
        foreach ($tif in $tifs) {
            $i++
            $name = [IO.Path]::GetFileNameWithoutExtension($tif)
            $stem = $name -replace '_RGBN$', ''
            Write-Host "[$i/$($tifs.Count)] $name"
            $sw = [Diagnostics.Stopwatch]::StartNew()
            $t = Load-Tile $tif
            if (-not $t) { continue }
            $tfw = Find-Tfw $tif
            $stride = Get-Stride $t.Width

            $written = @()
            foreach ($j in $jobs) {
                if ($j.Label -eq 'ColorInfrared' -and $t.Bands -lt 4) { continue }
                $out = Join-Path $OutDir "$stem`_$($j.Label)$ext"
                $buf = $t.Render($j.Bands, $stride)
                Save-Buffer $buf $t.Width $t.Height $stride $out
                $buf = $null
                $written += $out
                if ($tfw) { $wf = [IO.Path]::ChangeExtension($out, $wext); Copy-Item -LiteralPath $tfw $wf -Force; $written += $wf }
                Write-Host "  wrote $([IO.Path]::GetFileName($out))"
            }
            if ($Zip -and $written) { Write-Bundle $written (Join-Path $OutDir "$stem`_Renders.zip") }
            $t = $null; [GC]::Collect()
            Write-Host ("  {0:N1}s" -f $sw.Elapsed.TotalSeconds) -ForegroundColor DarkGray
        }
        Write-Host "Done -> $OutDir" -ForegroundColor Green
    } finally {
        if (Test-Path $tmp) { Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue }
    }
}
