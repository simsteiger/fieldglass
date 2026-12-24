# Apple Silicon Performance Benchmarks

All measurements below were captured on an **Apple M1 Max MacBook Pro (10-core CPU, 64 GB unified memory, macOS 27.2)** using the Release `FieldglassCore` library and real Metal `r16Uint` GPU rendering into a `2880 × 1800` Retina framebuffer.

---

## Large Multichannel Stitch Stress Test (512 MB → 3.20 GB)

Synthetic calibrated 16-bit BigTIFF stitches (`0.212 µm/px`) spanning `4` to `8` fluorescence channels and `8,192 × 8,192` up to `20,480 × 20,480` pixels:

| Dataset | Uncompressed Size | Load + Exact 16-bit Hist | Smart Brightness Click | GPU Upload (`r16Uint`) | GPU Mip Pyramid | Fit Frame (`2880×1800`) | 100% Frame | Split Grid (`N+1` tiles) | Peak RSS |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| **`8,192 × 8,192 × 4 ch`** | 512 MB | **272.6 ms** | **0.000 ms** | 300.4 ms | 27.8 ms | **1.33 ms** (752 fps) | **1.22 ms** | **0.58 ms** (1,724 fps) | 1.08 GB |
| **`16,384 × 16,384 × 4 ch`** | 2.05 GB | **410.3 ms** | **0.000 ms** | 1,251.6 ms | 203.7 ms | **1.38 ms** (725 fps) | **1.76 ms** | **0.89 ms** (1,124 fps) | 4.16 GB |
| **`20,480 × 20,480 × 4 ch`** *(auto 2× overview)* | 3.20 GB | **771.6 ms** | **0.001 ms** | 486.2 ms | 57.2 ms | **1.39 ms** (719 fps) | **0.96 ms** | **0.48 ms** (2,083 fps) | 4.86 GB |
| **`8,192 × 8,192 × 8 ch`** *(all 8 ch live)* | 1.02 GB | **334.5 ms** | **0.000 ms** | 687.2 ms | 53.3 ms | **1.11 ms** (901 fps) | **1.07 ms** | **0.72 ms** (1,389 fps) | 2.11 GB |

---

## Before vs After v1.3.0 Scale Engine

| Bottleneck | v1.2.0 Baseline | v1.3.0 Scale Engine | Improvement |
|---|---|---|---|
| **Smart Brightness click (`16K × 16K × 4 ch`)** | 2,907 ms main-thread stall | **0.000 ms** (precomputed O(1) cache) | **> 1,000× faster** |
| **Load + 16-bit histogram (`16K × 16K × 4 ch`)** | 995 ms | **410.3 ms** (4-lane parallel histogram) | **2.4× faster** |
| **Giant `>16,384 px` stitch (`20K × 20K × 4 ch`)** | Hard-refused by Metal 16K texture cap | **Opens in 772 ms as calibrated `2×` overview** | **Unblocked @ > 700 fps** |
| **8–12 channel multiplex (`8K × 8K × 8 ch`)** | Channels 7–8 silently truncated | **All 12 primary + 12 partner channels on Metal** | **Zero truncation** |

---

## Real Imaris `.ims` & Spatial Omics Timings

- **266 MB Imaris `.ims` (3 ch × 31 Z slices)**: initial open `~0.60 s`, cached Z slice `~0.48 s`, full 31-slice parallel MIP `~0.48–1.0 s`.
- **2.23 GB 9-tile `.ims` Stage Mosaic (`3 × 3`)**: full pre-stitch stage-calibrated preview in **`0.9 s`** via HDF5 `ResolutionLevel 2`.
- **117,994 Spotiflow detections**: single-pass spatial hash index + per-channel colocalization in **`141 ms`**.
- **280,000+ Xenium transcripts (`FGPTS001`)**: zero-copy `mmap` load in **`< 5 ms`**, GPU-instanced rendering at **60 fps**.
