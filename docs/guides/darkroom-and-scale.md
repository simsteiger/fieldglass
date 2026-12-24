# Darkroom & Large-Stitch Scale Engine

Fieldglass renders raw 16-bit fluorescence planes directly as `MTLPixelFormat.r16Uint` textures on Apple Silicon — never down-quantizing to 8-bit before windowing, gamma, or LUT evaluation.

## 12 + 12 Channel Multiplex Metal Pipeline

The Metal fragment compositor supports **12 simultaneous primary channels (`texture(0..11)`)** and **12 independent partner channels (`texture(13..24)`)**, alongside:

- `texture(12)` & `texture(25)`: 32-bit `r32Uint` segmentation label masks (supporting millions of cell IDs without `UInt16` wraparound).
- `texture(26)`: `r32Float` spatially resolved registration-error heatmap (µm).
- `texture(27)`: `256 × 24` RGBA8 custom Fiji `.lut` atlas (rows `0..11` primary, `12..23` partner).
- `buffer(5)`: `ThresholdOverlayUniform` for zero-copy live GPU interactive thresholding.

When more than 6 channels are loaded, the sidebar automatically shows a live **channel search filter** so multiplex panels (e.g., 8–12 channel cyclic IF / CODEX / COMET / Xenium + Confocal) stay fast to navigate.

![8-channel multiplex NumPy stack rendered simultaneously on Metal GPU with sidebar channel filter and Fiji LUT picker](../assets/multiplex-8ch-metal.png)

---

## Handling Giant `>16,384 px` Stitches Automatically

Apple Silicon Metal enforces a hard hardware maximum of `16,384 × 16,384` per `MTLTexture`. Fieldglass handles larger acquisitions automatically without crashing or silently cropping:

1. **Pyramidal OME-TIFF & OME-Zarr**: Automatically reads the highest-resolution pyramid level fitting within `≤ 16,384 px`, scaling `physicalSizeXUm` and `physicalSizeYUm` proportionally.
2. **Flat Giant BigTIFF Stitches** (e.g. `20,480 × 20,480 × 4 ch`, 3.20 GB): Runs a multi-core anti-aliased integer **block-mean downsampler** (`2×`, `4×`, …) in parallel across CPU cores, updating calibration (`µm/px × factor`) and displaying an **`Overview 2×`** badge in the sidebar header.

See [Apple Silicon Benchmarks](../reference/benchmarks.md) for measured load, upload, and frame timings up to 3.2 GB.

---

## Instant Smart Brightness, Adaptive Histograms & HiLo Clip

- **Zero-Latency Smart Brightness (`0.000 ms`)**: During initial load, Fieldglass computes the exact 65,536-bin histogram using a 4-lane cache-friendly parallel reducer and precomputes the background-mode + noise-sigma Smart fluorescence window in one pass. Clicking **Smart** (++shift+a++ or per-channel) is an instant O(1) toggle that restores your previous `(B, W, γ)` on second click.
- **Dual Linear + Log + γ Histograms**: Displays an outlier-capped linear histogram with a subtle log ghost, live B→W gamma transfer curve, data-adaptive vs full 16-bit axis switch, and double-click numeric entry for exact `uint16` bounds.
- **3-State HiLo + 65535 Clip Overlay (++c++)**: Switches the GPU mipmap pyramid from mean-mip to peak-preserving **max-mip** so even a single saturated pixel (`65535`, Magenta), display white-clipped pixel (`≥ W`, Red-Orange), or crushed black pixel (`≤ B`, Blue) remains visible at Fit zoom.

![3-state HiLo Clip overlay and Fiji-style dual linear+log+gamma histograms](../assets/clip-hilo-histograms.png)

---

## Pixel-Perfect Zoom & 5-Mode Z-Projections

- **Mipmapped Zoom-Out (`< 85%`)**: Compute-generated mipmaps eliminate aliasing shimmer on dense nuclei or puncta.
- **Integer-Snapped Zoom-In (`≥ 100%` to `3200%`)**: Nearest-texel sampling paired with an optional 1-device-px **Pixel Grid** (`≥ 800%`) preserves raw PSF shape honestly.
- **5-Mode Z-Projection (`HyperstackBar` & `Analyze › Z-Projection Mode`)**: Project any `.ims` or multi-Z TIFF stack using **Max (MIP)**, **Mean**, **Sum**, **StdDev**, or **Depth Color** (color-coding the axial Z slice of maximum intensity).

---

## Multi-Window Darkroom & Synchronize Windows

Open multiple independent darkroom windows with **++cmd+n++** (e.g., comparing Control vs Treated conditions side-by-side) and toggle **Window › Synchronize All Windows (++shift+cmd+y++)** to lock pan, zoom, and Z-slice across every open Fieldglass window at 60 fps.
