# RippeLab/dips Integration Guide

Fieldglass natively understands the complete **`RippeLab/dips`** Dragonfly microscopy processing pipeline—from raw `.ims` acquisitions through FFC/CA correction, Noise2Void denoising, tile stitching, Cellpose segmentation, and per-cell quantitative statistics.

```
Raw .ims ──▶ Process (FFC/CA) ──▶ Denoise (N2V + QC) ──▶ Stitch (Mosaic + Seams) ──▶ Segment (Cellpose) ──▶ Stats (Per-Cell CSV)
```

---

## 1. Automatic 6-Step DIPS Pipeline Stepper

Open *any* file inside a DIPS experiment folder (`*.ims`, `_TIF_MaxProj/_corrected/...`, `_TIF_MaxProj 2/_405/_corrected/...`, `_TIF_Stack/...`, `_denoised/...`, `_stitched/...`, `_masks/...`) and Fieldglass automatically discovers:
- **`experiment.yaml`** — reads experiment name and optional channel biological targets (e.g., `488 nm · C23`).
- **Both DIPS folder layouts** — stage-first (`_corrected/_405/`) and wavelength-first (`_405/_corrected/`), plus renamed projection roots like `_TIF_MaxProj 2`.
- **Every completed pipeline step** — rendered in the 6-step **Pipeline Stepper** (`IMS → Process → Denoise → Stitch → Segment → Stats`).
  - Click any **green (completed)** step to inspect/navigate directly (raw `.ims` stage grid, processed/denoised stage, stitched mosaic/seams, Cellpose mask toggle, or Population Stats popover) — completed steps never nag you to re-run them.
  - Click any **dashed (missing)** step or the primary **`Run <Next>…`** button to launch the in-app **DIPS Pipeline Runner** pre-configured for that step.
  - When **all 6 steps are green**, the stepper shows a calm **`✓`** completion state with two secondary actions: **`Folder`** (reveal experiment directory in Finder) and **`Re-run…`** (explicitly open the runner if you want to re-run a step). Right-clicking any dot also offers `Inspect`, `Reveal in Finder`, and `Re-run`.

---

## 2. Denoising & Correction QC: Blink (`Space`), Wipe (`W`) & Residual (`D`)

Fieldglass gives you three instant GPU-accelerated ways to verify that `dips process` (FFC/CA) and `dips denoise` (Noise2Void) cleaned noise without hallucinating or distorting biological signal:

| Mode | Shortcut | What It Does |
|---|---|---|
| **Stage Blink** | `Space` | Zero-reupload toggle between two stages (e.g., `Corrected ↔ Denoised`) at identical contrast, zoom, and pan. |
| **Split-Curtain Wipe** | `W` | Drag a vertical glass wipe handle across the canvas at 60 fps (`CORRECTED ◀┃▶ DENOISED`) with synchronized LUTs & windows. |
| **Signed Residual Map** | `D` | Real-time Metal difference `current − partner` scaled by adjustable gain (`1×–10×`): **Cyan/Blue** = removed background noise, **Obsidian** = unchanged, **Amber/Red** = positive residual / potential signal amplification (`SIGNAL_AMPLIFIED_RATIO > 1.05`). |

Noise2Void QC badges (`denoise_qc.csv`, `_run_info.json`, `_metadata/*_metadata.json`) appear inside the **`(i)` Image Info** popover (`I`) alongside the full file path, objective, camera, binning, and calibration details.

---

## 3. Raw `.ims` Pre-Stitch Stage Grid (`⌥⌘I` or Click `IMS` in Stepper)

Before even running `dips process` or `dips stitch` on a multi-tile Dragonfly acquisition (`F0.ims .. F8.ims`), click **`IMS`** in the DIPS Pipeline Stepper (or **DIPS › Raw .ims Pre-Stitch Tile Grid… (`⌥⌘I`)**):
- Reads Imaris HDF5 `ResolutionLevel 2` pyramids (`256×256`) and exact microscope stage extents (`ExtMin0/ExtMax0/ExtMin1/ExtMax1`) across a 9-tile (2.5 GB) acquisition in ~100 ms.
- Visualizes the full un-stitched tiled field in two modes:
  1. **Stage Mosaic (Pre-Stitch)** — max-blended at true physical stage coordinates with nominal overlap % and clickable `F0..F8` tile outlines.
  2. **Tile Grid** — per-tile multichannel cards showing dimensions, Z-depth, and file size.
- Toggle individual fluorescence channels, switch between **Mid-Z** and **MIP (All Z)**, or click any tile to immediately open its full-resolution 16-bit 3D `.ims` Z-stack in the Metal darkroom.

---

## 4. Exact Seam Overlap Corridors, Graph Optimization & Pre-Stitch Seam Inspector (`S` / `⌥⌘S`)

When viewing any DIPS stitched mosaic alongside `*stitching_metadata.json`:
- Press **`S`** (or click **Seams** in the sidebar) to overlay:
  - Subtle tile footprint outlines with **`F0..F8`** corner badges in true DIPS column-snake geometry.
  - **Exact translucent pixel-overlap corridors (`tileA ∩ tileB`)** showing the exact band of pixels that overlap and blend between neighboring tiles, color-coded by registration confidence (**Emerald** `≥ 0.90`, **Amber** `0.80–0.90`, **Orange** `0.70–0.80`, **Red** `< 0.70`).
  - **Clickable seam pills (`F2↔F1 · 0.99 · Δ0.3px`)** showing both pairwise confidence and Huber IRLS graph residual.
- Click any seam pill or **Pre-Stitch (`⌥⌘S`)** to open the **Stitch Graph & Pre-Stitch Seam Inspector**:
  - **Left Pane — Global Grid & Huber IRLS Graph Optimization**: Interactive tile placement map comparing dashed nominal footprints against Huber IRLS solved positions, `4×` stage drift vectors, color-coded graph edges, and global solver summary (`Mean/Min Conf`, `IRLS Mean/Max Residual px`, `Overlap %`, `Blend px`).
  - **Right Pane — Interactive Pre-Stitch Alignment Viewer**: Loads the actual raw pre-stitch source tiles (`_denoised/` or `_corrected/`) for both sides of the selected seam (`tileA` & `tileB`) and renders the overlap corridor in **Anaglyph (Cyan/Magenta → crisp White when aligned)**, **Split Curtain**, or **Overlap Diff**:
    - Drag **`ΔX` / `ΔY` alignment sliders** (or `−1` / `+1 px` nudges) to slide Tile B against Tile A in real time with sub-millisecond live **ZNCC `r`** & **MAE** readouts.
    - Switch instantly between **`Nominal (Pre-Stitch)`**, **`Pairwise Measured`**, and **`Graph-Optimized (DIPS)`** presets to inspect how much registration improved alignment.
    - Switch wavelengths (`405 / 488 / 561 / 637 nm`) and toggle exact overlap & blend-zone guides.

---

## 5. Spotiflow Subpixel Spot Investigator (`O` / `⌥⌘O`)

When Spotiflow has been run (via `dips spots` writing `_spots/*_ch<nm>_spots.csv` + `*_spots_heatmap.tif`, or standalone `spotiflow-predict` CSVs—or manually via **DIPS › Load Spotiflow Spots CSV…**):
- **Live Canvas Overlay (`O`)**: Displays scale-invariant subpixel spot rings color-coded by wavelength channel or probability score (`Emerald / Amber / Red`), filtered live by probability threshold, channel toggles, and **All / In Cells / Outside** spatial mode.
- **Automatic Cellpose Integration**: Every spot is automatically matched to its containing Cellpose label (`Cell #ID`) and raw 16-bit local peak intensity—clicking a cell shows per-channel Spotiflow spot counts directly inside the **Cell Inspector Card**.
- **Spotiflow Investigator (`⌥⌘O`)**:
  - **32-Bin Probability Distribution Histogram** with interactive threshold slider (`p ≥ 0.00…0.99`).
  - **Per-Channel Breakdown & Per-Cell Spot Ranking** (click any cell to jump and center on the canvas).
  - **Pixel-Exact Subpixel PSF Loupe (`37×37 px`)**: Shows raw 16-bit PSF pixels, subpixel `(x, y)` crosshair, neighboring spots, and an interactive **Spotiflow Heatmap** fire-LUT overlay slider when `*_spots_heatmap.tif` exists.
  - **Hotspot Finder (`Jump to Densest Cluster`)** and **Export Filtered CSV** (with `cell_id` and `peak_uint16` columns).

---

## 6. Cellpose Masks (`M`) & Click-to-Inspect Per-Cell Statistics

- Fieldglass auto-discovers matching 16-bit Cellpose masks in `_masks/` (stage-level, stitched-level, or projection-root-level) and renders crisp colored outlines in Metal (`M` toggles). Opening a `*_mask.tif` file directly switches to standalone Glasbey label mode.
- When `dips stats` outputs (`_statistics/*_mask_stats.csv` or `combined_stats.csv`) exist:
  1. **Click any cell** on the fluorescence canvas to highlight that cell with a crisp GPU white-and-gold halo and open the floating **Cell Inspector Card**.
  2. Read exact morphology (`Area µm²`, `Solidity`, `Eccentricity`, `Border distance`), **Signal Profile** (e.g., `405+ · 488+ · 637-`), per-channel `Mean`, `Bg-Corrected`, `SNR (σ)`, `Local Bleed`, `Signal+`, and per-cell Spotiflow counts when present.
  3. Open the **Population Summary** popover in the sidebar to filter by `signal_profile` and click any cell row to jump straight to its `(centroid_x, centroid_y)` at `200%` zoom.

---

## 7. Live In-App DIPS Step Runner (`⇧⌘D`)

Press **`⇧⌘D`** (or **DIPS › Open DIPS Pipeline Runner…**) to configure and run any `dips` subcommand (`process`, `denoise`, `stitch`, `segment`, `stats`, `zproject`) without leaving Fieldglass:
- Auto-detects `dips` in your local `.venv`, `miniconda3`, Homebrew, or `PATH` (custom override saved in preferences).
- Shows the **exact copyable shell command** before executing—never hides flags or mutates data without explicit confirmation.
- Streams live stdout/stderr (including progress bars) into the built-in console with one-click **`Cancel (SIGTERM)`**.
- On completion, flushes cached indices automatically so you can load the fresh outputs immediately.

---

## 9. DIPS Process Correction Investigator — Physical FFC & Chromatic Aberration (`⌥⌘P`)

Click **`Process QC`** in the sidebar (or **DIPS › Process Correction Investigator (FFC & CA)… `⌥⌘P`**, or right-click the **Process** stepper dot) on any tile, raw `.ims`, or **Final Stitched Mosaic** to quantitatively verify what `dips process` changed:
- **Works even with `store_raw: false`:** Automatically pairs `_corrected/` planes with `_uncorrected/` OR directly computes the raw MIP from the original `.ims` tiles at the experiment root.
- **Physical dark-offset-subtracted 2D quadratic FFC model (`I_corr = g(x, y) · (I_raw_aligned − B_dark)`):** Recovers the camera's dark pedestal (`B₀`) and smooth optical illumination dome (`center → corner` gain + `R²` fit quality) with **zero cell/signal bleed-through**.
- **Gradient-ZNCC 3×3 local affine CA measurement:** Immune to illumination shading; measures exact center translation, radial lateral chromatic magnification (`%`), max corner shift (`px` & `nm`), and overlays a magnified 3×3 color-coded **Shift Vector** field across the FOV.
- **Interactive slider & 4 views:** **`Curtain`** (Before ◀┃▶ After), **`Morph`** (0%→100% smooth blend), **`Move`** (Cyan/Magenta anaglyph), and **`FFC Gain`** (smooth optical boost dome), plus **`Blink`**, individual **`F0..F8`** tile grid switching, **`Final Stitch (3×3)`** full-mosaic before/after mode, and **`Analyze All N Tiles`** batch consistency summary.

---

## 10. Smart Multi-Run Spotiflow Batch & Dense Spot Rendering (`Spots` tab)

- **Run Single or Multi-Model Spotiflow directly inside Fieldglass:** Open **DIPS › Run Spotiflow (Single / Multi-Model)…** (or click **`Spotiflow…`** / **`+`** in the sidebar).
- **Smart presets:** `Single (general)` (auto-skips `405 nm` DAPI), **`Compare 3 Models`** (queues `general`, `hybiss`, and `synth_complex` into named `_spots/<run>/` folders), `Per-Channel`, or `+ Local Model…` for custom trained checkpoints.
- **Multi-run A↔B consensus comparison:** Open **Spotiflow Investigator (`⌥⌘O`)** to switch between runs and compare any two runs side-by-side (Emerald = consensus, Cyan = A-only, Amber = B-only) with live **F1**, **Jaccard**, and mean localization offset (`Δ px`).
- **120 FPS dense spot overlay:** Filtered spots and A↔B comparisons are cached; canvas rendering uses image-space viewport culling, batched color `Path` drawing (1–4 draw calls instead of 10,000+), and zoom-adaptive LOD (translucent micro-dots + screen-space thinning when zoomed out on 10,000–100,000+ spots, expanding into rings and subpixel crosshairs as you zoom in).
