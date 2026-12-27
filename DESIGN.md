# Fieldglass Design System

**Incisive, Not Simplistic — The Fluorescence Image Is the Color.**

Fieldglass is a native macOS 16-bit scientific microscopy darkroom built for fluorescence, spatial transcriptomics, and quantitative image analysis. Every chrome decision protects perceptual accuracy of raw fluorophore intensities, LUT ramps, and saturation warnings while keeping quantitative workflows fast and unambiguous.

---

## 1. Darkroom Surface Palette (`enum Darkroom`)

Chrome is strictly neutral and achromatic so biological signal owns the color gamut.

| Token | Value | Role |
|---|---|---|
| `Darkroom.canvas` | `#0B0E13` | Image viewport backdrop and deep recessed wells |
| `Darkroom.sidebar` | `#12161F` | Inspector rail, header bars, footer bars, popover chrome |
| `Darkroom.card` | `#181D29` | Primary elevated section surfaces and focused channel cards |
| `Darkroom.hairline` | `white @ 8%` | Structural 1 pt dividers and quiet outer strokes |
| `Darkroom.text` | `white @ 92%` | Primary labels, active headings, numeric readouts |
| `Darkroom.secondary` | `white @ 66%` | Secondary metadata, inactive tab labels, axis descriptions |
| `Darkroom.tertiary` | `white @ 48%` | Hints, shortcut captions, inactive icons |

### Semantic & Data Color Discipline
- **Fluorophore channel tints**: Reserved strictly for image channels, histogram curves, channel stripe indicators, and per-channel overlays.
- **Emerald (`WorkbenchPalette.emerald`)**: Verified, ready, calibrated, or completed pipeline state.
- **Amber (`Darkroom.amber`)**: Caution, pending action, highlight ceiling, or non-fatal warning.
- **Clip Red (`Darkroom.clipRed`)**: Hard 65,535 saturation, destructive action, or fatal error.
- **System Blue**: Reserved strictly for `NSTableView` / `ScientificDataTable` row selection and active sort column indication—never decorative chrome.

---

## 2. Three-Tier Control Hierarchy (`DarkroomButtonStyle`)

Every control belongs to one of three unmistakable visual tiers. `DarkroomButtonStyle` supports `compact: Bool`, `prominent: Bool`, `active: Bool`, and `fill: Bool = false` (expands button background to `.frame(maxWidth: .infinity)` in grids and footers).

1. **Tier 1 — Primary CTA (`prominent: true`)**
   - **Visual**: Solid high-contrast white fill (`white @ 92%`, hover `98%`, pressed `80%`), dark obsidian `#0B0E13` (`Darkroom.canvas`) semibold text, no border.
   - **Rule**: Strictly **one primary CTA per window or active view** (`Export`, `Run Cellpose`, `Find Spots`, `Create Mask Layer`, `Export Measurements…`).
   - **Never** apply `prominent: true` to toggle pills, presets, or dismiss `Done` buttons when a primary workflow action exists.

2. **Tier 2 — Calm Tonal Active (`active: true`)**
   - **Visual**: Elevated darkroom tonal fill (`white @ 15%`, hover `19%`, pressed `22%`), crisp `white @ 36%` 1 pt border, bright `white @ 96%` semibold text.
   - **Role**: Selected segmented tabs (`Simple | Advanced`, `Channels | Layers | Tools`, Preferences tabs), active toggle buttons (`MIP`, `Rings`, `All`, `1–99%`), pinned/active overlays.
   - **Zero white-pill glare**: Active toggles remain calm and legible without competing with the window's primary CTA.

3. **Tier 3 — Neutral Chrome (default)**
   - **Visual**: Quiet recessed fill (`white @ 5%`, hover `10%`, pressed `14%`), `white @ 11%` 1 pt border (hover `20%`), `Darkroom.text` medium label.
   - **Role**: Secondary actions, dismiss buttons (`Done`, `Cancel`), navigation arrows, utility triggers.

---

## 3. Metrics & Spatial Rhythm (`enum DarkroomMetrics`)

All layout spacing and radii adhere to the 4 pt grid defined in `Sources/FieldglassApp/ContentView.swift`:

| Token | Value | Usage |
|---|---|---|
| `DarkroomMetrics.spaceXS` | `4 pt` | Tight inline icon-label pairs, compact vertical button padding |
| `DarkroomMetrics.spaceSM` | `8 pt` | Standard control spacing, compact horizontal button padding |
| `DarkroomMetrics.spaceMD` | `12 pt` | Section padding, card spacing, regular horizontal button padding |
| `DarkroomMetrics.spaceLG` | `16 pt` | Window margins, major pane padding |
| `DarkroomMetrics.radiusBadge` | `4 pt` | Index badges, keycaps, inline micro-wells |
| `DarkroomMetrics.radiusControl` | `6 pt` | Buttons, inputs, segmented tab items, tonal metric wells |
| `DarkroomMetrics.radiusCard` | `8 pt` | Section containers, channel cards, segmented bar housings |

---

## 4. Typography & Numeric Precision

| Role | Size & Weight | Style |
|---|---|---|
| Window / Section Title | `13 pt` semibold | System default |
| Card Header / Row Title | `11.5–12 pt` medium–semibold | System default |
| Compact Control / Telemetry | `11 pt` regular–semibold | System or `.monospaced` with `.monospacedDigit()` |
| Caption / Shortcut Hint / Badge | `10–10.5 pt` regular–medium | **Hard minimum `10 pt`** for all interactive and readable UI copy |

### Numeric & Locale Rules
- Always attach `.monospacedDigit()` (and `design: .monospaced` for tabular columns, coordinates, intensities, ratios, and percentages) so numbers never jitter while scrubbing or hovering.
- **POSIX Decimal Formatting (`en_US_POSIX`)**: Format all scientific numeric text fields, CLI parameters, and coordinate/threshold readouts with `.` as the decimal separator (e.g., `0.80`, `-1.0`, `0.30`), never mixing locale commas (`0,80`) beside `.`-formatted command previews or units.

---

## 5. Anti-AI-Slop Rules

1. **Hairlines & Tonal Wells Over Nested Boxes**: Use `1 pt` `Darkroom.hairline` dividers and borderless tonal wells (`white @ 3.5%`) for inline KPI strips instead of bordered cards nested inside bordered cards.
2. **Plain Typography Over Pill Diarrhea**: Render counts, dimensions, and channel statistics as calm monospaced typography; reserve tinted capsules for true status/warning flags or active removable filter tokens.
3. **Progressive Disclosure With Explicit Active Tokens**: Tuck secondary presets, axis toggles, and infrequent export destinations into compact popovers (`Button` + `.popover`). Whenever a filter or threshold narrows displayed data, surface a removable active token (`✕`)—**zero silent filters**.
4. **Hover-Revealed & Uncrowded Actions**: Keep floating canvas ribbons and sidebar footers to ≤4 core controls (grouping infrequent actions under `More ▴` or `Save ▴`). Keep tool lists full-width 1-column rows with right-aligned shortcut hints rather than truncated multi-column grids.
5. **Human Scientific Copy**: Label toggles and options with clear microscopy terms (`Skip flat-field (FFC)`, `Overwrite existing`) and place exact CLI `--flags` in `.help()` tooltips.
6. **Zero Default-Frame Clipping**: Primary settings and runner windows must fit core controls cleanly inside their default `NSWindow` dimensions without clipping bottom sections or leaving empty layout voids.

---

## 6. Swift 6 & AppKit Engineering Guardrails

- **No raw `@State`**: Always use `@ViewState` (`typealias ViewState<Value> = SwiftUI.State<Value>`) in `Sources/FieldglassApp/` for Command Line Tools SDK compatibility.
- **No `.menuStyle(.borderlessButton)` with custom graphics**: Always use `Button` + `.popover` for custom pickers, LUT chips, and action overflow menus.
- **Window & Focus Discipline**: Use `makeResizableHostingView` (`sizingOptions = []`); never call `.activateIgnoringOtherApps`; never bind Option-Space.
- **SwiftUI Type-Checker Hygiene**: Keep `<= 6` chained `.onChange` modifiers per view and build cleanly with zero warnings under `-warnings-as-errors`.
