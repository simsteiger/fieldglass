# Changelog

All notable changes to **Fieldglass** are documented in this file.

## [1.3.0] — Multimodal Microscopy, Large-Stitch Scale & Native Fiji Companion

### Performance & Scale Engine
- **Instant Smart Brightness (`0.000 ms`)**: Precomputed O(1) Smart fluorescence window inside the single-pass 4-lane parallel 16-bit histogram calculation (`HistogramMath`), eliminating the 2.9 s pause on `16,384 × 16,384 × 4 ch` (2.05 GB) stitches and speeding full load by **2.3×**.
- **12-Channel Multiplex Metal Compositor**: Expanded Metal fragment shader, uniforms, and textures from 6 → **12 primary + 12 partner channels** (`24` independent channels total) with a sidebar channel search filter for multiplex panels.
- **Automatic `>16,384 px` Calibrated GPU Overviews**: Giant flat BigTIFF stitches (e.g., `20,480 × 20,480 × 4 ch`, 3.20 GB) and pyramidal OME-TIFFs automatically select a native pyramid level or parallel block-mean overview (`≤ 16,384 px`) while preserving calibrated `µm/px` and displaying an `Overview N×` badge.

### Native Fiji / ImageJ Interoperability Suite
- **Native ImageJ `.roi` & `RoiSet.zip` Codec**: Pure-Swift reader/writer for ImageJ binary `.roi` (`Iout` v227) and `RoiSet.zip` archives (Rect, Oval, Polygon, Freehand, Line, Polyline, Point/Multi-Point, STORE + DEFLATE).
- **Native Fiji `.lut` Metal GPU Atlas (`texture(27)`)**: Automatically discovers `/Applications/Fiji.app/luts/*.lut` and user `.lut` files (768-byte binary, 800-byte NIH, and ASCII) and renders them at 60+ fps on Metal for both primary and partner channels, plus headless/publication export parity.
- **Bidirectional Fiji Companion & Live Round-Trip Watcher**:
  - Automatic `RoiSet.zip` forwarding into Fiji's ROI Manager on `Open Active Stack in Fiji (⇧⌘F)`.
  - One-click **Send Cropped ROI (16-bit Lossless) to Fiji** from the canvas crop ribbon or `File › Fiji Companion`.
  - **Refine Registration in Fiji BigWarp…** pre-loading Primary, Partner, and `bigwarp_landmarks.csv` with live landmark auto-reload.
  - Opt-in **Install Fieldglass Bridge Plugin in Fiji** (`AutoRun/Fieldglass_Bridge.ijm` + `Plugins › Fieldglass › Send to Fieldglass`).
  - Live `DispatchSourceFileSystemObject` round-trip banner (`Updated in Fiji · [Wipe] [Residual] [Reload]`).

### Direct Explorative Analysis Built Native on Metal (`Analyze` Menu)
- **Multi-ROI Manager (`⇧⌘R`) & Multi-Channel Measure (`⇧⌘M`)**: Interactive drawing tools (`Rect`, `Oval`, `Polygon`, `Line`, `Multi-Point`), `T` shortcut to promote selections, raw 16-bit multi-channel quantification (`Area µm²`, `Perimeter`, `Mean`, `StdDev`, `Median`, `Min`, `Max`, `IntDen`, `RawIntDen`), `Copy TSV`, and `Export CSV`.
- **Analysis Studio (`⇧⌘T`)**:
  - **Live GPU Interactive Thresholding**: Zero-copy Metal fragment overlay (`Red Fill`, `Over/Under`, `Cyan Outline`) with all 5 ImageJ auto-threshold algorithms (**Otsu**, **Triangle**, **Yen**, **Li**, **Moments**) + 8-connected particle counter & ROI extraction.
  - **Real-Time 2D Colocalization & Cytofluorogram**: **Pearson's $r$**, **$r_{>thr}$**, **Manders' $M_1 / M_2$**, **Li's ICQ**, **Costes auto-threshold**, and `128×128` log-scaled cytofluorogram across any two primary or cross-modality partner channels (whole image or ROI).
- **9×9 Raw `uint16` Pixel Matrix Inspector**: Floating darkroom readout around the hovered pixel.
- **Expanded 5-Mode Z-Projection**: `Max (MIP)`, `Mean`, `Sum`, `StdDev`, and `Depth Color` in `HyperstackBar` and `Analyze › Z-Projection Mode`.

### Universal Formats, Spatial Companion & Multi-Window Sync
- **Mainstream & Scientific Formats**: Native ImageIO support for `.png` (preserving 16-bit scientific grayscale losslessly), `.jpg`, `.jpeg`, `.webp`, `.heic`, `.bmp`, `.jp2`; pure-Swift **NumPy `.npy`** and **NRRD `.nrrd`** (raw + gzip) readers; native pure-Swift **OME-Zarr / NGFF v0.4** multiscale reader; transparent **Bio-Formats import cache** for `.czi`, `.nd2`, `.lif`, `.lsm`.
- **Multimodal Workspace Sessions (`.fgproject`)**: Save and restore primary/partner files, display recipes, custom LUTs, ROIs, BigWarp landmarks, and GPU registration nudge.
- **Multi-Window & Synchronize All Windows (`⇧⌘Y`)**: Open multiple independent darkroom windows (`⌘N`) with synchronized pan, zoom, and Z-slice locking.
- **Cross-Modality Spatial Companion (`.fgspatial`)**: Independent 12-channel partner uniforms, 60 fps GPU registration nudge, 12-color collision-free palette, Cross-Modality Split Grid (`All | Primary | Confocal`), GPU-instanced transcript point cloud (`FGPTS001`), dual-mask disagreement, registration error heatmap, and sub-millisecond click-any-cell forensics.

## [1.2.0] — Native Resizable Subwindows, 3D Z-View, Export Studio & Process QC
- Native resizable `NSWindow` workbench subwindows (Spotiflow Investigator, 3D Orthogonal Z-View, Export & Crop Studio, Process QC, Stitch Inspector, IMS Tile Grid).
- Physical 2D quadratic FFC dome fit and 3×3 affine CA vector auditing.
- 110k+ Spotiflow spatial-hashed canvas overlay, per-channel probability sliders, and dual 8× PSF loupe.
- Two-phase async SMB/NAS loading with remote-safe Quick Look thumbnails.
