# 5-Minute Quickstart

## 1. Open Anything by Drag-and-Drop

Drop any supported file or folder onto the Fieldglass window (or press ++cmd+o++):

- **Single multichannel file**: `.ims`, `.ome.tif`, `.btf`, `.zarr`, `.npy`, `.nrrd`, `.png`
- **Multiple single-channel TIFFs**: auto-sorted by wavelength (`405 → 488 → 561 → 637 nm`) and stacked into one composite
- **A folder**: auto-detects DIPS experiment folders, multi-channel FOVs, OME-Zarr stores, or `.fgspatial` spatial companion bundles
- **Fiji sidecars**: drop `.roi`, `RoiSet.zip`, or `.lut` files directly onto an open image to import ROIs or apply a Fiji lookup table without closing your image!

---

## 2. Navigate & Inspect at 60–1,200 fps

| Action | Gesture / Shortcut |
|---|---|
| **Pan** | Drag with mouse or two-finger trackpad scroll |
| **Zoom** | Pinch, scroll wheel, ++plus++ / ++minus++, ++0++ (Fit), ++cmd+1++ (1:1 pixel-exact) |
| **Toggle / Solo channels** | ++1++–++9++ to toggle, ++opt+1++–++opt+9++ to solo |
| **Smart Brightness (2-click toggle)** | ++shift+a++ (all channels) or click **Smart** on any channel card |
| **1–99% Auto / Full Range / Log γ** | ++a++ / ++shift+f++ / ++l++ |
| **HiLo + 65535 Clip Overlay** | ++c++ (uses GPU max-mipmaps so single saturated pixels stay visible zoomed out) |
| **Split-Channel Grid** | ++g++ (synchronized pan/zoom across every channel + composite) |
| **Z-Scrub / 5-Mode Z-Projection** | ++bracket-left++ / ++bracket-right++, ++p++ for projection, ++backslash++ to play |

---

## 3. Measure, Threshold & Analyze Natively

- **Calibrated Ruler & 2D Strip Profile (++r++)**: Click two points or drag a line; adjust perpendicular averaging width (`1–51 px`) and copy raw CSV intensity profiles.
- **Crop / ROI Box (++x++)**: Drag a box for instant **3D Orthogonal Z-View**, **Crop & Export Studio**, **Spotiflow ROI scoping**, or **16-bit lossless Fiji Crop**.
- **Multi-ROI Manager (++shift+cmd+r++)**: Draw Rect, Oval, Polygon, Line, or Multi-Point ROIs, press ++t++ to promote any active crop/ruler, quantify all channels (`Area µm²`, `Mean`, `StdDev`, `Median`, `IntDen`, `RawIntDen`), and copy TSV or save `RoiSet.zip`.
- **Analysis Studio (++shift+cmd+t++)**: Live GPU Thresholding (`Otsu`, `Triangle`, `Yen`, `Li`, `Moments`) with particle counting and real-time 2D Colocalization (`Pearson r`, `Manders M1/M2`, `Li ICQ`, Costes cytofluorogram).

---

## 4. Compare Stages, Modalities, or Windows

- **Compare any two files (++cmd+d++)**: Open a partner image for live GPU **Split Wipe (++w++)**, **Signed Residual (++d++)**, **Cyan/Magenta Anaglyph**, or **Multi-Channel Overlay**.
- **Multiple Synchronized Windows**: Open a second window with ++cmd+n++ and lock pan, zoom, and Z across all windows via **Window › Synchronize All Windows (++shift+cmd+y++)**.
- **Save Your Workspace**: Press ++opt+cmd+s++ to save a `.fgproject` file preserving images, recipes, custom Fiji LUTs, ROIs, BigWarp landmarks, and GPU registration nudge.

---

## 5. Round-Trip with Fiji & Export Publication Figures

- Press **++shift+cmd+f++** to open the active stack + your exact B/W windows, LUTs, calibration, and active ROIs directly inside a single Fiji instance. Save in Fiji to get an instant **`Updated in Fiji · [Wipe] [Residual] [Reload]`** banner back in Fieldglass.
- Press **++cmd+e++** for **Export & Crop Studio**: PNG, LZW RGB TIFF, JPEG, or calibrated lossless **Raw 16-bit TIFF** with color-coded channel legend, scale bar, Split Grid, or Overview + Zoom Inset.
