# Contributing to Fieldglass

We welcome bug reports, format readers, Fiji/spatial interoperability improvements, and documentation updates.

## Quick Dev Loop

```bash
git clone https://github.com/simsteiger/fieldglass.git
cd fieldglass

# Build debug (must have 0 Swift warnings)
swift build

# Run full Swift Testing suite (84 tests across 14 suites)
swift test

# Build & install signed Release /Applications/Fieldglass.app
./scripts/build-app.sh --install

# Run live AppKit + Metal GPU self-test suite (T1-T18 + Retina captures)
/Applications/Fieldglass.app/Contents/MacOS/Fieldglass --gui-self-test /tmp/fg-selftest
```

## Documentation Preview (Local MkDocs)

```bash
pip install mkdocs-material
mkdocs serve
```

Then open [http://127.0.0.1:8000](http://127.0.0.1:8000) for live reload. Before opening a PR touching docs, run `mkdocs build --strict`.

## Guardrails

1. Keep `Sources/FieldglassCore/` **100% free of AppKit and SwiftUI imports**.
2. Use `@ViewState` (never raw `@State`) inside `Sources/FieldglassApp/`.
3. Never bind `⌥Space` and never call `.activateIgnoringOtherApps`.
4. Never commit private microscopy data, patient/sample identifiers, or institutional cluster paths.
