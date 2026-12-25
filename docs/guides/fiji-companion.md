# Fiji / ImageJ Companion Guide

Fieldglass sits directly in front of **Fiji / ImageJ** as a native Apple Silicon Metal viewer—keeping both tools coupled without replacing Fiji's Java plugin ecosystem.

Fieldglass automatically discovers Fiji across `/Applications/Fiji.app`, `/Applications/Fiji/Fiji.app`, and `~/Applications/Fiji.app`.

## 1. One-Key Single-Instance Handoff (++shift+cmd+f++)

Press **++shift+cmd+f++** (or choose **File › Open Active Stack in Fiji**) to send the active stack (or soloed channel) to Fiji:

- Launches Fiji once with `--force-single-instance --port7` so subsequent handoffs reuse the same Fiji JVM without spawning duplicate Dock icons.
- Scales Fieldglass's **Black/White contrast window** accurately for **8-bit, 16-bit, 32-bit float, and 24-bit RGB** images without RGB LUT aborts, preserving Merge Channels LUTs, **physical µm/px calibration**, and the **current Z-slice**.
- Opens Imaris `.ims` files cleanly via windowless Bio-Formats (`series_1`), merges separate single-channel TIFFs into a Fiji Composite stack, and opens single-channel crops directly in grayscale/color mode.
- **Automatic ROI Sync**: When Fieldglass has active ROIs in the **ROI Manager** (or a drawn Canvas Crop Box), Fieldglass writes a lossless `RoiSet.zip` and loads it into Fiji's ROI Manager (`Show All with labels`).

---

## 2. Live Round-Trip File Watcher (`Updated in Fiji`)

Whenever you send an image or 16-bit crop to Fiji, Fieldglass arms a lightweight `DispatchSourceFileSystemObject` watcher on the file's directory (catching atomic saves reliably).

Save your processed result in Fiji (++cmd+s++), and Fieldglass displays a non-blocking banner:

> **`Updated in Fiji · sample.tif`** &nbsp; `Wipe` &nbsp; `Residual` &nbsp; `Reload`

- **Wipe**: Opens the Fiji-processed image as a live GPU Split-Curtain partner (++w++) against the original.
- **Residual**: Inspects the diverging signed pixel residual (`Original − Fiji`) on Metal to audit whether a filter removed noise or altered true signal.
- **Reload**: Replaces the active canvas with the saved Fiji file.

---

## 3. Lossless 16-Bit Crop to Fiji

On large stitches, draw a Crop / ROI box (**++x++**) and choose **File › Fiji Companion › Send Cropped ROI (16-bit Lossless) to Fiji** (or click **Fiji Crop** on the crop ribbon). Fieldglass exports a calibrated lossless 16-bit ImageJ TIFF to `~/Library/Caches/Fieldglass/FijiHandoff/` and opens it in Fiji with live round-trip watching active.

---

## 4. Calibrated & Interactive Fiji RS-FISH (++shift+cmd+o++)

From **Analyze › Spots & RS-FISH…** (++shift+cmd+o++), Fieldglass can launch Fiji's **RS-FISH** (`Radial Symmetry` update site) plugin on the selected channel:

- **Auto (Calibrated)** mode passes `compute_min/max`, computes channel-specific DoG and spot-intensity thresholds from each channel's robust median and MAD noise floor, and exposes support radius, max error, minimum inlier ratio, background subtraction, and spot intensity estimation methods in the RS-FISH settings popover.
- **Interactive Sliders** mode opens Fiji's live RS-FISH DoG & RANSAC preview with exact 16-bit image min/max. Clicking **OK** in Fiji saves the `smFISH localizations` table to CSV, and Fieldglass's file watcher automatically imports it as a new spot layer.

---

## 5. Native Fiji `.lut` Metal GPU Atlas

Fieldglass discovers `.lut` files installed in `<Fiji.app>/luts/` and `~/Library/Application Support/Fieldglass/LUTs/` (supporting 768-byte binary, 800-byte NIH, and ASCII `.lut` formats) and uploads active ramps into a `256 × 24` Metal GPU lookup-table atlas (`texture(27)`, `lutMode == 6`).

- Pick any Fiji LUT from the **Fiji LUTs** picker inside any channel card.
- Drag-and-drop any `.lut` file onto Fieldglass to install and apply it immediately.
- Custom Fiji LUTs persist inside `.fieldglass.json` recipes and `.fgproject` workspaces, and match identically in Export and headless CLI renders.

---

## 6. Lossless `.roi` & `RoiSet.zip` Codec

- **Import**: Drag-and-drop `.roi` or `RoiSet.zip` onto Fieldglass (or **File › Fiji Companion › Import ImageJ ROIs (.roi / RoiSet.zip)…**).
- **Export**: Save all managed ROIs via **File › Fiji Companion › Export ImageJ RoiSet.zip…** (pure-Swift ImageJ `Iout` v227 binary encoder with STORE + DEFLATE ZIP support).

---

## 7. Live BigWarp Registration Refinement

When comparing a Primary and registered Partner image (**++cmd+d++**) or `.fgspatial` bundle:

1. Choose **File › Fiji Companion › Refine Registration in Fiji BigWarp…**.
2. Fieldglass launches Fiji BigWarp (opening `.ims` and proprietary formats via Bio-Formats automatically) pre-loaded with Primary (Fixed), Partner (Moving), `bigwarp_landmarks.csv`, and the `apply` option enabled.
3. Every time you save landmarks in BigWarp, Fieldglass reloads the CSV, refits the 2D affine residual, and updates the live canvas overlay.

---

## 8. Optional Fiji Plugin: `Plugins › Fieldglass › Send to Fieldglass`

Choose **File › Fiji Companion › Install Fieldglass Bridge Plugin in Fiji…** (or install from **Settings (++cmd+comma++) → Fiji & LUTs**; strictly opt-in and never modifies Fiji unless clicked) to install:

- `<Fiji.app>/plugins/Fieldglass/Send_to_Fieldglass.ijm`

(Any legacy startup `AutoRun/Fieldglass_Bridge.ijm` script is removed automatically so Fiji never opens a startup Log window.) Restart Fiji once, and use **Plugins › Fieldglass › Send to Fieldglass** to duplicate and send any open Fiji image—together with its ROI Manager—directly to Fieldglass without altering the active Fiji window's save path.
