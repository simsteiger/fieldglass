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
| Z-Scrub / 5-Mode Z-Projection | ++bracket-left++ / ++bracket-right++, ++p++ for projection, ++backslash++ to play |
| Undo / Redo | ++cmd+z++ / ++shift+cmd+z++ |
| Shortcuts & Gestures Reference | `?` or ++cmd+slash++ (searchable overlay) |

---

## 4. Measure ROIs, Segment Masks & Detect Spots

- **Calibrated Ruler & 2D Strip Profile (++r++)**: Click two points or drag a line; adjust perpendicular averaging width (`1–51 px`) and copy CSV intensity profiles.
- **Crop / ROI Box (++x++)**: Drag a box for 3D Orthogonal Z-View (++opt+cmd+z++), Export & Crop Studio (++cmd+e++), ROI-scoped spot calling, or 16-bit lossless Fiji Crop.
- **Multi-ROI Manager (++shift+cmd+r++) & Measure (++opt+cmd+m++)**: Draw Rect, Oval, Polygon, Line, or Multi-Point ROIs, press ++t++ to promote an active crop or ruler, quantify raw 16-bit channels (`Area µm²`, `Mean`, `StdDev`, `Median`, `IntDen`, `RawIntDen`), and copy TSV or export `RoiSet.zip`.
- **Masks & Cellpose/SAM Manager (++shift+cmd+m++)**: Manage segmentation layers, run CellposeSAM (`cpsam`) or Cellpose v3 on Apple Silicon MPS (++opt+cmd+c++), and export per-object multi-channel stats. User-created masks save to `_fieldglass_masks/` without touching pipeline `_masks/` folders.
- **Spots & RS-FISH Manager (++shift+cmd+o++)**: Run native ~50 ms 2D DoG + Radial Symmetry spot detection, import Spotiflow / RS-FISH / TrackMate / Big-FISH / AirLocalize CSVs, or open the **Spotiflow & PSF Investigator (++opt+cmd+o++)**.
- **Analysis Studio (++shift+cmd+t++)**: Live GPU Thresholding (`Otsu`, `Triangle`, `Yen`, `Li`, `Moments`) with 8-connected particle counting and 2D Colocalization (`Pearson r`, `Manders M1/M2`, `Li ICQ`, Costes cytofluorogram).

---

## 5. Compare, Save Workspaces & Round-Trip with Fiji

- **Compare any two files (++cmd+d++)**: Load a partner image for live GPU **Split Wipe (++w++)**, **Signed Residual (++d++)**, **Cyan/Magenta Anaglyph**, or **Partner Composite Overlay**.
- **Synchronized Multi-Window**: Open another window (++cmd+n++) and lock pan, zoom, and Z across windows via **Window › Synchronize All Windows (++shift+cmd+y++)**.
- **Save `.fgproject` Package (++ctrl+cmd+s++)**: Save a self-contained `.fgproject` workspace package containing display recipes, custom LUTs, `rois.zip`, `masks/`, `spots/`, BigWarp landmarks, GPU nudge, and optionally embedded 16-bit calibrated TIFFs. Reopen with ++ctrl+cmd+o++.
- **Fiji Round-Trip (++shift+cmd+f++)**: Send the active stack, contrast windows, LUTs, calibration, and ROIs to a single Fiji instance. Saving in Fiji triggers an `Updated in Fiji · [Wipe] [Residual] [Reload]` banner back in Fieldglass.
- **Export Figures (++cmd+e++ / ++shift+cmd+e++)**: Open **Export & Crop Studio** for PNG, LZW RGB TIFF, JPEG, calibrated 16-bit `IJMetadata` TIFF, channel legends, scale bars, Split Grids, and bundled CSV/TSV statistics.
