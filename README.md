<div align="center">

# Fieldglass

**Native macOS Apple Silicon Metal GPU darkroom, QuickView companion, and `RippeLab/dips` workbench for 16-bit fluorescence microscopy.**

[![macOS 14+ Apple Silicon](https://img.shields.io/badge/macOS-14%2B%20Apple%20Silicon-0B0E13?style=flat-square&logo=apple&logoColor=white)](#installation)
[![Swift 6 + Metal](https://img.shields.io/badge/Swift%206-Metal%20r16Uint-34D399?style=flat-square&logo=swift&logoColor=white)](ARCHITECTURE.md)
[![Formats](https://img.shields.io/badge/Formats-.ims%20%7C%20OME--TIFF%20%7C%20ImageJ%20%7C%20BigTIFF-38BDF8?style=flat-square)](#supported-formats)
[![License: MIT](https://img.shields.io/badge/License-MIT-F59E0B?style=flat-square)](LICENSE)

*Opens 266 MB Imaris `.ims` Z-stacks natively in half a second, previews 2.2 GB multi-tile `.ims` acquisitions in a stage-calibrated grid in < 1 s, compares denoising/stitching stages live on Metal, investigates Spotiflow detections & Cellpose masks, and hands off cleanly to Fiji.*

<br>

<img src="docs/assets/hero-split-grid.png" alt="Fieldglass Metal GPU darkroom showing a synchronized 2x2 Split-Channel Grid of a 31-slice native Imaris .ims Max Intensity Projection" width="960">

</div>

---

## Why Fieldglass?

Microscopists spend hours every week opening 16-bit fluorescence TIFFs and Imaris `.ims` stacks just to check focus, audit flat-field / Noise2Void denoising, inspect stitched seams, check Spotiflow detections, or assemble consistent multi-panel figures. macOS Preview renders 16-bit scientific TIFFs near-black; Fiji and napari take 5–12 seconds to spin up a JVM or Python/Qt runtime and still require manual LUT/contrast setup on every open.

**Fieldglass is not a replacement for Fiji's plugin ecosystem or napari's Python scripting—it is the instant native darkroom in front of them**, built from scratch in **Swift 6 + Metal (`r16Uint`)** with zero Python/Qt/JVM runtime overhead and one-key macro handoff straight to Fiji (`⇧⌘F`).

| Capability | **Fieldglass** (Native macOS Metal) | **napari** (Python / Qt) | **Fiji / ImageJ** (Java / AWT) |
|---|---|---|---|
| **Cold launch** | **< 0.2 s** native binary | 4–10 s Python + Qt | 4–8 s JVM |
| **Native Imaris `.ims` (HDF5)** | **Built-in** (`libhdf5` bundled, lazy Z/T, `< 1 s`) | External reader plugin | Bio-Formats dialog (5–15 s) |
| **Pre-stitch multi-tile `.ims` stage grid** | **Built-in** (9 tiles / 2.2 GB in `0.9 s` via pyramid + stage extents) | Manual scripting | Manual Grid/Collection Stitcher |
| **16-bit GPU downsampling & pixel zoom** | **Compute mean/max mipmaps + integer-snapped `100%–3200%` + pixel grid** | VisPy / bilinear | CPU / nearest |
| **Stage QC: Split Wipe (`W`) & Residual (`D`)** | **Built-in 60 fps Metal shader (`1×–10×` diverging diff)** | Manual layer math | Image Calculator |
| **Process QC: Physical FFC & CA Optics (`⌥⌘P`)** | **Built-in** (dark-offset `B₀` + 2D quadratic gain dome `R²`, 3×3 affine CA vector field, per-tile & Full Stitch curtain/morph slider) | None | None |
| **Stitch Seams, Huber IRLS Graph & Pre-Stitch Slider** | **Built-in** (overlap corridors, `ΔX/ΔY` anaglyph slider, live ZNCC, decluttered dark-glass pills) | None | None |
| **Spotiflow Subpixel Investigator, Live `p` & Overlap** | **Built-in** (110k+ spot spatial-hashed canvas, live global & per-channel `p` sliders, scoped ROI/Cell crop map, cross-channel colocalization `Overlap` + Dual 8× PSF Loupe, multi-run A↔B compare) | Manual points layer | Manual ROI overlay |
| **3D Orthogonal Z-View & Oblique Line-Z (`⌥⌘Z`)** | **Built-in** (pixel-aligned XY/XZ/YZ & oblique Line-Z from `.ims`/Z-stack or reverse-mapped 2D stitch, **Cutout-Local Smart** 2-click revert, Merge/Screen/Max/Split modes, per-channel B/W/γ/tint/LUT) | External slicer | Orthogonal Views |
| **Publication Export & Crop Studio (`⌘E`)** | **Built-in** (interactive crop box, **Color + Channel Name Legend**, calibrated scale bar, Split Grid, Overview + Inset, Per-Channel batch, lossless **Raw 16-bit TIFF**) | Manual script | Flatten + Save |
| **Native Resizable Multi-Window Darkroom** | **Built-in** (real macOS `NSWindow` subwindows — resize, move across monitors, open Spotiflow + 3D Z side-by-side, instant `⌘Q`/`⌘W`/`Esc`) | Dock widgets | Multi-frame AWT |
| **Smart Brightness (`⇧A`), Full (`⇧F`), HiLo Clip (`C`) & Histograms** | **Deterministic 2-click Smart & Full toggles, 3-state HiLo+65535 GPU max-mip clip, Fiji linear+log+γ histogram, Welcome Recent Files/Folders** | Manual sliders | Auto B&C |
| **SMB/NAS Instant Loading & Remote-Safe Quick Look** | **Two-phase async load (image first, DIPS metadata in background + `Skip`), embedded `.ims` thumbs, bottleneck HUD** | Blocks on full scan | Blocks on Bio-Formats |
| **Cross-FOV Contrast Lock & Reproducible Recipes** | **`⌘K` lock + `.fieldglass.json` + headless CLI** | Manual script | Macro recording |
| **Instant Finder QuickView + Single-Instance Fiji (`⇧⌘F`)** | **Floating HUD + single-instance port-7 Fiji macro handoff** | None | Native |

---

## Live Demos

### 1. Native Imaris `.ims` 31-Slice Z-Stack & Parallel Max Intensity Projection
Scrub full 16-bit Imaris `.ims` Z-volumes smoothly and project 31-slice 3-channel MIPs in parallel—zero Bio-Formats wait, zero Python environment.

<p align="center">
  <img src="docs/assets/demo-zstack-mip.gif" alt="Native 266 MB Imaris .ims 31-slice Z-stack scrubbing into Max Intensity Projection in Fieldglass" width="880">
</p>

### 2. GPU Split-Curtain Stage Wipe (`W`) & Signed Denoising Residual (`D`)
Audit Noise2Void denoising or FFC/CA correction in real time on the GPU: wipe `Corrected ◀┃▶ Denoised` at 60 fps, then flip to diverging **Signed Residual** (`Blue = removed noise`, `Amber/Red = positive residual / potential signal amplification`) with `1×–10×` gain.

<p align="center">
  <img src="docs/assets/demo-stage-wipe-residual.gif" alt="GPU Split-Curtain Stage Wipe and Signed Residual Difference view comparing Corrected vs Denoised stages" width="880">
</p>

### 3. Interactive Pre-Stitch Seam Alignment & Huber IRLS Graph Optimization
Slide raw pre-stitch tiles against each other across the exact overlap corridor in **Cyan/Magenta Anaglyph** (aligned structures lock into **crisp white**) or **Split Curtain**, with sub-millisecond live **ZNCC `r`** correlation and 1-click **Nominal → Pairwise → Graph-Optimized** presets.

<p align="center">
  <img src="docs/assets/demo-prestitch-align.gif" alt="Interactive Pre-Stitch Tile Alignment sliding Cyan Tile A and Magenta Tile B into crisp White Huber IRLS alignment" width="840">
</p>

---

## Feature Showcase

<table>
  <tr>
    <td width="50%" valign="top">
      <strong>Process QC: Physical FFC &amp; CA Investigator (<code>⌥⌘P</code>)</strong><br>
      Audit <code>dips process</code> per tile (<code>F0..F8</code>) or across the <strong>Final Stitch</strong>. Fits dark-offset-subtracted 2D quadratic flat-field domes (<code>I<sub>corr</sub> = g(x,y)·(I<sub>raw</sub> − B₀)</code>, <code>R² ≈ 0.99</code>) and 3×3 gradient-ZNCC chromatic aberration shift vectors with interactive Curtain, Morph, Move, and FFC Gain modes.<br><br>
      <img src="docs/assets/process-inspector-ffc-ca.png" alt="DIPS Process Correction Investigator showing physical 2D quadratic FFC dome fit and radial chromatic aberration shift vectors">
    </td>
    <td width="50%" valign="top">
      <strong>HiLo Clip (<code>C</code>), Smart Brightness (<code>⇧A</code>) &amp; Dual Histograms</strong><br>
      GPU peak-preserving max-mipmaps keep crushed blacks (Blue), clipped highlights (Red-Orange), and 65535 sensor saturation (Magenta) visible at any zoom. Histograms pair outlier-capped linear bars with a subtle log ghost, live B→W (<code>γ</code>) curve, and <code>0-pad</code> exclusion.<br><br>
      <img src="docs/assets/clip-hilo-histograms.png" alt="3-state HiLo Clip overlay, zoom-adaptive Spotiflow micro-dots, and Fiji-style dual linear+log+gamma histograms">
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <strong>Raw <code>.ims</code> Pre-Stitch Stage Grid (<code>⌥⌘I</code>)</strong><br>
      Click <code>IMS</code> in the DIPS stepper to preview all stitchable raw <code>.ims</code> tiles positioned by exact microscope stage extents (<code>ExtMin/ExtMax</code>)—9 tiles (2.23 GB) loaded in <code>0.9 s</code> via Imaris pyramid levels. Click any tile to open its full 3D stack.<br><br>
      <img src="docs/assets/ims-pre-stitch-grid.png" alt="9 raw Imaris .ims tiles positioned in a 3x3 stage mosaic preview before stitching">
    </td>
    <td width="50%" valign="top">
      <strong>Exact Overlap Corridors &amp; Seam QC (<code>S</code>)</strong><br>
      Overlays true DIPS column-snake tile footprints (<code>F0..F8</code>), translucent pixel overlap corridors (<code>tileA ∩ tileB</code>), and clickable confidence + Huber IRLS residual pills directly onto multi-channel mosaics.<br><br>
      <img src="docs/assets/stitch-seams-corridors.png" alt="4-channel stitched mosaic with exact translucent overlap corridors and clickable seam confidence pills">
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <strong>Stitch Graph &amp; Pre-Stitch Inspector (<code>⌥⌘S</code>)</strong><br>
      Inspect the full Huber IRLS global placement graph with <code>4×</code> stage drift vectors, then audit any seam's raw pre-stitch tiles interactively with <code>ΔX / ΔY</code> sliders, Anaglyph/Curtain/Diff modes, and live ZNCC (<code>0.52 → 0.99</code>).<br><br>
      <img src="docs/assets/stitch-graph-prestitch.png" alt="DIPS Stitch Graph Optimization map alongside live Cyan/Magenta Pre-Stitch Overlap Inspector">
    </td>
    <td width="50%" valign="top">
      <strong>Spotiflow Subpixel Investigator (<code>O</code> / <code>⌥⌘O</code>)</strong><br>
      Auto-discovers <code>_spots/*_spots.csv</code> and <code>*_spots_heatmap.tif</code> (or loads any <code>spotiflow-predict</code> CSV). Filter live with a 32-bin probability histogram, inspect subpixel PSFs in a <code>37×37 px</code> loupe with heatmap blend, rank spots per Cellpose cell, and export filtered CSVs.<br><br>
      <img src="docs/assets/spotiflow-investigator.png" alt="Spotiflow Subpixel Spot Investigator with 32-bin probability histogram and magnified PSF loupe">
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <strong>Calibrated Ruler &amp; Live Line Profile (<code>R</code>)</strong><br>
      Measure distances in calibrated <code>µm</code>, pixels, and angle with a real-time Bresenham multi-channel raw <code>uint16</code> intensity plot, synchronized hover dot, and one-click <code>Copy CSV</code>.<br><br>
      <img src="docs/assets/ruler-line-profile.png" alt="Calibrated micrometer ruler and live multi-channel Bresenham intensity line profile">
    </td>
    <td width="50%" valign="top">
      <strong>Cellpose Cell Inspector &amp; GPU Halo (<code>M</code>)</strong><br>
      Click any segmented cell to highlight it with a crisp GPU halo and inspect morphology, signal profiles, per-channel SNR/bleed from <code>dips stats</code> CSVs, and per-cell Spotiflow spot counts.<br><br>
      <img src="docs/assets/cell-inspector.png" alt="Click-to-inspect Cellpose cell with GPU halo and per-cell DIPS quantitative statistics card">
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <strong>Pixel-Perfect Zoom &amp; Pixel Grid (<code>100%–3200%</code>)</strong><br>
      Compute-generated mean/max mipmaps eliminate aliasing when zoomed out; integer-snapped texels at <code>≥ 100%</code> with a crisp 1-px pixel grid at <code>≥ 800%</code> keep raw PSF pixels razor sharp.<br><br>
      <img src="docs/assets/zoom-1600-pixelgrid.png" alt="1600 percent pixel-perfect zoom with 1-px pixel grid over fluorescence PSF">
    </td>
    <td width="50%" valign="top">
      <strong>Instant Floating QuickView HUD</strong><br>
      Instant 16-bit false-color preview from Finder Services, menu bar, or CLI (<code>--quickview</code>) with LUT/preset switching, sibling channel stacking, Z-scrubbing, and <code>Return</code> promotion into full darkroom mode.<br><br>
      <img src="docs/assets/quickview-ims.png" alt="Floating QuickView HUD rendering a native Imaris .ims stack with channel and Z controls">
    </td>
  </tr>
</table>

---

## Supported Formats

- **Imaris `.ims` (HDF5)** — Native C-API reader (`libhdf5` bundled inside `Fieldglass.app`), logical `ImageSizeZ` padding clamp, lazy Z/T hyperslab loading, fast `ResolutionLevel 2` pyramid stage-grid previews, physical XY/Z calibration, excitation wavelengths, and channel colors.
- **OME-TIFF & ImageJ Hyperstacks (`.tif`, `.tiff`, BigTIFF)** — Classic & 64-bit BigTIFF lazy IFD indexing, `CZT`/`XYZCT` axis parsing, ImageJ `50838/50839` metadata, Deflate/Zlib + horizontal predictor, PackBits, LZW, globally-normalized `Float32` MIP, and standard RGB(A) photo fallback.
- **Multi-File Channel Stacks** — Auto-discovers wavelength siblings (`405 / 445 / 488 / 514 / 561 / 594 / 637 / 647 nm`) in both stage-first (`_corrected/_405/`) and wavelength-first (`_405/_corrected/`) layouts, with smart 3-channel tinting (637 nm renders Magenta alongside 405 Blue + 488 Green).
- **Cellpose Label Masks, DIPS Provenance & Spotiflow** — `*_mask.tif` (Glasbey outlines or standalone), `experiment.yaml`, `stitching_metadata.json`, `denoise_qc.csv`, `*_mask_stats.csv`, and `_spots/*_spots.csv` + `*_spots_heatmap.tif`.

---

## Installation

### Option 1 — Download Prebuilt `.dmg` (Apple Silicon)
Download `Fieldglass-v1.2.0-arm64.dmg` from [Releases](../../releases), open it, and drag **Fieldglass.app** into `/Applications`.

> **First launch (ad-hoc signed open-source build):** Right-click `Fieldglass.app` → **Open**, or run `xattr -dr com.apple.quarantine /Applications/Fieldglass.app`.
>
> **Intel / AMD-GPU Mac support:** The Metal shaders and discrete-GPU `.managed` readback sync support Intel Macs with AMD Radeon Pro / Vega / W5700X / W6800X GPUs on macOS 14+ (Sonoma). Build a Universal2 binary with `swift build -c release --arch arm64 --arch x86_64` (plus Homebrew `hdf5` in `/usr/local/lib/libhdf5.dylib` for `.ims` files).

### Option 2 — Build from Source (Swift Command Line Tools Only — No Xcode Required)
Requirements: macOS 14+ (Apple Silicon), Apple Swift 6.0+ Command Line Tools (`xcode-select --install`), and Homebrew `hdf5` (`brew install hdf5`) for native `.ims` bundling.

```bash
git clone git@github.com:simsteiger/fieldglass.git
cd fieldglass
./scripts/build-app.sh --install
```

This compiles `FieldglassCore` + `FieldglassApp` in release mode, bundles and signs `libhdf5.310.dylib` + `libz.1.3.1.dylib` inside `Contents/Frameworks/`, builds both Quick Look extensions, verifies strict code signatures, gracefully stops any older Fieldglass process, and atomically installs `/Applications/Fieldglass.app`.

Install the `fieldglass` CLI symlink from the menu bar (**Fieldglass › Install “fieldglass” CLI Tool…**) or manually:

```bash
ln -sf /Applications/Fieldglass.app/Contents/MacOS/Fieldglass /opt/homebrew/bin/fieldglass
```

---

## Headless CLI & Reproducible Display Recipes

Lock contrast across FOVs in the GUI with **`⌘K`**, export your exact B/W bounds, gamma, LUTs, and tints to a **`.fieldglass.json`** recipe (**`⇧⌘S`**), and regenerate identical publication figures from the terminal:

```bash
# Calibrated 31-slice .ims Max Intensity Projection
fieldglass --export f7_mip.png --mip --scale-bar sample_F7.ims

# Publication 2x2 Split-Channel Grid with a saved Display Recipe
fieldglass --export fig1_grid.png --grid --mip --scale-bar \
  --recipe fig1.fieldglass.json sample_F7.ims

# Denoising Signed Residual QC map (current - partner at 4x gain)
fieldglass --export residual.png --diff corrected_F7.tif --diff-gain 4 \
  --scale-bar denoised_F7.tif

# Stitched mosaic annotated with exact overlap corridors & seam confidence
fieldglass --export mosaic_seams.png --seams --scale-bar Fused_multichannel.tif

# Instant QuickView HUD from terminal
fieldglass --quickview sample_F7.ims
```

---

## Keyboard Shortcuts

| Key | Action | Key | Action |
|---|---|---|---|
| **`1`–`6`** / **`⌥1`–`⌥6`** | Toggle / Solo channel 1–6 | **`W`** / **`D`** | GPU Stage Wipe / Signed Residual |
| **`A`** / **`⇧A`** / **`⇧F`** / **`L`** / **`C`** | Auto 1–99% / Smart / Full / Log γ / HiLo Clip | **`Space`** | Blink DIPS Stage or Raw sibling |
| **`0`** / **`⌘1`** / **`+`** **`-`** | Fit / 1:1 Actual Size / Integer zoom ladder | **`M`** / **`S`** / **`O`** | Masks / Stitch Seams / Spotiflow Spots |
| **`G`** / **`R`** / **`X`** / **`B`** | Split Grid / Ruler (2-click + 2D) / Crop ROI / Scale Bar | **`⌥⌘I`** / **`⌥⌘S`** / **`⌥⌘O`** / **`⌥⌘P`** / **`⌥⌘Z`** | IMS Grid / Pre-Stitch / Spotiflow / Process QC / 3D Z-View |
| **`[`** **`]`** / **`{`** **`}`** / **`P`** / **`\`** | Z slice / Time frame / MIP / Cine play | **`⇧⌘D`** / **`i`** | Live DIPS Pipeline Runner / Provenance Popover |
| **`⌘K`** / **`⇧⌘S`** / **`⌥⌘R`** | Lock Contrast / Save Recipe / Apply Recipe | **`⇧⌘F`** | Open in Fiji (windowless `.ims` / Composite macro) |
| **`⌘L`** / **`Tab`** / **`Esc`** | Load Siblings / Clean View / Clear overlays or close subwindow | **`⌘E`** / **`⇧⌘E`** / **`⇧⌘C`** | Export & Crop Studio / Quick PNG / Copy Composite |

> **Alfred-safe by design:** `⌥Space` is intentionally never registered. Configure an optional global QuickView shortcut (`⌃Space`, `⌥Q`, `⌃⌥Space`, or `Off`) from the menu bar icon.

---

## Documentation

- [**User Guide**](docs/USER_GUIDE.md) — Adaptive histograms, LUTs, pixel-perfect zoom, ruler & line profile, cine playback, QuickView HUD, and macro-powered Fiji handoff.
- [**RippeLab/dips & Spotiflow Workbench Guide**](docs/DIPS_WORKFLOW.md) — 6-step stepper, raw `.ims` stage grid, GPU Wipe/Residual QC, Huber IRLS Stitch Graph & Pre-Stitch Inspector, Spotiflow Investigator, Cellpose Inspector, and live DIPS runner.
- [**Display Recipes & CLI Reference**](docs/RECIPES_AND_CLI.md) — `.fieldglass.json` schema, batch export flags, and `fieldglass://` URL scheme.
- [**Open Sidecar Spec v1 & Spatial/Xenium Roadmap**](docs/SIDECAR_AND_ROADMAP.md) — `fieldglass-sidecar/v1` contract for DIPS & external tools, plus the cross-modality spatial transcriptomics + confocal re-imaging QC plan.
- [**Architecture**](ARCHITECTURE.md) — Module map, runtime MSL Metal pipeline, HDF5 bundling, and CLT build architecture.

---

## Testing & Verification

Fieldglass includes both a Swift Testing suite (**68 tests across 13 suites**) and an automated **live AppKit + Metal GPU self-test suite** (`--gui-self-test`, **91 checks**) that verifies buffer purging on window close, zero stale frame flash on reopen, native resizable multi-window management & `⌘Q` quit, instant two-phase loading, native `.ims` Z/MIP rendering, Split Grid, 2-click Ruler + 2D Strip Profile, GPU Wipe/Residual, Decoupled Stitch (Huber IRLS) & Physical FFC/CA Process QC, Pre-Stitch Graph Inspector, Raw `.ims` Tile Grid, Per-Channel Spotiflow `p` + Colocalization + Scoped ROI Investigator, 3D Orthogonal Z-View (Cutout-Local Smart + Split Merge) & Line-Z, Publication Export & Crop Studio, HiLo Clip, and single-instance Fiji handoff:

```bash
# Run unit & integration tests (Command Line Tools)
swift test -Xswiftc -load-plugin-library \
  -Xswiftc /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing/libTestingMacros.dylib

# Run live AppKit + Metal GPU self-tests with Retina screenshots
fieldglass --gui-self-test /tmp/fieldglass-selftest

# Package distributable arm64 DMG + SHA-256
./scripts/package-dmg.sh 1.2.0
```

### Note on macOS Finder Quick Look
Fieldglass ships signed `FieldglassQuickLook.appex` and `FieldglassThumbnail.appex` extensions for `com.bitplane.imaris` and `public.tiff`. On macOS 15+, Apple's built-in `Image.qlgenerator` takes precedence over third-party plugins for `public.tiff`. Use **Finder › Services › QuickView in Fieldglass**, the menu bar companion, or `fieldglass --quickview` for guaranteed instant 16-bit false-color previews with zero Spotlight delay.

---

## License

MIT License — © 2026 Simon Steiger.
