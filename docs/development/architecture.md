# Architecture & Metal Pipeline

Fieldglass is a pure **Swift 6 + Metal** macOS application compiled with Apple Command Line Tools alone (no Xcode project required).

## Layer Separation

```mermaid
flowchart TB
    subgraph Core["FieldglassCore (Zero AppKit / SwiftUI Imports)"]
        C1["Codecs: TIFFReader · IMSReader · OMEZarrReader · UniversalFormatReaders"]
        C2["Fiji Interop: ImageJROI (.roi / RoiSet.zip) · FijiLUT (.lut)"]
        C3["Math & Analysis: HistogramMath · ROIMeasurementEngine · ThresholdEngine · ColocalizationEngine · SpotPSFAnalyzer · StitchBorderCropper · ZProjectionEngine"]
        C4["DIPS & Spatial: DIPSInspector · DIPSPipeline · SpotiflowReader · SpatialCompanionLoader · BigWarpLandmarks"]
        C5["Export & Sessions: HeadlessExporter · ExportStudioEngine · DisplayRecipe · ProjectSession"]
    end

    subgraph App["FieldglassApp (AppKit + SwiftUI + MetalKit)"]
        A1["AppModel + Extensions (+Workbench, +Spatial, +Fiji, +Analysis, +Masks, +Spots, +Undo)"]
        A2["MetalCompositorView (Runtime MSL · 12+12ch r16Uint · LUT Atlas · GPU Threshold · Instanced Points)"]
        A3["FijiLiveBridge · FinderBridge · WindowSyncManager · WorkbenchWindowManager"]
        A4["Darkroom Views & Native Resizable NSWindow Subwindows"]
    end

    subgraph PlugIns["Quick Look Extensions"]
        P1["FieldglassQuickLook.appex"]
        P2["FieldglassThumbnail.appex"]
    end

    Core --> App
    Core --> PlugIns
```

---

## Metal Texture & Buffer Binding Table

| Slot | Resource | Format / Stride | Purpose |
|---|---|---|---|
| `texture(0..11)` | Primary fluorescence channels | `r16Uint` (mipmapped) | Up to 12 raw 16-bit primary planes |
| `texture(12)` | Label Mask A | `r32Uint` | Cellpose / Spatial Mask A (>65,535 IDs) |
| `texture(13..24)` | Partner / Confocal channels | `r16Uint` (mipmapped) | Up to 12 independent partner planes |
| `texture(25)` | Label Mask B | `r32Uint` | Competing Spatial Mask B for Dual-Mask Diff |
| `texture(26)` | Registration Error Map | `r32Float` | Spatially varying registration error (µm) |
| `texture(27)` | Custom Fiji `.lut` Atlas | `rgba8Unorm` (`256 × 24`) | Rows `0..11` primary, `12..23` partner (`lutMode == 6`) |
| `texture(29)` | ROI Threshold Mask | `r8Unorm` | Rasterized interior mask clipping live GPU thresholding to Oval and Polygon ROIs |
| `buffer(0)` | Frame Uniforms | `float4[6]` | Viewport, scale, image dimensions, compare state |
| `buffer(1)` | Primary Channel Uniforms | `ChannelUniform[12]` (48 B) | Black, White, γ, visibility, tint, `lutMode` |
| `buffer(2)` | Signal-Profile Cell Filter | `uint32[2048]` (8 KB) | 65,536-bit matching-cell bitmask |
| `buffer(3)` | Spatial Overlay Uniform | `SpatialOverlayUniform` (80 B) | Dual-mask, error heatmap, 32-bit halo ID, 3×3 inverse GPU nudge |
| `buffer(4)` | Partner Channel Uniforms | `ChannelUniform[12]` (48 B) | Independent partner B/W, γ, tint, opacity, `lutMode` |
| `buffer(5)` | Live GPU Threshold Uniform | `ThresholdOverlayUniform` (32 B) | Live Red / Over-Under / Cyan Outline threshold overlay |

---

## Engineering Guardrails (CI-Enforced)

- **Zero Swift compiler warnings** under Swift 6 strict concurrency.
- **`@ViewState` macro-free state**: Uses `typealias ViewState = SwiftUI.State` so CLT-only builds never require Xcode's `SwiftUIMacros`.
- **Self-contained HDF5**: Bundles pinned `arm64` `libhdf5.310.dylib` + `libz.1.3.1.dylib` verified via `otool -L` to depend only on `@loader_path/libz.1.3.1.dylib` and `/usr/lib/libSystem.B.dylib`.
- **Automated Live GPU Verification**: `--gui-self-test` executes 18 real AppKit + Metal GPU test suites (`T1–T18`) verifying pixel signatures, texture purge on close, and Retina window renders.
