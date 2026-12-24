# Changelog

For the full version history, see [`CHANGELOG.md`](https://github.com/simsteiger/fieldglass/blob/main/CHANGELOG.md) in the repository root.

## v1.3.0 — Multimodal Microscopy, Large-Stitch Scale & Native Fiji Companion

### Scale & Metal Compositor
- Precomputed O(1) **Smart Brightness (`0.000 ms`)** inside the single-pass 4-lane parallel histogram (**2.4× faster** load on `16K × 16K × 4 ch`).
- Expanded Metal GPU compositor to **12 primary + 12 partner channels** with sidebar channel filter.
- Automatic calibrated GPU overview downsampling for **`>16,384 px` stitches** (e.g. `20,480 × 20,480 × 4 ch` 3.20 GB opens in 772 ms at `> 700 fps`).

### Native Fiji / ImageJ Interop
- Pure-Swift **`.roi` & `RoiSet.zip`** codec (STORE + DEFLATE, all ImageJ shape types).
- Native **`/Applications/Fiji.app/luts/*.lut` Metal GPU atlas** (`texture(27)`).
- Auto-`RoiSet.zip` Fiji handoff, **16-bit lossless Crop to Fiji**, **Live BigWarp launcher + CSV watcher**, opt-in **Fiji Bridge plugin installer**, and live `DispatchSource` round-trip **`Updated in Fiji · [Wipe] [Residual] [Reload]`** banner.

### Direct Explorative Analysis (`Analyze` Menu)
- **Multi-ROI Manager (`⇧⌘R`) & Multi-Channel Measure (`⇧⌘M`)** with TSV clipboard & CSV export.
- **Analysis Studio (`⇧⌘T`)**: live GPU Thresholding (Otsu, Triangle, Yen, Li, Moments + 8-connected Particle Counter) and 2D Colocalization (`Pearson r`, `Manders M1/M2`, `Li ICQ`, Costes auto-threshold, `128×128` cytofluorogram).
- **9×9 Raw `uint16` Pixel Matrix Inspector** and **5-Mode Z-Projection** (`Max`, `Mean`, `Sum`, `StdDev`, `Depth Color`).

### Universal Formats, Spatial Companion & Multi-Window Sync
- Native **OME-Zarr / NGFF v0.4**, **NumPy `.npy`**, **NRRD `.nrrd`**, lossless 16-bit PNG / standard sRGB images, **Bio-Formats cache** (`.czi/.nd2/.lif`), **`.fgproject` workspaces**, and **`⌘N` Multi-Window + `⇧⌘Y` Synchronize All Windows**.
- Full **Spatial Companion (`.fgspatial`)** with 12-color collision-free cross-modality palette, Cross-Modality Split Grid, GPU registration nudge, BigWarp landmarks, and click-any-cell forensics.
