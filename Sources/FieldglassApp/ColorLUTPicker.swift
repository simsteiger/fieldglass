import AppKit
import SwiftUI
import UniformTypeIdentifiers
import FieldglassCore

// MARK: - Unified Compact Color / Scientific LUT / Fiji .lut Picker
//
// Replaces 3 separate controls (`SwatchButton`, 2-row `LUTSwitcher`, broken `.borderlessButton` `FijiLUTMenuRow`)
// with ONE crisp `ColorLUTChip` (`Button + .popover` — NEVER `.menuStyle(.borderlessButton)` with graphic shapes!).
// Saves ~88 pt per channel card while unlocking real gradient previews, live search, category filters, and recents.

enum LUTGradientCache {
    @MainActor private static var customStops: [String: [Color]] = [:]

    private static func contentKey(for lut: FijiLUT) -> String {
        var h: UInt64 = 0xcbf29ce484222325
        for b in lut.rgba256 {
            h ^= UInt64(b)
            h &*= 0x100000001b3
        }
        return "\(lut.id)#\(String(h, radix: 16))"
    }

    @MainActor
    static func colors(for lut: ChannelLUT, tint: Color, customLUT: FijiLUT?) -> [Color] {
        if let customLUT {
            let key = contentKey(for: customLUT)
            if let hit = customStops[key] { return hit }
            let stops: [Color] = (0..<16).map { i in
                let c = customLUT.sample(Float(i) / 15.0)
                return Color(red: Double(c.x), green: Double(c.y), blue: Double(c.z))
            }
            customStops[key] = stops
            return stops
        }
        switch lut {
        case .tint:
            return [Color.black, tint.opacity(0.65), tint]
        case .grayscale:
            return [.black, .white]
        case .invertedGray:
            return [.white, .black]
        case .fire:
            return (0..<12).map { i in
                let c = ChannelLUT.evaluateFire(Float(i) / 11.0)
                return Color(red: Double(c.x), green: Double(c.y), blue: Double(c.z))
            }
        case .viridis:
            return (0..<12).map { i in
                let c = ChannelLUT.evaluateViridis(Float(i) / 11.0)
                return Color(red: Double(c.x), green: Double(c.y), blue: Double(c.z))
            }
        case .cyanHot:
            return (0..<12).map { i in
                let c = ChannelLUT.evaluateCyanHot(Float(i) / 11.0)
                return Color(red: Double(c.x), green: Double(c.y), blue: Double(c.z))
            }
        }
    }

    @MainActor
    static func invalidate() {
        customStops.removeAll()
    }

    @MainActor
    static func recentFijiLUTNames() -> [String] {
        UserDefaults.standard.stringArray(forKey: "FGRecentFijiLUTs") ?? []
    }

    @MainActor
    static func recordRecentFijiLUT(_ name: String) {
        var list = recentFijiLUTNames().filter { $0 != name }
        list.insert(name, at: 0)
        if list.count > 4 { list = Array(list.prefix(4)) }
        UserDefaults.standard.set(list, forKey: "FGRecentFijiLUTs")
    }
}

struct ColorLUTChip: View {
    let channelTitle: String
    let tint: ChannelTint
    let lut: ChannelLUT
    let customLUTName: String?
    let customLUTPath: String?
    let installedFijiLUTs: [FijiLUT]
    var compact: Bool = false
    let onPickTint: (ChannelTint) -> Void
    let onPickLUT: (ChannelLUT) -> Void
    let onPickFijiLUT: (FijiLUT) -> Void
    let onImportLUT: () -> Void
    var onApplyAllLUT: (() -> Void)? = nil
    var onReloadLUTs: (() -> Void)? = nil

    @ViewState private var isPresented = false

    private var activeCustomLUT: FijiLUT? {
        FijiLUTLibrary.lookup(name: customLUTName, path: customLUTPath)
    }

    private var isCustomLUTMissing: Bool {
        guard let name = customLUTName, !name.isEmpty else { return false }
        return activeCustomLUT == nil
    }

    private var activeLabel: String {
        if let name = customLUTName, !name.isEmpty {
            return isCustomLUTMissing ? "\(name) (missing)" : name
        }
        if lut == .tint { return tint.name }
        return lut.shortLabel
    }

    private var rampGradient: LinearGradient {
        LinearGradient(
            colors: LUTGradientCache.colors(for: lut, tint: tint.color, customLUT: activeCustomLUT),
            startPoint: .leading,
            endPoint: .trailing
        )
    }

    var body: some View {
        Button {
            isPresented.toggle()
        } label: {
            HStack(spacing: compact ? 3 : 5) {
                ZStack(alignment: .topTrailing) {
                    RoundedRectangle(cornerRadius: 2.5)
                        .fill(rampGradient)
                        .frame(width: compact ? 24 : 26, height: compact ? 8 : 9)
                        .overlay(RoundedRectangle(cornerRadius: 2.5).strokeBorder(Color.white.opacity(0.24), lineWidth: 0.5))
                    if compact, let name = customLUTName, !name.isEmpty {
                        Circle()
                            .fill(isCustomLUTMissing ? Darkroom.amber : WorkbenchPalette.emerald)
                            .frame(width: 4.5, height: 4.5)
                            .overlay(Circle().strokeBorder(Color.black.opacity(0.8), lineWidth: 0.5))
                            .offset(x: 1.5, y: -1.5)
                    }
                }
                if !compact {
                    Text(verbatim: activeLabel)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(isCustomLUTMissing ? Darkroom.amber : Darkroom.text)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: 60, alignment: .leading)
                }
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Darkroom.tertiary)
            }
            .padding(.horizontal, compact ? 5 : 6)
            .padding(.vertical, compact ? 3 : 3.5)
            .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl).fill(Color.white.opacity(0.07)))
            .overlay {
                if isCustomLUTMissing {
                    RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl)
                        .strokeBorder(Darkroom.amber.opacity(0.55), lineWidth: 0.75)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: "\(channelTitle) color and lookup table"))
        .accessibilityValue(Text(verbatim: activeLabel))
        .help("\(channelTitle) · Color / LUT: \(activeLabel) (click for Fluorophore Tints, Scientific LUTs & Fiji .lut library)")
        .popover(isPresented: $isPresented, arrowEdge: .leading) {
            ColorLUTPopover(
                channelTitle: channelTitle,
                tint: tint,
                lut: lut,
                customLUTName: customLUTName,
                activeCustomLUT: activeCustomLUT,
                installedFijiLUTs: installedFijiLUTs,
                onPickTint: { onPickTint($0); isPresented = false },
                onPickLUT: { onPickLUT($0); isPresented = false },
                onPickFijiLUT: {
                    LUTGradientCache.recordRecentFijiLUT($0.name)
                    onPickFijiLUT($0)
                    isPresented = false
                },
                onImportLUT: {
                    isPresented = false
                    onImportLUT()
                },
                onApplyAllLUT: onApplyAllLUT.map { fn in { fn(); isPresented = false } },
                onReloadLUTs: onReloadLUTs.map { fn in { LUTGradientCache.invalidate(); fn() } }
            )
        }
    }
}

private enum FijiLUTFilterCategory: String, CaseIterable, Identifiable {
    case all = "All"
    case perceptual = "Perceptual"
    case hot = "Hot"
    case diverging = "Diverging"
    case discrete = "Discrete"
    var id: String { rawValue }

    func matches(_ lut: FijiLUT) -> Bool {
        let n = lut.name.lowercased()
        switch self {
        case .all: return true
        case .perceptual:
            return n.contains("mpl-") || n.contains("viridis") || n.contains("inferno") || n.contains("magma") || n.contains("plasma") || n.contains("cividis") || n.contains("parula")
        case .hot:
            return n.contains("hot") || n.contains("fire") || n.contains("thermal") || n.contains("glow") || n.contains("ice")
        case .diverging:
            return n.contains("coolwarm") || n.contains("rdbu") || n.contains("bwr") || n.contains("seismic")
                || n.contains("diverg") || n.contains("brbg") || n.contains("piyg") || n.contains("prgn")
                || n.contains("puor") || n.contains("rdgy") || n.contains("rdyl") || n.contains("spectral")
                || n.contains("phase") || n.contains("red-green") || n.contains("magenta-cyan")
        case .discrete:
            return n.contains("glasbey") || n.contains("16_colors") || n.contains("6_shades") || n.contains("hilo") || n.contains("3-3-2") || n.contains("spectrum")
        }
    }
}

private struct ColorLUTPopover: View {
    let channelTitle: String
    let tint: ChannelTint
    let lut: ChannelLUT
    let customLUTName: String?
    let activeCustomLUT: FijiLUT?
    let installedFijiLUTs: [FijiLUT]
    let onPickTint: (ChannelTint) -> Void
    let onPickLUT: (ChannelLUT) -> Void
    let onPickFijiLUT: (FijiLUT) -> Void
    let onImportLUT: () -> Void
    let onApplyAllLUT: (() -> Void)?
    let onReloadLUTs: (() -> Void)?

    @ViewState private var query = ""
    @ViewState private var category: FijiLUTFilterCategory = .all
    @FocusState private var isSearchFocused: Bool

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private var filteredTints: [ChannelTint] {
        guard !trimmedQuery.isEmpty else { return ChannelTint.presets }
        return ChannelTint.presets.filter { $0.name.lowercased().contains(trimmedQuery) }
    }

    private var scientificLUTs: [ChannelLUT] {
        [.grayscale, .invertedGray, .fire, .viridis, .cyanHot]
    }

    private var filteredScientificLUTs: [ChannelLUT] {
        guard !trimmedQuery.isEmpty else { return scientificLUTs }
        return scientificLUTs.filter {
            $0.shortLabel.lowercased().contains(trimmedQuery)
            || LUTSwatch.help(for: $0).lowercased().contains(trimmedQuery)
        }
    }

    private var filteredFijiLUTs: [FijiLUT] {
        let q = trimmedQuery
        return installedFijiLUTs.filter { item in
            (q.isEmpty || item.name.lowercased().contains(q)) && category.matches(item)
        }
    }

    private func applyFirstMatch() {
        guard !trimmedQuery.isEmpty else { return }
        if category != .all, let fiji = filteredFijiLUTs.first {
            onPickFijiLUT(fiji)
            return
        }
        if let t = filteredTints.first {
            onPickTint(t)
        } else if let s = filteredScientificLUTs.first {
            onPickLUT(s)
        } else if let fiji = filteredFijiLUTs.first {
            onPickFijiLUT(fiji)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Pinned header, active custom LUT banner & search bar (single vertical ScrollView below)
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Text(verbatim: channelTitle)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(Darkroom.text)
                        .lineLimit(1)
                    Spacer()
                    if let onApplyAllLUT {
                        Button("Apply LUT to All") { onApplyAllLUT() }
                            .buttonStyle(DarkroomButtonStyle(compact: true))
                            .help("Apply this channel's scientific/Fiji LUT across all channels")
                    }
                }

                // Active Custom .lut status bar + Reset to Tint
                if let customName = customLUTName, !customName.isEmpty {
                    let missing = (activeCustomLUT == nil)
                    HStack(spacing: 6) {
                        Image(systemName: missing ? "exclamationmark.triangle.fill" : "paintpalette.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(missing ? Darkroom.amber : Darkroom.secondary)
                        Text(verbatim: "Custom .lut: \(customName)")
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundStyle(Darkroom.text)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if missing {
                            Text("Missing")
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .foregroundStyle(Darkroom.amber)
                                .padding(.horizontal, 5).padding(.vertical, 1)
                                .background(Capsule().fill(Darkroom.amber.opacity(0.18)))
                        }
                        Spacer(minLength: 4)
                        Button("Reset to Tint") {
                            onPickTint(tint)
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
                    }
                    .padding(.horizontal, 8).padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl)
                            .fill(missing ? Darkroom.amber.opacity(0.10) : Darkroom.well)
                    )
                    .overlay {
                        if missing {
                            RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl)
                                .strokeBorder(Darkroom.amber.opacity(0.35), lineWidth: 0.75)
                        }
                    }
                }

                // Unified Search across Tints, Built-in Metal LUTs & Fiji .lut Library
                HStack(spacing: 5) {
                    Image(systemName: "magnifyingglass").font(.system(size: 10)).foregroundStyle(Darkroom.tertiary)
                    TextField("Search tints, scientific & Fiji LUTs…", text: $query)
                        .textFieldStyle(.plain)
                        .font(.system(size: 10.5))
                        .foregroundStyle(Darkroom.text)
                        .focused($isSearchFocused)
                        .onSubmit { applyFirstMatch() }
                        .onExitCommand { NSApp.keyWindow?.makeFirstResponder(nil) }
                        .accessibilityLabel("Search tints and lookup tables")
                    if !query.isEmpty {
                        Button { query = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(Darkroom.tertiary)
                                .frame(width: 20, height: 20)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear LUT search")
                    }
                }
                .padding(.horizontal, 7).padding(.vertical, 4.5)
                .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl).fill(Darkroom.well))
                .overlay(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl).strokeBorder(Darkroom.hairline, lineWidth: 0.5))
            }
            .padding(12)

            Divider().overlay(Darkroom.hairline)

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    let noMatchesAnywhere = !trimmedQuery.isEmpty && filteredTints.isEmpty && filteredScientificLUTs.isEmpty && filteredFijiLUTs.isEmpty
                    if noMatchesAnywhere {
                        HStack(spacing: 6) {
                            Text(verbatim: "No LUTs match “\(query)”")
                                .font(.system(size: 10.5))
                                .foregroundStyle(Darkroom.secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Spacer()
                            Button("Show All") {
                                query = ""
                                category = .all
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true))
                        }
                        .padding(8)
                        .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl).fill(Darkroom.card))
                    }

                    // Section A: 12 Fluorophore Tints (6x2 compact grid)
                    if !filteredTints.isEmpty {
                        VStack(alignment: .leading, spacing: 5) {
                            Text("Fluorophore tint")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(Darkroom.secondary)
                            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 6), spacing: 4) {
                                ForEach(filteredTints, id: \.self) { preset in
                                    let active = (customLUTName == nil && lut == .tint && tint == preset)
                                    Button {
                                        onPickTint(preset)
                                    } label: {
                                        VStack(spacing: 3) {
                                            Circle()
                                                .fill(preset.color)
                                                .frame(width: 16, height: 16)
                                                .overlay {
                                                    if active {
                                                        Circle().strokeBorder(Color.white, lineWidth: 1.75)
                                                    }
                                                }
                                            Text(preset.name)
                                                .font(.system(size: 10, weight: active ? .semibold : .regular))
                                                .foregroundStyle(active ? Darkroom.text : Darkroom.secondary)
                                                .lineLimit(1)
                                                .minimumScaleFactor(0.85)
                                        }
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 3)
                                        .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl).fill(active ? Color.white.opacity(0.12) : Color.clear))
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel(Text(verbatim: "\(preset.name) fluorophore tint"))
                                    .accessibilityValue(active ? "Selected" : "Not selected")
                                    .accessibilityAddTraits(active ? .isSelected : AccessibilityTraits())
                                }
                            }
                        }
                    }

                    // Section B: Built-in Scientific LUTs + Direct Import .lut...
                    if !filteredScientificLUTs.isEmpty || trimmedQuery.isEmpty {
                        if !filteredTints.isEmpty {
                            Divider().overlay(Darkroom.hairline)
                        }
                        VStack(alignment: .leading, spacing: 5) {
                            Text("Scientific LUTs (Metal GPU)")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(Darkroom.secondary)
                            LazyVGrid(columns: [GridItem(.flexible(), spacing: 5), GridItem(.flexible(), spacing: 5)], spacing: 5) {
                                ForEach(filteredScientificLUTs, id: \.self) { item in
                                    let active = (customLUTName == nil && lut == item)
                                    Button {
                                        onPickLUT(item)
                                    } label: {
                                        HStack(spacing: 6) {
                                            RoundedRectangle(cornerRadius: 2)
                                                .fill(LinearGradient(
                                                    colors: LUTGradientCache.colors(for: item, tint: tint.color, customLUT: nil),
                                                    startPoint: .leading, endPoint: .trailing
                                                ))
                                                .frame(width: 44, height: 8)
                                            Text(item.shortLabel)
                                                .font(.system(size: 10.5, weight: active ? .semibold : .regular))
                                                .foregroundStyle(active ? Color.black.opacity(0.88) : Darkroom.text)
                                                .lineLimit(1)
                                            Spacer(minLength: 0)
                                        }
                                        .padding(.horizontal, 6).padding(.vertical, 4)
                                        .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl).fill(active ? Color.white.opacity(0.88) : Color.white.opacity(0.06)))
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel(Text(verbatim: "\(item.shortLabel) scientific LUT"))
                                    .accessibilityValue(active ? "Selected" : "Not selected")
                                    .accessibilityAddTraits(active ? .isSelected : AccessibilityTraits())
                                    .help(LUTSwatch.help(for: item))
                                }

                                Button {
                                    onImportLUT()
                                } label: {
                                    HStack(spacing: 5) {
                                        Image(systemName: "plus.circle")
                                            .font(.system(size: 10.5))
                                            .foregroundStyle(WorkbenchPalette.emerald)
                                        Text("Import .lut…")
                                            .font(.system(size: 10.5, weight: .medium))
                                            .foregroundStyle(Darkroom.text)
                                        Spacer(minLength: 0)
                                    }
                                    .padding(.horizontal, 6).padding(.vertical, 4)
                                    .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl).fill(WorkbenchPalette.emerald.opacity(0.12)))
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Import Fiji lookup table file")
                                .help("Install any ImageJ/Fiji 768-byte or ASCII .lut file into Fieldglass")
                            }
                        }
                    }

                    // Section C: Searchable Fiji .lut Library with REAL 16-stop Gradient Bars
                    if !installedFijiLUTs.isEmpty {
                        Divider().overlay(Darkroom.hairline)
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 5) {
                                Text(verbatim: "Fiji .lut library (\(filteredFijiLUTs.count)/\(installedFijiLUTs.count))")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(Darkroom.secondary)
                                Spacer()
                                if let onReloadLUTs {
                                    Button { onReloadLUTs() } label: {
                                        Image(systemName: "arrow.clockwise")
                                            .font(.system(size: 10))
                                            .frame(width: 20, height: 20)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .foregroundStyle(Darkroom.tertiary)
                                    .accessibilityLabel("Rescan Fiji LUT library")
                                    .help("Rescan Fiji.app/luts and Fieldglass user LUT folder")
                                }
                            }

                            HStack(spacing: 4) {
                                ForEach(FijiLUTFilterCategory.allCases) { cat in
                                    Button(cat.rawValue) { category = cat }
                                        .buttonStyle(DarkroomButtonStyle(compact: true, active: category == cat))
                                }
                                Spacer(minLength: 0)
                            }

                            // Recent Fiji LUTs quick pills when search is empty (horizontally scrollable so names never clip)
                            let recents = query.isEmpty ? LUTGradientCache.recentFijiLUTNames().compactMap { name in
                                installedFijiLUTs.first(where: { $0.name == name })
                            } : []
                            if !recents.isEmpty {
                                HStack(spacing: 4) {
                                    Text("Recent").font(.system(size: 10)).foregroundStyle(Darkroom.tertiary)
                                    ScrollView(.horizontal, showsIndicators: false) {
                                        HStack(spacing: 4) {
                                            ForEach(recents) { rlut in
                                                Button {
                                                    onPickFijiLUT(rlut)
                                                } label: {
                                                    HStack(spacing: 4) {
                                                        RoundedRectangle(cornerRadius: 1.5)
                                                            .fill(LinearGradient(
                                                                colors: LUTGradientCache.colors(for: .tint, tint: tint.color, customLUT: rlut),
                                                                startPoint: .leading, endPoint: .trailing
                                                            ))
                                                            .frame(width: 18, height: 6)
                                                        Text(verbatim: rlut.name)
                                                            .font(.system(size: 10, weight: .medium))
                                                            .foregroundStyle(Darkroom.text)
                                                            .lineLimit(1)
                                                    }
                                                    .padding(.horizontal, 6).padding(.vertical, 2.5)
                                                    .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusBadge).fill(Color.white.opacity(0.07)))
                                                    .contentShape(Rectangle())
                                                }
                                                .buttonStyle(.plain)
                                                .accessibilityLabel(Text(verbatim: "Recent Fiji LUT \(rlut.name)"))
                                            }
                                        }
                                    }
                                }
                            }

                            // Inline LUT list inside the single vertical ScrollView (no nested vertical ScrollView)
                            if filteredFijiLUTs.isEmpty {
                                HStack(spacing: 6) {
                                    Text(verbatim: trimmedQuery.isEmpty ? "No Fiji LUTs in \(category.rawValue)" : "No Fiji LUTs match “\(query)”")
                                        .font(.system(size: 10))
                                        .foregroundStyle(Darkroom.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                    Spacer()
                                    Button("Show All") {
                                        query = ""
                                        category = .all
                                    }
                                    .buttonStyle(DarkroomButtonStyle(compact: true))
                                }
                                .padding(.horizontal, 8).padding(.vertical, 10)
                                .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl).fill(Darkroom.card))
                            } else {
                                LazyVStack(spacing: 2) {
                                    ForEach(filteredFijiLUTs) { item in
                                        let active = (customLUTName == item.name)
                                        Button {
                                            onPickFijiLUT(item)
                                        } label: {
                                            HStack(spacing: 8) {
                                                RoundedRectangle(cornerRadius: 2)
                                                    .fill(LinearGradient(
                                                        colors: LUTGradientCache.colors(for: .tint, tint: tint.color, customLUT: item),
                                                        startPoint: .leading, endPoint: .trailing
                                                    ))
                                                    .frame(width: 68, height: 9)
                                                Text(verbatim: item.name)
                                                    .font(.system(size: 10.5, weight: active ? .semibold : .regular))
                                                    .foregroundStyle(active ? Color.black.opacity(0.88) : Darkroom.text)
                                                    .lineLimit(1)
                                                    .truncationMode(.tail)
                                                Spacer(minLength: 4)
                                                if active {
                                                    Image(systemName: "checkmark")
                                                        .font(.system(size: 10, weight: .bold))
                                                        .foregroundStyle(Color.black.opacity(0.85))
                                                }
                                            }
                                            .padding(.horizontal, 6).padding(.vertical, 4)
                                            .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl).fill(active ? Color.white.opacity(0.88) : Color.clear))
                                            .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)
                                        .accessibilityLabel(Text(verbatim: "\(item.name) Fiji LUT"))
                                        .accessibilityValue(active ? "Selected" : "Not selected")
                                        .accessibilityAddTraits(active ? .isSelected : AccessibilityTraits())
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(12)
            }
        }
        .frame(width: 320)
        .frame(maxHeight: 520)
        .background(Darkroom.sidebar)
        .preferredColorScheme(.dark)
        .onAppear {
            isSearchFocused = true
        }
    }
}
