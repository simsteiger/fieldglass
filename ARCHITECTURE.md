# Fieldglass Architecture

Fieldglass is a native macOS Apple Silicon (arm64) GPU darkroom, QuickView companion, and `RippeLab/dips` workbench for 8/16/32-bit fluorescence microscopy TIFF/OME-TIFF/ImageJ hyperstacks and Imaris `.ims` (HDF5) volumes.

## Toolchain & Packaging Constraints

- **Swift 6.4+ Command Line Tools only** (no Xcode project required): builds via `swift build -c release`, assembles `Fieldglass.app` via `scripts/build-app.sh`, and packages a distributable `.dmg` via `scripts/package-dmg.sh`.
- **Runtime-compiled Metal Shading Language**: MSL compute and fragment kernels live in `MetalCompositorView.swift` and compile on launch via `MTLDevice.makeLibrary(source:options:)` (no `.metallib` / Xcode `metal` CLI dependency).
- **CLT-compatible SwiftUI state**: Uses `typealias ViewState = SwiftUI.State` so views compile cleanly without Xcode's `SwiftUIMacros` plugin.
- **Self-contained HDF5**: Bundles pinned arm64 `libhdf5.310.dylib` + `libz.1.3.1.dylib` inside `Contents/Frameworks/` (verified via `otool -L` to depend only on `@loader_path/libz.1.3.1.dylib` and `/usr/lib/libSystem.B.dylib`), signed inside-out before `.appex` plugins and the outer `.app`.

## Module Layout

### `FieldglassCore` (zero AppKit/SwiftUI dependencies)
- **`Types.swift`** — Core immutable domain types (`TIFFMetadata`, `TIFFPlane`, `ChannelStats`, `ChannelLUT` with exact CPU evaluators for Fire/Viridis/CyanHot, `ScaleBarMath`, `StackDimensions`, `DIPSStageEntry`, `DIPSDatasetOverview`, `DIPSStitchOverlay`, `DIPSCellTable`, `DIPSCommandKind`/`Options`, `ChannelBundle`).
- **`TIFFReader.swift`** — Classic & BigTIFF lazy IFD walker, OME-XML & ImageJ `50838/50839` metadata parser, Deflate/Zlib + horizontal predictor, PackBits, LZW, globally-normalized Float32 MIP, standard RGB fallback via ImageIO, and thread-safe `StackIndexCache`.
- **`HDF5Bindings.swift` & `IMSReader.swift`** — Dynamic `dlopen` C bindings to `libhdf5.310.dylib` serialized on one process-wide queue (`H5is_library_threadsafe` safe), logical `ImageSizeZ` chunk-padding clamp, lazy hyperslab Z/T reads, chunk-aligned slab MIP, XY/Z extent & excitation wavelength parsing.
- **`HistogramMath.swift`** — Exact 65536-bin uint16 percentile (`p01`/`p99`/`median`), clip-count, and data-adaptive histogram domain computation.
- **`ChannelSet.swift`** — Multi-file/folder channel discovery, wavelength-aware default tinting (Magenta for 637 nm in 3-channel 405/488/637 stacks), single-FOV folder guard, parallel channel MIP & stats, and cache invalidation.
- **`DIPSInspector.swift`, `DIPSPipeline.swift`, `DIPSStatsReader.swift`, `DIPSRunner.swift`** — Full `RippeLab/dips` discovery supporting both stage-first (`_corrected/_405`) and wavelength-first (`_405/_corrected`) layouts, 6-step experiment overview (`IMS → Process → Denoise → Stitch → Segment → Stats`), `experiment.yaml` channel targets, true column-snake `stitching_metadata.json` Huber IRLS global graph optimization + exact pixel overlap corridors, `*_mask_stats.csv` per-cell quantitative measurements, and streaming `dips` CLI execution with `SIGTERM` cancellation.
- **`PreStitchSeamLoader.swift`** — Loads raw pre-stitch tile pairs (`tileA`, `tileB`), evaluates sub-millisecond live ZNCC correlation & MAE at any candidate `(stepX, stepY)` offset, and renders overlap corridor previews in Anaglyph (C/M), Split Curtain, and Overlap Diff modes.
- **`IMSTileGridLoader.swift`** — Fast HDF5 `ResolutionLevel 2` pyramid & physical stage extent (`ExtMin0/ExtMax0/ExtMin1/ExtMax1`) reader for multi-tile `.ims` acquisitions, rendering stage-positioned pre-stitch mosaic previews in ~100 ms.
- **`SpotiflowReader.swift`** — Auto-discovers `_spots/*_spots.csv`, `*_spots_heatmap.tif`, and `spotiflow-predict` CSVs, enriches every spot with Cellpose `cellID` and raw 16-bit local peak intensity, detects dense spatial hotspots, renders pixel-exact PSF loupes, and exports filtered CSVs.
- **`DisplayRecipe.swift`** — Versioned `.fieldglass.json` schema for cross-FOV contrast locking (`⌘K`) and reproducible CLI/GUI figure rendering.
- **`HeadlessExporter.swift`** — Multi-threaded composite PNG export, publication Split-Channel Grid PNG export, signed diverging Stage Residual QC PNG export, calibrated scale bar & exact overlap-corridor stitching seam rendering.
- **`QuickLookRenderer.swift`** — Memory-bounded scientific TIFF & fast-pyramid Imaris `.ims` preview/thumbnail rasterizer shared by both Quick Look extensions.

### `FieldglassApp` (AppKit + SwiftUI + MetalKit)
- **`FieldglassApp.swift`** — `@main` headless CLI (`--export`, `--mip`, `--z`, `--grid`, `--seams`, `--diff`, `--recipe`, `--scale-bar`, `--gui-self-test`, `--render-demo-frames`) vs GUI split, menu bar companion, `NSServices`, `fieldglass://` URL scheme, `windowWillClose` buffer purge, active-window & text-editing-aware menu routing.
- **`AppModel.swift` & `AppModel+Workbench.swift`** — Single source of truth for display settings, viewport/zoom ladder, separate `loadToken`/`sliceToken`/`stageToken`/`compareToken` cancellation, keyed `stageCache`, cine playback, ruler & Bresenham line profile, GPU stage compare (`W`/`D`), cell inspector & signal-profile filtering, seam QC (`S`), Spotiflow state (`O`), Contrast Lock (`⌘K`), and DIPS stepper/runner state.
- **`MetalCompositorView.swift`** — On-demand `MTKView` with runtime compute mipmap pyramids (`fg_mip_mean` / `fg_mip_max`), bilinear uint16 downsampling below 85%, integer-snapped pixel-perfect zoom (`≥100%`) with 1-px pixel grid (`≥800%`), texture reuse, 6 LUTs, single-pass multi-viewport Split-Channel Grid (`G`), partner-stage textures (`7..12`) for Split-Curtain Wipe (`W`) & Signed Residual (`D`), and GPU selected-cell halo.
- **`ContentView.swift`, `ChannelSidebarView.swift`, `HistogramControlView.swift`, `DIPSControls.swift`, `MicroscopyOverlays.swift`, `DIPSWorkbenchViews.swift`, `DIPSRunnerSession.swift`** — Darkroom UI chrome, adaptive histograms with inline numeric B/W editing, calibrated scale bar, ruler + line profile card (`Copy CSV`), wipe handle, residual legend, clickable cell inspector (with Spotiflow per-cell counts) & population popover, exact overlap-corridor seam QC overlay, 6-step DIPS stepper, and live DIPS step runner sheet (`⇧⌘D`).
- **`StitchInspectorView.swift`, `IMSTileGridView.swift`, `SpotiflowInvestigatorView.swift`** — Dedicated darkroom inspector sheets for Global Grid + Huber IRLS Graph Optimization & Interactive Pre-Stitch Alignment (`⌥⌘S`), Raw `.ims` Multi-Tile Stage Grid (`⌥⌘I`), and Spotiflow Subpixel Probability / PSF Loupe / Per-Cell Investigator (`⌥⌘O`).
- **`QuickViewController.swift`, `FinderBridge.swift`, `GlobalHotKey.swift`** — Floating QuickView HUD with immediate close/promote memory purge, Finder AppleScript selection reader, macro-powered Fiji handoff (`.ims` windowless Bio-Formats `series_1`, multi-file `Merge Channels...`, preserved LUTs & B/W), and opt-in hotkey presets (Option-Space intentionally excluded).
- **`GUISelfTest.swift`** — Built-in end-to-end live AppKit + Metal GPU self-test suite (`--gui-self-test <outDir>`).

### Quick Look Extensions
- **`FieldglassQuickLook`** (`com.apple.quicklook.preview`) & **`FieldglassThumbnail`** (`com.apple.quicklook.thumbnail`) — Sandboxed extensions bundled under `Contents/PlugIns/` supporting `com.bitplane.imaris` (`.ims`) and `public.tiff`.
