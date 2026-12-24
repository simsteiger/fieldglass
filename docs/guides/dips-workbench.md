# DIPS & Spotiflow Workbench Guide

Fieldglass provides first-class visual inspection and QC for **`RippeLab/dips`** pipelines, **Cellpose** segmentation masks, and **Spotiflow** subpixel RNA/puncta detection — with zero Python dependencies at runtime.

---

## 1. Two-Phase Instant Loading & 6-Step DIPS Stepper

When you open any image inside a DIPS experiment folder, Fieldglass loads and uploads the 16-bit fluorescence image to Metal **first**, then enriches DIPS metadata asynchronously in the background (so slow SMB/NAS network shares never block viewing):

- **6-Step Pipeline Stepper** (`IMS → Process → Denoise → Stitch → Segment → Stats`): click any completed stage to switch stages instantly while preserving exact B/W contrast, gamma, LUTs, and viewport zoom/pan.
- **Stage Compare (++w++ / ++d++)**:
  - **Split-Curtain Wipe (++w++)**: drag the live glass divider comparing e.g. `Corrected ◀┃▶ Denoised` at 60 fps.
  - **Signed Residual (++d++)**: diverging `Blue = removed` vs `Amber/Red = amplified` difference map with `1×–10×` gain.

![GPU Split-Curtain Stage Wipe and Signed Residual Difference view](../assets/demo-stage-wipe-residual.gif)

---

## 2. Physical FFC & CA Process QC (++opt+cmd+p++)

Audit `dips process` per tile (`F0..F8`) or across the **Final Stitch**:

- Fits a dark-offset-subtracted 2D quadratic flat-field dome ($I_{\text{corr}} = g(x,y) \cdot (I_{\text{raw}} - B_0)$, $R^2 \approx 0.99$).
- Measures 3×3 gradient-ZNCC **Chromatic Aberration (CA)** shift vectors decoupled from tile stitching vectors.
- Interactive Curtain, Morph, Move, and FFC Gain inspection modes.

![DIPS Process Correction Investigator](../assets/process-inspector-ffc-ca.png)

---

## 3. Raw `.ims` Pre-Stitch Stage Grid (++opt+cmd+i++) & Stitch Graph (++opt+cmd+s++)

- **Raw `.ims` Pre-Stitch Stage Grid (++opt+cmd+i++)**: Reads HDF5 `ResolutionLevel 2` pyramids and physical microscope stage extents (`ExtMin/ExtMax`) — rendering 9 tiles (2.23 GB) in `< 1 s`. Click any tile to open its full 3D stack.
- **Stitch Seam Corridors (++s++)**: Overlays true column-snake tile footprints, translucent overlap corridors, and clickable confidence + Huber IRLS residual pills directly on the stitched mosaic.
- **Pre-Stitch Overlap Slider (++opt+cmd+s++)**: Slide Tile A (Cyan) against Tile B (Magenta) in anaglyph with live sub-millisecond ZNCC correlation and 1-click **Nominal → Pairwise → Graph-Optimized** presets.

![Interactive Pre-Stitch Tile Alignment](../assets/demo-prestitch-align.gif)

---

## 4. Spotiflow Subpixel Investigator (++o++ / ++opt+cmd+o++)

Auto-discovers `_spots/*_spots.csv` and `*_spots_heatmap.tif` (or loads any external `spotiflow-predict` CSV):

- Spatial-hashed overlay handling **110,000+ spots** smoothly on 3×3 stitched mosaics.
- **Live Global & Per-Channel Probability Sliders (`p`)** with 32-bin distribution histogram.
- **Scoped ROI / Cell Crop Map + Dual 8× PSF Loupe** with heatmap blend.
- **Cross-Channel Colocalization (`Overlap`)** and **Multi-Run A↔B Comparison**.

![Spotiflow Subpixel Spot Investigator](../assets/spotiflow-investigator.png)

---

## 5. 3D Orthogonal Z-View & Oblique Line-Z (++opt+cmd+z++)

Select any cell, crop a region (**++x++**), or draw a line (**++r++**) and press **++opt+cmd+z++** to inspect pixel-aligned **XY / XZ / YZ** or **Oblique Line-Z** cross-sections directly from the underlying `.ims` / Z-stack (including reverse-mapped 2D stitches):

- **Cutout-Local Smart Brightness** (2-click toggle back to global image settings) for inspecting dim or sparse regions.
- Merge modes (**Additive**, **Screen**, **Max**, **Split Channels**) and per-channel B/W/γ/tint/LUT controls.
- Full native resizable subwindow (`NSWindow`) that works side-by-side with the main canvas and Spotiflow Investigator.

---

## Companion: DIPS Studio GUI

For running `dips` pipelines end-to-end from a raw `.ims`-only folder to a final analyzed merged stitch with dynamic Click CLI schema introspection, pair Fieldglass with **DIPS Studio** (`/Applications/DIPSStudio.app`), which includes 1-click **Open in Fieldglass** and **Open with Seams** handoff after every stage.
