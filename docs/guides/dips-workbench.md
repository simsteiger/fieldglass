# DIPS & Spotiflow Workbench Guide

Fieldglass works as a general-purpose microscopy viewer on any standard dataset. When you open files produced by the optional [`RippeLab/dips`](https://github.com/RippeLab/dips) pipeline, or load Cellpose masks and Spotiflow/RS-FISH spot tables, Fieldglass activates dedicated inspection and QC panels.

---

## 1. Two-Phase Loading & 6-Step DIPS Stepper

When an image belongs to a DIPS experiment directory, Fieldglass decodes and uploads the 16-bit image to Metal first, then loads DIPS sidecar metadata asynchronously so network shares (SMB/NAS) do not block viewing:

- **6-Step Pipeline Stepper** (`IMS → Process → Denoise → Stitch → Segment → Stats`): Switch between completed pipeline stages while keeping contrast windows, gamma, LUTs, and viewport coordinates locked.
- **Stage Compare (++w++ / ++d++)**:
  - **Split-Curtain Wipe (++w++)**: Drag a divider comparing stages (e.g., `Corrected ◀┃▶ Denoised`) at 60 fps.
  - **Signed Residual (++d++)**: Diverging difference map (`Blue = removed`, `Amber/Red = amplified`) with `1×–10×` gain.
- **Provenance Info (++i++)**: Inspect stage parameters and acquisition metadata.

![GPU Split-Curtain Stage Wipe and Signed Residual Difference view](../assets/demo-stage-wipe-residual.gif)

---

## 2. Physical FFC & CA Process QC (++opt+cmd+p++)

Inspect `dips process` results per tile (`F0..F8`) or across the stitched mosaic:

- Fits a dark-offset-subtracted 2D quadratic flat-field dome ($I_{\text{corr}} = g(x,y) \cdot (I_{\text{raw}} - B_0)$, $R^2 \approx 0.99$).
- Measures 3×3 gradient-ZNCC **Chromatic Aberration (CA)** shift vectors decoupled from tile stitching vectors.
- Provides Curtain, Morph, Move, and FFC Gain views.

![DIPS Process Correction Investigator](../assets/process-inspector-ffc-ca.png)

---

## 3. Raw `.ims` Tile Grid (++opt+cmd+i++) & Stitch Graph (++opt+cmd+s++)

- **Raw `.ims` Pre-Stitch Stage Grid (++opt+cmd+i++)**: Reads HDF5 `ResolutionLevel 2` pyramids and physical stage coordinates (`ExtMin/ExtMax`), rendering 9 tiles (2.23 GB) in `< 1 s`. Click any tile to open its full 3D stack.
- **Stitch Seam Corridors (++s++)**: Overlays tile footprints, overlap corridors, and clickable confidence + Huber IRLS residual pills directly on the stitched mosaic.
- **Pre-Stitch Overlap Slider (++opt+cmd+s++)**: Slide Tile A (Cyan) against Tile B (Magenta) in anaglyph with sub-millisecond ZNCC readout and **Nominal → Pairwise → Graph-Optimized** presets.

![Interactive Pre-Stitch Tile Alignment](../assets/demo-prestitch-align.gif)

---

## 4. Masks, CellposeSAM & Spotiflow / RS-FISH

- **Masks & Cellpose/SAM Manager (++shift+cmd+m++ / ++opt+cmd+c++)**: Inspect pipeline `_masks/` layers alongside interactive CellposeSAM (`cpsam`) or Cellpose v3 runs. Fieldglass writes user-created masks to `_fieldglass_masks/` so original DIPS `_masks/` files remain intact.
- **Spots & RS-FISH Manager (++shift+cmd+o++)**: Run native ~50 ms 2D DoG + Radial Symmetry spot detection, or load external Spotiflow, RS-FISH, TrackMate, Big-FISH, and AirLocalize CSVs.
- **Spotiflow & PSF Investigator (++o++ / ++opt+cmd+o++)**: Auto-discovers `_spots/*_spots.csv` and `*_spots_heatmap.tif`:
  - Spatial-hashed overlay handling `110,000+` spots on stitched mosaics.
  - Global and per-channel probability sliders (`p`) with a 32-bin histogram.
  - Scoped ROI / cell crop map and dual 8× PSF loupe with heatmap blend.
  - Cross-channel colocalization (`Overlap`) and multi-run A↔B comparison.

![Spotiflow Subpixel Spot Investigator](../assets/spotiflow-investigator.png)

---

## 5. 3D Orthogonal Z-View & Oblique Line-Z (++opt+cmd+z++)

Select a cell, draw a crop box (++x++), or draw a line (++r++) and press ++opt+cmd+z++ to inspect pixel-aligned **XY / XZ / YZ** or **Oblique Line-Z** cross-sections from the underlying `.ims` or multi-Z TIFF stack (including reverse-mapped 2D stitches):

- **Cutout-Local Smart Brightness** (2-click toggle back to global settings) for dim or sparse regions.
- Merge modes (**Additive**, **Screen**, **Max**, **Split Channels**) and per-channel B/W/γ/tint/LUT controls.
- Resizable native `NSWindow` usable alongside the main canvas and Spotiflow Investigator.

---

## 6. Unified `~/.fieldglass/env` & DIPS Studio Companion

Optional local ML inference (CellposeSAM, Spotiflow) and `dips` CLI runs share a single managed Python environment at `~/.fieldglass/env` (configured in **Settings (++cmd+comma++) → Python & GPU**).

For running end-to-end `dips` pipelines (locally or on remote Slurm/SSH GPU hosts) with automatic stage handoff into Fieldglass, pair Fieldglass with **DIPS Studio** (`/Applications/DIPSStudio.app`), or launch quick runs from **DIPS › Open DIPS Pipeline Runner… (++shift+cmd+d++)**.
