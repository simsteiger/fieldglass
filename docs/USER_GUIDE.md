# Fieldglass User Guide

Fieldglass is a native macOS Apple Silicon GPU darkroom and QuickView companion built specifically for fluorescence microscopy. It opens raw Imaris `.ims` stacks, OME-TIFFs, ImageJ hyperstacks, BigTIFFs, and RGB composites in milliseconds—without Python environments, Qt crashes, or JVM startup overhead.

---

## 1. Opening Files & Navigation

| Method | Behavior |
|---|---|
| **Double-click in Finder** | Opens `.tif` / `.tiff` / `.ims` directly in the darkroom (set as default via **Fieldglass › Set as Default for .tif / .tiff**). |
| **Drag & Drop** | Drop individual channels, a multi-page stack, an `.ims` file, or an entire folder onto the canvas or Dock icon. Re-dropping the same file always reloads from disk. |
| **QuickView HUD** | Right-click any `.tif` / `.tiff` / `.ims` or folder in Finder → **Services › QuickView in Fieldglass**, or click the menu bar icon (`viewfinder.circle`). |
| **Finder Spacebar Quick Look (`.ims`)** | Press **Space** in Finder on any `.ims` file to render a multi-channel false-color fluorescence composite with metadata bar natively—no Imaris license required. |
| **Terminal CLI (`fieldglass`)** | Run **Fieldglass › Install “fieldglass” CLI Tool…** once, then run `fieldglass F7.ims` or `fieldglass ./_TIF_MaxProj` from any shell. |

### Sibling Channel Discovery & Folder Scrubbing
- Opening a single wavelength file (e.g. `405nm_MAX_corr_..._F7.tif`) automatically scans for same-shape siblings (`_488`, `_561`, `_637`) across both flat folders and DIPS subdirectories (`_corrected/_405/` and `_405/_corrected/`). Click the glowing emerald **`Load Siblings · N ch ⌘L`** pill to merge them into one multichannel composite.
- Opening a multi-FOV single-wavelength folder opens the first FOV rather than erroneously stacking 18 FOVs as channels; use **`←` / `→`** in QuickView to scrub through every FOV in order.

---

## 2. Darkroom Display & Precision Contrast

### Exact 16-bit Histograms, Smart Brightness & HiLo Clipping
- Every fluorescence channel opens with an exact 65,536-bin **1st–99th percentile** auto-window (`Auto`, key `A`), or press **`Smart` (`⇧A`)** for deterministic one-click microscopy Smart Brightness: suppresses the camera background noise pedestal (`mode + 1σ`), sets `W` to the **foreground-only `p98.5`** (protecting sparse nucleoli and puncta from clipping), and applies gentle HDR-aware `γ` only when foreground dynamic range is wide.
- Each channel card renders a **Fiji-style dual Linear + subtle Log-ghost histogram** with a live **B→W (`γ`) transfer ramp** overlaid across the curve. Detached zero-padding borders (common on stitched mosaics) are automatically flagged (`0-pad`) and excluded from the data-adaptive axis (`Data` / `16-bit`).
- Drag the **`B`** (black) and **`W`** (white) handles directly, or **double-click** the `black — white` numbers to type exact `uint16` bounds (`Return` commits, `Esc` cancels).
- **3-State HiLo + Sensor Saturation Clip Overlay (`C`):** Press **`C`** (or click **`Clip`**) to inspect clipping live at any zoom level (using GPU peak-preserving max mips so saturated pixels never average away when zoomed out):
  - **Cobalt Blue (`≤ B`):** display black-crushed pixels / zero-padded margins
  - **Vivid Red-Orange (`≥ W`):** display white-clipped pixels
  - **Hot Magenta (`= 65535`):** true 16-bit hardware sensor saturation (also flagged by the **`65535 CLIP`** badge).

### Scientific LUTs & Multi-Channel Color Integrity
Each channel supports six lookup tables rendered natively in Metal:
- **Tint** — Additive wavelength false-color compositing. On 3-channel `405 / 488 / 637 nm` stacks (without `561 nm`), Fieldglass automatically assigns **Magenta** to `637 nm` so `Blue + Green + Cyan` never wash out green nucleoli.
- **Gray** — Pure luminance grayscale (morphology standard).
- **Fire** — 6-stop perceptually uniform Inferno/Fire heatmap for faint puncta & illumination gradients.
- **Viridis** — Colorblind-safe scientific standard colormap.
- **Cyan** — Fiji Cyan Hot ramp (obsidian → deep teal → cyan → white peaks).
- **Inv** — Ink-black signal on clean white paper for manuscript proofing.

---

## 3. Pixel-Perfect Zoom, Mipmaps & Split-Channel Grid

- **Zero-shimmer downsampling (`< 85%`):** On upload, a runtime Metal compute kernel builds a full `.r16Uint` mipmap pyramid (`fg_mip_mean` by default; toggle **View › Peak-Preserving Downsampling (Max Mip)** to preserve single-pixel puncta when zoomed way out). Downsampling averages raw `uint16` values *before* windowing and LUT mapping.
- **Pixel-perfect zoom (`≥ 100%`):** Pan origin snaps to exact integer device pixels on a microscopy zoom ladder (`6.25% · 12.5% · 25% · 50% · 100% · 200% · 400% · 800% · 1600% · 3200%`)—zero uneven texel columns, zero shimmer.
- **Pixel Grid (`≥ 800%`):** A subtle 1-device-px grid appears automatically from `800%` upward (toggleable in **View › Pixel Grid**, never burned into exports).
- **2×2 Split-Channel Grid (`G`):** Renders every individual channel alongside the Composite in a single Metal pass with synchronized pan, zoom, and live cursor readout across every tile.

---

## 4. Quantitative Measurement Tools

### Calibrated Scale Bar (`B`)
- Automatically displayed in the bottom-right corner whenever real XY physical calibration (`µm/px` from `.ims`, OME-XML, ImageJ, or DIPS metadata) is present; hidden automatically on uncalibrated images so Fieldglass never fabricates scale bars.
- Auto-rounds to clean scientific lengths (`0.5, 1, 2, 5, 10, 20, 50, 100, 200, 500 µm, 1 mm`).

### Distance Ruler & Live Multi-Channel Line Intensity Profile (`R`)
1. Press **`R`** (or click the ruler icon in the bottom bar) to enter measurement mode.
2. Click and drag across any structure (hold **`Space`** or **`⌥`** while dragging to pan without clearing the ruler).
3. Read exact calibrated distance in **`µm`** (accounting for independent X and Y pixel sizes), pixel length (**`px`**), and angle (**`°`**).
4. Inspect the live floating **Line Profile** card showing Bresenham-sampled raw `uint16` curves for every visible channel in its tint color. Hover the plot to move a synchronized cursor dot along the canvas line, or click **`Copy CSV`** to paste the raw table straight into R, Python, or Prism. Press **`Esc`** to clear.

---

## 5. Z-Stacks, Time Series & Cine Playback

- **Lazy hyperstack indexing:** Multi-gigabyte TIFF/OME-TIFF/ImageJ/Imaris `.ims` stacks open in milliseconds by indexing offsets lazily without loading all planes into RAM.
- Scrub Z slices with **`[` / `]`** or the bottom slider, scrub timepoints with **`{` / `}`**, toggle **Max Intensity Projection (`P`)** (computed in parallel across channels, ~0.16 s for a 266 MB 31-slice `.ims` volume), or press **`\`** for smooth **Cine playback** (`4 / 8 / 15 fps`).

---

## 6. Contrast Lock Across FOVs (`⌘K`) & Reproducible Display Recipes

To compare Control vs Treated images or multiple FOVs with scientifically identical intensity scaling:
1. Tune black/white bounds, gamma, tints, and LUTs on your reference image.
2. Press **`⌘K`** (or click the lock icon in the sidebar header) to **Lock Contrast Across FOVs**. Every subsequently opened FOV inherits those exact per-wavelength display settings automatically.
3. Save the configuration via **File › Save Display Recipe… (`⇧⌘S`)** to write a human-readable `.fieldglass.json` sidecar that can be re-applied in the GUI (**`⌥⌘R`**) or passed directly to the CLI (`--recipe fig2.fieldglass.json`).

---

## 7. QuickView HUD, Clean View & Fiji Handoff

- **QuickView → Full Darkroom (`↩ Return`):** Promotes the decoded bundle and full view state straight into the main darkroom window and immediately purges the HUD's GPU textures and memory.
- **Clean View (`Tab`):** Hides sidebar and bottom bars for distraction-free inspection; click **`Show Controls ⇥ Tab`** (or press `Tab`) to restore.
- **Open in Fiji (`⇧⌘F`):** Stays cleanly inside **one single Fiji instance** (never spawning duplicate Fiji apps/JVMs). Launches with `--no-splash --force-single-instance --port7 -macro` on first handoff so every subsequent click reuses the same running Fiji via ImageJ2's port-7 RMI server (and routes via native `NSWorkspace` if Fiji was started manually outside Fieldglass):
  - Opens Imaris **`.ims`** stacks windowlessly via **Bio-Formats Importer (`series_1`, Composite Hyperstack)** without blocking series-picker popups.
  - Opens multiple separate single-channel TIFFs stacked in Fieldglass via **`Merge Channels...`** into a single calibrated Composite stack.
  - Restores your exact Fieldglass **B/W contrast windows, LUTs, active Z-slice, and physical `µm/px` calibration** inside Fiji (and applies `glasbey_on_dark` for Cellpose label masks).
- **Instant Load + Network Share Safety (SMB/NFS):**
  - Opening any image uses **two-phase loading**: pixels and exact 16-bit histograms render on GPU immediately while DIPS context (masks, seams, cell CSVs, Spotiflow runs) populates silently in the background with a non-blocking **`Skip`** button in the sidebar.
  - A live loading overlay shows stage progress, volume badge (`Local SSD` vs `Network · <share>`), elapsed time, and automatic bottleneck diagnosis when a network mount or large compressed stack slows I/O.
  - Finder Quick Look extensions automatically detect remote volumes (`URLVolumeIsLocalKey == false`), prefer Imaris's embedded 256 KB `/Thumbnail/Data` for remote `.ims` icons, open each `.ims` once, avoid multi-IFD walks over SMB, and never cache remote indices.
- **Clean memory on close (`⌘W`):** Closing the main window or QuickView immediately cancels in-flight loads and purges all CPU pixel buffers and Metal GPU textures so RAM returns to baseline and stale images can never reappear.
