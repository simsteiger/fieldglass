# Supported Formats & Multimodal Workspaces

Fieldglass reads native fluorescence microscopy stacks, scientific arrays, spatial omics bundles, and Fiji sidecar files directly from disk.

## Format Matrix

| Format | Extensions | Reader Engine | Calibration / Metadata | Notes |
|---|---|---|---|---|
| **Imaris HDF5** | `.ims` | Bundled C `libhdf5` | XY/Z extents, λ (nm), colors | Lazy Z/T slabs, pyramid stage grid (`ResolutionLevel 2`) |
| **OME-TIFF / BigTIFF** | `.tif`, `.tiff`, `.btf`, `.tf8`, `.qptiff`, `.svs` | Native Swift lazy IFD | OME-XML & ImageJ tags | Uncompressed, Deflate/Predictor, LZW, PackBits, Float32, auto `>16K` overview |
| **OME-Zarr / NGFF** | `.zarr` (folder) | Pure Swift NGFF v0.4 | `multiscales` scale, `omero` channels | Auto-selects pyramid level `≤ 16,384 px`, uncompressed/zlib/gzip chunks |
| **NumPy Arrays** | `.npy` | Pure Swift v1/v2/v3 | 2D `YX`, 3D `CYX` / `YXC` | `u1`, `u2`, `i2`, `u4`, `i4`, `f4`, `f8` (little & big endian) |
| **NRRD Volumes** | `.nrrd` | Pure Swift NRRD0004/5 | `spacings` (`µm/px`) | Raw and gzip-compressed scientific volumes |
| **Standard Images** | `.png`, `.jpg`, `.jpeg`, `.webp`, `.heic`, `.bmp`, `.jp2` | Apple ImageIO | True 16-bit gray vs. sRGB | Lossless 16-bit grayscale PNG preserved without 8-bit quantization |
| **Proprietary Vendor** | `.czi`, `.nd2`, `.lif`, `.lsm`, `.oib`, `.vsi` | Bio-Formats Cache Bridge | Full OME-XML | One-time lossless OME-TIFF cache via `bfconvert` or Fiji |
| **Spatial Companion** | `.fgspatial` | Native `mmap` + JSON | Full registration & masks | GPU-instanced `FGPTS001` transcripts, dual 32-bit masks, BigWarp CSV |
| **Fiji Sidecars** | `.roi`, `RoiSet.zip`, `.lut` | Pure Swift codecs | ImageJ v227 & 256-entry LUT | Drag-and-drop directly onto an open image |
| **Spot Tables** | `.csv` | Native Swift parser | Subpixel XY(Z), prob, channel | Spotiflow, RS-FISH, TrackMate, Big-FISH (`axis-0,axis-1`), AirLocalize |
| **Workspace Packages** | `.fgproject` | `com.apple.package` bundle | Schema v3 + embedded assets | Self-contained directory bundle (also reads legacy single-file `.fgproject` JSON) |
| **Display Recipes** | `.fieldglass.json` | Versioned JSON | Channel B/W, γ, LUTs, toggles | Portable contrast presets for GUI and headless CLI |

---

## Self-Contained `.fgproject` Workspace Packages

Save an entire interactive session via **File › Save Multimodal Workspace (.fgproject)…** (++ctrl+cmd+s++) and reopen it via double-click in Finder, drag-and-drop, or **File › Open Multimodal Workspace (.fgproject)…** (++ctrl+cmd+o++).

A `.fgproject` package is a macOS `com.apple.package` directory bundle containing:

```text
experiment_session.fgproject/
├── project.json          # Schema v3 state: display recipes, viewport, Z/T, nudge, landmarks, layer manifests
├── images/
│   ├── primary.tif       # Optional embedded lossless 16-bit calibrated IJMetadata TIFF (all channels)
│   └── partner.tif       # Optional embedded partner image
├── rois.zip              # Standard ImageJ RoiSet.zip (also opens directly in Fiji)
├── masks/
│   └── <layer>_mask.tif  # All segmentation mask layers (DIPS, CellposeSAM, Threshold, Imported)
└── spots/
    └── <layer>_spots.csv # Saved custom Spotiflow / RS-FISH spot layers
```

- **Portable or linked**: Enable **Embed 16-bit image data** in the save dialog to share a self-contained bundle with collaborators, or leave it unchecked to store lightweight references to original paths on disk.
- **Fiji-compatible internals**: `rois.zip` and embedded `images/primary.tif` are standard ImageJ/Fiji files.
- **Backward compatibility**: Legacy single-file `.fgproject` JSON sessions continue to open transparently.

---

## Display Recipes (`.fieldglass.json`)

For reproducible contrast across FOVs or scripted figure export without bundling masks or ROIs:

- **Lock Contrast (++cmd+k++)**: Keeps the active channel recipe applied as you step through a folder (++opt+left++ / ++opt+right++).
- **Save / Apply Recipe (++shift+cmd+s++ / ++opt+cmd+r++)**: Writes or loads a `.fieldglass.json` preset usable in both the GUI and `fieldglass --export ... --recipe`.

---

## Unified `~/.fieldglass/env` Python Suite (Optional)

All core format readers (`.ims`, OME-TIFF, BigTIFF, OME-Zarr, `.npy`, `.nrrd`, `.fgspatial`, `.fgproject`) are implemented natively in Swift/C with no Python dependency. When running optional deep-learning tools (Cellpose/CellposeSAM or Spotiflow batch inference), Fieldglass uses a single managed virtual environment at `~/.fieldglass/env` (configured in **Settings (++cmd+comma++) → Python & GPU**), shared automatically with DIPSStudio.
