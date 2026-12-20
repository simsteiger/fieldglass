# Fieldglass Open Sidecar Spec v1 & Future Suite Roadmap

This document formalizes the lightweight file-based contract (**`fieldglass-sidecar/v1`**) between headless Python bioimage pipelines (such as `RippeLab/dips`, `ashlar`, `BigStitcher`, `Cellpose`, `Spotiflow`, `RS-FISH`, and `10x Xenium` / `SpatialData` workflows) and **Fieldglass's native macOS Metal GPU darkroom**.

By keeping heavy batch computation in Python and human-in-the-loop GPU inspection in Swift/Metal—connected only by plain JSON, CSV, and standard TIFF/PNG sidecars—both ecosystems stay lean, modular, and interoperable.

---

## 1. Open Sidecar Contract (`fieldglass-sidecar/v1`)

Any external pipeline can drop the following standard sidecar files next to its TIFF / OME-TIFF / `.ims` images to unlock zero-latency GPU inspection in Fieldglass:

| Artifact | Location / Naming | Schema (Key Fields) | Fieldglass Feature Unlocked |
|---|---|---|---|
| **Display Recipe** | `<stem>.fieldglass.json` | `{ version, channels: [{ label, wavelengthNm, blackPoint, whitePoint, gamma, tint, lut, isVisible }], showScaleBar, showMasks, showClipOverlay }` | Cross-FOV `⌘K` contrast lock & deterministic `--recipe` CLI figure exports |
| **Segmentation Mask** | `_masks/<stem>_mask.tif` (planned: `*_cp_masks.png`) | 2D `uint16` label image (`0` = background, `1..N` = cell ID) | GPU Glasbey outlines (`M`), selected-cell halo, click-to-inspect, 3D Z-View target |
| **Per-Cell Statistics** | `_statistics/<stem>_mask_stats.csv` | `label, area_um2, centroid_x, centroid_y, solidity, eccentricity, signal_profile, ch<nm>_mean, ch<nm>_snr, ...` | Click-to-inspect Cell Card, Population Popover, signal-profile GPU filter |
| **Subpixel Detections** | `_spots/<stem>_ch<nm>_spots.csv` (or multi-channel CSV) | `x_px, y_px, [z_px], prob / confidence, [channel / wavelength_nm], [cell_id]` + optional `*_spots_heatmap.tif` | GPU spot overlay (`O`), live global & per-channel `p` sliders, 8× PSF Loupe, Cross-Channel Overlap (`⌥⌘O`) |
| **Stitching Graph** | `stitching_metadata.json` | `{ grid_cols, grid_rows, strategy, overlap_percent, blend_width_px, irls_iterations, tiles: [{ id, nominal_x, nominal_y, solved_x, solved_y, width, height }], seams: [{ tile_a, tile_b, confidence, residual_px, overlap_rect }] }` | Exact overlap corridors (`S`), Huber IRLS Stitch Graph & Cyan/Magenta Pre-Stitch Alignment Slider (`⌥⌘S`), decoupled Stitch vs. CA vectors (`⌥⌘P`) |
| **Denoise / Process QC** | `denoise_qc.csv`, `_metadata/<stem>_metadata.json` | Severity (`pass / warn / fail`), physical pixel size (`resolutionX/Y/Z`), projection & correction provenance | Provenance popover (`i`), QC badges, calibrated scale bar (`B`) |

---

## 2. Companion Python Pipeline Evolution (Future DIPS Fork / Suite Alignment)

To broaden adoption beyond Andor Dragonfly `.ims` labs without bloating Fieldglass or breaking existing DIPS experiments:

1. **Format-Agnostic Input in `dips process` & `dips init-experiment`:**
   - Accept multi-channel **OME-TIFF** and **ImageJ hyperstacks** as first-class inputs alongside `.ims`, inferring wavelengths, physical XY/Z spacing, and stage coordinates from OME-XML / ImageJ metadata.
2. **Zero-GUI `dips qc` / `dips view` CLI Wrapper:**
   - Add a lightweight macOS subcommand (`dips qc ./_TIF_MaxProj` or `--open` on `process`/`denoise`/`stitch`/`detect`) that invokes the `fieldglass` CLI directly with `--seams`, `--diff`, `--masks`, or `--recipe`, making Fieldglass the interactive GPU frontend without adding Qt/GUI dependencies to Python.
3. **Multi-Level Spot Detection (`dips detect`) & Bleaching Sidecars:**
   - Emit `fieldglass-sidecar/v1` spot tables from `dips detect` (multi-level puncta + size + control-null q-values) alongside Spotiflow & RS-FISH so multi-caller A↔B consensus comparison works out of the box in Fieldglass.
   - Surface `{stem}_photobleaching.json` decay curves in Fieldglass's Time-Series (`T`) inspector.

---

## 3. Cross-Modality Spatial Transcriptomics & High-Res Confocal Re-Imaging QC Plan

Combining **10x Xenium** (or MERSCOPE / CosMx / multi-round SABER & DNA-FISH) onboard widefield imaging with **post-run high-NA spinning-disk confocal re-imaging** exposes a major visualization & validation bottleneck: aligning large `morphology_mip.ome.tif` tiles to high-resolution multi-channel confocal stacks, inspecting millions of decoded transcripts at subpixel resolution, and auditing cell-segmentation assignment bleed-through.

### Modular Split: Python Math + Fieldglass Metal GPU QC

| Responsibility | Python Companion (`fieldglass-spatial` / DIPS) | Fieldglass Native macOS Metal GPU |
|---|---|---|
| **Ingestion & Indexing** | Parse `transcripts.parquet` / `transcripts.csv.gz` / Polylux TSV (`x, y, z, gene, qv`) and `extracted_cells.csv` into compact ROI-cropped binary/CSV sidecars; compute initial feature/landmark affine or non-rigid transform (`registration_transform.json`) | Open ROI-cropped registered `morphology_mip.ome.tif` + high-res confocal channels (`405/488/561/647/750 nm`) natively in `< 0.5 s` |
| **Cross-Modality Registration QC** | Export initial warp + control points | **Arbitrary Two-File Partner Compare (`⌘D`):** load *any* partner image (e.g., Xenium onboard DAPI vs. high-NA confocal DAPI) for 60 fps **Cyan/Magenta Anaglyph**, **Split-Curtain Wipe (`W`)**, **Signed Residual (`D`)**, and interactive `ΔX / ΔY / θ` fine-nudging + axial Z-offset check |
| **Transcript & Spot Point Cloud** | Pre-filter/index transcripts & gene panels | Extend the 100k+ spatial-hashed Spotiflow overlay & Investigator to support **Gene Panel filtering** (search/multi-select genes, QV score slider `qv ≥ 20`) + **8× PSF & 3D Z-View** inspection directly over confocal nuclei/organelles |
| **Segmentation Bleed-Through Audit** | Align Xenium onboard cell polygons against high-NA re-imaged Cellpose masks (`*_cp_masks.png` / `*_mask.tif`) | Dual-mask GPU overlay comparing onboard polygons vs. high-NA Cellpose contours, highlighting reassigned transcripts & per-cell gene counts (`extracted_cells.csv`) inside the Cell Inspector card |

### Concrete Phased Implementation Plan (Next Milestone)

1. **Phase A — Universal Darkroom Primitives (1–2 days):**
   - Add **File › Compare Partner Image…** (arbitrary two-file Wipe / Residual / Anaglyph without requiring DIPS folder layout).
   - Support **16-bit PNG label masks** (`*_cp_masks.png`) alongside `*_mask.tif`.
   - Add optional `{stem}_photobleaching.json` decay overlay for 5D `XYCZT` time-series.
2. **Phase B — Spatial Transcriptomics Sidecar Reader & Gene Filter (3–4 days):**
   - Ingest `*_transcripts.tsv` / `transcripts.csv` (`x, y, z, gene, qv`) + `*_extracted_cells.csv` (`label, centroid_x, centroid_y, <genes...>`) via a dedicated `SpatialTranscriptReader` sharing the spatial hash index and GPU/Canvas overlay pipeline.
   - Add **Gene Selector + QV Slider** in the Inspector alongside per-cell top expressed genes in the Cell Inspector card.
3. **Phase C — Registration Audit & Packaging (3–4 days):**
   - Support `registration_transform.json` (`affine_2x3`, `z_offset_by_channel`, `landmarks`) with interactive subpixel `ΔX / ΔY / θ` verification and export of refined transforms.
   - Publish a **Homebrew Cask tap** (`brew tap simsteiger/tap && brew install --cask fieldglass`) plus a compact (~20 MB) synthetic/public **`fieldglass --demo`** sample bundle for instant 10-second onboarding.
