# Native Analysis Tools (`Analyze` Menu)

Fieldglass implements core quantitative microscopy workflows directly in Swift and Metal so you can measure ROIs, curate segmentation masks, fit spot PSFs, preview GPU thresholds, and evaluate colocalization directly on 16-bit image data.

---

## 1. Multi-ROI Manager (++shift+cmd+r++) & Multi-Channel Measure (++opt+cmd+m++)

Open via **Analyze › ROI Manager…** (++shift+cmd+r++).

- **Drawing Tools**: Draw **Rectangle**, **Oval**, **Polygon** (click vertices; double-click or press ++enter++ to close), **Line**, or **Multi-Point** ROIs on the canvas. Nudge selected ROIs with arrow keys (`1 px` or `10 px` with ++shift++), delete with ++backspace++, and undo/redo with ++cmd+z++ / ++shift+cmd+z++.
- **Promote Selections (++t++)**: Press ++t++ (matching ImageJ's ROI Manager shortcut) to add an active Crop Box (++x++) or Calibrated Ruler (++r++) to the ROI Manager. Promoting a segmented mask cell traces its exact Moore-neighbor boundary contour.
- **Raw 16-Bit Multi-Channel Measurement (++opt+cmd+m++)**: Computes statistics across every Primary channel and any loaded Partner channel:
  - `Pixels`, `Area_um2` (closed-area ROIs only; omitted for 1D Line and Point ROIs), `Perim_px`, anisotropic XY `Perim_um`, `Centroid_X`, `Centroid_Y`
  - `Mean`, centered `StdDev`, `Median`, `Min`, `Max`, `IntDen` (`Area × Mean`), `RawIntDen` (`∑ raw uint16`)
- **Export & Interop**:
  - **Copy TSV** for pasting into Excel, Prism, R, or pandas.
  - **Export CSV…** to save the measurement table to disk.
  - **RoiSet.zip** / **Send to Fiji** (++shift+cmd+f++) for lossless binary ImageJ `.roi` / `RoiSet.zip` exchange.

![Multi-ROI Manager showing Rect, Oval, and Polygon ROIs with raw 16-bit multi-channel Measure table](../assets/roi-manager-measure.png)

---

## 2. Masks & Cellpose Manager (++shift+cmd+m++)

Open via **Analyze › Masks & Cellpose Manager…** (++shift+cmd+m++), or launch segmentation directly with **Analyze › Run Cellpose / SAM…** (++opt+cmd+c++).

- **Redesigned Multi-Layer Mask Stack**: Track multiple segmentation layers on the same image (auto-discovered pipeline masks, Cellpose/SAM, GPU Threshold masks, or imported `*_mask.tif` files) with per-layer visibility, tint color, inline renaming, render styles (`Outline + Fill`, `Outlines`, `Solid`), opacity, and collision-free merging.
- **32-Bit (`>65,535` Cells) Safety**: Preserves `UInt32` mask planes end-to-end across Metal rendering, per-object measurement, and lossless 32-bit TIFF saving whenever object counts exceed `65,535`.
- **Non-Destructive Object Curation**: Select any object in the table or on the canvas (2-way synced) to **Flag**, **Hide** (non-destructively excluding it from overlays, stats, and exports), **Restore** from the `Hidden` view, or click **Bake Clean Layer** to create a clean layer with hidden objects removed. Permanent **Erase** requires explicit confirmation. Filter with `Active | Flagged | Hidden`, scope to Full Image or ROIs, and export the visible table via **Copy TSV** or **CSV…**.
- **Cellpose 4.3 & v3 on Apple Silicon MPS / CUDA (++opt+cmd+c++)**: Supports Cellpose v4 / 4.3 foundation models (`cpsam`, `cpsam_v2`, `cpdino`) and v3 models (`cyto3`, `nuclei`, `cyto2`, `tissuenet_cp3`, `livecell_cp3`, or custom checkpoints) across the full image, active ROI, or batch of ROIs (with background context padding). Choose `Linear`, `Log (log1p)`, or `Display (B/W/γ)` intensity scaling (auto-Log for the `Foci / Small` preset) via the `~/.fieldglass/env` suite in **Settings (++cmd+comma++) → Python & GPU**.
- **Non-Destructive `_masks/` Protection**: Pipeline-generated `_masks/` folders (such as DIPS outputs) are treated as read-only inputs. Masks created or saved from Fieldglass write to a sibling `_fieldglass_masks/` directory so original pipeline outputs are never overwritten.

![Fieldglass Masks and Cellpose Manager showing multi-layer segmentation controls and per-object statistics](../assets/mask-manager.png)

---

## 3. Spots, Calibrated RS-FISH & PSF Size Visualizer (++shift+cmd+o++ / ++opt+cmd+o++)

Open **Analyze › Spots & RS-FISH…** (++shift+cmd+o++) for the **Layers & Table** tab, or **Analyze › Spot PSF & Overlap…** (++opt+cmd+o++) for the **PSF & Overlap** tab inside the unified **Spots** window.

### Native Spot Calling & Calibrated / Interactive Fiji RS-FISH
- **Native ~50 ms 2D DoG + Radial Symmetry (`Find Spots`)**: Runs directly in Swift on raw 16-bit planes (channel-selectable, full image or ROI) with configurable Gaussian sigma (`σ`) and SNR threshold—no Python environment required.
- **Calibrated & Interactive Fiji RS-FISH**: Launches Fiji's `RS-FISH` plugin with exact 16-bit image min/max (`compute_min/max`) and noise-calibrated DoG and spot-intensity thresholds derived from each channel's robust median and MAD noise floor, plus configurable support radius, max error, inlier ratio, background subtraction, and intensity method. Switch to **Interactive Sliders** in the RS-FISH settings popover to open Fiji's live DoG & RANSAC preview; clicking **OK** in Fiji automatically writes and imports the CSV back into Fieldglass as a new spot layer.
- **Universal CSV Import & Multi-Layer Comparison**: Import external spot tables from **Spotiflow**, **RS-FISH**, **TrackMate**, **Big-FISH (`axis-0,axis-1`)**, and **AirLocalize**; compare any two runs (`A↔B`) with consensus F1 metrics; and export filtered detections as TSV or RS-FISH CSV.

### PSF & Spot Size Visualizer (`Spots › PSF & Overlap › PSF Size`)
- **Subpixel 2D Elliptical Gaussian Fitting (`SpotPSFAnalyzer`)**: Runs damped Levenberg–Marquardt optimization directly on raw 16-bit pixels around each spot, reporting `FWHM` (in pixels and calibrated nanometers), isotropic `σ`, principal-axis ellipticity, goodness-of-fit `R²`, local annular SNR, and analytical integrated flux ($2\pi A \sigma_{\text{major}} \sigma_{\text{minor}}$).
- **Interactive Spot Inspection**: Toggle the fitted 2D FWHM ellipse directly on the **`8× PSF Loupe`**, and switch between **`X / Y`** bilinear cross-sections with smooth Gaussian fits (annotated at half-maximum) and azimuthally averaged **`Radial` `I(r)`** decay curves.
- **Population Distribution & Ensemble Mean PSF**: Computes a 24-bin population FWHM histogram with median and IQR shading across up to 200 high-probability spots per channel, renders a subpixel-aligned, background-subtracted **ensemble mean PSF** per channel, summarizes every channel in a clickable table, and exports per-channel PSF metrics via **Copy TSV** or **CSV…**.

---

## 4. Live GPU Thresholding & Particle Counter (++shift+cmd+t++)

Open via **Analyze › Analysis Studio (Threshold & Colocalization)…** (++shift+cmd+t++) → **GPU Threshold & Particles**.

- **Zero-Copy Metal Overlay with Live ROI Masking**: Renders threshold masks directly in the Metal fragment shader (`ThresholdOverlayUniform` at `buffer(5)`) and clips live overlays to the exact shape of Rectangle, **Oval**, and **Polygon** ROIs via `texture(29)`:
  - **Red Fill**: highlights pixels inside `[Lower, Upper]`.
  - **Over/Under**: shades pixels below `Lower` in cobalt blue and above `Upper` in bright red.
  - **Cyan Outline**: draws 1-px connected boundary contours with subtle interior tint.
- **5 ImageJ Auto-Threshold Algorithms** (`< 0.2 ms` on 16-bit histograms):
  - **Otsu** — bimodal variance maximization (nuclei / DAPI)
  - **Triangle** — Zack signed-distance geometric triangle (sparse puncta / foci; ignores secondary peaks protruding above the peak-to-tail chord)
  - **Yen** — maximum correlation criterion (faint foreground)
  - **Li** — iterative minimum cross-entropy
  - **Moments** — Tsai moment-preserving threshold
- **8-Connected Particle Analysis**: Live debounced counting with editable 16-bit bounds, `Min Area` / `Max Area`, `Exclude Edges`, and `Active ROI only` scoping; reports **Particle Count**, **% Area**, and **Mean Size (µm²)**; zooms to any clicked particle; and saves directly as managed ROIs or a `.tif` mask layer.

![Analysis Studio showing live GPU Thresholding with Otsu auto-threshold and 36 detected particles](../assets/analysis-studio-threshold.png)

![Live Metal GPU Cyan Outline threshold contours with ImageJ ROIs and 9x9 raw pixel matrix](../assets/gpu-threshold-contours.png)

---

## 5. Real-Time 2D Colocalization & Cytofluorogram

Switch to the **2D Colocalization** tab inside Analysis Studio (++shift+cmd+t++):

- Compare any two primary channels or cross-modality Primary vs. registered Partner channels (with one-click channel swap and full-image or ROI scoping).
- Computes:
  - **Pearson's $r$** (overall) and Welford-centered **$r_{>thr}$** (above threshold)
  - **Costes (2004) Thresholded Manders' $tM_1$ & $tM_2$**: fraction of Channel A / B total intensity residing in double-positive pixels ($A \ge t_A \land B \ge t_B$)
  - **Li's Intensity Correlation Quotient (ICQ)** ($\in [-0.5, +0.5]$, returning `0.0` safely on constant planes)
  - **Costes Auto-Threshold** ($t_A, t_B$) searched along the regression line over the sub-threshold L-region ($A < t_A \lor B < t_B$), with automatic Otsu fallback for uncorrelated or constant planes, or manual override thresholds
  - **Interactive `128 × 128` Log-Density 2D Cytofluorogram** with hover readout, quadrant `A+B+` overlap statistics, **Copy TSV**, and PNG plot export.

---

## 6. Time-Series Curves, Ruler, 9×9 Pixel Matrix & Black Stitch Borders

- **5D Time-Series Photobleaching & Intensity Curves**: On multi-T hyperstacks, extract per-channel mean intensity and dark-frame-0-safe normalized `F/F₀` kinetics across time frames (full image or ROI) and copy/export TSV tables.
- **Calibrated Ruler (++r++)**: Supports click-drag and click-two-points, displays calibrated `µm` distance, pixels, and angle, supports perpendicular averaging (`1–51 px`), renders a straightened **2D fluorescence strip** with **1D intensity curves**, exports Euclidean diagonal distances in calibrated `line_profile.csv` tables, and opens a physically scaled **Oblique Line-Z** cross-section (++opt+cmd+z++).
- **9×9 Raw `uint16` Pixel Matrix**: Toggle via **Analyze › 9×9 Raw Pixel Matrix** to float a live `9 × 9` table of raw `uint16` counts centered on the cursor with channel switching and saturation highlighting.
- **Black Stitch Borders**: Choose **Analyze › Black Stitch Borders › Preview Black Border Trim** or **Trim Black Borders in New Window** (also available in **Export…**) to locate the largest zero-free interior rectangle outside boundary-connected black stitch wedges. On multi-Z stacks, border detection samples evenly spaced Z slices (`0`, `25%`, `50%`, `75%`, `100%`, plus the current slice) so dark edges on one focal plane never clip tissue on another, and isolated interior dead pixels are ignored.
- **5-Mode Z-Projection (++p++)**: Switch between **Max (MIP)**, **Mean**, **Sum**, **StdDev**, and **Depth Color** in `HyperstackBar` or **Analyze › Z-Projection Mode**.
