# Fieldglass

A fluorescence microscopy viewer for Apple silicon Macs. Inspect a Z-stack, compare a processed image with its source, and measure the same region across channels.

[Get Fieldglass](#installation) · [First measurement](https://simsteiger.github.io/fieldglass/getting-started/quickstart/) · [File formats](https://simsteiger.github.io/fieldglass/guides/formats-and-workspaces/) · [Keyboard shortcuts](https://simsteiger.github.io/fieldglass/reference/shortcuts/)

![Fieldglass split-channel view of a 31-slice Imaris Z-stack](docs/assets/hero-split-grid.png)

[![CI](https://img.shields.io/github/actions/workflow/status/simsteiger/fieldglass/ci.yml?style=flat-square&label=CI)](.github/workflows/ci.yml)
[![Docs](https://img.shields.io/badge/Docs-GitHub%20Pages-4B5563?style=flat-square)](https://simsteiger.github.io/fieldglass/)
[![macOS 14+ Apple Silicon](https://img.shields.io/badge/macOS-14%2B%20Apple%20Silicon-4B5563?style=flat-square)](#installation)
[![MIT License](https://img.shields.io/badge/License-MIT-4B5563?style=flat-square)](LICENSE)

## Opening and browsing microscopy files

Fieldglass opens 16-bit TIFF, OME-TIFF, BigTIFF, Imaris `.ims`, OME-Zarr, `.npy`, `.nrrd`, `.fgspatial`, and `.fgproject` files directly on macOS. Step through Z-slices, compute Z-projections (`P`), or open a folder and drop multiple multichannel files to browse across fields of view with `⌥←`/`⌥→` while preserving contrast (`⌘K`). Simple mode (`⌥⌘E`) keeps the interface focused on channels and contrast; Advanced mode opens layers and analysis tools.

## Comparison and Fiji interoperability

Inspect processing stages or paired acquisitions with Synchronized Split Grid (`G`), Wipe (`W`), and Residual Difference (`D`), or load any second image for side-by-side comparison (`⌘D`). Send the current view or a crop to Fiji (`⇧⌘F`) as a calibrated 16-bit composite TIFF with LUTs and display ranges preserved. Fieldglass also reads and writes Fiji `.roi`, `RoiSet.zip`, and `.lut` files.

## Reproducible measurements

Draw and measure multi-channel ROIs (`⇧⌘R`, measure with `⌥⌘M`), manage multi-layer segmentation masks (`⇧⌘M`) from Cellpose/SAM or threshold layers, and run spot detection and inspection (`⇧⌘O`, `⌥⌘O`). Add calibrated scale bars and export lossless figures alongside measurement tables (`⌘E`), or save a self-contained `.fgproject` package (`⌃⌘S`) to reopen the same view later.

## Installation

Fieldglass requires macOS 14 or newer on Apple silicon and Swift 6 Command Line Tools (`xcode-select --install`). Native Imaris `.ims` support uses HDF5 libraries discovered from `h5py` or `FIELDGLASS_HDF5_DIR`:

```bash
git clone https://github.com/simsteiger/fieldglass.git
cd fieldglass
swift test
./scripts/build-app.sh --install
```

If `h5py` is not on your `PATH`, install it in a temporary virtual environment and pass `FIELDGLASS_HDF5_DIR` to `build-app.sh`; see the [Installation guide](https://simsteiger.github.io/fieldglass/getting-started/installation/) for details and CLI setup. Tagged builds, when published, are posted on [GitHub Releases](https://github.com/simsteiger/fieldglass/releases).

## Documentation

Full documentation is at [simsteiger.github.io/fieldglass](https://simsteiger.github.io/fieldglass/), covering [Architecture](https://simsteiger.github.io/fieldglass/development/architecture/), [Benchmarks](https://simsteiger.github.io/fieldglass/reference/benchmarks/), [DIPS Workbench](https://simsteiger.github.io/fieldglass/guides/dips-workbench/), [Spatial Imaging](https://simsteiger.github.io/fieldglass/guides/spatial-companion/), [MCP](https://simsteiger.github.io/fieldglass/guides/mcp-and-ai-agents/), and [CLI & Recipes](https://simsteiger.github.io/fieldglass/reference/cli-and-recipes/).

Cite [`CITATION.cff`](CITATION.cff) when referencing Fieldglass in publications. Released under the [MIT License](LICENSE).
