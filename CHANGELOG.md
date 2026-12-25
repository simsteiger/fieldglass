# Changelog

All notable changes to Fieldglass are documented in this file.

## [1.4.0] — Unified Scientific Tables, Spatial Compartments, Multi-Color Spot Overlaps, PSF Visualizer & Global Shortcuts

### Unified Sortable Tables, Custom Summarizations & Spatial Compartments
- **Unified Sortable Tables (`ScientificDataTable`) & Custom Summarizations (`SummaryTableEngine`)**: Standardized ROIs, Masks, Spots, PSF, Spatial Companion, Analysis Studio, and Export › Measurements onto one virtualized sortable table with zero hover re-sorting, `↑`/`↓`/`Return` keyboard navigation, right-edge horizontal scroll indicators, and off-main-thread 100k+ spot filtering, sorting, and overlap clustering. Added a shared inline **Summarize** bar (`N`, `Mean`, `SD`, `SEM`, `Median`, `IQR`, `P10`, `P90`, `Min`, `Max`, `Sum`, `CV%`), saved custom presets, deduplicated ROI geometry summarization, per-channel ROI and mask spot counts, and TSV / Markdown / CSV export.
- **Spatial Compartment Analysis & Multi-Layer Measurement Export (`⌥⌘K` / `⌘E`)**: Open **Analyze › Spatial Compartments… (`⌥⌘K`)** or directly from Spots and Masks headers to combine chosen spot layers, mask layers, and ROIs across 1- or 2-mask spatial rules (`Inside Mask A`, `Outside A`, `Cytoplasm A − B`, `Overlap A ∩ B`, `Rim / Periphery`, `Interior / Core`), filter and highlight compartments live in Spots and on the canvas, and export `compartment_cells.csv`, `compartment_spots.csv`, `spot_overlap_clusters.csv`, `custom_summary.csv`, and `custom_summary.md` with single-pass cached BFS and lossless 32-bit mask export.
- **50-Step Global Undo/Redo (`⌘Z` / `⇧⌘Z`), `.fgproject` v4 & Floating-Window Shortcuts**: Extended Undo/Redo across ROIs, mask curation/layers, spot layers, thresholds, channel windows/gamma, partner alignment, BigWarp sync, and clear actions without text-field focus lockups. Upgraded `.fgproject` packages to schema v4 (preserving excluded mask cells, 32-bit label masks by UUID, shared summary/compartment configs, and spot filters/radii), added Save/Discard close guards and cache cleanup for unsaved cropouts (`⇧⌘N`), and routed canvas, channel, zoom, display, and hyperstack shortcuts cleanly across floating workbench windows (with `.shortcuts` key isolation and scope filters in `?`).

### Spots, Multi-Color Overlaps, PSF Visualizer & Calibrated Fiji RS-FISH
- **Smart 2-Color / 3-Color / N-Color Spot Overlap Finder (`SpotOverlapClusterEngine`, `⌥⌘O`)**: Replaced pairwise-only overlap lookup with O(N) spatial-hash multi-color clustering (`Any ≥2 Colors`, `3-Color+`, `2-Color`), clickable combination chips with Poisson CSR enrichment ratios, a pinned **Selected Spot's Cluster** banner, `8×` multi-channel cluster loupe, and 1-click **Highlight on Canvas**.
- **PSF & Spot Size Visualizer (`Spots › PSF & Overlap › PSF Size`, `⌥⌘O`) & Inline `Evaluate PSF`**: Fits a subpixel rotated 2D elliptical Gaussian (`SpotPSFAnalyzer`, damped Levenberg–Marquardt) directly to the displayed 16-bit plane around detected spots, reporting `FWHM Major × Minor`, `FWHM X / Y`, `σ`, ellipticity, amplitude, background, `R²`, local annular SNR, and integrated flux. Includes a toggleable FWHM ellipse overlay on the `8× PSF Loupe`, interactive `X / Y` and `Radial` `I(r)` curves, per-channel FWHM distribution with cross-channel comparison at the selected spot, ensemble mean PSF, and a 1-click **Evaluate PSF** toggle directly inside the Spots table (`⇧⌘O`).
- **ROI-Scoped Calibrated & Interactive Fiji RS-FISH (`⇧⌘O`)**: Crops the active displayed plane to the selected ROI/crop scope with exact coordinate round-tripping and polygon masking, passes channel MAD/SNR-calibrated DoG thresholds and 16-bit min/max, adds **Interactive Sliders** mode, protects CSV auto-import against Java 4 KB partial flushes with 2-poll size/mtime stability verification, automatically unhides hidden spot channels on import, and diagnoses empty filtered states with 1-click fixes.
- **`chroma-suite v2` `_detect/` Auto-Discovery**: Automatically detects sibling or ancestor `_detect/` outputs (`_spots.csv`, `_puncta.csv`, `_labels_*.tif` compartments and dense regions) natively with zero Python dependency.

### Masks Redesign, Dataset Saving & Image Info
- **Redesigned Masks Manager (`⇧⌘M`) & Cellpose 4.3 Support**: Streamlined multi-layer mask workspace with 32-bit (`>65,535` objects) lossless TIFF preservation, non-destructive `Flag` / `Hide` / `Restore` / `Bake Clean Layer` object curation, confirmed permanent `Erase`, filtered `Copy TSV` / `CSV…` export, and Cellpose v4 / 4.3 (`cpsam`, `cpsam_v2`, `cpdino`) plus v3 (`cyto3`, `nuclei`, `cyto2`, custom checkpoint) execution (`⌥⌘C`). Fixed mask layer synchronization to prevent raw-pixel clobbering and duplicate phantom layers.
- **Save Image / Dataset… (`⌘S`) & Cropout Windows (`⇧⌘N`)**: Added first-class dataset saving for full images, unsaved cropouts, ROIs, and cells in three formats that re-open cleanly in Fieldglass and Fiji: lossless 16-bit multi-channel ImageJ TIFF (`.tif`) with optional companion masks, ROIs, spots, and display recipe; self-contained `.fgproject` package; or split per-channel 16-bit TIFFs folder. Hardened cropout window staging (`⇧⌘N`) to preserve active layers, colors, display state, and translated annotations.
- **Image Info (`I`)**: Replaced `"DIPS Provenance"` with a universal **Image Info** popover available on every opened image, displaying the full file path, **Copy Path**, **Show in Finder**, dimensions, calibration, hyperstack layout, masks, and optional DIPS processing metadata.

### Unified Python Suite & DIPS Studio Integration
- **Solver-Accurate `~/.fieldglass/env` Update Checks**: Replaced raw PyPI version polling with dry-run solver checks (`uv pip install --upgrade --dry-run` / `pip install --upgrade --dry-run --report -`), honoring the environment's Python version and PEP 440 dependency bounds so incompatible releases are never flagged as phantom updates. Added `git+https://` DIPS installation (including a `RippeLab/dips` GitHub preset) and clean process-tree cancellation.
- **Bidirectional DIPS Studio Handoff & Border Trimming**: Added `dipsstudio://` deep-link handoff from **DIPS › Open Dataset in DIPS Studio…** paired with `fieldglass://` return links, plus Z-stack-safe interactive Black Stitch Border trimming (`Analyze › Black Stitch Borders`, sampling evenly spaced Z-planes so dark edges on one slice never clip tissue on other focal planes) and CLI-probed `--crop-black-borders` support in the DIPS Stitch runner.

### Core Scientific Accuracy & Fiji Interop Hardening
- **Quantitative Analysis Fixes**: Updated `ColocalizationEngine` to Costes (2004) thresholded Manders `tM1`/`tM2`, exact Costes L-region regression search (with Otsu fallback on uncorrelated/constant planes), Welford centered `r_thr`, and constant-plane safe Li's ICQ; fixed `ThresholdEngine` Triangle signed perpendicular distance; fixed `ROIMeasurementEngine` anisotropic XY perimeter, 1D Line/Point area exclusion, and centered StdDev; guarded `TimeSeriesAnalyzer` dark frame-0 `F/F₀`; enabled live Metal GPU ROI threshold masking (`texture(29)`) for Oval and Polygon ROIs; added Euclidean diagonal distances to calibrated line-profile CSV exports; applied physical Z/XY anisotropy in 3D Orthogonal Z-View; and fixed `.ims` X/Y chunk slicing and TIFF axes handling in Cellpose and Spotiflow runners.
- **Fiji Bridge & BigWarp Hardening**: Added bit-depth-aware contrast scaling for 8-, 16-, 32-bit float, and 24-bit RGB images without RGB LUT aborts, preserved Merge Channels LUTs, expanded Fiji discovery across `/Applications/Fiji.app`, `/Applications/Fiji/Fiji.app`, and `~/Applications/Fiji.app`, fixed `Send_to_Fieldglass.ijm` uppercase `.TIF` handling and cache directory creation, and added Bio-Formats opening plus `apply` support in Fiji BigWarp macros.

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
