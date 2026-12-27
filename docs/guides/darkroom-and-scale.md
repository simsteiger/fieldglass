# Darkroom & Large-Stitch Scale Engine

Fieldglass uploads raw 16-bit fluorescence planes directly as `MTLPixelFormat.r16Uint` textures on Apple Silicon without down-quantizing to 8-bit before windowing, gamma, or LUT evaluation.

## Simple & Advanced Workspace Modes (++opt+cmd+e++)

Fieldglass provides two workspace densities so routine image screening stays uncluttered while full quantitative tools remain one shortcut away:

- **Simple Mode**: Focused multichannel darkroom showing the canvas, channel contrast cards, folder scrubber, and core view controls. Plain ++left++ / ++right++ arrow keys step directly between images in the folder.
- **Advanced Mode**: Full workstation exposing Multi-ROI, Masks, Spots, Analysis Studio, Fiji Companion, Spatial Companion, and optional DIPS inspectors.
- **Auto (Smart) Preference (++cmd+comma++)**: In **Settings → General → Workspace Mode**, choose `Auto (Smart)`, `Always Simple`, or `Always Advanced`. Under `Auto (Smart)`, plain multichannel TIFFs and image folders open in Simple mode; datasets containing DIPS metadata, Spatial bundles, Masks, Spots, or ROIs open in Advanced mode. Press ++opt+cmd+e++ at any time to toggle modes manually.

---

## Folder Image Scrubber, Image Info & Cropout Windows

- **Folder Image Scrubber (`◀ N / M ▶`)**: When opening an image inside a folder or dropping multiple distinct image files onto Fieldglass, step through files with ++opt+left++ / ++opt+right++ (or plain ++left++ / ++right++ in Simple mode), or click the `◀ N / M ▶` pill to filter and jump by filename.
- **Contrast Lock (++cmd+k++)**: Lock your current channel display recipe (`B`, `W`, `γ`, LUTs, visibility) so every FOV renders on an identical intensity scale.
- **Image Info (++i++)**: Works on every opened image, displaying the full file path, **Copy Path**, **Show in Finder**, image dimensions, physical XY/Z calibration, hyperstack layout, loaded mask counts, and optional DIPS processing metadata.
- **Cropout Windows (++shift+cmd+n++) & Save Image / Dataset… (++cmd+s++)**: Open any active crop box, managed ROI, or mask cell in its own independent darkroom window (++shift+cmd+n++) with cropped 16-bit channels, translated ROIs/spots, cropped masks, and preserved display settings. Save any full image or cropout via **File › Save Image / Dataset… (++cmd+s++)**.
- **Black Stitch Borders**: Run **Analyze › Black Stitch Borders › Preview Black Border Trim** or **Trim Black Borders in New Window** to compute the largest zero-free interior rectangle outside boundary-connected black stitch edges. On Z-stacks, evenly spaced focal planes are sampled jointly so dark edges on one slice never clip signal on other Z-planes, while isolated interior dead pixels remain untouched.

---

## 12 + 12 Channel Multiplex Metal Pipeline

The Metal fragment compositor renders up to **12 primary channels (`texture(0..11)`)** and **12 independent partner channels (`texture(13..24)`)** simultaneously, alongside:

- `texture(12)` & `texture(25)`: 32-bit `r32Uint` segmentation label masks (supporting `> 65,535` cell IDs without `UInt16` wraparound).
- `texture(26)`: `r32Float` spatially resolved registration-error heatmap (µm).
- `texture(27)`: `256 × 24` RGBA8 custom Fiji `.lut` atlas (rows `0..11` primary, `12..23` partner).
- `texture(29)`: Rasterized ROI threshold mask clipping live GPU thresholding to exact **Oval** and **Polygon** ROI interiors.
- `buffer(5)`: `ThresholdOverlayUniform` for zero-copy live GPU thresholding.

Toggle **Compact / Detailed Channel Cards (++opt+cmd+l++)** to adapt sidebar density for high-plex stacks (or choose `Auto (Focus Active)`, `Always Detailed`, or `Always Compact` in **Settings (++cmd+comma++)**). When more than 6 channels are loaded, a live channel search filter appears automatically.

![8-channel multiplex stack rendered simultaneously on Metal GPU with sidebar channel filter, ROI selection, and 9x9 raw uint16 pixel matrix](../assets/multiplex-8ch-metal.png)

---

## Automatic `>16,384 px` Calibrated GPU Overviews

Apple Silicon Metal enforces a hardware texture limit of `16,384 × 16,384` per `MTLTexture`. Fieldglass handles larger acquisitions automatically:

1. **Pyramidal OME-TIFF & OME-Zarr**: Selects the highest-resolution pyramid level fitting within `≤ 16,384 px` and scales `physicalSizeXUm` and `physicalSizeYUm` proportionally.
2. **Flat Giant BigTIFF Stitches** (for example, `20,480 × 20,480 × 4 ch`, 3.20 GB): Runs a multi-core integer block-mean downsampler (`2×`, `4×`, …), scales pixel calibration (`µm/px × factor`), and shows an `Overview 2×` badge in the sidebar header.

See [Apple Silicon Benchmarks](../reference/benchmarks.md) for measured load, upload, and frame timings up to 3.2 GB.

---

## Instant Smart Brightness, Dual Histograms & HiLo Clip

- **Precomputed Smart Brightness (`0.000 ms`)**: During initial load, Fieldglass computes the exact 65,536-bin histogram using a 4-lane parallel reducer and derives the background-mode + noise-sigma Smart fluorescence window in the same pass. Pressing ++shift+a++ (or clicking **Smart** on a channel card) is an O(1) toggle that restores your previous `(B, W, γ)` on second click.
- **Dual Linear + Log + γ Histograms**: Displays an outlier-capped linear histogram with a subtle log ghost, live B→W gamma transfer curve, data-adaptive vs. full 16-bit axis toggle, and double-click numeric entry for exact `uint16` bounds.
- **3-State HiLo + 65535 Clip Overlay (++c++)**: Switches the GPU mipmap pyramid from mean-mip to peak-preserving **max-mip** so even a single saturated pixel (`65535`, Magenta), white-clipped pixel (`≥ W`, Red-Orange), or crushed black pixel (`≤ B`, Blue) stays visible at Fit zoom.

![3-state HiLo Clip overlay and Fiji-style dual linear+log+gamma histograms](../assets/clip-hilo-histograms.png)

---

## Pixel-Perfect Zoom, Z-Projections, Undo & Multi-Window Sync

- **Mipmapped Zoom-Out (`< 85%`)**: Compute-generated mipmaps suppress aliasing shimmer on dense nuclei and puncta. Enable **Peak-Preserving Max Mip** in **Settings (++cmd+comma++)** to keep diffraction-limited spots visible when zoomed out.
- **Integer-Snapped Zoom-In (`≥ 100%` to `3200%`)**: Nearest-texel sampling with an optional 1-device-px **Pixel Grid** (`≥ 800%`) preserves raw PSF geometry. Trackpad pinch, smart-zoom, and scroll zoom act directly on the canvas under the pointer, including background windows.
- **5-Mode Z-Projection (++p++)**: Project any `.ims` or multi-Z TIFF stack using **Max (MIP)**, **Mean**, **Sum**, **StdDev**, or **Depth Color**.
- **Undo / Redo (++cmd+z++ / ++shift+cmd+z++)**: Tracks 50 steps across ROIs, masks, spots, alignment, and display adjustments from both the main darkroom and floating tool windows.
- **Multi-Window & Synchronize All Windows (++cmd+n++ / ++shift+cmd+y++)**: Open independent darkroom windows side-by-side and lock pan, zoom, and Z-slice across all open windows.
