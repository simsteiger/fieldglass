# Cross-Modality Spatial Omics Companion (`.fgspatial`)

Fieldglass acts as a dedicated native macOS GPU companion for **paired spatial transcriptomics + high-NA confocal re-imaging** workflows (e.g., 10x Xenium / MERSCOPE / CosMx morphology & transcripts registered with Andor Dragonfly spinning-disk confocal Z-stacks).

Instead of replacing vendor exploration tools (such as 10x Xenium Explorer), Fieldglass solves the high-NA microscopy & registration QC bottleneck: auditing sub-pixel registration, inspecting multi-channel confocal stacks directly on top of widefield morphology, comparing competing segmentation masks, and adjudicating ambiguous single-cell measurements at 60 fps.

---

## Opening a Spatial Companion Bundle

Drop any `.fgspatial` directory onto Fieldglass or press **++shift+cmd+b++** (**File › Open Spatial Bundle…**).

You can also compare **any two arbitrary microscopy files** without a `.fgspatial` bundle via **File › Compare with… (++cmd+d++)**.

---

## Cross-Modality Visual Inspection Modes

| Mode | Shortcut / Control | Best For |
|---|---|---|
| **Multi-Channel Overlay** | Top Ribbon → `Overlay` | Overlaying 4–12 confocal protein/FISH markers onto Xenium DAPI/membrane with independent per-channel B/W, tint, opacity & LUTs |
| **Cross-Modality Split Grid** | ++g++ (`All` / `Primary` / `Confocal`) | Viewing every Primary + Partner channel side-by-side alongside the Merged Composite with synchronized pan & zoom |
| **Split-Curtain Wipe** | ++w++ | Sliding Primary ◀┃▶ Confocal at 60 fps to verify nuclear & membrane alignment |
| **Cyan / Magenta Anaglyph** | Top Ribbon → `Anaglyph` | Aligned nuclei appear crisp white; residual misalignment pops out as Cyan/Magenta fringes |
| **Signed Residual** | ++d++ | Highlighting intensity or structural differences between modalities |
| **Instant Partner Blink** | ++space++ | Full-frame blink toggle between Primary and Confocal |

### Zero-Collision 12-Color Cross-Modality Palette
Click **Smart Colors** in the sidebar to assign perceptually separated fluorescence tints across Primary (e.g. Blue DAPI, Teal membrane, Violet, Rose) and Confocal Partner channels (e.g. Cyan confocal DAPI, Lime 488, Orange 561, Magenta 637) with **zero color collisions across 8–12 channels**.

![Cross-Modality Synchronized Split Grid comparing Primary morphology against 4-channel registered confocal re-imaging](../assets/cross-modality-split-grid.png)

---

## Interactive Registration Refinement & BigWarp Interop

- **60 fps GPU Registration Nudge**: Adjust `ΔX`, `ΔY`, `Δθ` (rotation), `Scale`, and `Flip X/Y` live in the Metal fragment shader (`SpatialOverlayUniform`) without resampling a single pixel on CPU. Save back to `registration.json` with one click.
- **BigWarp Landmarks**: Toggle landmark display (`Pts`, hidden by default for a clean darkroom canvas), place/edit correspondences interactively, import/export standard **Fiji BigWarp CSVs**, or launch **File › Fiji Companion › Refine Registration in Fiji BigWarp…** (with Bio-Formats loading, `apply` support, and automatic CSV reload).
- **Spatially Resolved Registration Error Heatmap**: Toggle `Err` to overlay `r32Float` per-region registration error (µm) with explicit hatching for unresolved regions.

---

## Transcript Point Cloud & Click-Any-Cell Forensics

- **GPU-Instanced `FGPTS001` Point Cloud**: Streams millions of decoded 32-byte `SpatialPointGPU` transcript records via `mmap` directly to a Metal instanced render pass with live filtering by **Gene Panel**, **QV score**, **Assignment Stability ($S_{mc}$)**, **Reassigned Only**, and **Vertical Z-Conflict**.
- **Dual 32-Bit Mask Disagreement (`Masks`)**: Overlays Mask A (Cyan) vs Mask B (Gold) with coral disagreement fills, supporting `> 65,535` cell IDs cleanly via `r32Uint` textures.
- **Click-Any-Cell Forensics Card**: Click any cell on the canvas to inspect its sub-millisecond transcript reassignment count, mean $S_{mc}$, top differential genes (`Mask A / Mask B`), and record structured adjudications (`Genuine | Overlap | Merge | Expand | RegErr`) straight to `adjudications.json`.
