# Fiji / ImageJ Companion Guide

Fieldglass is engineered to sit right in front of **Fiji / ImageJ** as a 60+ fps native Apple Silicon Metal darkroom — keeping both tools seamlessly synchronized without replacing Fiji's rich plugin ecosystem.

## 1. One-Key Single-Instance Handoff (`⇧⌘F`)

Press **`⇧⌘F`** (or click **Fiji** in the bottom bar) to send the active stack (or soloed channel) to Fiji:
- Launches Fiji once with `--force-single-instance --port7` so subsequent handoffs reuse the exact same Fiji JVM without spawning duplicate Dock icons.
- Preserves your exact Fieldglass **Black/White contrast window**, **LUT** (built-in or custom `.lut`), **physical µm/px calibration**, and **current Z-slice**.
- Automatically opens Imaris `.ims` files via windowless Bio-Formats (`series_1`) and merges separate single-channel TIFFs into a Fiji Composite stack.
- **Automatic ROI Sync**: If you have active ROIs in Fieldglass's **ROI Manager** (or a drawn Canvas Crop Box), Fieldglass automatically packs them into a lossless `RoiSet.zip` and loads them straight into Fiji's ROI Manager (`Show All with labels`).

## 2. Live Round-Trip Editing (`Updated in Fiji` Banner)

Whenever you send an image or 16-bit crop to Fiji, Fieldglass arms a lightweight `DispatchSourceFileSystemObject` watcher on the file.
When you run a filter, background subtraction, or deconvolution in Fiji and save (`⌘S`), Fieldglass immediately shows a live banner at the top of the darkroom:

> **`Updated in Fiji · sample.tif`  `[Wipe]` `[Residual]` `[Reload]`**

- **Wipe**: Opens the Fiji-processed image as a live GPU Split-Curtain partner (`W`) against your original.
- **Residual**: Computes the live GPU signed pixel residual (`Original − Fiji`) to audit whether your filter removed noise or altered real signal.
- **Reload**: Replaces the active canvas with the saved Fiji output.

## 3. Lossless 16-Bit Crop to Fiji

Draw a crop box (`X`) on any massive multi-gigabyte stitch and click **Fiji Crop** (or `File › Fiji Companion › Send Cropped ROI (16-bit Lossless) to Fiji`). Fieldglass writes a calibrated lossless 16-bit ImageJ TIFF into `~/Library/Caches/Fieldglass/FijiHandoff/` and opens it in Fiji with live round-trip watching active — so you can run heavy Fiji plugins on a small ROI in milliseconds instead of waiting for a 3 GB stitch to load in Java.

## 4. Native Fiji `.lut` Support on Metal GPU

Fieldglass automatically discovers every `.lut` file in `/Applications/Fiji.app/luts/` and `~/Library/Application Support/Fieldglass/LUTs/` (768-byte binary, 800-byte NIH, and ASCII formats) and renders them at 60+ fps via a `256×24` Metal GPU lookup-table atlas (`lutMode == 6`).
- Select any Fiji LUT from the **Fiji LUTs** picker inside each channel card.
- Drag-and-drop any `.lut` file onto Fieldglass to install and apply it immediately.
- Custom Fiji LUTs are saved in `.fieldglass.json` recipes and `.fgproject` workspaces, and matched pixel-for-pixel in headless/Studio PNG & TIFF exports.

## 5. Lossless `.roi` & `RoiSet.zip` Interoperability

- **Import**: Drag-and-drop any ImageJ `.roi` or `RoiSet.zip` directly onto Fieldglass (or use `File › Fiji Companion › Import ImageJ ROIs…`).
- **Draw & Measure Natively (`⇧⌘R`)**: Draw Rect, Oval, Polygon, Line, or Multi-Point ROIs directly on the Metal canvas, run multi-channel raw 16-bit **Measure** (`Area µm²`, `Mean`, `StdDev`, `Median`, `Min`, `Max`, `IntDen`, `RawIntDen`), and copy TSV straight into Excel, Prism, or R.
- **Export**: Save `RoiSet.zip` (`File › Fiji Companion › Export ImageJ RoiSet.zip…`) for 100% lossless reopening in Fiji's ROI Manager.

## 6. Live BigWarp Registration Refinement

When inspecting a registered partner image (`⌘D`) or `.fgspatial` bundle:
1. Choose **`File › Fiji Companion › Refine Registration in Fiji BigWarp…`**.
2. Fieldglass launches Fiji BigWarp with Primary (Fixed), Partner (Moving), and your current `bigwarp_landmarks.csv`.
3. Whenever you save landmarks in BigWarp, Fieldglass automatically reloads the CSV, refits the affine residual, and updates the live canvas overlay.

## 7. Optional Fiji Plugin: `Plugins › Fieldglass › Send to Fieldglass`

Choose **`File › Fiji Companion › Install Fieldglass Bridge Plugin in Fiji…`** (opt-in; never touches `/Applications/Fiji.app` unless you click it) to install:
- `/Applications/Fiji.app/macros/AutoRun/Fieldglass_Bridge.ijm`
- `/Applications/Fiji.app/plugins/Fieldglass/Send_to_Fieldglass.ijm`

After restarting Fiji once, you can send any active Fiji window (+ its ROI Manager) straight into Fieldglass via **Plugins › Fieldglass › Send to Fieldglass**.
