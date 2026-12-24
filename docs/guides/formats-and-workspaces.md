# Supported Formats & Multimodal Workspaces

Fieldglass is designed as a single starting point for modern fluorescence microscopy, spatial biology, and scientific array inspection.

## Complete Format Matrix

| Format | Extensions | Reader Engine | Calibration / Metadata | Notes |
|---|---|---|---|---|
| **Imaris HDF5** | `.ims` | Bundled C `libhdf5` | XY/Z extents, λ (nm), colors | Lazy Z/T slabs, pyramid stage grid (`ResolutionLevel 2`) |
| **OME-TIFF / BigTIFF** | `.tif`, `.tiff`, `.btf`, `.tf8`, `.qptiff`, `.svs` | Native Swift lazy IFD | OME-XML & ImageJ tags | Uncompressed, Deflate/Predictor, LZW, PackBits, Float32, auto `>16K` overview |
| **OME-Zarr / NGFF** | `.zarr` (folder) | Pure Swift NGFF v0.4 | `multiscales` scale, `omero` channels | Auto-selects pyramid level `≤ 16,384 px`, uncompressed/zlib/gzip chunks |
| **NumPy Arrays** | `.npy` | Pure Swift v1/v2/v3 | 2D `YX`, 3D `CYX` / `YXC` | `u1`, `u2`, `i2`, `u4`, `i4`, `f4`, `f8` (little & big endian) |
| **NRRD Volumes** | `.nrrd` | Pure Swift NRRD0004/5 | `spacings` (`µm/px`) | Raw & gzip-compressed scientific volumes |
| **Standard Images** | `.png`, `.jpg`, `.jpeg`, `.webp`, `.heic`, `.bmp`, `.jp2` | Apple ImageIO | True 16-bit gray vs sRGB | Lossless 16-bit grayscale PNG preserved without 8-bit quantization |
| **Proprietary Vendor** | `.czi`, `.nd2`, `.lif`, `.lsm`, `.oib`, `.vsi` | Bio-Formats Cache Bridge | Full OME-XML | Transparent one-time lossless OME-TIFF cache via `bfconvert` or Fiji |
| **Spatial Companion** | `.fgspatial` | Native `mmap` + JSON | Full registration & masks | GPU-instanced `FGPTS001` transcripts, dual 32-bit masks, BigWarp CSV |
| **Fiji Sidecars** | `.roi`, `RoiSet.zip`, `.lut` | Pure Swift codecs | ImageJ v227 & 256-entry LUT | Drag-and-drop directly onto an open image |
| **Workspaces & Recipes** | `.fgproject`, `.fieldglass.json` | Versioned JSON | Full multimodal state | Deterministic figure & session reproducibility |

---

## Multimodal Workspaces (`.fgproject`)

Save your entire interactive session via **File › Save Multimodal Workspace (.fgproject)…** (++opt+cmd+s++):

- Primary image paths & display recipe (B/W, γ, tints, built-in & custom Fiji `.lut`, visibility)
- Partner image path, compare mode (`wipe`, `difference`, `anaglyph`, `partnerOverlay`), wipe position & 60 fps GPU manual nudge (`ΔX`, `ΔY`, `θ`, scale, flips)
- Spatial companion bundle path (if open)
- All managed ImageJ ROIs (`[ImageJROI]`)
- All BigWarp landmarks (`[BigWarpLandmark]`)
- Viewport center, zoom scale, and Z/T/projection state

Reopen any `.fgproject` by double-clicking in Finder, dropping onto Fieldglass, or pressing ++opt+cmd+o++.
