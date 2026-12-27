---
hide:
  - navigation
---

<div class="fg-hero" markdown>

# Fieldglass

A fluorescence microscopy viewer for Apple silicon Macs. Inspect Z-stacks, compare images across processing stages or modalities, and measure regions across channels.

[Get Fieldglass](getting-started/installation.md){ .md-button .md-button--primary }
[First measurement](getting-started/quickstart.md){ .md-button }
[File formats](guides/formats-and-workspaces.md){ .md-button }
[Keyboard shortcuts](reference/shortcuts.md){ .md-button }

<br><br>

![Fieldglass 4-channel fluorescence split-channel view with live histograms and Metal GPU compositing](assets/hero-split-grid.png)

</div>

---

## Overview

Fieldglass is a native macOS application for 16-bit fluorescence microscopy, designed to sit alongside Fiji/ImageJ and Python analysis pipelines. Open single stacks or browse folders while preserving contrast (`⌘K`), inspect file paths and calibration with Image Info (`I`), switch between Simple viewing and Advanced analysis (`⌥⌘E`), and save lossless 16-bit datasets (`⌘S`) or calibrated figures and measurement tables (`⌘E`) from the GUI or CLI.

<div class="fg-grid" markdown>

<div class="fg-card" markdown>
### :material-image-filter-frames: Viewing, cropouts & scale
Browse folders or dropped multichannel files (`⌥←`/`⌥→`), lock contrast across fields of view (`⌘K`), inspect Image Info (`I`), open any ROI or cell in an independent window (`⇧⌘N`), trim black stitch borders, and compare images with Split Grid (`G`), Wipe (`W`), and Residual Difference (`D`).
[Viewing & scale guide →](guides/darkroom-and-scale.md)
</div>

<div class="fg-card" markdown>
### :material-connection: Fiji / ImageJ interoperability
Send 8-, 16-, 32-bit, or RGB stacks and lossless 16-bit crops to Fiji (`⇧⌘F`) with LUTs, display ranges, calibration, and ROIs preserved. Run calibrated or interactive Fiji RS-FISH, launch BigWarp refinement, load `.lut` palettes, and watch files edited in Fiji.
[Fiji companion guide →](guides/fiji-companion.md)
</div>

<div class="fg-card" markdown>
### :material-chart-scatter-plot: Measurements, masks, spots & compartments
Measure multi-channel ROIs (`⇧⌘R`, `⌥⌘M`), curate multi-layer 16/32-bit masks (`⇧⌘M`) with Cellpose 4.3 (`⌥⌘C`), run Metal GPU thresholding and Costes 2D colocalization (`⇧⌘T`), analyze spots with the 2D Gaussian PSF visualizer and multi-color (2/3/N-color) overlap cluster finder (`⇧⌘O`, `⌥⌘O`), summarize any table with saved presets, and export spatial compartment bundles (`⌘E`).
[Analysis tools guide →](guides/analysis-tools.md)
</div>

<div class="fg-card" markdown>
### :material-layers-triple: Formats, datasets & `.fgproject`
Read 16-bit TIFF, OME-TIFF, BigTIFF, Imaris `.ims`, OME-Zarr, `.npy`, `.nrrd`, and `.fgspatial` files. Save full images or crops (`⌘S`) as calibrated 16-bit TIFFs, split per-channel folders, or self-contained `.fgproject` packages (`⌃⌘S` / `⌃⌘O`).
[Formats & workspaces →](guides/formats-and-workspaces.md)
</div>

<div class="fg-card" markdown>
### :material-microscope: DIPS & Spotiflow workbench
Optional `RippeLab/dips` inspectors for flat-field and chromatic aberration QC (`⌥⌘P`), stitch graph and seam review (`⌥⌘S`), raw `.ims` tile grids (`⌥⌘I`), Spotiflow PSF & size inspection (`⌥⌘O`), physical-anisotropy 3D Z-ortho views (`⌥⌘Z`), and bidirectional DIPS Studio handoff.
[DIPS workbench guide →](guides/dips-workbench.md)
</div>

<div class="fg-card" markdown>
### :material-crosshairs-gps: Spatial imaging companion
Inspect paired spatial transcriptomics and confocal re-imaging bundles (`.fgspatial`) with transcript overlays, dual 32-bit segmentation masks, registration nudging, BigWarp landmark sync, and per-cell inspection.
[Spatial companion guide →](guides/spatial-companion.md)
</div>

</div>

---

## Reference & automation

- [CLI, display recipes & URL scheme](reference/cli-and-recipes.md) — headless figure export, reproducible display recipes, and `fieldglass://` / `dipsstudio://` links.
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

See the [Installation guide](getting-started/installation.md) for `FIELDGLASS_HDF5_DIR` setup and optional `~/.fieldglass/env` Python configuration, or check [GitHub Releases](https://github.com/simsteiger/fieldglass/releases) for tagged builds when published.
