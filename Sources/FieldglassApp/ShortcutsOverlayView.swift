import AppKit
import SwiftUI
import FieldglassCore

// MARK: - Interactive Visual Keyboard Overlay Visualizer & Searchable Shortcuts Reference

enum ShortcutsViewMode: String, CaseIterable, Identifiable {
    case keyboardMap = "Keyboard Map"
    case allShortcuts = "All Shortcuts"
    var id: String { rawValue }
}

struct ShortcutsOverlayView: View {
    let model: AppModel
    var initialMode: ShortcutsViewMode = .keyboardMap

    @ViewState private var viewMode: ShortcutsViewMode = .keyboardMap
    @ViewState private var searchQuery = ""
    @ViewState private var pinnedModifier: ModifierLayer = .plain
    @ViewState private var liveHeldModifier: ModifierLayer? = nil
    @ViewState private var selectedKeyID: String = "D"
    @ViewState private var hoveredKeyID: String? = nil
    @ViewState private var flagsMonitor: Any? = nil

    private var activeModifier: ModifierLayer {
        liveHeldModifier ?? pinnedModifier
    }

    private var inspectedKeyID: String {
        hoveredKeyID ?? selectedKeyID
    }

    // MARK: - Modifier Layers & Keyboard Data Model

    private enum ModifierLayer: String, CaseIterable, Identifiable {
        case plain = "Plain"
        case cmd = "⌘"
        case opt = "⌥"
        case shift = "⇧"
        case shiftCmd = "⇧⌘"
        case optCmd = "⌥⌘"
        case ctrlCmd = "⌃⌘"

        var id: String { rawValue }

        var prefix: String {
            self == .plain ? "" : rawValue
        }

        static func from(flags: NSEvent.ModifierFlags) -> ModifierLayer? {
            let relevant = flags.intersection([.command, .option, .shift, .control])
            if relevant.isEmpty { return nil }
            if relevant == [.command] { return .cmd }
            if relevant == [.option] { return .opt }
            if relevant == [.shift] { return .shift }
            if relevant == [.shift, .command] { return .shiftCmd }
            if relevant == [.option, .command] { return .optCmd }
            if relevant == [.control, .command] { return .ctrlCmd }
            if relevant.contains(.command) && relevant.contains(.control) { return .ctrlCmd }
            if relevant.contains(.command) && relevant.contains(.option) { return .optCmd }
            if relevant.contains(.command) && relevant.contains(.shift) { return .shiftCmd }
            if relevant.contains(.command) { return .cmd }
            if relevant.contains(.option) { return .opt }
            if relevant.contains(.shift) { return .shift }
            return nil
        }
    }

    private struct KeyBinding: Identifiable {
        let id: String
        let keyID: String
        let modifier: ModifierLayer
        let shortCaption: String
        let action: String
        let detail: String
        let category: String
        let accent: Color

        init(
            key: String,
            mod: ModifierLayer,
            caption: String,
            action: String,
            detail: String,
            category: String,
            accent: Color
        ) {
            self.id = "\(mod.rawValue)|\(key)"
            self.keyID = key
            self.modifier = mod
            self.shortCaption = caption
            self.action = action
            self.detail = detail
            self.category = category
            self.accent = accent
        }

        var comboBadge: String {
            if modifier == .plain { return keyID }
            if keyID == "←" || keyID == "→" || keyID == "Space" || keyID == "Tab" || keyID == "Esc" {
                return "\(modifier.prefix)\(keyID)"
            }
            return "\(modifier.prefix)\(keyID)"
        }

        func matches(_ needle: String) -> Bool {
            action.localizedCaseInsensitiveContains(needle)
                || detail.localizedCaseInsensitiveContains(needle)
                || shortCaption.localizedCaseInsensitiveContains(needle)
                || category.localizedCaseInsensitiveContains(needle)
                || comboBadge.localizedCaseInsensitiveContains(needle)
                || keyID.localizedCaseInsensitiveContains(needle)
        }
    }

    private struct KeycapSpec: Identifiable {
        let id: String
        let label: String
        let weight: CGFloat

        init(_ id: String, label: String? = nil, weight: CGFloat = 1.0) {
            self.id = id
            self.label = label ?? id
            self.weight = weight
        }
    }

    private struct KeyRowSpec: Identifiable {
        let id: Int
        let leadingSpacer: CGFloat
        let trailingSpacer: CGFloat
        let keys: [KeycapSpec]
    }

    private static let keyboardRows: [KeyRowSpec] = [
        KeyRowSpec(id: 0, leadingSpacer: 0, trailingSpacer: 0, keys: [
            KeycapSpec("Esc", weight: 1.35),
            KeycapSpec("1"), KeycapSpec("2"), KeycapSpec("3"), KeycapSpec("4"),
            KeycapSpec("5"), KeycapSpec("6"), KeycapSpec("7"), KeycapSpec("8"),
            KeycapSpec("9"), KeycapSpec("0"), KeycapSpec("-"), KeycapSpec("="),
            KeycapSpec("⌫", weight: 1.55),
        ]),
        KeyRowSpec(id: 1, leadingSpacer: 0, trailingSpacer: 0, keys: [
            KeycapSpec("Tab", weight: 1.55),
            KeycapSpec("Q"), KeycapSpec("W"), KeycapSpec("E"), KeycapSpec("R"),
            KeycapSpec("T"), KeycapSpec("Y"), KeycapSpec("U"), KeycapSpec("I"),
            KeycapSpec("O"), KeycapSpec("P"), KeycapSpec("["), KeycapSpec("]"),
            KeycapSpec("\\", weight: 1.35),
        ]),
        KeyRowSpec(id: 2, leadingSpacer: 0.60, trailingSpacer: 0.35, keys: [
            KeycapSpec("A", weight: 1.06), KeycapSpec("S", weight: 1.06), KeycapSpec("D", weight: 1.06),
            KeycapSpec("F", weight: 1.06), KeycapSpec("G", weight: 1.06), KeycapSpec("H", weight: 1.06),
            KeycapSpec("J", weight: 1.06), KeycapSpec("K", weight: 1.06), KeycapSpec("L", weight: 1.06),
            KeycapSpec("↩", weight: 1.85),
        ]),
        KeyRowSpec(id: 3, leadingSpacer: 0.95, trailingSpacer: 0.95, keys: [
            KeycapSpec("Z", weight: 1.06), KeycapSpec("X", weight: 1.06), KeycapSpec("C", weight: 1.06),
            KeycapSpec("V", weight: 1.06), KeycapSpec("B", weight: 1.06), KeycapSpec("N", weight: 1.06),
            KeycapSpec("M", weight: 1.06), KeycapSpec(",", weight: 1.06), KeycapSpec(".", weight: 1.06),
            KeycapSpec("/", weight: 1.06),
        ]),
        KeyRowSpec(id: 4, leadingSpacer: 2.30, trailingSpacer: 2.30, keys: [
            KeycapSpec("←", weight: 1.70),
            KeycapSpec("Space", weight: 5.50),
            KeycapSpec("→", weight: 1.70),
        ]),
    ]

    // Accent palette matching the categorized list
    private static let navBlue = Color(red: 0.28, green: 0.68, blue: 1.0)
    private static let aiViolet = Color(red: 0.72, green: 0.54, blue: 1.0)
    private static let exportCyan = Color(red: 0.14, green: 0.90, blue: 0.96)
    private static let stackPink = Color(red: 0.98, green: 0.44, blue: 0.74)

    private static let allBindings: [KeyBinding] = {
        var list: [KeyBinding] = []

        // Plain — Channels 1–9
        for ch in 1...9 {
            list.append(KeyBinding(
                key: "\(ch)", mod: .plain, caption: "Ch \(ch)",
                action: "Toggle Channel \(ch)",
                detail: "Show or hide channel \(ch)",
                category: "Channels", accent: WorkbenchPalette.emerald
            ))
            list.append(KeyBinding(
                key: "\(ch)", mod: .opt, caption: "Solo \(ch)",
                action: "Solo Channel \(ch)",
                detail: "Isolate channel \(ch); repeat to restore",
                category: "Channels", accent: WorkbenchPalette.emerald
            ))
        }

        // Plain — Navigation, Display, Compare, Overlays & Hyperstack
        list.append(contentsOf: [
            KeyBinding(key: "Esc", mod: .plain, caption: "Cancel", action: "Cancel / Clear", detail: "Exit active draw tool, ruler or subwindow", category: "ROIs & Masks", accent: Darkroom.amber),
            KeyBinding(key: "0", mod: .plain, caption: "Fit", action: "Fit to Window", detail: "Reset zoom & center image", category: "Navigation", accent: navBlue),
            KeyBinding(key: "-", mod: .plain, caption: "Zoom −", action: "Zoom Out", detail: "Step down microscopy zoom ladder", category: "Navigation", accent: navBlue),
            KeyBinding(key: "=", mod: .plain, caption: "Zoom +", action: "Zoom In", detail: "Step up microscopy zoom ladder", category: "Navigation", accent: navBlue),
            KeyBinding(key: "⌫", mod: .plain, caption: "Del ROI", action: "Delete Selected ROI", detail: "Remove active ROI (undoable with ⌘Z)", category: "ROIs & Masks", accent: Darkroom.amber),
            KeyBinding(key: "Tab", mod: .plain, caption: "Clean", action: "Clean View", detail: "Hide or show surrounding panels", category: "Navigation", accent: navBlue),
            KeyBinding(key: "W", mod: .plain, caption: "Wipe", action: "Wipe", detail: "Interactive curtain compare between stages or partner", category: "Compare", accent: exportCyan),
            KeyBinding(key: "R", mod: .plain, caption: "Ruler", action: "Ruler & Line Profile", detail: "Measure calibrated distance & intensity strip", category: "ROIs & Masks", accent: Darkroom.amber),
            KeyBinding(key: "T", mod: .plain, caption: "To ROI", action: "Promote to ROI", detail: "Add active crop box or ruler to ROI Manager", category: "ROIs & Masks", accent: Darkroom.amber),
            KeyBinding(key: "I", mod: .plain, caption: "Info", action: "Image Info", detail: "Inspect file path, calibration & metadata", category: "Navigation", accent: navBlue),
            KeyBinding(key: "O", mod: .plain, caption: "Spots", action: "Toggle Spots", detail: "Show or hide detected spot markers", category: "Spots & AI", accent: aiViolet),
            KeyBinding(key: "P", mod: .plain, caption: "MIP", action: "Toggle Z-Projection", detail: "Switch Max (MIP), Mean, Sum, StdDev or Depth", category: "Hyperstack", accent: stackPink),
            KeyBinding(key: "[", mod: .plain, caption: "Prev Z", action: "Previous Z Slice", detail: "Step backward in Z (auto-exits projection)", category: "Hyperstack", accent: stackPink),
            KeyBinding(key: "]", mod: .plain, caption: "Next Z", action: "Next Z Slice", detail: "Step forward in Z (auto-exits projection)", category: "Hyperstack", accent: stackPink),
            KeyBinding(key: "\\", mod: .plain, caption: "Cine", action: "Play / Pause Cine", detail: "Loop Z slices or time frames at 4 / 8 / 15 fps", category: "Hyperstack", accent: stackPink),
            KeyBinding(key: "A", mod: .plain, caption: "Auto", action: "Auto 1–99%", detail: "Percentile contrast stretch across channels", category: "Channels", accent: WorkbenchPalette.emerald),
            KeyBinding(key: "S", mod: .plain, caption: "Seams", action: "Stitching Seams", detail: "Overlay tile overlap corridors & confidence", category: "Spots & AI", accent: aiViolet),
            KeyBinding(key: "D", mod: .plain, caption: "Residual", action: "Residual Difference (Compare)", detail: "Signed difference view against partner or stage", category: "Compare", accent: exportCyan),
            KeyBinding(key: "F", mod: .plain, caption: "LUT", action: "Cycle LUT", detail: "Tint, Gray, Fire, Viridis, Cyan Hot, Inverted", category: "Channels", accent: WorkbenchPalette.emerald),
            KeyBinding(key: "G", mod: .plain, caption: "Grid", action: "Split Grid", detail: "Synchronized multi-channel grid view", category: "Navigation", accent: navBlue),
            KeyBinding(key: "L", mod: .plain, caption: "Log γ", action: "Log γ 0.45", detail: "Toggle display gamma between 0.45 and 1.00", category: "Channels", accent: WorkbenchPalette.emerald),
            KeyBinding(key: "X", mod: .plain, caption: "Crop", action: "Crop Box", detail: "Draw region for 3D Z-View, Export, or Fiji", category: "ROIs & Masks", accent: Darkroom.amber),
            KeyBinding(key: "C", mod: .plain, caption: "Clip", action: "Clip Overlay", detail: "Highlight saturated pixels at 65,535", category: "Channels", accent: WorkbenchPalette.emerald),
            KeyBinding(key: "B", mod: .plain, caption: "Scale", action: "Scale Bar", detail: "Toggle calibrated µm scale bar overlay", category: "Navigation", accent: navBlue),
            KeyBinding(key: "M", mod: .plain, caption: "Masks", action: "Toggle Masks", detail: "Show or hide segmentation mask outlines", category: "ROIs & Masks", accent: Darkroom.amber),
            KeyBinding(key: "↩", mod: .plain, caption: "Commit", action: "Commit Polygon / Multi-Point ROI", detail: "Finish active polygon or multi-point ROI while drawing", category: "ROIs & Masks", accent: Darkroom.amber),
            KeyBinding(key: "Space", mod: .plain, caption: "Blink", action: "Blink Raw / Stage / Partner", detail: "Zero-latency toggle between primary and reference", category: "Navigation", accent: navBlue),
            KeyBinding(key: "←", mod: .plain, caption: "Prev", action: "Previous Image / Nudge ROI", detail: "Browse folder in Simple mode or nudge selected ROI 1 px", category: "Navigation", accent: navBlue),
            KeyBinding(key: "→", mod: .plain, caption: "Next", action: "Next Image / Nudge ROI", detail: "Browse folder in Simple mode or nudge selected ROI 1 px", category: "Navigation", accent: navBlue),
        ])

        // ⌘ (Command)
        list.append(contentsOf: [
            KeyBinding(key: "1", mod: .cmd, caption: "1:1", action: "Actual Size 1:1", detail: "Map 1 image pixel to 1 device pixel", category: "Navigation", accent: navBlue),
            KeyBinding(key: "-", mod: .cmd, caption: "Zoom −", action: "Zoom Out", detail: "Step down microscopy zoom ladder", category: "Navigation", accent: navBlue),
            KeyBinding(key: "=", mod: .cmd, caption: "Zoom +", action: "Zoom In", detail: "Step up microscopy zoom ladder", category: "Navigation", accent: navBlue),
            KeyBinding(key: "W", mod: .cmd, caption: "Close", action: "Close Window", detail: "Close active window and release image memory", category: "Navigation", accent: navBlue),
            KeyBinding(key: "E", mod: .cmd, caption: "Export…", action: "Export…", detail: "Figures, crops, 16-bit TIFF & measurement tables", category: "Export", accent: exportCyan),
            KeyBinding(key: "O", mod: .cmd, caption: "Open…", action: "Open…", detail: "Open microscopy images, stacks, or folders", category: "Navigation", accent: navBlue),
            KeyBinding(key: "S", mod: .cmd, caption: "Save…", action: "Save Image / Dataset…", detail: "Save active image or crop as lossless 16-bit OME-TIFF", category: "Export", accent: exportCyan),
            KeyBinding(key: "D", mod: .cmd, caption: "Compare", action: "Compare with… (Partner Image)", detail: "Load a second modality or stage for side-by-side QC", category: "Compare", accent: exportCyan),
            KeyBinding(key: "K", mod: .cmd, caption: "Lock B/W", action: "Lock Contrast across FOVs", detail: "Carry display recipe to newly opened files", category: "Channels", accent: WorkbenchPalette.emerald),
            KeyBinding(key: "L", mod: .cmd, caption: "Siblings", action: "Load Sibling Channels", detail: "Stack matching-shape wavelength files together", category: "Navigation", accent: navBlue),
            KeyBinding(key: "Z", mod: .cmd, caption: "Undo", action: "Undo", detail: "Undo ROI edits, deletions & display actions", category: "ROIs & Masks", accent: Darkroom.amber),
            KeyBinding(key: "N", mod: .cmd, caption: "New Win", action: "New Window", detail: "Open another window for side-by-side viewing", category: "Navigation", accent: navBlue),
            KeyBinding(key: ",", mod: .cmd, caption: "Settings", action: "Settings…", detail: "Open Fieldglass preferences & GPU environment", category: "Navigation", accent: navBlue),
            KeyBinding(key: ".", mod: .cmd, caption: "Stop", action: "Stop Pipeline Job", detail: "Stop the running task inside the Pipeline Runner", category: "Spots & AI", accent: aiViolet),
            KeyBinding(key: "/", mod: .cmd, caption: "Keys", action: "Keyboard Shortcuts", detail: "Open interactive Keyboard Map & Shortcuts", category: "Navigation", accent: navBlue),
            KeyBinding(key: "↩", mod: .cmd, caption: "Run", action: "Run Pipeline Job", detail: "Start active task inside the Pipeline Runner", category: "Spots & AI", accent: aiViolet),
        ])

        // ⌥ (Option modifier)
        list.append(contentsOf: [
            KeyBinding(key: "←", mod: .opt, caption: "Prev Img", action: "Previous Image in Folder", detail: "Open the previous sibling image in the folder", category: "Navigation", accent: navBlue),
            KeyBinding(key: "→", mod: .opt, caption: "Next Img", action: "Next Image in Folder", detail: "Open the next sibling image in the folder", category: "Navigation", accent: navBlue),
        ])

        // ⇧ (Shift)
        list.append(contentsOf: [
            KeyBinding(key: "A", mod: .shift, caption: "Smart", action: "Smart Brightness", detail: "Background-suppressed fluorescence contrast stretch", category: "Channels", accent: WorkbenchPalette.emerald),
            KeyBinding(key: "F", mod: .shift, caption: "Full", action: "Full Range", detail: "Stretch display across full data min–max range", category: "Channels", accent: WorkbenchPalette.emerald),
            KeyBinding(key: "[", mod: .shift, caption: "Prev T", action: "Previous Time Frame ({)", detail: "Step backward by one time frame", category: "Hyperstack", accent: stackPink),
            KeyBinding(key: "]", mod: .shift, caption: "Next T", action: "Next Time Frame (})", detail: "Step forward by one time frame", category: "Hyperstack", accent: stackPink),
            KeyBinding(key: "/", mod: .shift, caption: "?", action: "Keyboard Shortcuts (?)", detail: "Show keyboard overlay & shortcuts reference", category: "Navigation", accent: navBlue),
            KeyBinding(key: "←", mod: .shift, caption: "Nudge 10", action: "Nudge Selected ROI Left (10 px)", detail: "Move selected ROI 10 pixels left", category: "ROIs & Masks", accent: Darkroom.amber),
            KeyBinding(key: "→", mod: .shift, caption: "Nudge 10", action: "Nudge Selected ROI Right (10 px)", detail: "Move selected ROI 10 pixels right", category: "ROIs & Masks", accent: Darkroom.amber),
        ])

        // ⇧⌘ (Shift-Command)
        list.append(contentsOf: [
            KeyBinding(key: "E", mod: .shiftCmd, caption: "Quick PNG", action: "Quick Export PNG", detail: "1-step composite or split-grid PNG save", category: "Export", accent: exportCyan),
            KeyBinding(key: "R", mod: .shiftCmd, caption: "ROIs", action: "ROI Manager", detail: "Multi-channel ROI measurements & RoiSet.zip", category: "ROIs & Masks", accent: Darkroom.amber),
            KeyBinding(key: "T", mod: .shiftCmd, caption: "Analysis", action: "Analysis Studio", detail: "Live threshold, particles & 2D colocalization", category: "ROIs & Masks", accent: Darkroom.amber),
            KeyBinding(key: "Y", mod: .shiftCmd, caption: "Sync Win", action: "Sync Windows", detail: "Lock pan, zoom & Z slice across open windows", category: "Navigation", accent: navBlue),
            KeyBinding(key: "O", mod: .shiftCmd, caption: "Spots", action: "Spots (Layers & Table)", detail: "Find spots by channel, manage layers & export CSV", category: "Spots & AI", accent: aiViolet),
            KeyBinding(key: "S", mod: .shiftCmd, caption: "Save Rec", action: "Save Display Recipe", detail: "Save .fieldglass.json display preset", category: "Channels", accent: WorkbenchPalette.emerald),
            KeyBinding(key: "D", mod: .shiftCmd, caption: "Pipeline", action: "Pipeline Runner", detail: "Process, denoise, stitch, segment & spots", category: "Spots & AI", accent: aiViolet),
            KeyBinding(key: "F", mod: .shiftCmd, caption: "Fiji", action: "Open Stack + ROIs in Fiji", detail: "Single-instance Fiji handoff with live watch", category: "Export", accent: exportCyan),
            KeyBinding(key: "Z", mod: .shiftCmd, caption: "Redo", action: "Redo", detail: "Reapply undone ROI or display action", category: "ROIs & Masks", accent: Darkroom.amber),
            KeyBinding(key: "C", mod: .shiftCmd, caption: "Copy PNG", action: "Copy Composite PNG", detail: "Copy rendered image for slides or notes", category: "Export", accent: exportCyan),
            KeyBinding(key: "B", mod: .shiftCmd, caption: "Spatial", action: "Open Spatial Bundle", detail: "Load .fgspatial transcript & mask bundle", category: "Export", accent: exportCyan),
            KeyBinding(key: "M", mod: .shiftCmd, caption: "Masks Mgr", action: "Masks Manager", detail: "Multi-layer segmentation masks & object stats", category: "ROIs & Masks", accent: Darkroom.amber),
            KeyBinding(key: "N", mod: .shiftCmd, caption: "Region Win", action: "Open Region in New Window", detail: "Open active ROI, crop, or cell in its own window", category: "Navigation", accent: navBlue),
        ])

        // ⌥⌘ (Option-Command)
        list.append(contentsOf: [
            KeyBinding(key: "E", mod: .optCmd, caption: "Mode", action: "Simple / Advanced Mode", detail: "Switch between focused Simple and full workbench", category: "Navigation", accent: navBlue),
            KeyBinding(key: "R", mod: .optCmd, caption: "Apply Rec", action: "Apply Display Recipe", detail: "Load saved .fieldglass.json display settings", category: "Channels", accent: WorkbenchPalette.emerald),
            KeyBinding(key: "I", mod: .optCmd, caption: "IMS Grid", action: "Raw .ims Tile Grid", detail: "Inspect pre-stitch Imaris mosaic tiles", category: "Spots & AI", accent: aiViolet),
            KeyBinding(key: "O", mod: .optCmd, caption: "PSF Loupe", action: "Spots (PSF & Overlap)", detail: "8× PSF loupe, probability QC & cross-channel overlap", category: "Spots & AI", accent: aiViolet),
            KeyBinding(key: "P", mod: .optCmd, caption: "Proc QC", action: "Process QC", detail: "Flat-field & chromatic aberration audit", category: "Spots & AI", accent: aiViolet),
            KeyBinding(key: "S", mod: .optCmd, caption: "Stitch QC", action: "Stitch QC", detail: "Pre-stitch overlap & graph alignment inspector", category: "Spots & AI", accent: aiViolet),
            KeyBinding(key: "L", mod: .optCmd, caption: "Compact", action: "Compact / Detailed Channels", detail: "Toggle sidebar channel card density", category: "Navigation", accent: navBlue),
            KeyBinding(key: "Z", mod: .optCmd, caption: "3D Z", action: "3D Orthogonal Z-View", detail: "Pixel-aligned XY / XZ / YZ & Line-Z views", category: "Spots & AI", accent: aiViolet),
            KeyBinding(key: "X", mod: .optCmd, caption: "Spatial", action: "Spatial Imaging", detail: "Transcripts, BigWarp landmarks & dual masks", category: "Export", accent: exportCyan),
            KeyBinding(key: "C", mod: .optCmd, caption: "Cellpose", action: "Cellpose / CellposeSAM", detail: "Segment full image, active ROI, or batch ROIs", category: "Spots & AI", accent: aiViolet),
            KeyBinding(key: "M", mod: .optCmd, caption: "Measure", action: "Measure ROIs", detail: "Compute multi-channel ROI measurements", category: "ROIs & Masks", accent: Darkroom.amber),
        ])

        // ⌃⌘ (Control-Command)
        list.append(contentsOf: [
            KeyBinding(key: "O", mod: .ctrlCmd, caption: "Open Proj", action: "Open Project…", detail: "Restore .fgproject workspace, ROIs & masks", category: "Export", accent: exportCyan),
            KeyBinding(key: "S", mod: .ctrlCmd, caption: "Save Proj", action: "Save Project…", detail: "Save .fgproject workspace, ROIs & masks", category: "Export", accent: exportCyan),
            KeyBinding(key: "F", mod: .ctrlCmd, caption: "Full Scr", action: "Toggle Full Screen", detail: "Enter or exit macOS full-screen view", category: "Navigation", accent: navBlue),
        ])

        return list
    }()

    private static let bindingsByModAndKey: [String: KeyBinding] = {
        Dictionary(uniqueKeysWithValues: allBindings.map { ($0.id, $0) })
    }()

    private static let bindingsByKey: [String: [KeyBinding]] = {
        var map: [String: [KeyBinding]] = [:]
        let order = Dictionary(uniqueKeysWithValues: ModifierLayer.allCases.enumerated().map { ($0.element, $0.offset) })
        for b in allBindings {
            map[b.keyID, default: []].append(b)
        }
        for (k, v) in map {
            map[k] = v.sorted { (order[$0.modifier] ?? 99) < (order[$1.modifier] ?? 99) }
        }
        return map
    }()

    private func binding(for keyID: String, modifier: ModifierLayer) -> KeyBinding? {
        Self.bindingsByModAndKey["\(modifier.rawValue)|\(keyID)"]
    }

    private func allBindings(for keyID: String) -> [KeyBinding] {
        Self.bindingsByKey[keyID] ?? []
    }

    private var trimmedSearch: String {
        searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var matchingBindings: [KeyBinding] {
        let needle = trimmedSearch
        guard !needle.isEmpty else { return [] }
        return Self.allBindings.filter { $0.matches(needle) }
    }

    private var matchingKeyIDs: Set<String> {
        Set(matchingBindings.map(\.keyID))
    }

    // MARK: - Categorized List Data ("All Shortcuts" mode)

    private struct ShortcutItem: Identifiable {
        let id = UUID()
        let keys: [String]
        let action: String
        let detail: String?

        init(_ keys: [String], _ action: String, detail: String? = nil) {
            self.keys = keys
            self.action = action
            self.detail = detail
        }

        func matches(_ needle: String) -> Bool {
            if action.localizedCaseInsensitiveContains(needle) { return true }
            if let detail, detail.localizedCaseInsensitiveContains(needle) { return true }
            return keys.contains { $0.localizedCaseInsensitiveContains(needle) }
        }
    }

    private struct ShortcutCategory: Identifiable {
        let id: String
        let title: String
        let symbol: String
        let accent: Color
        let isGestureCategory: Bool
        let items: [ShortcutItem]
    }

    private static let categories: [ShortcutCategory] = [
        ShortcutCategory(
            id: "navigation",
            title: "Navigation & View",
            symbol: "viewfinder",
            accent: navBlue,
            isGestureCategory: false,
            items: [
                ShortcutItem(["0"], "Fit to Window", detail: "Reset zoom & center"),
                ShortcutItem(["⌘1"], "Actual Size 1:1", detail: "1 image pixel per device pixel"),
                ShortcutItem(["=", "-", "⌘=", "⌘-"], "Zoom In / Out", detail: "Microscopy zoom ladder (+ also zooms in)"),
                ShortcutItem(["Space"], "Blink Raw / Stage / Partner", detail: "Zero-latency toggle"),
                ShortcutItem(["Tab"], "Clean View", detail: "Hide / show panels"),
                ShortcutItem(["⌥⌘E"], "Simple / Advanced Mode", detail: "Switch minimalist Simple vs full workbench"),
                ShortcutItem(["⌥←", "⌥→"], "Previous / Next Image in Folder", detail: "Browse sibling files (or ← / → in Simple mode)"),
                ShortcutItem(["G"], "Split Grid", detail: "Multi-channel synchronized grid"),
                ShortcutItem(["B"], "Scale Bar", detail: "Calibrated µm overlay"),
                ShortcutItem(["⌥⌘L"], "Compact / Detailed Channels", detail: "Sidebar card density"),
                ShortcutItem(["I"], "Image Info", detail: "Inspect file path, calibration & metadata"),
                ShortcutItem(["⌘O"], "Open…", detail: "Open microscopy images, stacks, or folders"),
                ShortcutItem(["⌘L"], "Load Sibling Channels", detail: "Stack same-shape wavelength files"),
                ShortcutItem(["⌘N"], "New Window", detail: "Side-by-side comparison"),
                ShortcutItem(["⇧⌘N"], "Open Region in New Window", detail: "Inspect active ROI, crop, or cell independently"),
                ShortcutItem(["⇧⌘Y"], "Sync Windows", detail: "Lock pan, zoom & Z across windows"),
                ShortcutItem(["⌘W"], "Close Window", detail: "Close active window and release image memory"),
                ShortcutItem(["⌃⌘F"], "Toggle Full Screen", detail: "Enter or exit macOS full-screen view"),
                ShortcutItem(["⌘,"], "Settings", detail: "Open Fieldglass Preferences"),
                ShortcutItem(["⌘/", "?"], "Keyboard Shortcuts", detail: "Open interactive Keyboard Map & reference"),
            ]
        ),
        ShortcutCategory(
            id: "channels",
            title: "Channels, Display & LUTs",
            symbol: "slider.horizontal.3",
            accent: WorkbenchPalette.emerald,
            isGestureCategory: false,
            items: [
                ShortcutItem(["1–9"], "Toggle Channel", detail: "Show or hide channel 1 through 9"),
                ShortcutItem(["⌥1–9"], "Solo Channel", detail: "Isolate one channel; repeat to restore"),
                ShortcutItem(["A"], "Auto 1–99%", detail: "Percentile contrast stretch"),
                ShortcutItem(["⇧A"], "Smart Brightness", detail: "Background-suppressed fluorescence stretch"),
                ShortcutItem(["⇧F"], "Full Range", detail: "Data min–max stretch"),
                ShortcutItem(["L"], "Log γ 0.45", detail: "Toggle gamma 0.45 ↔ 1.00"),
                ShortcutItem(["F"], "Cycle LUT", detail: "Tint, Gray, Fire, Viridis, Cyan Hot, Inv"),
                ShortcutItem(["C"], "Clip Overlay", detail: "Highlight saturated 65535 px"),
                ShortcutItem(["⌘K"], "Lock Contrast across FOVs", detail: "Carry recipe to newly opened files"),
                ShortcutItem(["⇧⌘S", "⌥⌘R"], "Save / Apply Recipe", detail: ".fieldglass.json display preset"),
            ]
        ),
        ShortcutCategory(
            id: "rois",
            title: "ROIs, Masks & Undo",
            symbol: "selection.pin.in.out",
            accent: Darkroom.amber,
            isGestureCategory: false,
            items: [
                ShortcutItem(["X"], "Crop Box", detail: "Quick ROI for 3D Z-View, Export & Fiji"),
                ShortcutItem(["R"], "Ruler & 1D/2D Profile", detail: "Distance & live intensity strip"),
                ShortcutItem(["T"], "Promote to ROI", detail: "Add active crop or ruler to ROI Manager"),
                ShortcutItem(["⇧⌘R"], "ROI Manager", detail: "Multi-channel measure & RoiSet.zip"),
                ShortcutItem(["⌥⌘M"], "Measure ROIs", detail: "Compute multi-channel ROI measurements"),
                ShortcutItem(["⇧⌘M"], "Masks Manager", detail: "Multi-layer masks & bulk object stats"),
                ShortcutItem(["⇧⌘O"], "Spots (Layers & Table)", detail: "Find spots by channel, manage layers & export CSV"),
                ShortcutItem(["⇧⌘T"], "Analysis Studio", detail: "Live threshold, particles & colocalization"),
                ShortcutItem(["M"], "Toggle Masks", detail: "Show / hide segmentation outlines"),
                ShortcutItem(["Arrow", "⇧Arrow"], "Nudge Selected ROI (1 / 10 px)", detail: "Precision placement"),
                ShortcutItem(["↩"], "Commit Polygon / Multi-Point ROI", detail: "Finish active polygon or multi-point ROI"),
                ShortcutItem(["⌫"], "Delete Selected ROI", detail: "Undoable with ⌘Z"),
                ShortcutItem(["⌘Z", "⇧⌘Z"], "Undo / Redo", detail: "ROIs, edits & display actions"),
                ShortcutItem(["Esc"], "Cancel / Clear", detail: "Exit active draw tool, ruler or subwindow"),
            ]
        ),
        ShortcutCategory(
            id: "ai_dips",
            title: "AI, Pipeline & Spots",
            symbol: "brain.head.profile",
            accent: aiViolet,
            isGestureCategory: false,
            items: [
                ShortcutItem(["⌥⌘C"], "Cellpose / CellposeSAM", detail: "Full image, active ROI or batch ROIs"),
                ShortcutItem(["⇧⌘D"], "Pipeline Runner", detail: "Process, denoise, stitch, segment & stats"),
                ShortcutItem(["⌘↩"], "Run Pipeline Job", detail: "Start active task inside Pipeline Runner"),
                ShortcutItem(["⌘."], "Stop Pipeline Job", detail: "Cancel running task inside Pipeline Runner"),
                ShortcutItem(["O"], "Toggle Spots", detail: "Show / hide detected spot overlay"),
                ShortcutItem(["⌥⌘O"], "Spots (PSF & Overlap)", detail: "8× PSF loupe, probability QC & cross-channel overlap"),
                ShortcutItem(["S"], "Stitching Seams", detail: "Confidence & residual overlay"),
                ShortcutItem(["⌥⌘I"], "Raw .ims Tile Grid", detail: "Inspect pre-stitch Imaris mosaic tiles"),
                ShortcutItem(["⌥⌘S"], "Stitch QC", detail: "Pre-stitch overlap & graph inspector"),
                ShortcutItem(["⌥⌘P"], "Process QC", detail: "Flat-field & chromatic aberration audit"),
                ShortcutItem(["⌥⌘Z"], "3D Orthogonal Z-View", detail: "Pixel-aligned XY / XZ / YZ & Line-Z"),
            ]
        ),
        ShortcutCategory(
            id: "fiji_export",
            title: "Compare, Spatial & Export",
            symbol: "square.and.arrow.up",
            accent: exportCyan,
            isGestureCategory: false,
            items: [
                ShortcutItem(["⇧⌘F"], "Open Stack + ROIs in Fiji", detail: "Single-instance handoff + live watch"),
                ShortcutItem(["⌘S"], "Save Image / Dataset…", detail: "Save active image or crop as lossless 16-bit OME-TIFF"),
                ShortcutItem(["⌘E"], "Export…", detail: "Figures, crops, 16-bit TIFF & measurements"),
                ShortcutItem(["⇧⌘E"], "Quick Export PNG", detail: "1-step composite / split-grid save"),
                ShortcutItem(["⇧⌘C"], "Copy Composite PNG", detail: "Clipboard paste for Keynote / Slack"),
                ShortcutItem(["⌘D"], "Compare with…", detail: "Load partner modality or pipeline stage"),
                ShortcutItem(["W"], "Wipe", detail: "Interactive curtain compare"),
                ShortcutItem(["D"], "Residual Difference", detail: "Signed difference map"),
                ShortcutItem(["⌃⌘S"], "Save Project…", detail: "Save .fgproject workspace with ROIs & masks"),
                ShortcutItem(["⌃⌘O"], "Open Project…", detail: "Restore saved .fgproject workspace"),
                ShortcutItem(["⇧⌘B"], "Open Spatial Bundle", detail: "Load .fgspatial transcript & mask bundle"),
                ShortcutItem(["⌥⌘X"], "Spatial Imaging", detail: "Transcripts, BigWarp & dual masks"),
            ]
        ),
        ShortcutCategory(
            id: "hyperstack",
            title: "Hyperstack (Z / T)",
            symbol: "square.stack.3d.up",
            accent: stackPink,
            isGestureCategory: false,
            items: [
                ShortcutItem(["[", "]"], "Prev / Next Z", detail: "Step Z slices (auto-exits projection)"),
                ShortcutItem(["{", "}"], "Prev / Next T", detail: "Step time frames"),
                ShortcutItem(["P"], "Toggle Z-Projection", detail: "Max (MIP), Mean, Sum, StdDev, Depth"),
                ShortcutItem(["\\"], "Play / Pause Cine", detail: "Loop Z or T at 4 / 8 / 15 fps"),
            ]
        ),
        ShortcutCategory(
            id: "gestures",
            title: "Mouse, Trackpad & Canvas Gestures",
            symbol: "hand.draw",
            accent: Color(red: 0.34, green: 0.88, blue: 0.72),
            isGestureCategory: true,
            items: [
                ShortcutItem(["Drag"], "Drag to pan", detail: "Smooth 120 Hz Metal viewport panning"),
                ShortcutItem(["⌥-Drag", "Space-Drag"], "Pan inside any draw tool", detail: "Works in Ruler, Crop Box & ROI tools"),
                ShortcutItem(["Scroll", "Pinch"], "Zoom at cursor", detail: "Anchors exact image pixel under pointer"),
                ShortcutItem(["2× Click"], "Double-click canvas to Fit", detail: "Instant fit-to-window reset"),
                ShortcutItem(["2× Click ROI"], "Double-click ROI to Zoom", detail: "Centers & frames selected ROI"),
                ShortcutItem(["Drag ROI"], "Drag ROI interior to move", detail: "Updates multi-channel stats on release"),
                ShortcutItem(["Drag Handle", "⇧"], "Drag ROI corners/edges to resize", detail: "Hold ⇧ for 1:1 square / circle"),
                ShortcutItem(["Right-Click"], "Context menu anywhere", detail: "ROI, cell, channel, overlay & Fiji actions"),
                ShortcutItem(["Drop Files"], "Drag-and-drop into canvas", detail: ".tif · .ims · .zarr · .fgspatial · .roi · RoiSet.zip · .lut · .fgproject"),
            ]
        ),
    ]

    private var filteredCategories: [ShortcutCategory] {
        let needle = trimmedSearch
        guard !needle.isEmpty else { return Self.categories }
        return Self.categories.compactMap { cat in
            if cat.title.localizedCaseInsensitiveContains(needle) {
                return cat
            }
            let matching = cat.items.filter { $0.matches(needle) }
            guard !matching.isEmpty else { return nil }
            return ShortcutCategory(
                id: cat.id,
                title: cat.title,
                symbol: cat.symbol,
                accent: cat.accent,
                isGestureCategory: cat.isGestureCategory,
                items: matching
            )
        }
    }

    // MARK: - Body

    var body: some View {
        let visible = filteredCategories
        let totalMatches = visible.reduce(0) { $0 + $1.items.count }

        VStack(spacing: 0) {
            headerBar(totalMatches: totalMatches)
            Rectangle().fill(Darkroom.hairline).frame(height: 1)

            if viewMode == .keyboardMap {
                keyboardMapBody
            } else {
                allShortcutsListBody(visible: visible)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Darkroom.canvas)
        .preferredColorScheme(.dark)
        .onAppear {
            viewMode = initialMode
            installFlagsMonitor()
        }
        .onDisappear {
            removeFlagsMonitor()
        }
        .onChange(of: searchQuery) { _, _ in
            guard viewMode == .keyboardMap, !trimmedSearch.isEmpty else { return }
            let matches = matchingBindings
            if let first = matches.first, !matchingKeyIDs.contains(selectedKeyID) {
                selectedKeyID = first.keyID
            }
        }
    }

    // MARK: - Physical Modifier Key Monitor

    private func installFlagsMonitor() {
        removeFlagsMonitor()
        flagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { event in
            MainActor.assumeIsolated {
                self.liveHeldModifier = ModifierLayer.from(flags: event.modifierFlags)
            }
            return event
        }
    }

    private func removeFlagsMonitor() {
        if let monitor = flagsMonitor {
            NSEvent.removeMonitor(monitor)
            flagsMonitor = nil
        }
        liveHeldModifier = nil
    }

    // MARK: - Header Bar

    private func headerBar(totalMatches: Int) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "keyboard")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(WorkbenchPalette.emerald)

            VStack(alignment: .leading, spacing: 1) {
                Text("Keyboard Shortcuts")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(Darkroom.text)
                    .lineLimit(1)
                Text(verbatim: trimmedSearch.isEmpty
                     ? "\(Self.allBindings.count) bindings · click any key or hold ⌘ ⌥ ⇧ ⌃"
                     : "\(viewMode == .keyboardMap ? matchingBindings.count : totalMatches) matching shortcut\((viewMode == .keyboardMap ? matchingBindings.count : totalMatches) == 1 ? "" : "s")")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(Darkroom.tertiary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(minWidth: 0, alignment: .leading)

            Spacer(minLength: 6)

            // Mode Switcher: Keyboard Map | All Shortcuts
            HStack(spacing: 3) {
                ForEach(ShortcutsViewMode.allCases) { mode in
                    Button {
                        viewMode = mode
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: mode == .keyboardMap ? "keyboard" : "list.bullet")
                                .font(.system(size: 10, weight: .semibold))
                            Text(verbatim: mode.rawValue)
                                .font(.system(size: 11, weight: .semibold))
                        }
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: viewMode == mode))
                    .fixedSize()
                }
            }
            .fixedSize()
            .padding(2.5)
            .background(RoundedRectangle(cornerRadius: 7).fill(Color.black.opacity(0.32)))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Darkroom.hairline))

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Darkroom.tertiary)
                TextField("Filter keys or actions…", text: $searchQuery)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11.5))
                    .foregroundStyle(Darkroom.text)
                    .frame(minWidth: 100, maxWidth: 180)
                if !searchQuery.isEmpty {
                    Button {
                        searchQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(Darkroom.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Clear search")
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 7).fill(Color.black.opacity(0.38)))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Darkroom.hairline))

            Button("Done") {
                model.closeSubwindow(.shortcuts)
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
            .keyboardShortcut(.cancelAction)
            .help("Close Keyboard Shortcuts (Esc)")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Darkroom.sidebar)
    }

    // MARK: - Keyboard Map Mode

    private var keyboardMapBody: some View {
        let active = activeModifier
        let needle = trimmedSearch
        let activeBoundCount = Self.allBindings.filter { $0.modifier == active }.count
        let matches = matchingBindings

        return ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                // Quiet Modifier Bar
                HStack(spacing: 8) {
                    HStack(spacing: 4) {
                        ForEach(ModifierLayer.allCases) { layer in
                            let isSelected = active == layer
                            let isHeld = liveHeldModifier == layer
                            Button {
                                pinnedModifier = layer
                                liveHeldModifier = nil
                            } label: {
                                HStack(spacing: 4) {
                                    if isHeld {
                                        Circle()
                                            .fill(WorkbenchPalette.emerald)
                                            .frame(width: 5, height: 5)
                                    }
                                    Text(verbatim: layer.rawValue)
                                        .font(.system(size: 11.5, weight: .semibold, design: layer == .plain ? .default : .monospaced))
                                }
                                .padding(.horizontal, 3)
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: isSelected))
                        }
                    }

                    Spacer(minLength: 6)

                    if let held = liveHeldModifier {
                        HStack(spacing: 5) {
                            Circle().fill(WorkbenchPalette.emerald).frame(width: 6, height: 6)
                            Text(verbatim: "Holding \(held.rawValue)")
                                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(WorkbenchPalette.emerald)
                        }
                    } else {
                        Text(verbatim: "\(activeBoundCount) keys in \(active.rawValue) · hold ⌘ ⌥ ⇧ ⌃ to preview")
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(Darkroom.tertiary)
                            .lineLimit(1)
                    }
                }

                // Sleek Darkroom Mac Keyboard Chassis (5 neat rows)
                VStack(spacing: 6) {
                    ForEach(Self.keyboardRows) { row in
                        keyboardRowView(row, activeModifier: active, searchNeedle: needle)
                    }
                }
                .padding(11)
                .background(
                    RoundedRectangle(cornerRadius: 12)
                        .fill(
                            LinearGradient(
                                colors: [Color(hex: 0x151A25), Color(hex: 0x10141D)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(Color.white.opacity(0.10), lineWidth: 1)
                )

                // Search match ribbon (when filtering in Keyboard Map mode)
                if !needle.isEmpty {
                    searchMatchesBar(matches: matches, needle: needle)
                }

                // Key Inspector Card (ALL modifier combinations on the selected/hovered key)
                keyInspectorCard(for: inspectedKeyID, activeModifier: active, searchNeedle: needle)
            }
            .padding(14)
        }
    }

    private func keyboardRowView(_ row: KeyRowSpec, activeModifier: ModifierLayer, searchNeedle: String) -> some View {
        let gap: CGFloat = 5
        let totalWeight = row.leadingSpacer + row.trailingSpacer + row.keys.reduce(0) { $0 + $1.weight }
        let slotCount = row.keys.count + (row.leadingSpacer > 0 ? 1 : 0) + (row.trailingSpacer > 0 ? 1 : 0)

        return GeometryReader { geo in
            let availW = max(1, geo.size.width - CGFloat(max(0, slotCount - 1)) * gap)
            HStack(spacing: gap) {
                if row.leadingSpacer > 0 {
                    Color.clear
                        .frame(width: availW * (row.leadingSpacer / totalWeight), height: 48)
                }
                ForEach(row.keys) { spec in
                    let w = availW * (spec.weight / totalWeight)
                    keycapView(spec: spec, activeModifier: activeModifier, searchNeedle: searchNeedle)
                        .frame(width: w, height: 48)
                }
                if row.trailingSpacer > 0 {
                    Color.clear
                        .frame(width: availW * (row.trailingSpacer / totalWeight), height: 48)
                }
            }
        }
        .frame(height: 48)
    }

    private func keycapView(spec: KeycapSpec, activeModifier: ModifierLayer, searchNeedle: String) -> some View {
        let activeBinding = binding(for: spec.id, modifier: activeModifier)
        let keyAllBindings = allBindings(for: spec.id)
        let hasOtherCombos = activeBinding == nil && !keyAllBindings.isEmpty
        let isSelected = selectedKeyID == spec.id
        let isHovered = hoveredKeyID == spec.id

        let isSearching = !searchNeedle.isEmpty
        let activeMatchesSearch = isSearching && (activeBinding?.matches(searchNeedle) == true)
        let otherMatchesSearch = isSearching && !activeMatchesSearch && keyAllBindings.contains { $0.matches(searchNeedle) }
        let firstSearchMatch = isSearching ? keyAllBindings.first(where: { $0.matches(searchNeedle) }) : nil
        let isDimmedBySearch = isSearching && !activeMatchesSearch && !otherMatchesSearch

        let displayCaption: String? = {
            if let activeBinding { return activeBinding.shortCaption }
            if let firstSearchMatch { return "\(firstSearchMatch.modifier.prefix)\(firstSearchMatch.shortCaption)" }
            return nil
        }()

        let accentColor: Color = {
            if activeMatchesSearch { return WorkbenchPalette.emerald }
            if otherMatchesSearch { return Darkroom.amber }
            if let activeBinding { return activeBinding.accent }
            return Darkroom.tertiary
        }()

        let fillColor: Color = {
            if isSelected {
                return WorkbenchPalette.emerald.opacity(0.18)
            }
            if activeMatchesSearch {
                return WorkbenchPalette.emerald.opacity(0.15)
            }
            if otherMatchesSearch {
                return Darkroom.amber.opacity(0.14)
            }
            if isHovered {
                return Color.white.opacity(activeBinding != nil ? 0.13 : 0.06)
            }
            if activeBinding != nil {
                return Color.white.opacity(0.08)
            }
            return Color.white.opacity(0.03)
        }()

        let borderColor: Color = {
            if isSelected { return WorkbenchPalette.emerald.opacity(0.95) }
            if activeMatchesSearch { return WorkbenchPalette.emerald.opacity(0.85) }
            if otherMatchesSearch { return Darkroom.amber.opacity(0.80) }
            if isHovered { return Color.white.opacity(0.35) }
            if activeBinding != nil { return accentColor.opacity(0.45) }
            return Color.white.opacity(0.07)
        }()

        return Button {
            selectedKeyID = spec.id
        } label: {
            ZStack(alignment: .topTrailing) {
                VStack(spacing: 2.5) {
                    Text(verbatim: spec.label)
                        .font(.system(size: 12, weight: .semibold, design: spec.label.count == 1 ? .rounded : .default))
                        .foregroundStyle(
                            (activeBinding != nil || isSelected || otherMatchesSearch)
                                ? Darkroom.text
                                : Darkroom.tertiary.opacity(0.75)
                        )
                        .lineLimit(1)

                    if let caption = displayCaption {
                        Text(verbatim: caption)
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(isSelected ? Darkroom.text : accentColor.opacity(0.95))
                            .lineLimit(1)
                            .minimumScaleFactor(0.76)
                            .padding(.horizontal, 2)
                    } else {
                        Text(verbatim: " ")
                            .font(.system(size: 9.5))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.horizontal, 2)
                .background(
                    RoundedRectangle(cornerRadius: 7)
                        .fill(fillColor)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7)
                        .strokeBorder(borderColor, lineWidth: isSelected ? 1.5 : 0.9)
                )
                .shadow(color: .black.opacity(activeBinding != nil ? 0.35 : 0.12), radius: 1.5, y: 1)

                // Quiet dot showing this key has bindings on other modifier layers
                if hasOtherCombos && !otherMatchesSearch {
                    Circle()
                        .fill(Color.white.opacity(0.28))
                        .frame(width: 4, height: 4)
                        .padding(.top, 5)
                        .padding(.trailing, 5)
                }
            }
            .opacity(isDimmedBySearch ? 0.30 : 1.0)
            .contentShape(RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(.plain)
        .onHover { inside in
            if inside {
                hoveredKeyID = spec.id
            } else if hoveredKeyID == spec.id {
                hoveredKeyID = nil
            }
        }
        .help(activeBinding.map { "\($0.comboBadge) — \($0.action)" } ?? "Inspect shortcuts on \(spec.label)")
    }

    private func searchMatchesBar(matches: [KeyBinding], needle: String) -> some View {
        HStack(spacing: 8) {
            if matches.isEmpty {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundStyle(Darkroom.tertiary)
                Text(verbatim: "No keyboard bindings match “\(needle)”")
                    .font(.system(size: 11))
                    .foregroundStyle(Darkroom.secondary)
                Spacer()
                Button("Check All Shortcuts") {
                    viewMode = .allShortcuts
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
            } else {
                Text(verbatim: "\(matches.count) match\(matches.count == 1 ? "" : "es"):")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Darkroom.secondary)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        ForEach(matches.prefix(10)) { m in
                            Button {
                                selectedKeyID = m.keyID
                                pinnedModifier = m.modifier
                            } label: {
                                HStack(spacing: 4) {
                                    Text(verbatim: m.comboBadge)
                                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                                        .foregroundStyle(WorkbenchPalette.emerald)
                                    Text(verbatim: m.action)
                                        .font(.system(size: 10.5, weight: .medium))
                                        .foregroundStyle(Darkroom.text)
                                        .lineLimit(1)
                                }
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(RoundedRectangle(cornerRadius: 5).fill(Color.white.opacity(0.07)))
                                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Darkroom.hairline))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                Button("List View") {
                    viewMode = .allShortcuts
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 8).fill(Darkroom.card))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Darkroom.hairline))
    }

    private func keyInspectorCard(for keyID: String, activeModifier: ModifierLayer, searchNeedle: String) -> some View {
        let combos = allBindings(for: keyID)

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(verbatim: keyID)
                    .font(.system(size: 13, weight: .bold, design: .monospaced))
                    .foregroundStyle(Darkroom.text)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 3.5)
                    .frame(minWidth: 30)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(WorkbenchPalette.emerald.opacity(0.18))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .strokeBorder(WorkbenchPalette.emerald.opacity(0.65), lineWidth: 1)
                    )

                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: "Key Inspector · \(keyID)")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Darkroom.text)
                    Text(verbatim: combos.isEmpty
                         ? "No shortcuts bound to \(keyID)"
                         : "\(combos.count) modifier combination\(combos.count == 1 ? "" : "s") on \(keyID)")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Darkroom.tertiary)
                }

                Spacer()

                if hoveredKeyID != nil && hoveredKeyID != selectedKeyID {
                    Text("Previewing hover · click key to pin")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(Darkroom.tertiary)
                } else if !combos.isEmpty {
                    Text("Click any row to switch modifier layer")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(Darkroom.tertiary)
                }
            }

            Rectangle().fill(Darkroom.hairline).frame(height: 1)

            if combos.isEmpty {
                Text(verbatim: "Select any highlighted key above to inspect all of its plain and modifier combinations.")
                    .font(.system(size: 11))
                    .foregroundStyle(Darkroom.secondary)
                    .padding(.vertical, 6)
            } else {
                VStack(spacing: 5) {
                    ForEach(combos) { item in
                        let isActiveLayer = item.modifier == activeModifier
                        let isSearchHit = !searchNeedle.isEmpty && item.matches(searchNeedle)
                        Button {
                            pinnedModifier = item.modifier
                            liveHeldModifier = nil
                            selectedKeyID = keyID
                        } label: {
                            HStack(spacing: 10) {
                                KeyBadge(label: item.comboBadge)
                                    .frame(width: 64, alignment: .leading)

                                VStack(alignment: .leading, spacing: 1.5) {
                                    Text(verbatim: item.action)
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundStyle(Darkroom.text)
                                        .lineLimit(1)
                                    Text(verbatim: item.detail)
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(Darkroom.secondary)
                                        .lineLimit(1)
                                }

                                Spacer(minLength: 8)

                                Text(verbatim: item.category)
                                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(item.accent)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2.5)
                                    .background(Capsule().fill(item.accent.opacity(0.14)))
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 6)
                            .background(
                                RoundedRectangle(cornerRadius: 7)
                                    .fill(
                                        isActiveLayer
                                            ? WorkbenchPalette.emerald.opacity(0.11)
                                            : (isSearchHit ? Darkroom.amber.opacity(0.10) : Color.white.opacity(0.025))
                                    )
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 7)
                                    .strokeBorder(
                                        isActiveLayer
                                            ? WorkbenchPalette.emerald.opacity(0.45)
                                            : (isSearchHit ? Darkroom.amber.opacity(0.45) : Darkroom.hairline)
                                    )
                            )
                            .contentShape(RoundedRectangle(cornerRadius: 7))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Darkroom.card))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Darkroom.hairline))
    }

    // MARK: - All Shortcuts Categorized List Mode

    private func allShortcutsListBody(visible: [ShortcutCategory]) -> some View {
        let shortcutCats = visible.filter { !$0.isGestureCategory }
        let gestureCats = visible.filter { $0.isGestureCategory }

        return Group {
            if visible.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 26, weight: .light))
                        .foregroundStyle(Darkroom.tertiary)
                    Text("No shortcuts match “\(searchQuery)”")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Darkroom.secondary)
                    Button("Clear Search") { searchQuery = "" }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if !shortcutCats.isEmpty {
                            LazyVGrid(
                                columns: [
                                    GridItem(.flexible(minimum: 270), spacing: 12, alignment: .top),
                                    GridItem(.flexible(minimum: 270), spacing: 12, alignment: .top),
                                ],
                                spacing: 12
                            ) {
                                ForEach(shortcutCats) { cat in
                                    categoryCard(cat)
                                }
                            }
                        }

                        ForEach(gestureCats) { cat in
                            gesturesCard(cat)
                        }
                    }
                    .padding(14)
                }
            }
        }
    }

    private func categoryCard(_ category: ShortcutCategory) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                Image(systemName: category.symbol)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(category.accent)
                Text(verbatim: category.title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Darkroom.text)
                Spacer()
                Text(verbatim: "\(category.items.count)")
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Darkroom.tertiary)
            }

            Rectangle().fill(Darkroom.hairline).frame(height: 1)

            VStack(spacing: 5) {
                ForEach(category.items) { item in
                    HStack(alignment: .center, spacing: 8) {
                        VStack(alignment: .leading, spacing: 1.5) {
                            Text(verbatim: item.action)
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(Darkroom.text)
                                .lineLimit(1)
                            if let detail = item.detail {
                                Text(verbatim: detail)
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(Darkroom.tertiary)
                                    .lineLimit(1)
                            }
                        }
                        Spacer(minLength: 6)
                        keyGroup(item.keys)
                    }
                    .padding(.vertical, 1.5)
                }
            }
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Darkroom.card))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Darkroom.hairline))
    }

    private func gesturesCard(_ category: ShortcutCategory) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                Image(systemName: category.symbol)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(category.accent)
                Text(verbatim: category.title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Darkroom.text)
                Spacer()
                Text(verbatim: "\(category.items.count)")
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Darkroom.tertiary)
            }

            Rectangle().fill(Darkroom.hairline).frame(height: 1)

            LazyVGrid(
                columns: [
                    GridItem(.flexible(minimum: 250), spacing: 14, alignment: .top),
                    GridItem(.flexible(minimum: 250), spacing: 14, alignment: .top),
                ],
                spacing: 7
            ) {
                ForEach(category.items) { item in
                    HStack(alignment: .top, spacing: 8) {
                        keyGroup(item.keys)
                        VStack(alignment: .leading, spacing: 1.5) {
                            Text(verbatim: item.action)
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(Darkroom.text)
                            if let detail = item.detail {
                                Text(verbatim: detail)
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(Darkroom.tertiary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 2)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Darkroom.card))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(category.accent.opacity(0.24)))
    }

    private func keyGroup(_ keys: [String]) -> some View {
        HStack(spacing: 4) {
            ForEach(Array(keys.enumerated()), id: \.offset) { idx, key in
                if idx > 0 {
                    Text("/")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(Darkroom.tertiary)
                }
                KeyBadge(label: key)
            }
        }
        .fixedSize()
    }
}

// MARK: - Darkroom Keycap Badge

struct KeyBadge: View {
    let label: String

    var body: some View {
        Text(verbatim: label)
            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
            .foregroundStyle(Darkroom.text)
            .padding(.horizontal, 6.5)
            .padding(.vertical, 2.5)
            .frame(minWidth: 22)
            .background(
                RoundedRectangle(cornerRadius: 5)
                    .fill(
                        LinearGradient(
                            colors: [Color.white.opacity(0.13), Color.white.opacity(0.06)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 5)
                    .strokeBorder(Color.white.opacity(0.20), lineWidth: 0.85)
            )
            .shadow(color: .black.opacity(0.45), radius: 1, y: 1)
    }
}
