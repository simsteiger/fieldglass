---
hide:
  - navigation
---

<div class="fg-hero" markdown>

# Fieldglass

**Native Apple Silicon Metal GPU darkroom for multimodal fluorescence microscopy, spatial omics, Fiji interoperability, and `RippeLab/dips`.**

<span class="fg-stat-pill">12 + 12 Channels on Metal</span>
<span class="fg-stat-pill">16K Stitch @ 1.38 ms (725 fps)</span>
<span class="fg-stat-pill">0.000 ms Smart Brightness</span>
<span class="fg-stat-pill">Pure Swift 6 · Zero Python/JVM Overhead</span>

<br><br>

![Fieldglass Metal GPU darkroom showing a synchronized 2x2 Split-Channel Grid of a 31-slice native Imaris .ims Max Intensity Projection](assets/hero-split-grid.png)

</div>

---

## What Makes Fieldglass Different

Microscopists routinely spend minutes waiting for Java JVMs or Python/Qt viewers just to check focus on a multi-gigabyte 16-bit Z-stack, verify a stitched seam, compare denoising stages, or audit a spatial transcriptomics re-imaging overlay.

**Fieldglass** is a purpose-built native macOS **Swift 6 + Metal (`r16Uint` / `r32Uint` / `r32Float`)** workbench engineered to sit cleanly in front of **Fiji / ImageJ** and **`RippeLab/dips`**:

<div class="fg-grid" markdown>

<div class="fg-card" markdown>
### :material-speedometer: Large-Stitch Scale Engine
Opens `16,384 × 16,384 × 4 ch` (2.05 GB) in **410 ms**, renders at **725 fps**, and handles `>16K` stitches automatically via calibrated block-mean overviews. Up to **12 primary + 12 partner channels** live on GPU.
[Explore Scale & Darkroom →](guides/darkroom-and-scale.md)
</div>

<div class="fg-card" markdown>
### :material-connection: Bidirectional Fiji Companion
Native `.roi` / `RoiSet.zip` codec, `/Applications/Fiji.app/luts/*.lut` GPU rendering, single-instance port-7 macro handoff, 16-bit lossless crop export, live BigWarp sync, and auto round-trip Wipe/Residual watcher.
[Fiji Companion Guide →](guides/fiji-companion.md)
</div>

<div class="fg-card" markdown>
### :material-chart-scatter-plot: Native Explorative Analysis
Multi-ROI Manager (`Rect`, `Oval`, `Polygon`, `Line`, `Points`) with raw 16-bit multi-channel `Measure`, 60 fps GPU Thresholding (Otsu/Triangle/Yen/Li/Moments + Particles), 2D Colocalization cytofluorograms, and 9×9 Pixel Matrix.
[Analysis Tools Guide →](guides/analysis-tools.md)
</div>

<div class="fg-card" markdown>
### :material-layers-triple: Universal Formats & OME-Zarr
Native Imaris `.ims` (bundled HDF5), OME-TIFF / BigTIFF, pure-Swift **OME-Zarr (NGFF v0.4)**, NumPy `.npy`, NRRD `.nrrd`, lossless 16-bit PNG, Bio-Formats import cache (`.czi/.nd2/.lif`), and `.fgproject` workspaces.
[Formats & Workspaces →](guides/formats-and-workspaces.md)
</div>

<div class="fg-card" markdown>
### :material-microscope: DIPS & Spotiflow Workbench
Physical 2D quadratic FFC & 3×3 CA optics audit, Huber IRLS Stitch Graph & pre-stitch anaglyph slider, 110k+ Spotiflow PSF Investigator, 3D Orthogonal Z-View & Line-Z, and publication Export Studio.
[DIPS Workbench Guide →](guides/dips-workbench.md)
</div>

<div class="fg-card" markdown>
### :material-crosshairs-gps: Spatial Omics Companion
Inspect paired 10x Xenium / spatial omics + high-NA confocal re-imaging (`.fgspatial`) with GPU-instanced transcript point clouds, dual 32-bit masks, 60 fps registration nudge, BigWarp landmarks, and click-any-cell forensics.
[Spatial Companion Guide →](guides/spatial-companion.md)
</div>

</div>

---

## Ecosystem Architecture

```mermaid
flowchart LR
    A["Microscope / Spatial Data<br/>.ims · OME-TIFF · OME-Zarr · .npy · .fgspatial"] --> B["FieldglassCore<br/>Pure Swift 6 Codecs & Math"]
    B --> C["Fieldglass Metal Engine<br/>12+12ch r16Uint · 60–1200 fps"]
    C <--> D["Fiji / ImageJ<br/>RoiSet.zip · .lut · BigWarp · Live Watch"]
    C <--> E["RippeLab/dips & dips-spatial<br/>Sidecar v1 · Coords v2 · FGPTS001"]
    C --> F["Publication Figures & Tables<br/>PNG · LZW TIFF · Raw 16-bit · TSV/CSV"]
```

---

## Quick Install

=== "Homebrew Cask (Recommended)"
    ```bash
    brew install --cask packaging/homebrew/fieldglass.rb
    ```

=== "Prebuilt DMG (Apple Silicon)"
    Download `Fieldglass-v1.3.0-arm64.dmg` from [GitHub Releases](https://github.com/simsteiger/fieldglass/releases), drag **Fieldglass.app** into `/Applications`, and run:
    ```bash
    xattr -dr com.apple.quarantine /Applications/Fieldglass.app
    ```

=== "Build from Source (Swift CLT — No Xcode)"
    ```bash
    git clone https://github.com/simsteiger/fieldglass.git
    cd fieldglass
    ./scripts/build-app.sh --install
    ```

[Read the Full Installation Guide →](getting-started/installation.md){ .md-button .md-button--primary }
[5-Minute Quickstart →](getting-started/quickstart.md){ .md-button }
