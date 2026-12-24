# Fiji / ImageJ Companion Guide

Fieldglass is engineered to sit directly in front of **Fiji / ImageJ** as an instant Apple Silicon Metal darkroom — keeping both tools tightly coupled without replacing Fiji's rich Java plugin ecosystem.

## 1. One-Key Single-Instance Handoff (++shift+cmd+f++)

Press **++shift+cmd+f++** (or click **Fiji** in the bottom bar) to send the active stack (or soloed channel) to Fiji:

- Launches Fiji once with `--force-single-instance --port7` so subsequent handoffs reuse the exact same Fiji JVM without spawning duplicate Dock icons.
- Preserves your exact Fieldglass **Black/White contrast window**, **LUT** (built-in or custom `.lut`), **physical µm/px calibration**, and **current Z-slice**.
- Opens Imaris `.ims` files cleanly via windowless Bio-Formats (`series_1`) and merges separate single-channel TIFFs into a Fiji Composite stack.
- **Automatic ROI Sync**: When Fieldglass has active ROIs in the **ROI Manager** (or a drawn Canvas Crop Box), Fieldglass automatically writes a lossless `RoiSet.zip` and loads it straight into Fiji's ROI Manager (`Show All with labels`).

---

## 2. Live Round-Trip File Watcher (`Updated in Fiji`)

Whenever you send an image or 16-bit crop to Fiji, Fieldglass arms a lightweight `DispatchSourceFileSystemObject` watcher on the file's directory (catching atomic saves reliably).

Save your processed result in Fiji (++cmd+s++), and Fieldglass immediately displays a non-blocking banner:

> **`Updated in Fiji · sample.tif`** &nbsp; `Wipe` &nbsp; `Residual` &nbsp; `Reload`

- **Wipe**: Opens the Fiji-processed image as a live 60 fps GPU Split-Curtain partner (++w++) against the original.
- **Residual**: Inspects the diverging signed pixel residual (`Original − Fiji`) on Metal to audit whether a filter removed noise or altered true signal.
- **Reload**: Replaces the active canvas with the saved Fiji file.

---

## 3. Lossless 16-Bit Crop to Fiji

On multi-gigabyte stitches, draw a Crop / ROI box (**++x++**) and click **Fiji Crop** (or **File › Fiji Companion › Send Cropped ROI (16-bit Lossless) to Fiji**). Fieldglass exports a calibrated lossless 16-bit ImageJ TIFF to `~/Library/Caches/Fieldglass/FijiHandoff/` and opens it in Fiji with live round-trip watching active.

---

## 4. Native Fiji `.lut` Metal GPU Atlas

Fieldglass discovers every `.lut` file installed in `/Applications/Fiji.app/luts/` and `~/Library/Application Support/Fieldglass/LUTs/` (supporting 768-byte binary, 800-byte NIH, and ASCII `.lut` formats) and uploads active ramps into a `256 × 24` Metal GPU lookup-table atlas (`texture(27)`, `lutMode == 6`).

- Pick any Fiji LUT from the **Fiji LUTs** picker inside any channel card.
- Drag-and-drop any `.lut` file onto Fieldglass to install and apply it immediately.
- Custom Fiji LUTs persist inside `.fieldglass.json` recipes and `.fgproject` workspaces, and match identically in Export Studio & headless CLI renders.

---

## 5. Lossless `.roi` & `RoiSet.zip` Codec

- **Import**: Drag-and-drop `.roi` or `RoiSet.zip` onto Fieldglass (or **File › Fiji Companion › Import ImageJ ROIs…**).
- **Export**: Save all managed ROIs via **File › Fiji Companion › Export ImageJ RoiSet.zip…** (pure-Swift ImageJ `Iout` v227 binary encoder with STORE + DEFLATE ZIP support).

---

## 6. Live BigWarp Registration Refinement

When comparing a Primary and registered Partner image (**++cmd+d++**) or `.fgspatial` bundle:

1. Choose **File › Fiji Companion › Refine Registration in Fiji BigWarp…**.
2. Fieldglass launches Fiji BigWarp pre-loaded with Primary (Fixed), Partner (Moving), and `bigwarp_landmarks.csv`.
3. Every time you save landmarks in BigWarp, Fieldglass automatically reloads the CSV, refits the 2D affine residual, and updates the live canvas overlay.

---

## 7. Optional Fiji Plugin: `Plugins › Fieldglass › Send to Fieldglass`

Choose **File › Fiji Companion › Install Fieldglass Bridge Plugin in Fiji…** (strictly opt-in; never modifies `/Applications/Fiji.app` unless clicked) to install:

- `/Applications/Fiji.app/macros/AutoRun/Fieldglass_Bridge.ijm`
- `/Applications/Fiji.app/plugins/Fieldglass/Send_to_Fieldglass.ijm`

Restart Fiji once, and use **Plugins › Fieldglass › Send to Fieldglass** to send any open Fiji image (+ its ROI Manager) straight into Fieldglass.
