<div align="center">

# Fieldglass

**Native Apple Silicon Metal GPU darkroom for multimodal fluorescence microscopy, spatial omics, Fiji interoperability, and `RippeLab/dips`.**

[![Documentation](https://img.shields.io/badge/Docs-GitHub%20Pages-34D399?style=flat-square&logo=materialformkdocs&logoColor=white)](https://simsteiger.github.io/fieldglass/)
[![macOS 14+ Apple Silicon](https://img.shields.io/badge/macOS-14%2B%20Apple%20Silicon-0B0E13?style=flat-square&logo=apple&logoColor=white)](#installation)
[![Swift 6 + Metal](https://img.shields.io/badge/Swift%206-Metal%2012%2B12ch%20r16Uint-38BDF8?style=flat-square&logo=swift&logoColor=white)](https://simsteiger.github.io/fieldglass/development/architecture/)
[![CI](https://img.shields.io/github/actions/workflow/status/simsteiger/fieldglass/ci.yml?style=flat-square&label=CI)](.github/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-F59E0B?style=flat-square)](LICENSE)

*Opens 2 GB `16K × 16K` stitches in `0.41 s` at `725 fps`, renders up to **12 primary + 12 partner channels** natively on Metal, writes Fiji-native 16-bit **`IJMetadata` Composite TIFFs** (`⇧⌘F`), runs **Multi-Layer Masks & CellposeSAM/v3 MPS/GPU** (`⇧⌘M`) alongside **50 ms native Radial-Symmetry / RS-FISH spot calling**, saves portable **`.fgproject` packages**, and inspects cross-modality **spatial omics** (`.fgspatial`).*

<br>

[**Full Documentation Site →**](https://simsteiger.github.io/fieldglass/) &nbsp;·&nbsp; [**Fiji Companion Guide**](https://simsteiger.github.io/fieldglass/guides/fiji-companion/) &nbsp;·&nbsp; [**Benchmarks**](https://simsteiger.github.io/fieldglass/reference/benchmarks/) &nbsp;·&nbsp; [**Install**](#installation)

<br>

<img src="docs/assets/hero-split-grid.png" alt="Fieldglass Metal GPU darkroom showing a synchronized Split-Channel Grid of a 31-slice native Imaris .ims Max Intensity Projection" width="960">

</div>

---

## Why Fieldglass?

Bioimage analysts and microscopists spend hours every week opening multi-gigabyte 16-bit fluorescence stacks just to verify focus, inspect denoising residuals, audit stitched seams, quantify ROIs, or overlay confocal re-imaging onto spatial transcriptomics data. macOS Preview renders 16-bit TIFFs near-black; Fiji and napari take 5–12 seconds to spin up a JVM or Python/Qt runtime and still require manual LUT/contrast setup on every open.

**Fieldglass does not replace Fiji's plugin ecosystem or napari's Python scripting—it is the instant, zero-runtime native GPU darkroom directly in front of them**, written in pure **Swift 6 + Metal (`r16Uint` / `r32Uint` / `r32Float`)** with seamless bidirectional Fiji handoff (`⇧⌘F`) and headless CLI figure reproduction.

```mermaid
flowchart LR
    A["Microscopy & Spatial Data<br/>.ims · OME-TIFF · BigTIFF · OME-Zarr · .npy · .nrrd · .fgspatial"] --> B["FieldglassCore<br/>Pure Swift 6 Codecs & Analysis"]
    B --> C["Metal GPU Compositor<br/>12+12ch r16Uint · 60–1,200 fps"]
    C <--> D["Fiji / ImageJ<br/>RoiSet.zip · .lut · BigWarp · Live Watch"]
    C <--> E["RippeLab/dips & Spatial<br/>Sidecar v1 · Coords v2 · FGPTS001"]
    C --> F["Publication & Data Outputs<br/>PNG · LZW TIFF · 16-bit IJMetadata · .fgproject · TSV/CSV"]
```

---

## Highlights at a Glance

| Capability | Fieldglass (Native Swift 6 + Metal) |
|---|---|
| **Cold Launch & Large Stitches** | **< 0.2 s** cold start · `16,384 × 16,384 × 4 ch` (2.05 GB) opens in **410 ms**, renders at **725 fps**, `0.000 ms` Smart Brightness · `>16K` stitches auto-open as calibrated GPU overviews (`20K × 20K × 4 ch` 3.2 GB @ **719 fps**) |
| **Multiplex GPU Compositor** | **12 primary + 12 partner channels** live on Metal with **Compact Channel Cards**, sidebar channel filter, adaptive dual linear+log+γ histograms, 2-click Smart/Full toggles, and peak-preserving max-mip **3-state HiLo + 65535 Clip (`C`)** |
| **Fiji-Native 16-bit TIFF & Live Bridge** | Writes calibrated **16-bit `IJMetadata` TIFFs** (`50838`/`50839` embedding channel `labl`, `rang`, and 768-byte `luts` with `IFD[0]`-only `ImageDescription`) · native **`.roi` / `RoiSet.zip`**, **`/Applications/Fiji.app/luts/*.lut`** GPU atlas, single-instance `--port7` macro handoff (`⇧⌘F`), lossless **16-bit Crop to Fiji**, **Live BigWarp** CSV sync, and live **`Updated in Fiji`** watcher |
| **Multi-Layer Masks & CellposeSAM/v3** | **Masks & Cellpose Manager (`⇧⌘M`)** for simultaneous multi-layer segmentation (DIPS, **CellposeSAM `cpsam`**, Cellpose v3 `cyto3`/`nuclei`, GPU Threshold, imported `*_mask.tif`) with collision-free layer merge, **Apple Silicon MPS / CUDA GPU** multi-ROI Rect/Oval/Polygon execution with context padding, and instant $O(W\times H)$ per-object multi-channel stats (TSV/CSV) |
| **Native 50 ms Spot Calling & Spotiflow** | Pure-Swift **2D DoG + Radial Symmetry** subpixel spot caller directly on 16-bit planes (full image or multi-ROI) with **RS-FISH CSV** export and universal import for **Spotiflow, RS-FISH, TrackMate, Big-FISH (`axis-0,axis-1`), and AirLocalize** inside the 110k+ Spot Investigator (`⌥⌘O`) |
| **Built-In Explorative Analysis & 5D Curves** | **Multi-ROI Manager (`⇧⌘R`)** (`Rect`, `Oval`, `Polygon`, `Line`, `Points` + raw 16-bit multi-channel `Measure`) · **Live GPU Threshold (`⇧⌘T`)** (`Otsu`, `Triangle`, `Yen`, `Li`, `Moments` + 8-connected Particles) · **2D Colocalization** (`Pearson r`, `Manders M1/M2`, `Li ICQ`) · **5D Time-Series Photobleaching Curves (`F/F₀` + TSV)** · pinnable **9×9 Pixel Matrix** · **5-Mode Z-Projection** |
| **Cross-Modality Spatial Omics** | Inspect **`.fgspatial`** (Xenium + Confocal re-imaging) or any two files (`⌘D`): **Cross-Modality Split Grid**, 12-color collision-free palette, 60 fps **GPU Registration Nudge**, **GPU-instanced `FGPTS001` transcript cloud**, dual 32-bit masks, registration error heatmap, and click-any-cell forensics |
| **Universal Formats & Portable `.fgproject`** | Native Imaris **`.ims`** (bundled HDF5), **OME-TIFF / BigTIFF**, pure-Swift **OME-Zarr (NGFF v0.4)**, **NumPy `.npy`**, **NRRD `.nrrd`**, Bio-Formats cache (`.czi/.nd2/.lif`), **Portable `.fgproject` Packages** (with embedded 16-bit calibrated TIFFs, `rois.zip` & `masks/*.tif`), and **Synchronized Multi-Window (`⌘N` / `⇧⌘Y`)** |
| **Unified Export Studio & Darkroom Ergonomics** | **Export & Crop Studio (`⌘E`)** with publication PNG / LZW TIFF / Fiji-native 16-bit TIFF plus bundled Data/Stats CSV/TSV outputs · **DIPS Process QC (`⌥⌘P`)**, **Stitch Graph (`⌥⌘S`)**, **Raw `.ims` Grid (`⌥⌘I`)**, **3D Z-Ortho (`⌥⌘Z`)** · **Keyboard Shortcuts (`?`)**, **Tabbed Preferences (`⌘,`)**, and native **Undo / Redo (`⌘Z` / `⇧⌘Z`)** |

---

## Apple Silicon Performance Benchmarks

Measured on an **Apple M1 Max (64 GB unified memory)** against real multi-gigabyte calibrated 16-bit BigTIFF stitches rendering into a `2880 × 1800` Retina framebuffer ([full benchmark methodology →](https://simsteiger.github.io/fieldglass/reference/benchmarks/)):

| Stitch Dimensions | File Size | Load + Exact 16-bit Hist | Smart Click | Fit Frame (Metal) | Split Grid (Metal) |
|---|---:|---:|---:|---:|---:|
| **`8,192 × 8,192 × 4 ch`** | 512 MB | **273 ms** | **0.000 ms** | **1.33 ms** (752 fps) | **0.58 ms** (1,724 fps) |
| **`16,384 × 16,384 × 4 ch`** | 2.05 GB | **410 ms** | **0.000 ms** | **1.38 ms** (725 fps) | **0.89 ms** (1,124 fps) |
| **`20,480 × 20,480 × 4 ch`** *(auto 2× overview)* | 3.20 GB | **772 ms** | **0.001 ms** | **1.39 ms** (719 fps) | **0.48 ms** (2,083 fps) |
| **`8,192 × 8,192 × 8 ch`** *(all 8 ch live)* | 1.02 GB | **335 ms** | **0.000 ms** | **1.11 ms** (901 fps) | **0.72 ms** (1,389 fps) |

---

## Live Demos

<table>
  <tr>
    <td width="50%" valign="top">
      <strong>Native 31-Slice Imaris <code>.ims</code> Z-Stack &amp; Parallel MIP</strong><br>
      Scrub full 16-bit <code>.ims</code> Z-volumes and compute 5-mode Z-projections in parallel with bundled <code>libhdf5</code> — zero Bio-Formats wait.<br><br>
      <img src="docs/assets/demo-zstack-mip.gif" alt="Native Imaris .ims Z-stack scrubbing into Max Intensity Projection">
    </td>
    <td width="50%" valign="top">
      <strong>GPU Split Wipe (<code>W</code>) &amp; Signed Residual (<code>D</code>)</strong><br>
      Audit denoising, FFC/CA, Fiji filters, or cross-modality registration at 60 fps with live diverging residuals (<code>1×–10×</code> gain).<br><br>
      <img src="docs/assets/demo-stage-wipe-residual.gif" alt="GPU Split-Curtain Stage Wipe and Signed Residual Difference view">
    </td>
  </tr>
</table>

---

## Feature Showcase

<table>
  <tr>
    <td width="50%" valign="top">
      <strong>Multi-ROI Manager &amp; Multi-Channel Measure (<code>⇧⌘R</code>)</strong><br>
      Draw Rect, Oval, Polygon, Line, or Multi-Point ROIs, quantify raw 16-bit intensity across all Primary + Partner channels in calibrated <code>µm²</code>, copy TSV, or export lossless Fiji <code>RoiSet.zip</code>.<br><br>
      <img src="docs/assets/roi-manager-measure.png" alt="Fieldglass Multi-ROI Manager and raw 16-bit multi-channel Measure table">
    </td>
    <td width="50%" valign="top">
      <strong>Live GPU Thresholding, Particles &amp; 2D Colocalization (<code>⇧⌘T</code>)</strong><br>
      Zero-copy Metal Red/Over-Under/Cyan-Outline threshold preview with Otsu, Triangle, Yen, Li, and Moments auto-thresholders, 8-connected particle counting, and Costes cytofluorograms.<br><br>
      <img src="docs/assets/analysis-studio-threshold.png" alt="Fieldglass Analysis Studio showing GPU Thresholding and 36 detected particles">
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <strong>12-Channel Multiplex &amp; Native Fiji <code>.lut</code> GPU Atlas</strong><br>
      Render up to 12 primary + 12 partner channels natively (here 8-channel <code>.npy</code> with sidebar filter), applying any installed <code>/Applications/Fiji.app/luts/*.lut</code> at 60+ fps on Metal.<br><br>
      <img src="docs/assets/multiplex-8ch-metal.png" alt="8-channel multiplex NumPy stack rendered live on Metal with sidebar channel filter and Fiji LUT picker">
    </td>
    <td width="50%" valign="top">
      <strong>Cross-Modality Split Grid &amp; Spatial Companion (<code>.fgspatial</code>)</strong><br>
      Compare Primary widefield morphology alongside registered multi-channel confocal stacks with 12-color collision-free palettes, GPU nudge, BigWarp sync, and <code>FGPTS001</code> transcript clouds.<br><br>
      <img src="docs/assets/cross-modality-split-grid.png" alt="Cross-Modality Synchronized Split Grid comparing widefield morphology with 4-channel confocal re-imaging">
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <strong>Process QC: Physical FFC &amp; CA Optics (<code>⌥⌘P</code>)</strong><br>
      Dark-offset-subtracted 2D quadratic flat-field domes (<code>R² ≈ 0.99</code>) and 3×3 affine chromatic aberration vectors across single tiles or full stitches.<br><br>
      <img src="docs/assets/process-inspector-ffc-ca.png" alt="DIPS Process Correction Investigator showing FFC dome fit and CA vectors">
    </td>
    <td width="50%" valign="top">
      <strong>Spotiflow 110k+ Subpixel Investigator (<code>⌥⌘O</code>)</strong><br>
      Spatial-hashed spot overlay, live global &amp; per-channel probability sliders, scoped ROI crop map, cross-channel Overlap, and dual 8× PSF loupe.<br><br>
      <img src="docs/assets/spotiflow-investigator.png" alt="Spotiflow Subpixel Spot Investigator with probability histogram and PSF loupe">
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <strong>Stitch Graph &amp; Pre-Stitch Anaglyph Slider (<code>⌥⌘S</code>)</strong><br>
      Inspect Huber IRLS global tile graphs, overlap corridors, and interactive <code>ΔX / ΔY</code> pre-stitch alignment with sub-millisecond live ZNCC.<br><br>
      <img src="docs/assets/demo-prestitch-align.gif" alt="Interactive Pre-Stitch Tile Alignment in Cyan/Magenta Anaglyph">
    </td>
    <td width="50%" valign="top">
      <strong>Live Cyan Outline Contours, ROIs &amp; 9×9 Pixel Matrix</strong><br>
      Simultaneous live GPU threshold outlines, multi-shape ImageJ ROIs, calibrated scale bar, and floating <code>9×9</code> raw <code>uint16</code> pixel matrix.<br><br>
      <img src="docs/assets/gpu-threshold-contours.png" alt="Live Metal GPU threshold cyan outlines with ImageJ ROIs and 9x9 pixel matrix">
    </td>
  </tr>
</table>

---

## Installation

### Option 1 — Homebrew Cask (Recommended)

```bash
brew install --cask packaging/homebrew/fieldglass.rb
```

Installs both `/Applications/Fieldglass.app` and the `fieldglass` CLI tool.

### Option 2 — Prebuilt `.dmg` (Apple Silicon)

Download `Fieldglass-v1.3.0-arm64.dmg` from [GitHub Releases](https://github.com/simsteiger/fieldglass/releases), drag **Fieldglass.app** into `/Applications`, and clear quarantine once for the ad-hoc signed open-source build:

```bash
xattr -dr com.apple.quarantine /Applications/Fieldglass.app
```

### Option 3 — Build from Source (Swift CLT Only — No Xcode Required)

Requires macOS 14+ (Apple Silicon), Swift 6 Command Line Tools (`xcode-select --install`), and Homebrew `hdf5` (`brew install hdf5`):

```bash
git clone https://github.com/simsteiger/fieldglass.git
cd fieldglass
./scripts/build-app.sh --install
```

Link the CLI from **Fieldglass › Install “fieldglass” CLI Tool…** or:

```bash
ln -sf /Applications/Fieldglass.app/Contents/MacOS/Fieldglass /opt/homebrew/bin/fieldglass
```

---

## Headless CLI & Reproducible Display Recipes

Lock display settings across FOVs (`⌘K`), save a deterministic **`.fieldglass.json`** recipe (`⇧⌘S`) or full multimodal **`.fgproject`** workspace (`⌥⌘S`), and reproduce figures identically from Terminal:

```bash
# Calibrated 31-slice .ims Max Intensity Projection
fieldglass --export f7_mip.png --mip --scale-bar sample_F7.ims

# Publication Split-Channel Grid with a saved Display Recipe
fieldglass --export fig1_grid.png --grid --mip --scale-bar \
  --recipe fig1.fieldglass.json sample_F7.ims

# Diverging Signed Residual QC (current - partner at 4x gain)
fieldglass --export residual.png --diff corrected_F7.tif --diff-gain 4 \
  --scale-bar denoised_F7.tif

# Stitched mosaic annotated with overlap corridors & seam confidence
fieldglass --export mosaic_seams.png --seams --scale-bar Fused_multichannel.tif

# Floating QuickView HUD from Terminal
fieldglass --quickview sample_F7.ims
```

---

## Documentation (Hosted via GitHub Pages)

The full searchable documentation site is published automatically from `docs/` via [Material for MkDocs](mkdocs.yml) and [GitHub Actions](.github/workflows/docs.yml):

- [**Documentation Home**](https://simsteiger.github.io/fieldglass/)
- [**Installation & 5-Minute Quickstart**](https://simsteiger.github.io/fieldglass/getting-started/quickstart/)
- [**Darkroom & Large-Stitch Scale Engine**](https://simsteiger.github.io/fieldglass/guides/darkroom-and-scale/)
- [**Native Analysis Tools (Multi-ROI, GPU Threshold, 2D Colocalization)**](https://simsteiger.github.io/fieldglass/guides/analysis-tools/)
- [**Fiji / ImageJ Companion Guide**](https://simsteiger.github.io/fieldglass/guides/fiji-companion/)
- [**DIPS & Spotiflow Workbench Guide**](https://simsteiger.github.io/fieldglass/guides/dips-workbench/)
- [**Cross-Modality Spatial Omics Companion (`.fgspatial`)**](https://simsteiger.github.io/fieldglass/guides/spatial-companion/)
- [**MCP & AI Agent Integration (`fieldglass --mcp`)**](https://simsteiger.github.io/fieldglass/guides/mcp-and-ai-agents/)
- [**Supported Formats & Workspaces**](https://simsteiger.github.io/fieldglass/guides/formats-and-workspaces/)
- [**CLI, Recipes, Shortcuts & Open Sidecar Specs**](https://simsteiger.github.io/fieldglass/reference/cli-and-recipes/)
- [**Architecture & Metal Pipeline**](https://simsteiger.github.io/fieldglass/development/architecture/) · [**Changelog**](CHANGELOG.md) · [**Contributing**](CONTRIBUTING.md)

---

## Testing & Verification

Fieldglass ships with **93 Swift Testing unit & integration tests** and an automated **live AppKit + Metal GPU self-test suite** (`--gui-self-test`, **T1–T19**) capturing Retina screenshots of every renderer mode and workbench subwindow:

```bash
# Run unit & integration tests (0 Swift warnings)
swift test

# Run live AppKit + Metal GPU self-tests (T1-T19) with Retina captures
/Applications/Fieldglass.app/Contents/MacOS/Fieldglass --gui-self-test /tmp/fieldglass-selftest

# Package distributable arm64 DMG + SHA-256
./scripts/package-dmg.sh 1.3.0
```

---

## Citation & License

If you use Fieldglass in your microscopy workflow or publication, you can cite it via [`CITATION.cff`](CITATION.cff) (or GitHub's **Cite this repository** button).

Released under the [MIT License](LICENSE) — © 2026 Simon Steiger.
