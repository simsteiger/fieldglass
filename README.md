# Fieldglass

A fluorescence microscopy viewer for Apple silicon Macs. Inspect Z-stacks, compare images across processing stages or modalities, and measure regions across channels.

[Get Fieldglass](#installation) · [Quickstart](https://simsteiger.github.io/fieldglass/getting-started/quickstart/) · [File formats](https://simsteiger.github.io/fieldglass/guides/formats-and-workspaces/) · [Keyboard shortcuts](https://simsteiger.github.io/fieldglass/reference/shortcuts/)

![Fieldglass 4-channel fluorescence split-channel view with live histograms and Metal GPU compositing](docs/assets/hero-split-grid.png)

[![CI](https://img.shields.io/github/actions/workflow/status/simsteiger/fieldglass/ci.yml?style=flat-square&label=CI)](.github/workflows/ci.yml)
[![Docs](https://img.shields.io/badge/Docs-GitHub%20Pages-4B5563?style=flat-square)](https://simsteiger.github.io/fieldglass/)
[![macOS 14+ Apple Silicon](https://img.shields.io/badge/macOS-14%2B%20Apple%20Silicon-4B5563?style=flat-square)](#installation)
[![MIT License](https://img.shields.io/badge/License-MIT-4B5563?style=flat-square)](LICENSE)

## Viewing, comparison, and Fiji interoperability

Fieldglass reads 16-bit TIFF, OME-TIFF, BigTIFF, Imaris `.ims`, OME-Zarr, `.npy`, `.nrrd`, `.fgspatial`, and `.fgproject` files natively on macOS. Step through Z-slices, compute Z-projections (`P`), inspect file paths and calibration with Image Info (`I`), or browse folders and multi-file drops (`⌥←`/`⌥→`) while locking contrast (`⌘K`). Switch between Simple and Advanced modes (`⌥⌘E`), and compare processing stages or partner files (`⌘D`) with Split Grid (`G`), Wipe (`W`), and Residual Difference (`D`).

Send the active stack or a lossless 16-bit crop to Fiji (`⇧⌘F`) with display ranges, LUTs, calibration, and ROIs preserved across 8-, 16-, 32-bit, and RGB images. Fieldglass reads and writes Fiji `.roi`, `RoiSet.zip`, and `.lut` files, launches BigWarp refinement, and watches files edited in Fiji.

## ROIs, masks, spots, and datasets

Draw and measure multi-channel ROIs (`⇧⌘R`, measure with `⌥⌘M`), run Metal GPU thresholding and Costes 2D colocalization (`⇧⌘T`), and curate multi-layer 16/32-bit segmentation masks (`⇧⌘M`) from Cellpose/SAM (`⌥⌘C`) or thresholding. Detect and inspect spots (`⇧⌘O`, `⌥⌘O`) with native 2D DoG + Radial Symmetry, ROI-scoped calibrated or interactive Fiji RS-FISH, Spotiflow, `chroma-suite` `_detect/` outputs, a 2D Gaussian PSF & Spot Size visualizer, and a multi-color (2/3/N-color) overlap cluster finder.

Every measurement workspace shares sortable tables with custom saved summarizations (`TSV`, `CSV`, `Markdown`), 50-step Undo/Redo (`⌘Z`), and floating-window keyboard shortcuts. Open any ROI, crop, or cell in an independent window (`⇧⌘N`), save images or crops as lossless 16-bit TIFFs or `.fgproject` packages (`⌘S`), and export calibrated figures alongside spatial compartment and multi-layer measurement bundles (`⌘E`).

## Installation

Requires macOS 14 or newer on Apple silicon and Swift 6 Command Line Tools (`xcode-select --install`). Native Imaris `.ims` support bundles relocatable HDF5 libraries from `h5py` or `FIELDGLASS_HDF5_DIR`:

```bash
git clone https://github.com/simsteiger/fieldglass.git
cd fieldglass
swift test
./scripts/build-app.sh --install
```

See the [Installation guide](https://simsteiger.github.io/fieldglass/getting-started/installation/) for `FIELDGLASS_HDF5_DIR`, Homebrew cask, CLI linking, and optional `~/.fieldglass/env` Python setup. Tagged builds are published on [GitHub Releases](https://github.com/simsteiger/fieldglass/releases).

## Documentation

Full documentation is at [simsteiger.github.io/fieldglass](https://simsteiger.github.io/fieldglass/), covering [Analysis Tools](https://simsteiger.github.io/fieldglass/guides/analysis-tools/), [Fiji Companion](https://simsteiger.github.io/fieldglass/guides/fiji-companion/), [DIPS Workbench](https://simsteiger.github.io/fieldglass/guides/dips-workbench/), [Spatial Companion](https://simsteiger.github.io/fieldglass/guides/spatial-companion/), [MCP](https://simsteiger.github.io/fieldglass/guides/mcp-and-ai-agents/), [CLI & Recipes](https://simsteiger.github.io/fieldglass/reference/cli-and-recipes/), and [Architecture](https://simsteiger.github.io/fieldglass/development/architecture/).

Cite [`CITATION.cff`](CITATION.cff) in publications. Released under the [MIT License](LICENSE).
