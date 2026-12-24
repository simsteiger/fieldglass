# Keyboard Shortcuts & Gestures

!!! tip "Alfred & Spotlight Safe"
    `⌥Space` is **never** registered by Fieldglass. Configure an optional global Finder QuickView shortcut (`⌃Space`, `⌥Q`, `⌃⌥Space`, or `Off`) from the menu bar icon.

---

## Navigation & Viewport

| Shortcut / Gesture | Action |
|---|---|
| Drag / Two-finger scroll | Pan canvas |
| Pinch / Scroll wheel / ++plus++ ++minus++ | Smooth or ladder zoom |
| ++0++ / Double-click canvas | Fit image to window |
| ++cmd+1++ | Actual size (`1:1` pixel-perfect) |
| ++tab++ | Toggle Clean View (hide all panels) |
| ++esc++ | Clear active tool / overlay (priority order) or close focused subwindow |

## Channels, Contrast & LUTs

| Shortcut | Action |
|---|---|
| ++1++ – ++9++ | Toggle visibility of Channel 1–9 |
| ++opt+1++ – ++opt+9++ | Solo Channel 1–9 (press again to restore) |
| ++a++ | Auto 1–99% all channels |
| ++shift+a++ | Smart Brightness toggle (all channels; 2nd press restores prior settings) |
| ++shift+f++ | Full Range toggle (all channels; 2nd press restores prior settings) |
| ++l++ | Toggle Log γ (`0.45 ↔ 1.00`) |
| ++f++ | Cycle built-in LUTs (`Tint → Gray → Fire → Viridis → Cyan → Inv`) |
| ++c++ | Toggle 3-state HiLo + 65535 Clip Overlay (switches to GPU max-mip) |
| ++cmd+k++ | Lock Display Recipe across newly opened FOVs |

## Analysis, Overlays & Fiji Interop

| Shortcut | Action |
|---|---|
| ++g++ | Toggle Synchronized Split-Channel Grid (including Cross-Modality Grid) |
| ++b++ | Toggle calibrated Scale Bar |
| ++r++ | Calibrated Ruler & 1D/2D Line Profile (drag or click 2 points) |
| ++x++ | Drag Crop / ROI Box (3D Z-View · Export · Spots · Fiji 16-bit Crop) |
| ++t++ | Add active Crop / Ruler selection to Multi-ROI Manager |
| ++shift+cmd+r++ | Open Multi-ROI Manager & Multi-Channel Measure |
| ++shift+cmd+m++ | Measure active ROIs across all Primary + Partner channels |
| ++shift+cmd+t++ | Open Analysis Studio (Live GPU Threshold, Particles & 2D Colocalization) |
| ++shift+cmd+f++ | Send active stack + ROIs + LUTs to single-instance Fiji |

## Stage Compare, DIPS & Spatial Companion

| Shortcut | Action |
|---|---|
| ++cmd+d++ | Open arbitrary Partner image for live GPU comparison |
| ++w++ | Toggle GPU Split-Curtain Wipe |
| ++d++ | Toggle GPU Signed Residual / Difference view |
| ++space++ | Blink DIPS stage, Raw sibling, or Partner modality |
| ++m++ | Toggle Cellpose / Spatial segmentation masks |
| ++s++ | Toggle DIPS Stitching Seam corridors |
| ++o++ | Toggle Spotiflow subpixel spot overlay |
| ++shift+cmd+b++ | Open `.fgspatial` Spatial Companion bundle |
| ++opt+cmd+x++ | Open Spatial Companion Workbench |
| ++opt+cmd+p++ | Open DIPS Process QC Investigator (FFC & CA) |
| ++opt+cmd+s++ | Open Stitch Graph & Pre-Stitch Inspector |
| ++opt+cmd+i++ | Open Raw `.ims` Pre-Stitch Stage Tile Grid |
| ++opt+cmd+o++ | Open Spotiflow Subpixel Investigator |
| ++opt+cmd+z++ | Open 3D Orthogonal Z-View / Oblique Line-Z |

## Z/T Hyperstacks, Workspaces & Windows

| Shortcut | Action |
|---|---|
| ++bracket-left++ / ++bracket-right++ | Previous / Next Z slice |
| ++shift+brace-left++ / ++shift+brace-right++ | Previous / Next Time frame (T) |
| ++p++ | Toggle Z-Projection (Max / Mean / Sum / StdDev / Depth Color) |
| ++backslash++ | Play / Pause Z or T cine playback |
| ++cmd+e++ / ++shift+cmd+e++ | Export & Crop Studio / Quick Export Composite PNG |
| ++shift+cmd+c++ | Copy Composite PNG to clipboard |
| ++shift+cmd+s++ / ++opt+cmd+r++ | Save / Apply `.fieldglass.json` Display Recipe |
| ++opt+cmd+s++ / ++opt+cmd+o++ | Save / Open `.fgproject` Multimodal Workspace |
| ++cmd+n++ | New Darkroom Window |
| ++shift+cmd+y++ | Toggle Synchronize All Windows (Pan · Zoom · Z) |
