# Native Analysis Tools (`Analyze` Menu)

Fieldglass implements common quantitative microscopy checks directly in Swift and Metal so you can measure ROIs, manage segmentation masks, call subpixel spots, preview GPU thresholds, and evaluate colocalization directly on 16-bit image data.

---

## 1. Multi-ROI Manager (++shift+cmd+r++) & Multi-Channel Measure (++opt+cmd+m++)

Open via **Analyze › ROI Manager…** (++shift+cmd+r++).

- **Drawing Tools**: Draw **Rectangle**, **Oval**, **Polygon** (click vertices; double-click or press ++enter++ to close), **Line**, or **Multi-Point** ROIs on the canvas. Nudge selected ROIs with arrow keys (`1 px` or `10 px` with ++shift++), delete with ++backspace++, and undo/redo with ++cmd+z++ / ++shift+cmd+z++.
- **Promote Selections (++t++)**: Press ++t++ (matching ImageJ's ROI Manager shortcut) to add an active Crop Box (++x++) or Calibrated Ruler (++r++) to the ROI Manager.
- **Raw 16-Bit Multi-Channel Measurement (++opt+cmd+m++)**: Computes statistics across every Primary channel and any loaded Partner channel:
  - `Pixels`, `Area_um2`, `Perim_px`, `Perim_um`, `Centroid_X`, `Centroid_Y`
  - `Mean`, `StdDev`, `Median`, `Min`, `Max`, `IntDen` (`Area × Mean`), `RawIntDen` (`∑ raw uint16`)
- **Export & Interop**:
  - **Copy TSV** for pasting into Excel, Prism, R, or pandas.
  - **Export CSV…** to save the measurement table to disk.
  - **RoiSet.zip** / **Send to Fiji** (++shift+cmd+f++) for lossless binary ImageJ `.roi` / `RoiSet.zip` exchange.

![Multi-ROI Manager showing Rect, Oval, and Polygon ROIs with raw 16-bit multi-channel Measure table](../assets/roi-manager-measure.png)

---

## 2. Multi-Layer Masks & Cellpose/SAM Manager (++shift+cmd+m++)

Open via **Analyze › Masks & Cellpose Manager…** (++shift+cmd+m++), or launch segmentation directly with **Analyze › Run Cellpose / SAM…** (++opt+cmd+c++).

- **Multi-Layer Management**: Track multiple segmentation layers on the same image (auto-discovered pipeline masks, CellposeSAM `cpsam`, Cellpose v3 `cyto3`/`nuclei`, GPU Threshold masks, or imported `*_mask.tif` files) with per-layer visibility, tint color, renaming, and collision-free layer merging.
- **Cellpose / CellposeSAM on Apple Silicon MPS or CUDA (++opt+cmd+c++)**: Run segmentation across the full image, an active ROI, or a batch of ROIs (with context padding) using the managed `~/.fieldglass/env` Python suite configured in **Settings (++cmd+comma++) → Python & GPU**.
- **Per-Object Multi-Channel Stats**: Computes $O(W \times H)$ area, centroid, and raw 16-bit per-channel intensity statistics for every labeled object, with one-click TSV copy and CSV export.
- **Non-Destructive `_masks/` Protection**: Pipeline-generated `_masks/` folders (such as DIPS outputs) are treated as read-only inputs. Any masks created or saved from Fieldglass are written into a separate sibling `_fieldglass_masks/` directory so original pipeline outputs are never overwritten.

![Fieldglass Masks and Cellpose Manager showing multi-layer segmentation controls and per-object statistics](../assets/mask-manager.png)

---

## 3. Multi-Layer Spots & RS-FISH Manager (++shift+cmd+o++)

Open via **Analyze › Spots & RS-FISH Manager…** (++shift+cmd+o++).

- **Native ~50 ms 2D DoG + Radial Symmetry Spot Calling**: Runs directly in Swift on raw 16-bit planes (full image or active ROI) with configurable Gaussian sigma (`σ`) and SNR threshold—no Python environment required.
- **RS-FISH & Universal CSV Compatibility**: Export detections in standard RS-FISH CSV format, or import external spot tables from **Spotiflow**, **RS-FISH**, **TrackMate**, **Big-FISH (`axis-0,axis-1`)**, and **AirLocalize**.
- **Layer Organization & Explorer**: Manage multiple spot layers with independent colors, visibility toggles, inline renaming, sortable spot tables (by probability, intensity, cell ID, or channel), and A↔B consensus comparison.
- **Deep PSF & Probability QC**: For 110k+ spot overlays, global/per-channel probability sliders, and dual 8× PSF loupes, open the **Spotiflow & PSF Investigator (++opt+cmd+o++)**.

---

## 4. Live GPU Thresholding & Particle Counter (++shift+cmd+t++)

Open via **Analyze › Analysis Studio (Threshold & Colocalization)…** (++shift+cmd+t++) → **GPU Threshold & Particles**.

- **Zero-Copy Metal Overlay**: Renders threshold masks directly in the Metal fragment shader (`ThresholdOverlayUniform` at `buffer(5)`) without duplicating pixel buffers:
  - **Red Fill**: highlights pixels inside `[Lower, Upper]`.
  - **Over/Under**: shades pixels below `Lower` in cobalt blue and above `Upper` in bright red.
  - **Cyan Outline**: draws 1-px connected boundary contours with subtle interior tint.
- **5 ImageJ Auto-Threshold Algorithms** (`< 0.2 ms` on 16-bit histograms):
  - **Otsu** — bimodal variance maximization (nuclei / DAPI)
  - **Triangle** — Zack geometric triangle (sparse puncta / foci)
  - **Yen** — maximum correlation criterion (faint foreground)
  - **Li** — iterative minimum cross-entropy
  - **Moments** — Tsai moment-preserving threshold
- **8-Connected Particle Analysis**: Counts connected objects with configurable `Min Area (px)` and optional `Active ROI only` scoping, reports **Particle Count**, **% Area**, and **Mean Size (µm²)**, zooms to any clicked particle, and converts particles into managed ROIs or mask layers.

![Analysis Studio showing live GPU Thresholding with Otsu auto-threshold and 36 detected particles](../assets/analysis-studio-threshold.png)

![Live Metal GPU Cyan Outline threshold contours with ImageJ ROIs and 9x9 raw pixel matrix](../assets/gpu-threshold-contours.png)

---

## 5. Real-Time 2D Colocalization & Cytofluorogram

Switch to the **2D Colocalization** tab inside Analysis Studio (++shift+cmd+t++):

- Compare any two primary channels or cross-modality Primary vs. registered Partner channels.
- Scope to the full image or any managed ROI.
- Computes:
  - **Pearson's $r$** (overall) and **$r_{>thr}$** (above Costes threshold)
  - **Manders' Split Coefficients $M_1$ & $M_2$**
  - **Li's Intensity Correlation Quotient (ICQ)** ($\in [-0.5, +0.5]$)
  - **Costes Auto-Threshold** ($t_A, t_B$)
  - **`128 × 128` Log-Density 2D Cytofluorogram** with Costes threshold crosshairs and **Copy TSV**.

---

## 6. 5D Time-Series Curves, Ruler & 9×9 Pixel Matrix

- **5D Time-Series Photobleaching & Intensity Curves**: On multi-T hyperstacks, extract per-channel mean intensity and normalized `F/F₀` kinetics across time frames (full image or ROI) and copy/export TSV tables.
- **Calibrated Ruler (++r++)**: Supports click-drag and click-two-points, displays distance in calibrated `µm`, pixels, and angle, supports perpendicular averaging (`1–51 px`), shows a straightened **2D fluorescence strip** with **1D intensity curves**, and opens an **Oblique Line-Z** cross-section (++opt+cmd+z++).
- **9×9 Raw `uint16` Pixel Matrix**: Toggle via **Analyze › 9×9 Raw Pixel Matrix Inspector** to float a live `9 × 9` table of raw `uint16` counts centered on the cursor with channel switching and saturation highlighting.
- **5-Mode Z-Projection (++p++)**: Switch between **Max (MIP)**, **Mean**, **Sum**, **StdDev**, and **Depth Color** in `HyperstackBar` or **Analyze › Z-Projection Mode**.
