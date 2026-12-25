# Keyboard Shortcuts & Gestures

Press `?` or ++cmd+slash++ inside Fieldglass at any time to open the interactive **Keyboard Map** and searchable **All Shortcuts** reference, including `All Windows`, `Canvas Only`, and `Window Tools` scope filters.

!!! info "Works Across Floating Workbench Windows"
    Channel (`1–9`, `⌥1–9`), contrast (`A`, `⇧A`, `L`, `F`), zoom (`0`, `=`, `-`), overlays (`M`, `O`, `B`, `G`, `W`, `D`), hyperstack (`[`, `]`, `P`), and 50-step Undo/Redo (`⌘Z`, `⇧⌘Z`) work seamlessly from ROIs, Masks, Spots, Analysis, Export, and Spatial windows as well as the main darkroom — while never stealing keystrokes from focused text fields.

!!! tip "Alfred & Spotlight Safe"
    `⌥Space` is never registered by Fieldglass. Configure an optional global Finder QuickView shortcut (`⌃Space`, `⌥Q`, `⌃⌥Space`, or `Off`) from the menu bar icon.

![Fieldglass searchable Keyboard Shortcuts and Gestures reference overlay](../assets/shortcuts-overlay.png)

---

## Navigation, Workspace Modes & Folder Browsing

| Shortcut / Gesture | Action |
|---|---|
| Drag / Two-finger scroll | Pan canvas |
| ++opt++-Drag / ++space++-Drag | Pan inside any active draw tool (Ruler, Crop Box, ROI tools) |
| Pinch / Scroll wheel / ++equal++ ++minus++ | Zoom at cursor (also ++plus++, ++cmd+equal++ / ++cmd+minus++; works on background windows under the pointer) |
| ++0++ / Double-click canvas | Fit image to window |
| ++cmd+1++ | Actual size (`1:1` pixel-exact) |
| ++opt+cmd+e++ | Toggle **Simple / Advanced Mode** |
| ++opt+left++ / ++opt+right++ | Previous / Next image in folder (or plain ++left++ / ++right++ in Simple mode) |
| ++opt+cmd+l++ | Toggle Compact / Detailed Channel Cards |
| ++g++ | Toggle Synchronized Split-Channel Grid (including Cross-Modality Grid) |
| ++b++ | Toggle calibrated Scale Bar |
| ++tab++ | Toggle Clean View (hide all panels) |
| ++i++ | Toggle **Image Info** (full file path, Copy Path, Show in Finder, dimensions & calibration) |
| ++cmd+o++ | Open… (images, stacks, folders, `.fgspatial`, `.fgproject`) |
| ++cmd+l++ | Load Sibling Channels (stack same-shape wavelength files) |
| ++cmd+n++ | New Darkroom Window |
| ++shift+cmd+n++ | Open Active Region in New Window (crop box, ROI, or cell) |
| ++shift+cmd+y++ | Toggle Synchronize All Windows (Pan · Zoom · Z) |
| ++cmd+w++ | Close Window (releases image memory and GPU textures) |
| ++ctrl+cmd+f++ | Toggle Full Screen |
| ++cmd+comma++ | Open Settings… |
| `?` / ++cmd+slash++ | Open Keyboard Shortcuts & Gestures |
| ++esc++ | Cancel loading, exit active draw tool / overlay, or close focused subwindow |

## Channels, Contrast & LUTs

| Shortcut | Action |
|---|---|
| ++1++ – ++9++ | Toggle visibility of Channel 1–9 |
| ++opt+1++ – ++opt+9++ | Solo Channel 1–9 (repeat to restore) |
| ++a++ | Auto 1–99% all channels |
| ++shift+a++ | Smart Brightness toggle (all channels; 2nd press restores prior settings) |
| ++shift+f++ | Full Range toggle (all channels; 2nd press restores prior settings) |
| ++l++ | Toggle Log γ (`0.45 ↔ 1.00`) |
| ++f++ | Cycle built-in LUTs (`Tint → Gray → Fire → Viridis → Cyan Hot → Inv`) |
| ++c++ | Toggle 3-state HiLo + 65535 Clip Overlay (switches to GPU max-mip) |
| ++cmd+k++ | Lock Contrast / Display Recipe across FOVs and folder stepping |
| ++shift+cmd+s++ / ++opt+cmd+r++ | Save / Apply `.fieldglass.json` Display Recipe |

## ROIs, Masks, Spots, Analysis & Undo

| Shortcut | Action |
|---|---|
| ++x++ | Drag Crop / Region Box (Region Window · 3D Z-View · Export · Spots · Fiji 16-bit Crop) |
| ++r++ | Calibrated Ruler & 1D/2D Line Profile (drag or click 2 points) |
| ++t++ | Add active Crop / Ruler selection to ROI Manager |
| ++shift+cmd+r++ | Open **ROI Manager…** |
| ++opt+cmd+m++ | **Measure ROIs** across all Primary + Partner channels |
| ++shift+cmd+m++ | Open **Masks & Cellpose Manager…** |
| ++shift+cmd+o++ | Open **Spots & RS-FISH…** (`Layers & Table` tab) |
| ++opt+cmd+o++ | Open **Spot PSF & Overlap…** (`PSF & Overlap` and `PSF Size` visualizer) |
| ++shift+cmd+t++ | Open **Analysis Studio** (GPU Threshold, Particles & 2D Colocalization) |
| ++opt+cmd+c++ | Run **Cellpose / SAM…** (Cellpose 4.3 / v3 on MPS or CUDA) |
| ++m++ | Toggle segmentation mask outlines |
| ++o++ | Toggle spot overlay |
| Arrow / ++shift+++Arrow | Nudge selected ROI (`1 px` / `10 px`) |
| ++enter++ | Commit active Polygon or Multi-Point ROI while drawing |
| ++backspace++ | Delete selected ROI (undoable) |
| ++cmd+z++ / ++shift+cmd+z++ | **Undo / Redo** (ROIs, edits & display actions) |

## Stage Compare, DIPS & Spatial Companion

| Shortcut | Action |
|---|---|
| ++cmd+d++ | **Compare with…** (load a partner image or stage) |
| ++w++ | Toggle GPU Split-Curtain Wipe |
| ++d++ | Toggle GPU Signed Residual / Difference view |
| ++space++ | Blink Raw sibling, DIPS stage, or Partner modality |
| ++s++ | Toggle DIPS Stitching Seam corridors |
| ++opt+cmd+s++ | Open **Stitch Graph & Seam Inspector…** |
| ++opt+cmd+p++ | Open **Process Correction QC (FFC & CA)…** |
| ++opt+cmd+i++ | Open **Raw `.ims` Tile Grid…** |
| ++opt+cmd+z++ | Open **3D Orthogonal Z-View…** (XY / XZ / YZ & Oblique Line-Z) |
| ++shift+cmd+d++ | Open **Quick Pipeline Runner…** |
| ++cmd+enter++ / ++cmd+period++ | Run / Stop active job inside Pipeline Runner |
| ++shift+cmd+b++ | Open `.fgspatial` Spatial Bundle |
| ++opt+cmd+x++ | Open **Spatial Imaging…** Workbench |

## Hyperstacks (Z / T), Datasets, Projects, Fiji & Export

| Shortcut | Action |
|---|---|
| ++bracket-left++ / ++bracket-right++ | Previous / Next Z slice |
| ++shift+brace-left++ / ++shift+brace-right++ | Previous / Next Time frame (T) |
| ++p++ | Toggle Z-Projection (`Max`, `Mean`, `Sum`, `StdDev`, `Depth Color`) |
| ++backslash++ | Play / Pause Z or T cine playback |
| ++cmd+s++ | **Save Image / Dataset…** (16-bit TIFF + sidecars, `.fgproject`, or split per-channel TIFFs) |
| ++ctrl+cmd+s++ / ++ctrl+cmd+o++ | **Save Project…** / **Open Project…** (`.fgproject`) |
| ++cmd+e++ / ++shift+cmd+e++ | **Export…** (`Image` & `Measurements`) / Quick Export Composite PNG |
| ++shift+cmd+c++ | Copy Composite PNG to clipboard |
| ++shift+cmd+f++ | Open Active Stack + ROIs + LUTs in Fiji (single-instance) |

## Canvas Gestures

| Gesture | Action |
|---|---|
| Double-click ROI | Center and zoom to selected ROI |
| Drag ROI interior | Move ROI (recomputes multi-channel stats on release) |
| Drag ROI handles (hold ++shift++) | Resize ROI (hold ++shift++ for 1:1 square / circle) |
| Right-click anywhere | Context menu for ROI, cell, channel, overlay, dataset save, and Fiji actions |
| Drag-and-drop onto canvas | Open `.tif`, `.ims`, `.zarr`, `.npy`, `.nrrd`, `.fgspatial`, `.fgproject`, `.roi`, `RoiSet.zip`, `.lut`, or multi-file folder queue |
