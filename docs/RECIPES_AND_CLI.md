# Reproducible Display Recipes & CLI Reference

Fieldglass ships with a headless CLI inside `Fieldglass.app` (installable as `fieldglass` via **Fieldglass › Install “fieldglass” CLI Tool…**) so every figure panel, Z-projection, multi-panel split grid, and denoising residual QC image can be regenerated deterministically from raw `.ims` or TIFF files.

---

## 1. Display Recipes (`.fieldglass.json`)

Save your exact darkroom settings with **`⇧⌘S`** (**File › Save Display Recipe…**) or copy them to the clipboard (**File › Copy Display Recipe JSON**):

```json
{
  "channels": [
    {
      "blackPoint": 555,
      "gamma": 1,
      "index": 0,
      "isVisible": true,
      "label": "637 nm",
      "lut": "tint",
      "tint": { "b": 0.78, "g": 0.22, "name": "Magenta", "r": 0.98 },
      "wavelengthNm": 637,
      "whitePoint": 4278
    },
    {
      "blackPoint": 478,
      "gamma": 1,
      "index": 1,
      "isVisible": true,
      "label": "488 nm",
      "lut": "tint",
      "tint": { "b": 0.42, "g": 0.96, "name": "Green", "r": 0.12 },
      "wavelengthNm": 488,
      "whitePoint": 3747
    },
    {
      "blackPoint": 522,
      "gamma": 1,
      "index": 2,
      "isVisible": true,
      "label": "405 nm",
      "lut": "tint",
      "tint": { "b": 1, "g": 0.56, "name": "Blue", "r": 0.28 },
      "wavelengthNm": 405,
      "whitePoint": 7131
    }
  ],
  "schemaVersion": 1,
  "showClipOverlay": false,
  "showMasks": true,
  "showScaleBar": true
}
```

Apply any recipe in the GUI with **`⌥⌘R`**, or lock live settings across FOVs with **`⌘K`**.

---

## 2. Headless CLI Commands

### Export a calibrated 31-slice `.ims` Max Intensity Projection
```bash
fieldglass --export f7_mip.png --mip --scale-bar sample_F7.ims
```

### Export a publication-ready 2×2 Split-Channel Figure Panel with a saved Recipe
```bash
fieldglass --export fig2_panelA.png --grid --mip --scale-bar \
  --recipe fig2.fieldglass.json sample_F7.ims
```

### Export a specific Z slice (1-based) with Cellpose mask outlines
```bash
fieldglass --export z12_masks.png --z 12 --masks --scale-bar stack.ome.tif
```

### Export a Denoising Signed Residual QC Map (`current − partner`)
```bash
fieldglass --export f7_denoise_residual.png \
  --diff ./_TIF_MaxProj/_corrected/_405/F7.tif \
  --diff-gain 4.0 --scale-bar \
  ./_TIF_MaxProj/_denoised/_405/F7_denoised.tif
```

### Export a Stitched Mosaic with Color-Coded Seam Confidence Overlay
```bash
fieldglass --export mosaic_seams.png --seams --scale-bar \
  ./_TIF_MaxProj/_stitched/experiment/Fused_multichannel.tif
```

### Launch QuickView HUD or Background Menu Bar Companion
```bash
fieldglass --quickview sample_F7.ims
fieldglass --background
```

---

## 3. URL Scheme (`fieldglass://`)

Trigger Fieldglass from scripts, Raycast, Alfred, Obsidian, or HTML lab notebooks:

| URL | Action |
|---|---|
| `fieldglass://open?path=/abs/path/to/F7.ims` | Open file or folder in the full darkroom |
| `fieldglass://quickview?path=/abs/path/to/F7.ims` | Open directly in the floating QuickView HUD |
| `fieldglass://open-stack?path=/abs/path/to/405nm_F7.tif` | Auto-discover and open all sibling wavelength channels |
| `fieldglass://fiji?path=/abs/path/to/F7.tif` | Hand file(s) straight to Fiji |

---

## 4. Automated Live GUI + Metal GPU Self-Test

Verify the compiled binary, Metal shaders, close/reopen buffer purging, `.ims` decoding, Z-scrubbing, Split Grid, Ruler + Line Profile, DIPS stages/masks/cell-stats/seams, and QuickView promotion in one command:

```bash
fieldglass --gui-self-test /tmp/fieldglass-selftest
```
