# 5-Minute Quickstart

## 1. Open Files, Multi-File Drops, or Folders

Drop files or a folder onto the Fieldglass window (or press ++cmd+o++):

- **Single multichannel file**: `.ims`, `.ome.tif`, `.btf`, `.zarr`, `.npy`, `.nrrd`, `.png`
- **Same-FOV single-channel TIFFs**: auto-sorted by wavelength (`405 → 488 → 561 → 637 nm`) and stacked into one composite
- **Multiple distinct images**: opens the first image and loads the remaining files into the folder scrubber queue (`◀ N / M ▶`)
- **Folders**: auto-detects multichannel folders, OME-Zarr stores, `.fgspatial` spatial companion bundles, or optional DIPS experiment directories
- **Fiji sidecars**: drop `.roi`, `RoiSet.zip`, or `.lut` files directly onto an open image to import ROIs or apply a Fiji lookup table

---

## 2. Choose Simple or Advanced Mode & Scrub Folders

- **Simple / Advanced Mode (++opt+cmd+e++)**: Simple mode shows a focused multichannel viewer with contrast cards and folder stepping. Advanced mode exposes ROI, Mask, Spot, DIPS, and Spatial controls. By default, **Settings (++cmd+comma++)** uses `Auto (Smart)`: plain multichannel TIFFs and folders open in Simple mode, while datasets with DIPS stages, Spatial bundles, Masks, Spots, or ROIs open in Advanced mode.
- **Folder Image Scrubber (`◀ N / M ▶`)**: Step through sibling images with ++opt+left++ / ++opt+right++ (or plain ++left++ / ++right++ in Simple mode), or click the `◀ N / M ▶` pill to filter and jump by filename.
- **Contrast Lock (++cmd+k++)**: Lock your channel display recipe so black/white levels, gamma, and LUTs persist while stepping across FOVs.
- **Image Info (++i++)**: Works on every opened image to show the full file path, **Copy Path**, **Show in Finder**, dimensions, calibration, and optional processing metadata.

---

## 3. Navigate & Inspect

| Action | Gesture / Shortcut |
|---|---|
| Pan | Drag with mouse or two-finger trackpad scroll |
| Zoom | Pinch, scroll wheel, ++plus++ / ++minus++, ++0++ (Fit), ++cmd+1++ (1:1) |
| Toggle / Solo channels | ++1++–++9++ to toggle, ++opt+1++–++opt+9++ to solo |
| Smart Brightness (2-click toggle) | ++shift+a++ (all channels) or click **Smart** on a channel card |
| 1–99% Auto / Full Range / Log γ | ++a++ / ++shift+f++ / ++l++ |
| HiLo + 65535 Clip Overlay | ++c++ (uses GPU max-mipmaps so saturated pixels stay visible zoomed out) |
| Split-Channel Grid | ++g++ (synchronized pan/zoom across every channel + composite) |
| Compact / Detailed Channel Cards | ++opt+cmd+l++ |
| Image Info | ++i++ (full path, Copy Path, Show in Finder, dimensions & calibration) |
| Z-Scrub / 5-Mode Z-Projection | ++bracket-left++ / ++bracket-right++, ++p++ for projection, ++backslash++ to play |
| Undo / Redo | ++cmd+z++ / ++shift+cmd+z++ |
| Keyboard Shortcuts & Gestures | `?` or ++cmd+slash++ (interactive Keyboard Map & searchable list) |

---

## 4. Measure ROIs, Curate Masks & Analyze Spots

- **Calibrated Ruler & 2D Strip Profile (++r++)**: Click two points or drag a line; adjust perpendicular averaging width (`1–51 px`) and export Euclidean-calibrated intensity profiles.
- **Crop / ROI Box (++x++) & Region Windows (++shift+cmd+n++)**: Drag a box for **Open Region in New Window (++shift+cmd+n++)**, **3D Orthogonal Z-View (++opt+cmd+z++)**, **Export (++cmd+e++)**, ROI-scoped spot calling, or 16-bit lossless Fiji Crop.
- **Multi-ROI Manager (++shift+cmd+r++) & Measure (++opt+cmd+m++)**: Draw Rect, Oval, Polygon, Line, or Multi-Point ROIs, press ++t++ to promote an active crop or ruler, quantify raw 16-bit channels (`Area µm²`, anisotropic `Perim_um`, `Mean`, `StdDev`, `Median`, `IntDen`, `RawIntDen`), and copy TSV or export `RoiSet.zip`.
- **Masks & Cellpose Manager (++shift+cmd+m++)**: Manage 16/32-bit segmentation layers, curate objects non-destructively (`Flag`, `Hide`, `Restore`, `Bake Clean Layer`), run Cellpose 4.3 (`cpsam`, `cpsam_v2`, `cpdino`) or v3 on Apple Silicon MPS (++opt+cmd+c++), and export filtered TSV/CSV object stats. User-created masks save to `_fieldglass_masks/` without touching pipeline `_masks/` folders.
- **Spots & RS-FISH (++shift+cmd+o++) & PSF Size (++opt+cmd+o++)**: Run native ~50 ms 2D DoG + Radial Symmetry detection, launch calibrated or interactive **Fiji RS-FISH**, import Spotiflow / RS-FISH / TrackMate / Big-FISH / AirLocalize CSVs, and inspect 2D elliptical Gaussian `FWHM` fits, radial profiles, and ensemble mean PSFs in **Spots › PSF & Overlap › PSF Size**.
- **Analysis Studio (++shift+cmd+t++)**: Live Metal GPU Thresholding (`Otsu`, signed-distance `Triangle`, `Yen`, `Li`, `Moments`, with live Oval/Polygon ROI masking) plus 8-connected particle counting and 2D Colocalization (`Pearson r`, `r_thr`, Costes thresholded Manders `tM1`/`tM2`, `Li ICQ`, interactive cytofluorogram).

---

## 5. Compare, Save Datasets & Round-Trip with Fiji

- **Compare any two files (++cmd+d++)**: Load a partner image via **File › Compare with…** for live GPU **Split Wipe (++w++)**, **Signed Residual (++d++)**, **Cyan/Magenta Anaglyph**, or **Partner Overlay**.
- **Synchronized Multi-Window**: Open another window (++cmd+n++) and lock pan, zoom, and Z across windows via **Window › Synchronize All Windows (++shift+cmd+y++)**.
- **Save Image / Dataset… (++cmd+s++)**: Save a full image or unsaved cropout as a lossless 16-bit multi-channel ImageJ TIFF (with optional companion masks, ROIs, spots, and display recipe), a self-contained `.fgproject` package, or split per-channel 16-bit TIFFs.
- **Save / Open Project (++ctrl+cmd+s++ / ++ctrl+cmd+o++)**: Save a self-contained `.fgproject` workspace package containing display recipes, custom LUTs, `rois.zip`, `masks/`, `spots/`, BigWarp landmarks, GPU nudge, and optionally embedded 16-bit calibrated TIFFs.
- **Fiji Round-Trip (++shift+cmd+f++)**: Send 8-, 16-, 32-bit, or RGB stacks, contrast windows, LUTs, calibration, and ROIs to a single Fiji instance. Saving in Fiji triggers an `Updated in Fiji · [Wipe] [Residual] [Reload]` banner back in Fieldglass.
- **Export Figures & Measurements (++cmd+e++ / ++shift+cmd+e++)**: Open **Export…** for PNG, LZW RGB TIFF, JPEG, calibrated 16-bit `IJMetadata` TIFF, channel legends, scale bars, Split Grids, and bundled CSV/TSV measurement exports.
