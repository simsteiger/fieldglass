import SwiftUI
import FieldglassCore

// MARK: - Searchable Keyboard Shortcuts & Canvas Gestures Reference

struct ShortcutsOverlayView: View {
    let model: AppModel
    @ViewState private var searchQuery = ""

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
            accent: Color(red: 0.28, green: 0.68, blue: 1.0),
            isGestureCategory: false,
            items: [
                ShortcutItem(["0"], "Fit to Window", detail: "Reset zoom & center"),
                ShortcutItem(["⌘1"], "Actual Size 1:1", detail: "1 image pixel per device pixel"),
                ShortcutItem(["+", "-"], "Zoom In / Out", detail: "Microscopy zoom ladder"),
                ShortcutItem(["Space"], "Blink Raw / Stage / Partner", detail: "Zero-latency toggle"),
                ShortcutItem(["Tab"], "Clean View", detail: "Hide / show chrome"),
                ShortcutItem(["G"], "Split Grid", detail: "Multi-channel synchronized grid"),
                ShortcutItem(["B"], "Scale Bar", detail: "Calibrated µm overlay"),
                ShortcutItem(["⌥⌘L"], "Compact / Detailed Channels", detail: "Sidebar card density"),
                ShortcutItem(["I"], "DIPS Provenance Info", detail: "Inspect stage & acquisition metadata"),
                ShortcutItem(["⌘L"], "Load Sibling Channels", detail: "Stack same-shape wavelength files"),
                ShortcutItem(["⌘N"], "New Window", detail: "Side-by-side comparison"),
                ShortcutItem(["⇧⌘Y"], "Sync Windows", detail: "Lock pan, zoom & Z across windows"),
                ShortcutItem(["⌘,"], "Settings", detail: "Open Fieldglass Preferences"),
                ShortcutItem(["⌘/", "?"], "Keyboard Shortcuts", detail: "Show shortcuts & gestures reference"),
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
                ShortcutItem(["X"], "Crop Box", detail: "Quick ROI for Z-View, Export & Fiji"),
                ShortcutItem(["R"], "Ruler & 1D/2D Profile", detail: "Distance & live intensity strip"),
                ShortcutItem(["T"], "Promote to ROI", detail: "Add active crop or ruler to ROI Manager"),
                ShortcutItem(["⇧⌘R"], "ROI Manager", detail: "Multi-channel measure & RoiSet.zip"),
                ShortcutItem(["⌥⌘M"], "Measure ROIs", detail: "Compute multi-channel ROI statistics"),
                ShortcutItem(["⇧⌘M"], "Masks & Cellpose Manager", detail: "Multi-layer masks & bulk object stats"),
                ShortcutItem(["⇧⌘O"], "Spots & RS-FISH Manager", detail: "Manage spot layers, RS-FISH & instant detection"),
                ShortcutItem(["⇧⌘T"], "Analysis Studio", detail: "GPU threshold, particles & colocalization"),
                ShortcutItem(["M"], "Toggle Masks", detail: "Show / hide segmentation outlines"),
                ShortcutItem(["Arrow", "⇧Arrow"], "Nudge Selected ROI (1 / 10 px)", detail: "Precision placement"),
                ShortcutItem(["⌫"], "Delete Selected ROI", detail: "Undoable with ⌘Z"),
                ShortcutItem(["⌘Z", "⇧⌘Z"], "Undo / Redo", detail: "ROIs, edits & display actions"),
                ShortcutItem(["Esc"], "Cancel / Clear", detail: "Exit active draw tool, ruler or subwindow"),
            ]
        ),
        ShortcutCategory(
            id: "ai_dips",
            title: "AI, DIPS & Spot Calling",
            symbol: "brain.head.profile",
            accent: Color(red: 0.72, green: 0.54, blue: 1.0),
            isGestureCategory: false,
            items: [
                ShortcutItem(["⌥⌘C"], "Cellpose / CellposeSAM (MPS/GPU)", detail: "Full image, active ROI or batch ROIs"),
                ShortcutItem(["⇧⌘D"], "DIPS Pipeline Runner", detail: "Process, denoise, stitch, segment & stats"),
                ShortcutItem(["O"], "Toggle Spots", detail: "Show / hide Spotiflow overlay"),
                ShortcutItem(["⌥⌘O"], "Spotiflow & RS-FISH Investigator", detail: "Subpixel QC, loupes & A↔B compare"),
                ShortcutItem(["S"], "Stitching Seams", detail: "Confidence & residual overlay"),
                ShortcutItem(["⌥⌘I"], "Raw .ims Tile Grid", detail: "Inspect pre-stitch Imaris mosaic tiles"),
                ShortcutItem(["⌥⌘S"], "Stitch QC", detail: "Pre-stitch overlap & graph inspector"),
                ShortcutItem(["⌥⌘P"], "Process QC", detail: "Flat-field & chromatic aberration audit"),
                ShortcutItem(["⌥⌘Z"], "3D Orthogonal Z-View", detail: "Pixel-aligned XY / XZ / YZ & Line-Z"),
            ]
        ),
        ShortcutCategory(
            id: "fiji_export",
            title: "Fiji / ImageJ & Export",
            symbol: "square.and.arrow.up",
            accent: Color(red: 0.14, green: 0.90, blue: 0.96),
            isGestureCategory: false,
            items: [
                ShortcutItem(["⇧⌘F"], "Open Stack + ROIs in Fiji", detail: "Single-instance handoff + live watch"),
                ShortcutItem(["⌘E"], "Export & Crop Studio", detail: "Publication figures, insets & 16-bit TIFF"),
                ShortcutItem(["⇧⌘E"], "Quick Export PNG", detail: "1-step composite / split-grid save"),
                ShortcutItem(["⇧⌘C"], "Copy Composite PNG", detail: "Clipboard paste for Keynote / Slack"),
                ShortcutItem(["⌘D"], "Compare Partner Image", detail: "Load second modality or stage"),
                ShortcutItem(["W"], "Split Wipe", detail: "Interactive GPU curtain compare"),
                ShortcutItem(["D"], "Residual Diff", detail: "Signed GPU difference map"),
                ShortcutItem(["⌃⌘S", "⌥⌘O"], "Save / Open .fgproject", detail: "Multimodal workspace with ROIs & masks"),
                ShortcutItem(["⇧⌘B"], "Open Spatial Bundle", detail: "Load .fgspatial transcript & mask bundle"),
                ShortcutItem(["⌥⌘X"], "Spatial Companion", detail: "Transcripts, BigWarp & dual masks"),
            ]
        ),
        ShortcutCategory(
            id: "hyperstack",
            title: "Hyperstack (Z / T)",
            symbol: "square.stack.3d.up",
            accent: Color(red: 0.98, green: 0.44, blue: 0.74),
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
        let needle = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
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

    var body: some View {
        let visible = filteredCategories
        let shortcutCats = visible.filter { !$0.isGestureCategory }
        let gestureCats = visible.filter { $0.isGestureCategory }
        let totalMatches = visible.reduce(0) { $0 + $1.items.count }

        VStack(spacing: 0) {
            headerBar(totalMatches: totalMatches)
            Rectangle().fill(Darkroom.hairline).frame(height: 1)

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
        .frame(minWidth: 620, maxWidth: .infinity, minHeight: 480, maxHeight: .infinity)
        .background(Darkroom.canvas)
        .preferredColorScheme(.dark)
    }

    // MARK: - Header & Search

    private func headerBar(totalMatches: Int) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "keyboard")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(WorkbenchPalette.emerald)

            VStack(alignment: .leading, spacing: 1) {
                Text("Keyboard Shortcuts & Gestures")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(Darkroom.text)
                Text(verbatim: searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                     ? "7 categories · \(totalMatches) shortcuts & canvas gestures"
                     : "\(totalMatches) matching shortcut\(totalMatches == 1 ? "" : "s")")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Darkroom.tertiary)
            }

            Spacer(minLength: 8)

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Darkroom.tertiary)
                TextField("Filter shortcuts or gestures…", text: $searchQuery)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11.5))
                    .foregroundStyle(Darkroom.text)
                    .frame(width: 210)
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
            .help("Close Shortcuts Reference (Esc)")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Darkroom.sidebar)
    }

    // MARK: - Category Cards

    private func categoryCard(_ category: ShortcutCategory) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                Image(systemName: category.symbol)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(category.accent)
                Text(verbatim: category.title)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Darkroom.text)
                Spacer()
                Text(verbatim: "\(category.items.count)")
                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Darkroom.tertiary)
            }

            Rectangle().fill(Darkroom.hairline).frame(height: 1)

            VStack(spacing: 5) {
                ForEach(category.items) { item in
                    HStack(alignment: .center, spacing: 8) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(verbatim: item.action)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(Darkroom.text)
                                .lineLimit(1)
                            if let detail = item.detail {
                                Text(verbatim: detail)
                                    .font(.system(size: 9.5))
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
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Darkroom.text)
                Spacer()
                Text(verbatim: "\(category.items.count)")
                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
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
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(Darkroom.text)
                            if let detail = item.detail {
                                Text(verbatim: detail)
                                    .font(.system(size: 9.5, design: .monospaced))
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
                        .font(.system(size: 9.5, weight: .medium))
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
            .font(.system(size: 10, weight: .semibold, design: .monospaced))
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
