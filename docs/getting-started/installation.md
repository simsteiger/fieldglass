# Installation

Fieldglass targets macOS 14 (Sonoma) or newer on Apple Silicon (`arm64`).

## System Requirements

| Requirement | Minimum | Recommended |
|---|---|---|
| **macOS** | macOS 14.0 (Sonoma) | macOS 15+ |
| **Chip** | Apple Silicon (`arm64`) | M1 Pro / Max / Ultra or newer |
| **Memory** | 16 GB unified memory | 32–64 GB for multi-GB `16K+` stitches |
| **Optional: Fiji** | `/Applications/Fiji.app`, `/Applications/Fiji/Fiji.app`, or `~/Applications/Fiji.app` | Enables `.lut` discovery, single-instance handoff (`⇧⌘F`), RS-FISH, BigWarp, and Bio-Formats cache |
| **Optional: Python Suite** | `~/.fieldglass/env` (managed in `⌘,`) | Required only for Cellpose/CellposeSAM (`⌥⌘C`) and Spotiflow batch inference; core viewing, ROI analysis, PSF fitting, and native spot calling need no Python |

---

## Option 1 — Homebrew Cask

Fieldglass provides a Homebrew Cask definition at [`packaging/homebrew/fieldglass.rb`](https://github.com/simsteiger/fieldglass/blob/main/packaging/homebrew/fieldglass.rb):

```bash
brew install --cask packaging/homebrew/fieldglass.rb
```

This installs `/Applications/Fieldglass.app` and links the `fieldglass` CLI binary onto `PATH`.

Because open-source releases are ad-hoc signed rather than notarized with an Apple Developer ID, clear the macOS quarantine attribute once if Gatekeeper blocks the first launch:

```bash
xattr -dr com.apple.quarantine /Applications/Fieldglass.app
```

---

## Option 2 — Prebuilt `.dmg` Release

1. Download the latest `arm64` `.dmg` asset from [GitHub Releases](https://github.com/simsteiger/fieldglass/releases).
2. Open the DMG and drag **Fieldglass.app** into `/Applications`.
3. Clear the quarantine attribute once for the ad-hoc signed build:
   ```bash
   xattr -dr com.apple.quarantine /Applications/Fieldglass.app
   ```
4. Optionally link the CLI tool from **Fieldglass › Install “fieldglass” CLI Tool…** or manually:
   ```bash
   ln -sf /Applications/Fieldglass.app/Contents/MacOS/Fieldglass /opt/homebrew/bin/fieldglass
   ```

---

## Option 3 — Build from Source (Swift CLT Only)

Fieldglass builds without Xcode using Apple Swift 6 Command Line Tools.

For native Imaris `.ims` reading, `scripts/build-app.sh` bundles relocatable `arm64` copies of `libhdf5.310.dylib` and `libz.1.3.1.dylib` from a Python `h5py` wheel (`h5py/.dylibs`) and verifies with `otool -L` that only `@loader_path/libz.1.3.1.dylib` and `/usr/lib/libSystem.B.dylib` are linked. (Standard Homebrew `hdf5` does not match this relocatable dependency layout.)

`build-app.sh` locates `h5py/.dylibs` automatically from `FIELDGLASS_HDF5_DIR`, `~/.fieldglass/env`, an existing `/Applications/Fieldglass.app/Contents/Frameworks`, or any `python3` on `PATH` with `h5py` installed. On a fresh Mac, install `h5py` into a temporary virtual environment before building:

```bash
# 1. Install Swift Command Line Tools
xcode-select --install

# 2. Provide relocatable arm64 HDF5 dylibs via h5py
python3 -m venv /tmp/fg-h5
/tmp/fg-h5/bin/pip install h5py
export FIELDGLASS_HDF5_DIR="$(/tmp/fg-h5/bin/python -c 'import h5py, os; print(os.path.join(os.path.dirname(h5py.__file__), ".dylibs"))')"

# 3. Clone, build, sign, and install /Applications/Fieldglass.app
git clone https://github.com/simsteiger/fieldglass.git
cd fieldglass
./scripts/build-app.sh --install
```

`build-app.sh` compiles `FieldglassCore` and `FieldglassApp` in release mode, embeds and verifies `libhdf5.310.dylib` and `libz.1.3.1.dylib` in `Contents/Frameworks/`, builds both Quick Look `.appex` extensions, applies ad-hoc signatures inside-out, and atomically replaces `/Applications/Fieldglass.app`.

---

## Optional: Unified `~/.fieldglass/env` Python Suite

Core image viewing, 16-bit histograms, ROI measurements, GPU thresholding, colocalization, Fiji handoff, 2D Gaussian PSF fitting, and native 2D DoG + Radial Symmetry spot calling run in native Swift/Metal with no Python installation.

To run **Cellpose / CellposeSAM (`⌥⌘C`)** (including Cellpose 4.3 `cpsam`, `cpsam_v2`, and `cpdino`), **Spotiflow**, or local `dips` pipelines on Apple Silicon MPS:

1. Open **Settings (++cmd+comma++)** and select the **Python & GPU** tab.
2. Click **Install Unified Suite**.

Fieldglass creates `~/.fieldglass/env` and installs PyTorch (MPS), `torchvision`, `cellpose`, `spotiflow`, `tifffile`, `imagecodecs`, `numpy`, `scipy`, `scikit-image`, `h5py`, and `pandas` without modifying system Python. Update checks run a solver-accurate dry-run (`uv pip install --upgrade --dry-run` or `pip install --upgrade --dry-run --report -`) so reported updates always respect the environment's Python version and PEP 440 dependency bounds. You can also install or update `RippeLab/dips` directly from `git+https://github.com/RippeLab/dips.git`, a local repository checkout, or a `.whl` file. The same `~/.fieldglass/env` environment is shared automatically with DIPS Studio.

![Fieldglass Settings window showing workspace preferences and unified Python environment controls](../assets/preferences.png)

---

## Optional: Default Viewer & Finder QuickView

- **Default for `.tif`/`.tiff`**: Choose **Fieldglass › Set as Default for .tif / .tiff** in the menu bar.
- **Finder QuickView HUD**: Right-click any `.tif`, `.ims`, or folder in Finder → **Services › QuickView in Fieldglass**, or enable an optional menu bar hotkey (`⌃Space`, `⌥Q`, or `⌃⌥Space`; `⌥Space` is never bound).

!!! note "macOS 15+ Finder Quick Look Priority"
    Fieldglass bundles signed `FieldglassQuickLook.appex` and `FieldglassThumbnail.appex` extensions for `com.bitplane.imaris` and `public.tiff`. On macOS 15+, Apple's built-in `Image.qlgenerator` takes precedence over third-party plugins for `public.tiff`. Use **Finder › Services › QuickView in Fieldglass** or `fieldglass --quickview <file>` for 16-bit false-color previews.
