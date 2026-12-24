# Native Explorative Analysis Tools (`Analyze` Menu)

Fieldglass builds the most frequently used explorative ImageJ/Fiji quantitative tools directly into native Swift + Metal so you can inspect, measure, threshold, and check colocalization without waiting for external runtimes.

---

## 1. Multi-ROI Manager & Multi-Channel `Measure` (++shift+cmd+r++)

Open via **Analyze › ROI Manager & Multi-Channel Measure…** or the bottom toolbar pin icon.

- **Interactive Drawing Tools**: Draw **Rectangle**, **Oval**, **Polygon** (click vertices, double-click or ++enter++ to close), **Line**, or **Multi-Point** ROIs directly on the Metal canvas.
- **Promote Existing Selections (++t++)**: Press ++t++ (matching ImageJ's ROI Manager shortcut) to add an active Canvas Crop Box (++x++) or Calibrated Ruler (++r++) into the ROI Manager.
- **Raw 16-Bit Multi-Channel Measurement (++shift+cmd+m++)**: Computes exact statistics across **every Primary channel AND any loaded Partner channel** simultaneously:
  - `Pixels`, `Area_um2`, `Perim_px`, `Perim_um`, `Centroid_X`, `Centroid_Y`
  - `Mean`, `StdDev`, `Median`, `Min`, `Max`, `IntDen` (`Area × Mean`), `RawIntDen` (`∑ raw uint16`)
- **Seamless Export**:
  - **Copy TSV** → paste straight into Excel, GraphPad Prism, R, or Python pandas.
  - **Export CSV…** → save complete measurement tables.
  - **RoiSet.zip** / **Send to Fiji** → lossless binary ImageJ `.roi` / `RoiSet.zip` round-trip.

![Multi-ROI Manager showing Rect, Oval, and Polygon ROIs with raw 16-bit multi-channel Measure table](../assets/roi-manager-measure.png)

---

## 2. Live GPU Interactive Thresholding & Particle Counter (++shift+cmd+t++)

Open via **Analyze › Analysis Studio (Threshold & Colocalization)…** → **GPU Threshold & Particles**.

- **Zero-Copy 60 fps Metal Preview**: Renders threshold overlays directly in the Metal fragment shader (`ThresholdOverlayUniform` at `buffer(5)`) without duplicating image buffers:
  - **Red Fill**: highlights pixels inside `[Lower, Upper]`.
  - **Over/Under**: shades pixels below `Lower` in cobalt blue and above `Upper` in bright red.
  - **Cyan Outline**: draws crisp 1-px connected boundary contours with subtle interior tint.
- **5 Classic ImageJ Auto-Threshold Algorithms** (`< 0.2 ms` on 16-bit histograms):
  - **Otsu** — bimodal variance maximization (classic DAPI / nuclei)
  - **Triangle** — Zack geometric triangle (ideal for sparse puncta / foci)
  - **Yen** — maximum correlation criterion (robust on faint foreground)
  - **Li** — iterative minimum cross-entropy
  - **Moments** — Tsai moment-preserving threshold
- **8-Connected Particle Analysis**: Counts connected objects with configurable `Min Area (px)` and optional `Active ROI only` scoping, reports **Particle Count**, **% Area**, and **Mean Size (µm²)**, lets you click any particle to zoom to its centroid, and offers **Add to ROI Manager** for instant measurement or Fiji export.

![Analysis Studio showing live GPU Thresholding with Otsu auto-threshold and 36 detected particles](../assets/analysis-studio-threshold.png)

![Live Metal GPU Cyan Outline threshold contours with ImageJ ROIs and 9x9 raw pixel matrix](../assets/gpu-threshold-contours.png)

---

## 3. Real-Time 2D Colocalization & Cytofluorogram

Switch to the **2D Colocalization** tab inside Analysis Studio (++shift+cmd+t++):

- Compare **any two primary channels** OR **cross-modality Primary vs Registered Partner channels**.
- Scope to the **Full Image** or any specific **Managed ROI**.
- Computes:
  - **Pearson's $r$** (overall) and **$r_{>thr}$** (above Costes threshold)
  - **Manders' Split Coefficients $M_1$ & $M_2$**
  - **Li's Intensity Correlation Quotient (ICQ)** ($\in [-0.5, +0.5]$)
  - **Costes Auto-Threshold** ($t_A, t_B$)
  - **`128 × 128` Log-Density 2D Cytofluorogram** rendered live with Costes threshold crosshairs and one-click **Copy TSV**.

---

## 4. Calibrated Ruler, 2D Strip Profile & 9×9 Raw Pixel Matrix

- **Calibrated Ruler (++r++)**: Supports both **click-drag** and **click-two-points**, shows distance in calibrated `µm`, pixels, and angle, lets you widen perpendicular averaging (`1–51 px`), displays a straightened **2D fluorescence strip** alongside the **1D intensity curves**, and can launch an **Oblique Line-Z 3D Cross-Section**.
- **9×9 Raw `uint16` Pixel Matrix**: Toggle via **Analyze › 9×9 Raw Pixel Matrix Inspector** (or inside Analysis Studio) to float a live `9 × 9` table of exact raw `uint16` pixel counts centered on your cursor with channel switching and saturation highlighting.
