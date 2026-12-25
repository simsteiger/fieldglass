# CLI, Display Recipes & URL Scheme Reference

Link the CLI binary via **Fieldglass › Install “fieldglass” CLI Tool…** or:

```bash
ln -sf /Applications/Fieldglass.app/Contents/MacOS/Fieldglass /opt/homebrew/bin/fieldglass
```

---

## Headless Export & Inspection CLI

```bash
# Open one or more files, folders, OME-Zarr stores, .fgspatial, or .fgproject in GUI
fieldglass sample_F7.ims
fieldglass study.fgspatial

# Floating QuickView HUD from terminal
fieldglass --quickview sample_F7.ims

# Calibrated 31-slice .ims Max Intensity Projection PNG
fieldglass --export f7_mip.png --mip --scale-bar sample_F7.ims

# Publication Split-Channel Grid using a locked Display Recipe
fieldglass --export fig1_grid.png --grid --mip --scale-bar \
  --recipe fig1.fieldglass.json sample_F7.ims

# Signed diverging Stage Residual QC (current - partner at 4x gain)
fieldglass --export residual.png --diff corrected_F7.tif --diff-gain 4 \
  --scale-bar denoised_F7.tif

# Stitched mosaic annotated with exact overlap corridors & seam confidence
fieldglass --export mosaic_seams.png --seams --scale-bar Fused_multichannel.tif

# Automated live AppKit + Metal GPU self-test suite (T1-T18 + Retina screenshots)
fieldglass --gui-self-test /tmp/fieldglass-selftest
```

### Complete CLI Flags

| Flag | Description |
|---|---|
| `--export <out.png>` | Run headless CPU/CoreGraphics export without launching the GUI |
| `--mip` | Compute Max Intensity Projection across all Z slices |
| `--z <1-based>` | Export a specific Z slice (1-indexed) |
| `--grid` | Render synchronized Split-Channel Grid (`N channels + Composite`) |
| `--diff <partner.tif>` | Render diverging signed residual (`input − partner`) |
| `--diff-gain <float>` | Amplify signed residual (`1.0`–`10.0`, default `3.0`) |
| `--recipe <file.fieldglass.json>` | Apply exact B/W, γ, tints, and built-in/custom Fiji LUTs |
| `--scale-bar` | Burn calibrated micrometer scale bar (skipped if uncalibrated) |
| `--masks` | Burn Cellpose segmentation mask outlines |
| `--seams` | Burn DIPS overlap corridors & seam confidence pills |
| `--clip` | Burn 3-state HiLo + 65535 clipping diagnostic overlay |
| `--raw` | Use raw sibling planes instead of corrected planes |
| `--quickview` | Open in floating QuickView HUD instead of full darkroom |
| `--background` | Start menu bar companion only without opening main window |

---

## Reproducible Display Recipes (`.fieldglass.json`)

Lock contrast across FOVs in the GUI (**++cmd+k++**) and save via **++shift+cmd+s++**:

```json
{
  "schemaVersion": 1,
  "sourceTitle": "sample_F7.ims",
  "showScaleBar": true,
  "showMasks": true,
  "showClipOverlay": false,
  "channels": [
    {
      "index": 0,
      "wavelengthNm": 405,
      "label": "405 nm · DAPI",
      "blackPoint": 180,
      "whitePoint": 14500,
      "gamma": 1.0,
      "tint": { "name": "Blue", "r": 0.28, "g": 0.56, "b": 1.0 },
      "lut": "tint",
      "customLUTName": null,
      "isVisible": true
    }
  ]
}
```

When applied to a new FOV (**++opt+cmd+r++** or `--recipe`), channels match by `wavelengthNm` first and `index` second, and custom Fiji `.lut` ramps are restored automatically.

---

## `fieldglass://` & `dipsstudio://` URL Schemes

Integrate Fieldglass into notebooks, web portals, DIPS Studio, or automation scripts:

```text
fieldglass://open?path=/absolute/path/to/image.ims
fieldglass://open?path=/absolute/path/to/Fused_multichannel.tif&seams=1
fieldglass://open-stack?path=/absolute/path/to/sample_405nm.tif
fieldglass://quickview?path=/absolute/path/to/stack.ome.tif
fieldglass://fiji?path=/absolute/path/to/image.tif
```

When paired with **DIPS Studio**, **DIPS › Open Dataset in DIPS Studio…** hands off the active directory and stage via `dipsstudio://open?path=...&stage=...&source=fieldglass`, while completed pipeline outputs open back into Fieldglass via `fieldglass://open`.
