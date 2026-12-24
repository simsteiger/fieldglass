# Contributing to Fieldglass

Thank you for your interest in contributing to **Fieldglass**!

## Development Setup

Requirements:
- macOS 14 (Sonoma) or newer on Apple Silicon (or Intel Mac with Metal)
- Apple Swift 6.0+ Command Line Tools (`xcode-select --install`)
- Optional (for native Imaris `.ims` HDF5 reading): Homebrew `hdf5` (`brew install hdf5`)

```bash
git clone https://github.com/simsteiger/fieldglass.git
cd fieldglass
swift build
swift test
./scripts/build-app.sh
```

## Architecture & Engineering Guardrails

1. **Strict Separation of Core and UI**:
   - `Sources/FieldglassCore/` contains all pure-Swift scientific codecs, math, ROI/threshold/colocalization engines, and exporters — **zero AppKit or SwiftUI imports**.
   - `Sources/FieldglassApp/` contains the Metal compositor, `@Observable` `AppModel` extensions (`AppModel+Spatial.swift`, `AppModel+Fiji.swift`, `AppModel+Analysis.swift`, `AppModel+Workbench.swift`), and darkroom SwiftUI views.
2. **Swift 6 Strict Concurrency**:
   - All builds and tests must compile with **zero Swift compiler warnings**.
3. **macOS SwiftUI & AppKit Rules**:
   - Use `@ViewState` (never raw `@State`) inside `Sources/FieldglassApp/` views to keep Swift 6 strict observation clean.
   - Never bind `⌥Space` (reserved by Alfred/Raycast/macOS input switching).
   - Never call deprecated `.activateIgnoringOtherApps`.
   - Keep `MemoryLayout<SpatialPointGPU>.stride == 32` frozen bit-for-bit to match `dips-spatial` `FGPTS001` binary point clouds.
4. **Testing & Visual Verification**:
   - Add Swift Testing unit tests in `Tests/FieldglassCoreTests/` for every new `FieldglassCore` algorithm or format reader.
   - Run the automated live Metal GPU GUI self-test before submitting UI or shader changes:
     ```bash
     ./build/Fieldglass.app/Contents/MacOS/Fieldglass --gui-self-test /tmp/fieldglass-selftest
     ```
5. **Privacy & Sample Data**:
   - Never commit private microscopy datasets, patient/sample identifiers, or institutional cluster paths. Use purely synthetic fixtures in unit tests and self-tests.
