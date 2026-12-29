# Fieldglass Design System

**Incisive, Not Simplistic — The Fluorescence Image Is the Color.**

Fieldglass is a native macOS 16-bit scientific microscopy darkroom built for fluorescence, spatial transcriptomics, and quantitative image analysis. Every chrome decision protects perceptual accuracy of raw fluorophore intensities, LUT ramps, and saturation warnings while keeping quantitative workflows fast and unambiguous.

---

## 1. True Optical Graphite Surface Palette (`enum Darkroom`)

Chrome is strictly achromatic neutral optical graphite — zero blue/navy tint — so biological fluorophore hues remain perceptually honest.

| Token | Value | Role |
|---|---|---|
| `Darkroom.canvas` | `#0D0D0E` | Image viewport backdrop and table canvas |
| `Darkroom.well` | `#101011` | Recessed segmented tracks, grouped toolbar clusters, text inputs, plots, consoles |
| `Darkroom.sidebar` | `#171718` | Inspector rail, header bars, footer bars, window chrome |
| `Darkroom.card` | `#1E1E20` | Borderless elevated section panels, popovers, and focused channel cards |
| `Darkroom.raised` | `#2C2C2F` | Elevated interactive chrome and hover/control fills |
| `Darkroom.hairline` | `white @ 7%` | Structural 1 pt dividers and whisper-quiet edge definition |
| `Darkroom.hairlineStrong` | `white @ 12%` | Elevated rim separation for floating shells and focused panels |
| `Darkroom.text` | `white @ 92%` | Primary labels, active headings, numeric readouts |
| `Darkroom.secondary` | `white @ 66%` | Secondary metadata, inactive tab labels, axis descriptions |
| `Darkroom.tertiary` | `white @ 54%` | Hints, shortcut captions, inactive icons (`>= 5.2:1` contrast on `#2C2C2F`) |

### Semantic & Data Color Discipline
- **Fluorophore channel tints**: Reserved strictly for image channels, histogram curves, channel stripe indicators, and per-channel overlays.
- **Darkroom Emerald (`#2FA878` / `WorkbenchPalette.emerald`)**: Verified, ready, calibrated, active switch tracks, or completed pipeline state.
- **Amber (`Darkroom.amber`)**: Caution, solo indicator, pending action, highlight ceiling, or non-fatal warning.
- **Clip Red (`Darkroom.clipRed`)**: Hard 65,535 saturation, destructive action, or fatal error.
- **Graphite Table Selection (`ScientificDataTable`)**: Calm optical graphite row selection (`white @ 13%` row fill + crisp `2 pt` `white @ 85%` leading accent bar + `white @ 85%` sort chevron) — zero system-blue chrome distractions.

---

## 2. Borderless Fixed-Height Control Hierarchy (`DarkroomButtonStyle` & Primitives)

Controls use uniform fixed heights (`24 pt` compact / `28 pt` regular), borderless luminance fills (zero rectangle stroke fatigue), and `DarkroomCompactLabelStyle` (`5 pt` icon–title spacing). `DarkroomButtonStyle` supports `compact: Bool`, `prominent: Bool`, `active: Bool`, `fill: Bool = false`, and `ghost: Bool = false`.

1. **Tier 1 — Primary CTA (`prominent: true`)**
   - **Visual**: Solid high-contrast white fill (`white @ 94%`, hover `100%`, pressed `82%`), `#0D0D0E` (`Darkroom.canvas`) semibold text, no border.
   - **Rule**: Strictly **one primary CTA per window or active view** (`Export`, `Run Cellpose`, `Find Spots`, `Create Mask Layer`, `Export Measurements…`).
   - **Never** apply `prominent: true` to toggle pills, presets, or dismiss `Done` buttons when a primary workflow action exists.

2. **Tier 2 — Calm Tonal Active (`active: true`)**
   - **Visual**: Borderless elevated tonal fill (`white @ 16%`, hover `20%`, pressed `24%`), subtle `0.5 pt` top-edge specular highlight (`white @ 16% → clear`), bright `white @ 96%` semibold text — **no outer rectangle border**.
   - **Role**: Active toggle buttons (`MIP`, `Rings`, `All`, `1–99%`), pinned/active overlays, selected preset chips.
   - **Zero white-pill glare**: Active toggles remain calm and legible without competing with the window's primary CTA.

3. **Tier 3 — Borderless Neutral & Ghost Chrome (default / `ghost: true`)**
   - **Default**: Quiet borderless tonal fill (`white @ 6%`, hover `10%`, pressed `14%`), `Darkroom.text` medium label — **zero outer `strokeBorder`**.
   - **Ghost (`ghost: true`)**: Transparent at rest (`white @ 8%` hover, `white @ 13%` pressed, no border) for grouped bottom-bar clusters (`DarkroomControlCluster`), floating canvas HUD actions, and popover menu items.

### Shared Darkroom Primitives (`DarkroomToggleControls.swift`)
- **Recessed Segmented Switch (`DarkroomSegmentedSwitch`)**: Recessed `Darkroom.well` (`#101011`) track (`radius 6`, `2 pt` padding, no outer border) with a borderless raised `white @ 16%` thumb (`radius 4`, `0.5 pt` top specular rim, crisp micro-shadow). Supports `fill: Bool = false` for equal-width expansion in headers and tabs.
- **Borderless Toggle Pill (`DarkroomTogglePill`)**: Borderless `24/28 pt` pill (`white @ 6%` off → `activeTint @ 18%` on). Never draws stray hollow rings (`○`); renders a crisp `5 pt` lit status dot only when `isOn && systemImage == nil`.
- **Darkroom Pop-Up (`DarkroomPopUp<Value>`)**: Borderless `Button + .popover` replacement for native pale macOS `Picker`s (`24/28 pt` height, `white @ 6%` resting fill, darkroom checkmark menu).
- **Recessed Text Field (`.darkroomField()` / `DarkroomTextFieldStyle`)**: `Darkroom.well` (`#101011`) fill, `0.5 pt white @ 8%` hairline edge, `radius 6`, uniform `24 pt` height.
- **Neutral Opaque Canvas HUD Shell (`.canvasHUDShell()`)**: Opaque obsidian `Color(hex: 0x1A1A1C) @ 93%`, `0.5 pt white @ 14%` hairline rim, `radius 10`, soft drop shadow (`black @ 45%`, radius 12, y 4). **Never** apply frosted blur over fluorescence and **never** use colored neon perimeter borders—keep state color strictly inside a `6 pt` status dot or leading SF Symbol.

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

1. **Luminance Elevation Over Border Fatigue**: Separate panels, cards, segmented controls, and buttons through stepped optical graphite surfaces (`#0D0D0E → #101011 → #171718 → #1E1E20 → #2C2C2F`) and subtle `Darkroom.hairline` structural dividers—never wrap every button, pill, or nested module in competing `1 pt` outline boxes.
2. **Neutral Opaque HUDs Over Neon Outlines**: Float canvas ribbons and cards in neutral opaque `.canvasHUDShell()` obsidian (`#1A1A1C @ 93%`, `0.5 pt white @ 14%` rim, zero frosted blur over fluorescence). Confine semantic state color to a `6 pt` dot or leading SF Symbol—never colored full-perimeter outlines.
3. **Plain Typography Over Pill Diarrhea**: Render counts, dimensions, and channel statistics as calm typography (`system` font for prose phrases and shortcut hints; `.monospaced` strictly for coordinates, intensities, dimensions, and numeric columns); reserve tinted capsules for true status/warning flags or active removable filter tokens.
4. **Progressive Disclosure With Explicit Active Tokens**: Tuck secondary presets, axis toggles, and infrequent export destinations into compact popovers (`DarkroomPopUp` / `Button` + `.popover`). Whenever a filter or threshold narrows displayed data, surface a removable active token (`✕`)—**zero silent filters**.
5. **Hover-Revealed & Uncrowded Actions**: Group bottom-bar tools into recessed `Darkroom.well` clusters with ghost `24 pt` buttons, keep floating canvas ribbons and sidebar footers to ≤4 core controls (grouping infrequent actions under `More ▴` or `Save ▴`), and keep tool lists full-width 1-column rows with right-aligned system-font shortcut hints.
6. **Human Scientific Copy & Zero Default-Frame Clipping**: Label toggles with clear microscopy terms (`Skip flat-field (FFC)`, `Overwrite existing`) with exact CLI `--flags` in `.help()` tooltips, and ensure every settings, manager, and runner window fits cleanly inside its default `NSWindow` dimensions without clipping bottom sections or leaving empty layout voids.

---

## 6. Swift 6 & AppKit Engineering Guardrails

- **No raw `@State`**: Always use `@ViewState` (`typealias ViewState<Value> = SwiftUI.State<Value>`) in `Sources/FieldglassApp/` for Command Line Tools SDK compatibility.
- **No `.menuStyle(.borderlessButton)` with custom graphics**: Always use `Button` + `.popover` for custom pickers, LUT chips, and action overflow menus.
- **Window & Focus Discipline**: Use `makeResizableHostingView` (`sizingOptions = []`); never call `.activateIgnoringOtherApps`; never bind Option-Space.
- **SwiftUI Type-Checker Hygiene**: Keep `<= 6` chained `.onChange` modifiers per view and build cleanly with zero warnings under `-warnings-as-errors`.
