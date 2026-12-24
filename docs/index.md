---
hide:
  - navigation
---

<div class="fg-hero" markdown>

# Fieldglass

A fluorescence microscopy viewer for Apple silicon Macs. Inspect a Z-stack, compare a processed image with its source, and measure the same region across channels.

[Get Fieldglass](getting-started/installation.md){ .md-button .md-button--primary }
[First measurement](getting-started/quickstart.md){ .md-button }
[File formats](guides/formats-and-workspaces.md){ .md-button }
[Keyboard shortcuts](reference/shortcuts.md){ .md-button }

<br><br>

![Fieldglass split-channel view of a 31-slice Imaris Z-stack](assets/hero-split-grid.png)

</div>

---

## Overview

Fieldglass is a native macOS application for 16-bit fluorescence microscopy, designed to sit alongside Fiji/ImageJ and Python analysis pipelines. Open single stacks or browse folders while preserving contrast (`⌘K`), switch between Simple viewing and Advanced analysis (`⌥⌘E`), and export calibrated figures and measurement tables from the GUI or CLI.

<div class="fg-grid" markdown>

<div class="fg-card" markdown>
### :material-image-filter-frames: Viewing & large images
Browse folders or dropped multichannel files with `⌥←`/`⌥→`, lock contrast across fields of view (`⌘K`), switch between Simple and Advanced modes (`⌥⌘E`), and compare images with Split Grid (`G`), Wipe (`W`), and Residual Difference (`D`).
[Viewing & scale guide →](guides/darkroom-and-scale.md)
</div>

<div class="fg-card" markdown>
### :material-connection: Fiji / ImageJ interoperability
Send the current view or a calibrated 16-bit crop to Fiji (`⇧⌘F`) with LUTs and display ranges preserved, read and write `.roi` and `RoiSet.zip` files, load `.lut` palettes, and watch files for edits made in Fiji.
[Fiji companion guide →](guides/fiji-companion.md)
</div>

<div class="fg-card" markdown>
### :material-chart-scatter-plot: Measurements, masks & spots
Draw and measure multi-channel ROIs (`⇧⌘R`, measure with `⌥⌘M`), manage segmentation layers (`⇧⌘M`) from Cellpose/SAM or thresholding, run spot detection and inspection (`⇧⌘O`, `⌥⌘O`), and inspect 2D colocalization (`⇧⌘T`).
[Analysis tools guide →](guides/analysis-tools.md)
</div>

<div class="fg-card" markdown>
### :material-layers-triple: Formats & `.fgproject` packages
Read 16-bit TIFF, OME-TIFF, BigTIFF, Imaris `.ims`, OME-Zarr, `.npy`, `.nrrd`, and `.fgspatial` files. Save self-contained `.fgproject` packages (`⌃⌘S` / `⌃⌘O`) with display settings, ROIs, masks, and spots.
[Formats & workspaces →](guides/formats-and-workspaces.md)
</div>

<div class="fg-card" markdown>
### :material-microscope: DIPS & Spotiflow workbench
Optional `RippeLab/dips` inspectors for flat-field and chromatic aberration QC (`⌥⌘P`), stitch graph and seam review (`⌥⌘S`), raw `.ims` tile grids (`⌥⌘I`), Spotiflow PSF inspection (`⌥⌘O`), and 3D Z-ortho views (`⌥⌘Z`).
[DIPS workbench guide →](guides/dips-workbench.md)
</div>

<div class="fg-card" markdown>
### :material-crosshairs-gps: Spatial imaging companion
Inspect paired spatial transcriptomics and confocal re-imaging bundles (`.fgspatial`) with transcript overlays, dual segmentation masks, registration nudging, BigWarp landmark sync, and per-cell inspection.
[Spatial companion guide →](guides/spatial-companion.md)
</div>

</div>

---

## Reference & automation

- [CLI, display recipes & URL scheme](reference/cli-and-recipes.md) — headless figure export and reproducible display recipes.
- [MCP & AI agent integration](guides/mcp-and-ai-agents.md) — inspect images and measurements from external tools via `fieldglass --mcp`.
- [Apple silicon benchmarks](reference/benchmarks.md) — measured load times and frame timings on multi-gigabyte stitches.
- [Architecture](development/architecture.md) — Swift 6 core codecs, Metal rendering pipeline, and module layout.

---

## Build from source

Fieldglass requires macOS 14 or newer on Apple silicon and Swift 6 Command Line Tools (`xcode-select --install`). Native Imaris `.ims` support uses HDF5 libraries discovered from `h5py` or `FIELDGLASS_HDF5_DIR`:

```bash
git clone https://github.com/simsteiger/fieldglass.git
cd fieldglass
swift test
./scripts/build-app.sh --install
```

See the [Installation guide](getting-started/installation.md) for `FIELDGLASS_HDF5_DIR` setup and optional Python environment configuration, or check [GitHub Releases](https://github.com/simsteiger/fieldglass/releases) for tagged builds when published.
