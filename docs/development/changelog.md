# Changelog

For the full version history, see [`CHANGELOG.md`](https://github.com/simsteiger/fieldglass/blob/main/CHANGELOG.md) in the repository root.

## v1.4.0 — Unified Scientific Tables, Spatial Compartments, Multi-Color Spot Overlaps, PSF Visualizer & Global Shortcuts

### Unified Tables, Custom Summarizations, Compartments & Global Shortcuts
- **Unified Sortable Tables & Custom Summarizations**: Standardized ROIs, Masks, Spots, PSF, Spatial Companion, Analysis Studio, and Export › Measurements onto one zero-hover-sort virtualized table with keyboard navigation (`↑`/`↓`/`Return`), horizontal scroll cues, off-main-thread 100k+ spot pipelines, and a shared inline **Summarize** bar (built-in and custom presets, deduplicated ROI geometry, per-channel ROI/mask spot counts, and TSV/Markdown/CSV export).
- **Spatial Compartment Analysis & Multi-Layer Export (`⌥⌘K` / `⌘E`)**: Reachable directly from **Analyze › Spatial Compartments…** and Spots/Masks headers to combine spot layers, mask layers, and ROIs across 1- or 2-mask spatial rules (`Inside Mask A`, `Outside A`, `Cytoplasm A − B`, `Overlap A ∩ B`, `Rim / Periphery`, `Interior / Core`), filter/highlight compartments in Spots, and export single-pass bundles with lossless 32-bit mask TIFFs.
- **50-Step Global Undo/Redo (`⌘Z` / `⇧⌘Z`), `.fgproject` v4 & Floating-Window Shortcuts**: Full Undo/Redo across ROIs, masks, spots, thresholds, alignment, and display adjustments; `.fgproject` v4 preserving excluded mask cells, 32-bit masks, summary/compartment configs, and spot filters; unsaved cropout close guards; full `dips-spatial` `mask_diff_summary.json` / `registration.json` alignment + inverse-nudge landmarks; `fieldglass://open` `diff`/`recipe`/`seams`/`panel` routing; and `_detect/` QC discovery with automatic mode upgrade.

### Spots, Multi-Color Overlaps, PSF Visualizer & Calibrated Fiji RS-FISH
- **Smart 2-Color / 3-Color / N-Color Spot Overlap Finder (`⌥⌘O`)**: Spatial-hash multi-color clustering with combination chips, Poisson CSR enrichment ratios, pinned Selected Spot's Cluster inspection, `8×` cluster loupe, and 1-click **Highlight on Canvas**.
- **PSF & Spot Size Visualizer (`⌥⌘O`) & Inline `Evaluate PSF` (`⇧⌘O`)**: Subpixel rotated 2D elliptical Gaussian fitting (`FWHM Major × Minor`, `X / Y`, `σ`, ellipticity, amplitude, background, `R²`, local SNR, integrated flux), FWHM ellipse overlay on the `8× PSF Loupe`, interactive `X / Y` and `Radial` curves, per-channel FWHM histogram with cross-channel comparison at the selected spot, ensemble mean PSF, and 1-click inline PSF columns inside the Spots table.
- **ROI-Scoped Calibrated & Interactive Fiji RS-FISH (`⇧⌘O`) & `_detect/` Auto-Discovery**: ROI-cropped single-channel RS-FISH handoff with exact coordinate restoration, MAD/SNR-calibrated thresholds, Interactive Sliders mode, partial-flush-safe CSV watcher, auto-unhide of imported spot channels, clear empty-state diagnostics, and native discovery of `chroma-suite v2` `_detect/` spots, puncta, and label masks.

### Masks Redesign, Dataset Saving & Image Info
- **Redesigned Masks Manager (`⇧⌘M`) & Cellpose 4.3**: Streamlined multi-layer mask workspace with 32-bit (`>65,535` objects) safety, non-destructive `Flag` / `Hide` / `Restore` / `Bake Clean Layer` curation, confirmed permanent `Erase`, filtered TSV/CSV export, and Cellpose 4.3 (`cpsam`, `cpsam_v2`, `cpdino`) plus v3 support (`⌥⌘C`).
- **Save Image / Dataset… (`⌘S`) & Cropout Windows (`⇧⌘N`)**: Save full images, unsaved cropouts, ROIs, or cells as lossless 16-bit multi-channel ImageJ TIFF + optional companion sidecars, a self-contained `.fgproject` package, or split per-channel 16-bit TIFFs that re-open cleanly in Fieldglass and Fiji.
- **Image Info (`I`)**: Universal metadata popover on every opened image (replacing `"DIPS Provenance"`), with full file path, **Copy Path**, **Show in Finder**, dimensions, calibration, and processing metadata.

### Unified Python Suite, DIPS Studio & Scientific Accuracy
- **Solver-Accurate `~/.fieldglass/env` & DIPS Studio Links**: Switched update checks to dry-run `uv`/`pip` resolution (eliminating false updates across Python version constraints), added `git+https://` DIPS installs, bidirectional `fieldglass://` ↔ `dipsstudio://` deep links, and Z-stack-safe interactive Black Stitch Border trimming (sampling across Z slices so out-of-focus edges never clip other focal planes).
- **Core Scientific Accuracy & Fiji Interop**: Costes (2004) thresholded Manders `tM1`/`tM2`, signed-distance Triangle thresholding, anisotropic ROI perimeter and 1D area handling, Euclidean diagonal line-profile CSV distances, physical Z/XY anisotropy in 3D Z-View, live Metal GPU threshold masking (`texture(29)`) for Oval and Polygon ROIs, 8/16/32-bit/RGB-safe Fiji handoff, 3-location Fiji.app discovery, and BigWarp Bio-Formats/`apply` support.

---

## v1.3.1 — Workspace Modes, Folder Scrubber, Multi-Layer Masks & Spots, Unified Python Suite

### Workspace Modes & Folder Navigation
- **Simple & Advanced Workspace Modes (`⌥⌘E`)**: Toggle between a minimal multichannel evaluation darkroom and the full workstation, with `Auto (Smart)`, `Always Simple`, and `Always Advanced` defaults in Preferences (`⌘,`).
- **Folder Image Scrubber (`◀ N / M ▶`)**: Step across sibling folder images or multi-file drops with `⌥←` / `⌥→` (or `←` / `→` in Simple mode), a searchable jump popover, and Contrast Lock (`⌘K`).
- **Compact Channel Cards (`⌥⌘L`)**, **Undo / Redo (`⌘Z` / `⇧⌘Z`)**, **Tabbed Preferences (`⌘,`)**, and searchable **Keyboard Shortcuts & Gestures (`?` / `⌘/`)**.

### Multi-Layer Masks, Spots & Unified Python Suite
- **Masks & Cellpose/SAM Manager (`⇧⌘M`)**: Multi-layer mask management, Apple Silicon MPS / CUDA CellposeSAM & Cellpose v3 (`⌥⌘C`), per-object multi-channel stats (TSV/CSV), and non-destructive `_fieldglass_masks/` writes preserving pipeline `_masks/` directories.
- **Spots & RS-FISH Manager (`⇧⌘O`)**: Native ~50 ms 2D DoG + Radial Symmetry spot calling on 16-bit planes, RS-FISH CSV export, and universal CSV import (Spotiflow, RS-FISH, TrackMate, Big-FISH `axis-0,axis-1`, AirLocalize).
- **Unified `~/.fieldglass/env` Python Suite**: Managed virtual environment (shared with DIPSStudio) installed and updated from `⌘,` → **Python & GPU**.
- **Self-Contained `.fgproject` Packages (`⌃⌘S` / `⌃⌘O`)**: `com.apple.package` bundles storing `project.json`, optional embedded calibrated 16-bit TIFFs, `rois.zip`, `masks/`, and `spots/`.
- **Shortcut Updates**: `.fgproject` Save/Open moved to `⌃⌘S` / `⌃⌘O`, Measure ROIs moved to `⌥⌘M`, Masks Manager assigned to `⇧⌘M`, and Open Region in New Window assigned to `⇧⌘N`.

### Analysis, Curation, Stitch Border Trim & Fiji Polish
- **Analysis Studio (`⇧⌘T`)**: Live debounced particle counting, editable 16-bit bounds, max-area and edge-exclusion filters, sortable tables, Costes/Manual colocalization, interactive hover Cytofluorogram with colorbar and `A+B+` stats, and PNG plot export.
- **Mask Cell & ROI Curation**: Flag, non-destructively hide/exclude, or erase cells and ROIs with `Active | Flagged | Hidden` filters, `Hide Flagged`, `Clean Layer`, and `.fgproject` persistence.
- **Exact Cell Contours & Region Windows (`⇧⌘N`)**: Exact Moore-neighbor boundary tracing for cell-to-ROI promotion; open any ROI, crop, or cell in an independent darkroom window (`⇧⌘N`).
- **Black Stitch Border Remover**: Boundary-connected zero flood-fill + largest zero-free interior rectangle in Tools, Export Studio, and DIPS Stitch (`--crop-black-borders`).
- **CellposeSAM Intensity Scaling & Background Zoom**: `Linear`, `Log (log1p)`, and `Display (B/W/γ)` scaling for puncta/foci channels; background-window pinch/scroll zoom under the pointer; single-channel Fiji crops without forced composite mode; quiet Fiji bridge without startup Log popups; refined app icon and version-independent HDF5 bundling.

---

## v1.3.0 — Multimodal Microscopy, Large-Stitch Scale & Native Fiji Companion

### Scale & Metal Compositor
- Precomputed O(1) Smart Brightness (`0.000 ms`) inside the single-pass 4-lane parallel histogram (2.3× faster load on `16K × 16K × 4 ch`).
- Expanded Metal GPU compositor to 12 primary + 12 partner channels with a sidebar channel filter.
- Automatic calibrated GPU overview downsampling for `>16,384 px` stitches (`20,480 × 20,480 × 4 ch`, 3.20 GB opens in 772 ms at `1.39 ms/frame`).

### Native Fiji / ImageJ Interop
- Pure-Swift `.roi` & `RoiSet.zip` codec (STORE + DEFLATE, all ImageJ shape types).
- Native `/Applications/Fiji.app/luts/*.lut` Metal GPU atlas (`texture(27)`).
- Auto-`RoiSet.zip` Fiji handoff (`⇧⌘F`), 16-bit lossless Crop to Fiji, live BigWarp launcher + CSV watcher, opt-in Fiji Bridge plugin installer, and live `DispatchSource` round-trip `Updated in Fiji · [Wipe] [Residual] [Reload]` banner.

### Direct Explorative Analysis (`Analyze` Menu)
- Multi-ROI Manager (`⇧⌘R`) & Multi-Channel Measure (`⌥⌘M` in v1.3.1+) with TSV clipboard and CSV export.
- Analysis Studio (`⇧⌘T`): live GPU Thresholding (Otsu, Triangle, Yen, Li, Moments + 8-connected Particle Counter) and 2D Colocalization (Pearson r, Manders M1/M2, Li ICQ, Costes auto-threshold, `128×128` cytofluorogram).
- 9×9 Raw `uint16` Pixel Matrix Inspector and 5-Mode Z-Projection (`Max`, `Mean`, `Sum`, `StdDev`, `Depth Color`).

### Universal Formats, Spatial Companion & Multi-Window Sync
- Native OME-Zarr / NGFF v0.4, NumPy `.npy`, NRRD `.nrrd`, lossless 16-bit PNG / standard sRGB images, Bio-Formats cache (`.czi`, `.nd2`, `.lif`), `.fgproject` workspaces, and `⌘N` Multi-Window + `⇧⌘Y` Synchronize All Windows.
- Spatial Companion (`.fgspatial`) with 12-color cross-modality palette, Cross-Modality Split Grid, GPU registration nudge, BigWarp landmarks, and click-any-cell inspection.
