# Changelog

All notable changes to Fieldglass are documented in this file.

## [1.3.1] — Workspace Modes, Folder Scrubber, Multi-Layer Masks & Spots, Unified Python Suite

### Workspace Modes & Folder Navigation
- **Simple & Advanced Workspace Modes (`⌥⌘E`)**: Switch between a minimal multichannel evaluation darkroom and the full analysis workstation. Added `Auto (Smart)`, `Always Simple`, and `Always Advanced` defaults in Preferences (`⌘,`).
- **Folder Image Scrubber (`◀ N / M ▶`)**: Step through sibling images or multi-file drag-and-drop queues with `⌥←` / `⌥→` (or plain `←` / `→` in Simple mode), a searchable jump popover, and Contrast Lock (`⌘K`) across FOVs.
- **Compact Channel Cards (`⌥⌘L`) & Undo/Redo (`⌘Z` / `⇧⌘Z`)**: Toggle compact/detailed sidebar cards for high-plex stacks and undo/redo ROI edits and display changes.
- **Settings (`⌘,`) & Shortcuts Reference (`?` / `⌘/`)**: Tabbed Preferences window and searchable Keyboard Shortcuts & Gestures overlay.

### Multi-Layer Masks, Spots & Unified Python Suite
- **Masks & Cellpose/SAM Manager (`⇧⌘M`)**: Manage segmentation layers from DIPS, CellposeSAM (`cpsam`), Cellpose v3 (`cyto3`, `nuclei`), GPU Threshold, and imported `*_mask.tif` files, with per-object multi-channel stats (TSV/CSV) and Apple Silicon MPS / CUDA execution (`⌥⌘C`). User-created masks are written to `_fieldglass_masks/` to keep pipeline `_masks/` directories untouched.
- **Spots & RS-FISH Manager (`⇧⌘O`)**: Multi-layer spot management with native ~50 ms 2D DoG + Radial Symmetry spot calling on 16-bit planes (full image or ROI), RS-FISH CSV export, and universal CSV import (Spotiflow, RS-FISH, TrackMate, Big-FISH `axis-0,axis-1`, AirLocalize).
- **Unified `~/.fieldglass/env` Python Suite**: Managed virtual environment (shared with DIPSStudio) installed and updated from Preferences (`⌘,` → **Python & GPU**) for PyTorch MPS, CellposeSAM, Spotiflow, `tifffile`, and `h5py`.
- **Self-Contained `.fgproject` Packages (`⌃⌘S` / `⌃⌘O`)**: Saves `.fgproject` directory packages (`com.apple.package`) with `project.json`, optional embedded calibrated 16-bit TIFFs (`images/`), `rois.zip`, `masks/`, and `spots/`, while remaining backward-compatible with legacy single-file `.fgproject` JSON sessions.
- **Shortcut Reorganization**: Moved `.fgproject` Save/Open to `⌃⌘S` / `⌃⌘O` (freeing `⌥⌘S` for Stitch Graph and `⌥⌘O` for Spotiflow & PSF Investigator) and moved Measure ROIs to `⌥⌘M` (freeing `⇧⌘M` for Masks & Cellpose/SAM Manager).

### Analysis, Curation, Stitch Border Trim & Fiji Polish
- **Analysis Studio (`⇧⌘T`)**: Added live debounced particle counting, editable 16-bit threshold bounds, max-area and border-exclusion filters, sortable object tables, Save Mask `.tif…`, manual or Costes thresholds, channel swap, interactive hover Cytofluorogram with colorbar and `A+B+` overlap stats, and PNG plot export.
- **Mask Cell & ROI Curation**: Flag, non-destructively hide/exclude, or erase individual mask cells and ROIs with `Active | Flagged | Hidden` filters, `Hide Flagged`, `Clean Layer`, and `.fgproject` persistence.
- **Exact Cell Contours & Independent Region Windows (`⇧⌘N`)**: Promoting mask cells to ROIs traces exact Moore-neighbor boundaries (preserving concave shapes) instead of oval or convex-hull approximations. Any ROI, crop box, or cell opens in an independent window (`⇧⌘N`) with cropped 16-bit channels, masks, ROIs, and spots.
- **Black Stitch Border Remover**: Finds the largest zero-free interior rectangle outside boundary-connected black stitch wedges (ignoring interior dead pixels) in Tools, Export Studio, and the DIPS Stitch runner (`--crop-black-borders`).
- **CellposeSAM Intensity Scaling**: Added `Linear`, `Log (log1p)`, and `Display (B/W/γ)` scaling (auto-Log for the `Foci / Small` preset) plus peak cell-probability diagnostics on 0-object runs.
- **Background-Window Zoom & Quiet Fiji Interop**: Trackpad pinch, smart-zoom, and Option+scroll zoom work smoothly on background windows under the cursor; single-channel crops open in Fiji grayscale/color mode rather than composite; removed the noisy startup log window from the Fiji bridge; refined the app icon and version-independent HDF5 bundling.

## [1.3.0] — Multimodal Microscopy, Large-Stitch Scale & Native Fiji Companion

### Performance & Scale Engine
- **Instant Smart Brightness (`0.000 ms`)**: Precomputed O(1) Smart fluorescence window inside the single-pass 4-lane parallel 16-bit histogram calculation (`HistogramMath`), eliminating the 2.9 s pause on `16,384 × 16,384 × 4 ch` (2.05 GB) stitches and speeding full load by 2.3×.
- **12-Channel Multiplex Metal Compositor**: Expanded Metal fragment shader, uniforms, and textures from 6 to 12 primary + 12 partner channels (24 channels total) with a sidebar channel search filter.
- **Automatic `>16,384 px` Calibrated GPU Overviews**: Giant flat BigTIFF stitches (e.g., `20,480 × 20,480 × 4 ch`, 3.20 GB) and pyramidal OME-TIFFs automatically select a native pyramid level or parallel block-mean overview (`≤ 16,384 px`) while preserving calibrated `µm/px` and displaying an `Overview N×` badge.

### Native Fiji / ImageJ Interoperability
- **Native ImageJ `.roi` & `RoiSet.zip` Codec**: Pure-Swift reader/writer for ImageJ binary `.roi` (`Iout` v227) and `RoiSet.zip` archives (Rect, Oval, Polygon, Freehand, Line, Polyline, Point/Multi-Point, STORE + DEFLATE).
- **Native Fiji `.lut` Metal GPU Atlas (`texture(27)`)**: Discovers `/Applications/Fiji.app/luts/*.lut` and user `.lut` files (768-byte binary, 800-byte NIH, and ASCII) and renders them on Metal for primary and partner channels with headless export parity.
- **Bidirectional Fiji Companion & Live Round-Trip Watcher**:
  - Automatic `RoiSet.zip` forwarding into Fiji's ROI Manager on `Open Active Stack in Fiji (⇧⌘F)`.
  - Send Cropped ROI (16-bit Lossless) to Fiji from the canvas crop ribbon or `File › Fiji Companion`.
  - Refine Registration in Fiji BigWarp pre-loading Primary, Partner, and `bigwarp_landmarks.csv` with live landmark auto-reload.
  - Opt-in Fieldglass Bridge plugin installer for Fiji (`AutoRun/Fieldglass_Bridge.ijm` + `Plugins › Fieldglass › Send to Fieldglass`).
  - Live `DispatchSourceFileSystemObject` round-trip banner (`Updated in Fiji · [Wipe] [Residual] [Reload]`).

### Direct Explorative Analysis (`Analyze` Menu)
- **Multi-ROI Manager (`⇧⌘R`) & Multi-Channel Measure (`⌥⌘M`)**: Interactive drawing tools (`Rect`, `Oval`, `Polygon`, `Line`, `Multi-Point`), `T` shortcut to promote selections, raw 16-bit multi-channel quantification (`Area µm²`, `Perimeter`, `Mean`, `StdDev`, `Median`, `Min`, `Max`, `IntDen`, `RawIntDen`), `Copy TSV`, and `Export CSV`.
- **Analysis Studio (`⇧⌘T`)**:
  - **Live GPU Interactive Thresholding**: Zero-copy Metal fragment overlay (`Red Fill`, `Over/Under`, `Cyan Outline`) with 5 ImageJ auto-threshold algorithms (Otsu, Triangle, Yen, Li, Moments) and 8-connected particle counting + ROI extraction.
  - **2D Colocalization & Cytofluorogram**: Pearson's $r$, $r_{>thr}$, Manders' $M_1 / M_2$, Li's ICQ, Costes auto-threshold, and `128×128` log-scaled cytofluorogram across any two primary or cross-modality partner channels.
- **9×9 Raw `uint16` Pixel Matrix Inspector** and **5-Mode Z-Projection** (`Max (MIP)`, `Mean`, `Sum`, `StdDev`, `Depth Color`).

### Universal Formats, Spatial Companion & Multi-Window Sync
- **Mainstream & Scientific Formats**: Native ImageIO support for `.png` (preserving 16-bit scientific grayscale), `.jpg`, `.jpeg`, `.webp`, `.heic`, `.bmp`, `.jp2`; pure-Swift NumPy `.npy` and NRRD `.nrrd` (raw + gzip) readers; pure-Swift OME-Zarr / NGFF v0.4 multiscale reader; Bio-Formats import cache for `.czi`, `.nd2`, `.lif`, `.lsm`.
- **Multimodal Workspace Sessions (`.fgproject`)**: Save and restore primary/partner files, display recipes, custom LUTs, ROIs, BigWarp landmarks, and GPU registration nudge.
- **Multi-Window & Synchronize All Windows (`⇧⌘Y`)**: Open multiple independent darkroom windows (`⌘N`) with synchronized pan, zoom, and Z-slice locking.
- **Cross-Modality Spatial Companion (`.fgspatial`)**: Independent 12-channel partner uniforms, 60 fps GPU registration nudge, 12-color palette, Cross-Modality Split Grid (`All | Primary | Confocal`), GPU-instanced transcript point cloud (`FGPTS001`), dual-mask disagreement, registration error heatmap, and click-any-cell inspection.

## [1.2.0] — Native Resizable Subwindows, 3D Z-View, Export Studio & Process QC
- Native resizable `NSWindow` workbench subwindows (Spotiflow Investigator, 3D Orthogonal Z-View, Export & Crop Studio, Process QC, Stitch Inspector, IMS Tile Grid).
- Physical 2D quadratic FFC dome fit and 3×3 affine CA vector auditing.
- 110k+ Spotiflow spatial-hashed canvas overlay, per-channel probability sliders, and dual 8× PSF loupe.
- Two-phase async SMB/NAS loading with remote-safe Quick Look thumbnails.
