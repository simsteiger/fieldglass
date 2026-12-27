# DIPS & Spotiflow Workbench Guide

Fieldglass works as a general-purpose microscopy viewer on any standard dataset. When you open files produced by the optional [`RippeLab/dips`](https://github.com/RippeLab/dips) pipeline, or load Cellpose masks and Spotiflow/RS-FISH spot tables, Fieldglass activates dedicated inspection and QC panels.

---

## 1. Two-Phase Loading & 6-Step DIPS Stepper

When an image belongs to a DIPS experiment directory, Fieldglass decodes and uploads the 16-bit image to Metal first, then loads DIPS sidecar metadata asynchronously so network shares (SMB/NAS) do not block viewing:

- **6-Step Pipeline Stepper** (`IMS → Process → Denoise → Stitch → Segment → Stats`): Switch between completed pipeline stages while keeping contrast windows, gamma, LUTs, and viewport coordinates locked.
- **Stage Compare (++w++ / ++d++)**:
  - **Split-Curtain Wipe (++w++)**: Drag a divider comparing stages (e.g., `Corrected ◀┃▶ Denoised`) at 60 fps.
  - **Signed Residual (++d++)**: Diverging difference map (`Blue = removed`, `Amber/Red = amplified`) with `1×–10×` gain.
- **Image Info (++i++)**: Inspect the full file path (**Copy Path**, **Show in Finder**), dimensions, calibration, stitch parameters, and denoise QC metadata on any image.

![GPU Split-Curtain Stage Wipe and Signed Residual Difference view](../assets/demo-stage-wipe-residual.gif)

---

## 2. Physical FFC & CA Process QC (++opt+cmd+p++)

Inspect `dips process` results per tile (`F0..F8`) or across the stitched mosaic:

- Fits a dark-offset-subtracted 2D quadratic flat-field dome ($I_{\text{corr}} = g(x,y) \cdot (I_{\text{raw}} - B_0)$, $R^2 \approx 0.99$).
- Measures 3×3 gradient-ZNCC **Chromatic Aberration (CA)** shift vectors decoupled from tile stitching vectors.
- Provides Curtain, Morph, Move, and FFC Gain views.

![DIPS Process Correction Investigator](../assets/process-inspector-ffc-ca.png)

---

## 3. Raw `.ims` Tile Grid (++opt+cmd+i++), Stitch Graph (++opt+cmd+s++) & Border Trimming

- **Raw `.ims` Pre-Stitch Stage Grid (++opt+cmd+i++)**: Reads HDF5 `ResolutionLevel 2` pyramids and physical stage coordinates (`ExtMin/ExtMax`), rendering 9 tiles (2.23 GB) in `< 1 s`. Click any tile to open its full 3D stack.
- **Stitch Seam Corridors (++s++)**: Overlays tile footprints, overlap corridors, and clickable confidence + Huber IRLS residual pills directly on the stitched mosaic.
- **Pre-Stitch Overlap Slider (++opt+cmd+s++)**: Slide Tile A (Cyan) against Tile B (Magenta) in anaglyph with sub-millisecond ZNCC readout and **Nominal → Pairwise → Graph-Optimized** presets.
- **Black Stitch Border Trimming**: Preview or open a border-trimmed crop via **Analyze › Black Stitch Borders** (jointly sampling Z slices on 3D stacks so dark edges on one focal plane never clip tissue on another, while ignoring isolated interior dead pixels), or enable `--crop-black-borders` in the DIPS Stitch runner when supported by the installed `dips` CLI.

![Interactive Pre-Stitch Tile Alignment](../assets/demo-prestitch-align.gif)

---

## 4. Masks, Cellpose 4.3 & Spots / PSF Size Visualizer

- **Masks & Cellpose Manager (++shift+cmd+m++ / ++opt+cmd+c++)**: Inspect 16/32-bit pipeline `_masks/` layers alongside interactive Cellpose 4.3 (`cpsam`, `cpsam_v2`, `cpdino`) or v3 runs, with non-destructive object curation (`Flag`, `Hide`, `Restore`, `Bake Clean Layer`). Fieldglass writes user-created masks to `_fieldglass_masks/` so original DIPS `_masks/` files remain intact.
- **Spots & RS-FISH (++shift+cmd+o++)**: Run native ~50 ms 2D DoG + Radial Symmetry detection, launch calibrated or **Interactive Sliders** Fiji RS-FISH with live CSV auto-import, or import Spotiflow, RS-FISH, TrackMate, Big-FISH, and AirLocalize CSVs.
- **Spot PSF & Overlap (++o++ / ++opt+cmd+o++)**: Auto-discovers `_spots/*_spots.csv` and `*_spots_heatmap.tif`:
  - Spatial-hashed overlay handling `110,000+` spots on stitched mosaics.
  - Global and per-channel probability sliders (`p`) with a 32-bin histogram.
  - Scoped ROI / cell crop map and `8× PSF Loupe` with heatmap blend and toggleable 2D Gaussian FWHM ellipse overlay.
  - **PSF Size** tab: rotated 2D elliptical Gaussian fits (`FWHM` in px/nm, `σ`, ellipticity, `R²`, SNR, flux), `X / Y` and `Radial` `I(r)` fit curves, 24-bin population FWHM histogram with median & IQR, subpixel-aligned ensemble mean PSF, per-channel table, and TSV/CSV export.
  - Cross-channel colocalization (`Overlap`) and multi-run A↔B comparison.

![Spot PSF and Overlap Visualizer showing 8x PSF Loupe, 2D Gaussian FWHM fit, population distribution, and per-channel summary](../assets/spots-psf-size.png)

---

## 5. 3D Orthogonal Z-View & Oblique Line-Z (++opt+cmd+z++)

Select a cell, draw a crop box (++x++), or draw a line (++r++) and press ++opt+cmd+z++ to inspect physically scaled **XY / XZ / YZ** or **Oblique Line-Z** cross-sections from the underlying `.ims` or multi-Z TIFF stack (including reverse-mapped 2D stitches):

- Applies physical Z/XY voxel anisotropy ($\Delta z / \Delta x$) automatically so axial cross-sections preserve physical geometry.
- **Cutout-Local Smart Brightness** (2-click toggle back to global settings) for dim or sparse regions.
- Merge modes (**Additive**, **Screen**, **Max**, **Split Channels**) and per-channel B/W/γ/tint/LUT controls.
- Resizable native `NSWindow` usable alongside the main canvas and Spots window.

---

## 6. Unified `~/.fieldglass/env` & Bidirectional DIPS Studio Handoff

Optional local ML inference (Cellpose 4.3 / CellposeSAM, Spotiflow) and `dips` CLI runs share a single managed virtual environment at `~/.fieldglass/env` (configured in **Settings (++cmd+comma++) → Python & GPU**). Update checks run a solver-accurate dry-run via `uv` or `pip`, and `RippeLab/dips` can be installed or updated directly from `git+https://github.com/RippeLab/dips.git`, a local repo, or a wheel.

For end-to-end `dips` pipeline composition, multi-folder batching, or remote Slurm/SSH GPU execution, pair Fieldglass with **DIPS Studio** (`/Applications/DIPSStudio.app`):

- **Fieldglass → DIPS Studio**: Choose **DIPS › Open Dataset in DIPS Studio…** to hand off the active experiment directory and stage via `dipsstudio://open?path=...&stage=...`.
- **DIPS Studio → Fieldglass**: Outputs open directly back into Fieldglass via `fieldglass://open?path=...` (with optional `&seams=1`).
- **Quick local runs**: Launch single-stage runs directly inside Fieldglass via **DIPS › Quick Pipeline Runner… (++shift+cmd+d++)**.
