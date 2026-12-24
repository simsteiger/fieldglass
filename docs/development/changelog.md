# Changelog

For the full version history, see [`CHANGELOG.md`](https://github.com/simsteiger/fieldglass/blob/main/CHANGELOG.md) in the repository root.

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
- Automatic calibrated GPU overview downsampling for `>16,384 px` stitches (`20,480 × 20,480 × 4 ch`, 3.20 GB opens in 772 ms at `> 700 fps`).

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
