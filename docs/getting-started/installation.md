# Installation

Fieldglass targets **macOS 14 (Sonoma) or newer** on **Apple Silicon (M1/M2/M3/M4)** — with Intel/AMD-GPU Metal build support via Universal2.

## System Requirements

| Requirement | Minimum | Recommended |
|---|---|---|
| **macOS** | macOS 14.0 (Sonoma) | macOS 15+ |
| **Chip** | Apple Silicon (`arm64`) | M1 Pro / Max / Ultra or newer |
| **Memory** | 16 GB unified memory | 32–64 GB for multi-GB 16K+ stitches |
| **Optional: Fiji** | `/Applications/Fiji.app` | Enables `.lut` discovery, single-instance handoff, BigWarp & Bio-Formats cache |

---

## Option 1 — Homebrew Cask

Fieldglass ships a ready-to-use Homebrew Cask formula at [`packaging/homebrew/fieldglass.rb`](https://github.com/simsteiger/fieldglass/blob/main/packaging/homebrew/fieldglass.rb):

```bash
brew install --cask packaging/homebrew/fieldglass.rb
```

This installs both `/Applications/Fieldglass.app` and the `fieldglass` CLI binary on your `PATH`.

---

## Option 2 — Prebuilt `.dmg` Release

1. Download `Fieldglass-v1.3.0-arm64.dmg` from [GitHub Releases](https://github.com/simsteiger/fieldglass/releases).
2. Open the DMG and drag **Fieldglass.app** into `/Applications`.
3. Because open-source builds are ad-hoc signed, clear the macOS quarantine attribute once:
   ```bash
   xattr -dr com.apple.quarantine /Applications/Fieldglass.app
   ```
4. Optionally link the CLI tool from **Fieldglass › Install “fieldglass” CLI Tool…** or manually:
   ```bash
   ln -sf /Applications/Fieldglass.app/Contents/MacOS/Fieldglass /opt/homebrew/bin/fieldglass
   ```

---

## Option 3 — Build from Source (Command Line Tools Only)

Fieldglass builds **without Xcode** using only Apple Swift 6 Command Line Tools:

```bash
# 1. Install Command Line Tools & Homebrew HDF5 (for native .ims support)
xcode-select --install
brew install hdf5

# 2. Clone and build signed /Applications/Fieldglass.app
git clone https://github.com/simsteiger/fieldglass.git
cd fieldglass
./scripts/build-app.sh --install
```

`build-app.sh` compiles `FieldglassCore` and `FieldglassApp` in release mode, bundles and verifies strict arm64 `libhdf5.310.dylib` + `libz.1.3.1.dylib` inside `Contents/Frameworks/`, builds both Quick Look `.appex` extensions, signs inside-out, and installs atomically to `/Applications/Fieldglass.app`.

---

## Optional: Register as Default Viewer & QuickView

- **Default for `.tif`/`.tiff`**: Choose **Fieldglass › Set as Default for .tif / .tiff** in the menu bar.
- **Finder QuickView HUD**: Right-click any `.tif`, `.ims`, or folder in Finder → **Services › QuickView in Fieldglass**, or trigger the menu bar companion hotkey (`⌃Space`, `⌥Q`, or `⌃⌥Space` — `⌥Space` is intentionally never bound).

!!! note "macOS 15+ Finder Quick Look Priority"
    Fieldglass bundles signed `FieldglassQuickLook.appex` and `FieldglassThumbnail.appex` extensions for `com.bitplane.imaris` and `public.tiff`. On macOS 15+, Apple's built-in `Image.qlgenerator` takes precedence over third-party plugins for `public.tiff`. Use **Finder › Services › QuickView in Fieldglass** or `fieldglass --quickview <file>` for instant 16-bit false-color previews.
