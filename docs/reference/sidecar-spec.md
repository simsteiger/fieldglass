# Open Sidecar & Spatial Bundle Specifications

Fieldglass consumes open, language-agnostic JSON, CSV, and packed binary sidecar contracts so **any** pipeline (DIPS, BigStitcher, ASHLAR, StarDist, Cellpose, TrackMate, SpatialData, or custom Python/R scripts) can visualize results on Apple Silicon Metal without coupling to Fieldglass internals.

---

## 1. `fieldglass-sidecar/v1` (Microscopy Processing & QC)

| Artifact | Purpose | Key Fields |
|---|---|---|
| `experiment.yaml` | Channel targets, excitation wavelengths & physical calibration | `channels`, `pixel_size_um`, `z_step_um` |
| `stitching_metadata.json` | Authoritative tile positions (`coords-v2`) & pairwise/Huber IRLS graph links | `tiles[{id, x_px, y_px, file}]`, `links[{a, b, dx, dy, score, residual, rejected}]` |
| `denoise_qc.csv` | Per-tile denoising residuals & SNR telemetry | `tile`, `channel`, `psnr`, `ssim`, `residual_rms` |
| `*_mask.tif` / `*_mask_stats.csv` | 16/32-bit Cellpose label masks & per-cell morphological/intensity tables | `cell_id`, `area_um2`, `centroid_x`, `centroid_y`, per-channel intensities |
| `_spots/*_spots.csv` | Subpixel Spotiflow / puncta detections (`110k+` supported) | `y`, `x`, `prob`, optional `channel`, `z`, `intensity` |
| `RoiSet.zip` / `*.roi` | Standard ImageJ binary v227 ROIs | Full bidirectional Fiji ROI Manager parity |

---

## 2. `fieldglass-spatial/v1` (`.fgspatial` Cross-Modality Bundles)

A `.fgspatial` directory bundles registered multimodal microscopy, competing segmentations, spatially resolved registration error, and millions of GPU-ready transcripts:

```text
study.fgspatial/
├── manifest.json                 # Schema metadata, channel wavelengths & relative paths
├── images/
│   ├── primary.tif               # Reference modality (e.g. Xenium morphology OME-TIFF)
│   └── partner.tif               # Registered high-NA re-imaging stack (e.g. 4ch confocal)
├── masks/
│   ├── mask_a.tif                # 32-bit UInt32 segmentation mask A
│   └── mask_b.tif                # 32-bit UInt32 segmentation mask B
├── registration.json             # Transform, Z-alignment, residuals & saved manual_nudge
├── registration_error_um.f32     # Optional float32 error map (NaN / <0 = unresolved)
├── bigwarp_landmarks.csv         # Standard Fiji BigWarp 2D/3D landmark CSV
├── transcripts.fgpts             # Packed FGPTS001 binary point cloud (32 bytes / point)
├── genes.json                    # Gene ID palette & differential reassignment table
├── priority_rois.json            # Ranked uncertainty-guided re-imaging queue
└── adjudications.json            # Persistent analyst verdicts (Genuine/Overlap/Merge/...)
```

### Frozen 32-Byte `FGPTS001` Binary Record (`SpatialPointGPU`)

Header: 8-byte ASCII magic `"FGPTS001"` + `uint32` version (`1`) + `uint32` point count (`N`), followed by `N × 32`-byte little-endian records mapped directly into Metal vertex buffers via `mmap`:

| Offset | Type | Field | Description |
|---:|---|---|---|
| `0` | `float32` | `x` | Image X coordinate (px) |
| `4` | `float32` | `y` | Image Y coordinate (px) |
| `8` | `float32` | `z` | Axial Z coordinate (µm) |
| `12` | `uint16` | `geneId` | Index into `genes.json` |
| `14` | `uint16` | `qv100` | Decoding quality `QV × 100` |
| `16` | `uint32` | `cellA` | Assigned cell ID in Mask A (`0` = unassigned) |
| `20` | `uint32` | `cellB` | Assigned cell ID in Mask B (`0` = unassigned) |
| `24` | `uint16` | `stability1000` | Assignment stability $S_{mc} \times 1000$ (`0..1000`) |
| `26` | `uint16` | `flags` | Bit 0: reassigned, Bit 2: vertical Z-conflict |
| `28` | `uint32` | `reserved` | Reserved (zero-padded for 32-byte Metal alignment) |
