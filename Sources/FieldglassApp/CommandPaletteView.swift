import AppKit
import SwiftUI
import FieldglassCore

// MARK: - Fuzzy Command Palette (`⇧⌘P`)
//
// Raycast / Linear-caliber Optical Graphite floating command palette indexing:
//   1. ~55+ Core Actions & Workbench Windows
//   2. All Folder Images (`model.folderTIFFs`) — `Return` opens, `⌥Return` opens in 2-Up Compare
//   3. Loaded Channels — type wavelength or marker name ("488", "DAPI", "561") to Solo / Toggle
//   4. Managed ROIs — jump & zoom directly to any ROI by name

struct CommandPaletteOverlay: View {
    let model: AppModel

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.opacity(0.44)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture {
                    dismissPalette()
                }

            CommandPaletteView(model: model, onDismiss: dismissPalette)
                .padding(.top, 74)
                .padding(.horizontal, 20)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func dismissPalette() {
        model.showCommandPalette = false
        if let canvas = model.canvas {
            model.window?.makeFirstResponder(canvas)
        }
    }
}

struct CommandPaletteView: View {
    let model: AppModel
    let onDismiss: () -> Void

    @ViewState private var query: String = ""
    @ViewState private var selectedIndex: Int = 0
    @ViewState private var hoveredID: String? = nil
    @ViewState private var keyMonitor: Any? = nil
    @FocusState private var isSearchFocused: Bool

    private enum Category: String {
        case action = "Action"
        case analysis = "Analysis"
        case display = "Display"
        case export = "Export"
        case window = "Window"
        case file = "File"
        case channel = "Channel / LUT"
        case roi = "ROI"

        var tint: Color {
            switch self {
            case .action: return Color(red: 0.56, green: 0.74, blue: 0.88)
            case .analysis: return Color(red: 0.46, green: 0.78, blue: 0.68)
            case .display: return Color(red: 0.84, green: 0.74, blue: 0.50)
            case .export: return Color(red: 0.84, green: 0.62, blue: 0.54)
            case .window: return Color(red: 0.68, green: 0.62, blue: 0.86)
            case .file: return Color(red: 0.82, green: 0.70, blue: 0.46)
            case .channel: return WorkbenchPalette.emerald.opacity(0.90)
            case .roi: return Color(red: 0.48, green: 0.76, blue: 0.82)
            }
        }
    }

    private struct PaletteItem: Identifiable {
        let id: String
        let title: String
        let subtitle: String?
        let category: Category
        let systemImage: String
        let iconTint: Color
        let shortcut: String?
        let keywords: String
        let priority: Int
        let supportsOptionTwoUp: Bool
        let run: @MainActor (_ optionHeld: Bool) -> Void
    }

    private var allItems: [PaletteItem] {
        buildIndex()
    }

    private var filteredItems: [PaletteItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let items = allItems
        if trimmed.isEmpty {
            return items.sorted {
                if $0.priority != $1.priority { return $0.priority > $1.priority }
                return $0.title.localizedStandardCompare($1.title) == .orderedAscending
            }
        }
        let tokens = trimmed
            .lowercased()
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
        guard !tokens.isEmpty else { return items }

        var scored: [(item: PaletteItem, score: Double)] = []
        scored.reserveCapacity(items.count)
        for item in items {
            if let s = fuzzyScore(item: item, tokens: tokens) {
                scored.append((item, s))
            }
        }
        scored.sort {
            if abs($0.score - $1.score) > 0.001 { return $0.score > $1.score }
            if $0.item.priority != $1.item.priority { return $0.item.priority > $1.item.priority }
            return $0.item.title.localizedStandardCompare($1.item.title) == .orderedAscending
        }
        return scored.map(\.item)
    }

    var body: some View {
        let results = filteredItems
        let safeSelectedIdx = results.isEmpty ? 0 : min(max(0, selectedIndex), results.count - 1)
        let selectedItem = results.indices.contains(safeSelectedIdx) ? results[safeSelectedIdx] : nil

        VStack(spacing: 0) {
            searchHeader
            Rectangle().fill(Darkroom.hairline).frame(height: 1)
            resultsList(results: results, safeSelectedIdx: safeSelectedIdx)
            Rectangle().fill(Darkroom.hairline).frame(height: 1)
            footerBar(resultCount: results.count, selectedItem: selectedItem)
        }
        .frame(width: 540)
        .frame(maxHeight: 420)
        .canvasHUDShell(cornerRadius: 12)
        .onAppear {
            selectedIndex = 0
            isSearchFocused = true
            Task { @MainActor in
                isSearchFocused = true
            }
            installKeyMonitor()
        }
        .onDisappear {
            removeKeyMonitor()
        }
        .onChange(of: query) { _, _ in
            selectedIndex = 0
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { note in
            if let resigned = note.object as? NSWindow,
               let hostWin = model.window,
               resigned === hostWin,
               model.showCommandPalette {
                model.showCommandPalette = false
            }
        }
    }

    // MARK: - Search Header

    private var searchHeader: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(Darkroom.secondary)

            TextField("Search actions, windows, files, channels, or ROIs…", text: $query)
                .textFieldStyle(.plain)
                .font(.system(size: 13.5, weight: .regular))
                .foregroundStyle(Darkroom.text)
                .focused($isSearchFocused)

            if !query.isEmpty {
                Button {
                    query = ""
                    selectedIndex = 0
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(Darkroom.tertiary)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Clear query")
            }

            Text("ESC")
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(Darkroom.tertiary)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: 4).fill(Color.white.opacity(0.06)))
                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Darkroom.hairline))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background(Darkroom.well.opacity(0.65))
    }

    // MARK: - Scrollable Results

    private func resultsList(results: [PaletteItem], safeSelectedIdx: Int) -> some View {
        Group {
            if results.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 20, weight: .light))
                        .foregroundStyle(Darkroom.tertiary)
                    Text(verbatim: "No matches for “\(query)”")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Darkroom.secondary)
                    Text("Try a command name, window, wavelength (e.g. 488), filename, or ROI")
                        .font(.system(size: 11))
                        .foregroundStyle(Darkroom.tertiary)
                }
                .frame(maxWidth: .infinity)
                .frame(height: 150)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(Array(results.enumerated()), id: \.element.id) { idx, item in
                                resultRow(item: item, index: idx, isSelected: idx == safeSelectedIdx)
                                    .id(item.id)
                            }
                        }
                        .padding(.vertical, 6)
                        .padding(.horizontal, 6)
                    }
                    .frame(maxHeight: 332)
                    .onChange(of: safeSelectedIdx) { _, nextIdx in
                        if results.indices.contains(nextIdx) {
                            proxy.scrollTo(results[nextIdx].id, anchor: .center)
                        }
                    }
                }
            }
        }
    }

    private func resultRow(item: PaletteItem, index: Int, isSelected: Bool) -> some View {
        let isHovered = hoveredID == item.id
        let rowFill: Color = isSelected
            ? Color.white.opacity(0.12)
            : (isHovered ? Color.white.opacity(0.06) : Color.clear)

        return Button {
            let optHeld = NSEvent.modifierFlags.contains(.option)
            execute(item, optionHeld: optHeld)
        } label: {
            HStack(spacing: 0) {
                RoundedRectangle(cornerRadius: 1)
                    .fill(Color.white.opacity(isSelected ? 0.92 : 0.0))
                    .frame(width: 2, height: 22)
                    .padding(.trailing, 8)

                Image(systemName: item.systemImage)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(item.iconTint)
                    .frame(width: 18)
                    .padding(.trailing, 8)

                let truncation: Text.TruncationMode = (item.category == .file) ? .middle : .tail
                VStack(alignment: .leading, spacing: 1.5) {
                    Text(verbatim: item.title)
                        .font(.system(size: 12.5, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? Color.white.opacity(0.96) : Darkroom.text)
                        .lineLimit(1)
                        .truncationMode(truncation)
                    if let subtitle = item.subtitle, !subtitle.isEmpty {
                        Text(verbatim: subtitle)
                            .font(.system(size: 10.5))
                            .foregroundStyle(Darkroom.tertiary)
                            .lineLimit(1)
                            .truncationMode(truncation)
                    }
                }

                Spacer(minLength: 8)

                Text(verbatim: item.category.rawValue)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(item.category.tint.opacity(0.92))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(item.category.tint.opacity(0.12)))
                    .padding(.trailing, item.shortcut != nil ? 8 : 0)

                if let shortcut = item.shortcut, !shortcut.isEmpty {
                    Text(verbatim: shortcut)
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Darkroom.tertiary)
                        .fixedSize()
                }
            }
            .padding(.leading, 4)
            .padding(.trailing, 10)
            .padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 7).fill(rowFill))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { inside in
            if inside {
                hoveredID = item.id
            } else if hoveredID == item.id {
                hoveredID = nil
            }
        }
    }

    // MARK: - Footer Hints

    private func footerBar(resultCount: Int, selectedItem: PaletteItem?) -> some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Text("↑↓ Navigate")
                Text("·")
                Text("↩ Execute")
                if selectedItem?.supportsOptionTwoUp == true {
                    Text("·")
                    Text("⌥↩ 2-Up Compare")
                        .foregroundStyle(Darkroom.amber)
                }
            }
            .font(.system(size: 10.5, design: .monospaced))
            .foregroundStyle(Darkroom.tertiary)

            Spacer()

            Text(verbatim: "\(resultCount) \(resultCount == 1 ? "item" : "items")")
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(Darkroom.tertiary)
        }
        .padding(.horizontal, 12)
        .frame(height: 28)
        .background(Darkroom.well.opacity(0.45))
    }

    // MARK: - Scoped Keyboard Monitor (`↑` / `↓` / `Return` / `⌥Return` / `Esc`)

    private func installKeyMonitor() {
        removeKeyMonitor()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let keyCode = event.keyCode
            let optHeld = event.modifierFlags.contains(.option)
            let consumed: Bool = MainActor.assumeIsolated {
                guard self.model.showCommandPalette,
                      let hostWin = self.model.window,
                      NSApp.keyWindow === hostWin else { return false }
                let results = self.filteredItems
                switch keyCode {
                case 53: // Esc
                    self.onDismiss()
                    return true
                case 126: // Up arrow
                    if !results.isEmpty {
                        let count = results.count
                        let cur = min(max(0, self.selectedIndex), count - 1)
                        self.selectedIndex = (cur - 1 + count) % count
                    }
                    return true
                case 125: // Down arrow
                    if !results.isEmpty {
                        let count = results.count
                        let cur = min(max(0, self.selectedIndex), count - 1)
                        self.selectedIndex = (cur + 1) % count
                    }
                    return true
                case 36, 76: // Return / Enter
                    if !results.isEmpty {
                        let idx = min(max(0, self.selectedIndex), results.count - 1)
                        self.execute(results[idx], optionHeld: optHeld)
                    } else {
                        self.onDismiss()
                    }
                    return true
                default:
                    return false
                }
            }
            return consumed ? nil : event
        }
    }

    private func removeKeyMonitor() {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
    }

    private func execute(_ item: PaletteItem, optionHeld: Bool) {
        onDismiss()
        item.run(optionHeld)
    }

    // MARK: - Fuzzy Scorer

    private func fuzzyScore(item: PaletteItem, tokens: [String]) -> Double? {
        let titleLower = item.title.lowercased()
        let subtitleLower = (item.subtitle ?? "").lowercased()
        let catLower = item.category.rawValue.lowercased()
        let kwLower = item.keywords.lowercased()
        let combined = "\(titleLower) \(subtitleLower) \(catLower) \(kwLower)"

        var totalScore = 0.0
        for tok in tokens {
            if let titleScore = tokenScore(needle: tok, haystack: titleLower, isPrimaryField: true) {
                totalScore += titleScore
            } else if let subScore = tokenScore(needle: tok, haystack: combined, isPrimaryField: false) {
                totalScore += subScore
            } else {
                return nil
            }
        }
        // Slight preference for concise titles and higher-priority commands on ties
        totalScore += Double(item.priority) * 0.25 - Double(item.title.count) * 0.15
        return totalScore
    }

    private func tokenScore(needle: String, haystack: String, isPrimaryField: Bool) -> Double? {
        let nChars = Array(needle)
        let hChars = Array(haystack)
        guard !nChars.isEmpty, nChars.count <= hChars.count else { return nil }

        let fieldMultiplier = isPrimaryField ? 1.0 : 0.62

        if haystack.hasPrefix(needle) {
            return (220.0 + Double(nChars.count) * 14.0) * fieldMultiplier
        }
        if let range = haystack.range(of: needle) {
            let offset = haystack.distance(from: haystack.startIndex, to: range.lowerBound)
            let boundaryBonus: Double = (offset == 0 || isWordSeparator(hChars[offset - 1])) ? 48.0 : 0.0
            return (150.0 + boundaryBonus + Double(nChars.count) * 10.0 - Double(offset) * 0.6) * fieldMultiplier
        }

        // Subsequence fuzzy match with word-boundary & consecutive-run bonuses
        var ni = 0
        var score = 0.0
        var prevMatchIdx = -2
        var firstMatchIdx = -1

        for hi in 0..<hChars.count {
            if hChars[hi] == nChars[ni] {
                if firstMatchIdx < 0 { firstMatchIdx = hi }
                score += 14.0
                if hi == prevMatchIdx + 1 {
                    score += 18.0
                }
                if hi == 0 || isWordSeparator(hChars[hi - 1]) {
                    score += 32.0
                }
                prevMatchIdx = hi
                ni += 1
                if ni == nChars.count { break }
            }
        }
        guard ni == nChars.count else { return nil }
        score -= Double(max(0, firstMatchIdx)) * 0.45
        return max(1.0, score * fieldMultiplier)
    }

    private func isWordSeparator(_ ch: Character) -> Bool {
        ch == " " || ch == "-" || ch == "_" || ch == "/" || ch == "." || ch == "(" || ch == "·"
    }

    // MARK: - Dynamic Index (Actions, Windows, Folder Files, Channels, ROIs)

    private func buildIndex() -> [PaletteItem] {
        var list: [PaletteItem] = []
        let m = model
        let hasBundle = m.bundle != nil
        let isLabelMask = m.bundle?.isLabelMask == true
        let isRGB = m.bundle?.isStandardRGB == true
        let hasZ = m.bundle?.stackDimensions?.hasZ == true
        let hasT = m.bundle?.stackDimensions?.hasT == true

        func addAction(
            _ id: String,
            _ title: String,
            subtitle: String? = nil,
            category: Category = .action,
            icon: String,
            shortcut: String? = nil,
            keywords: String = "",
            priority: Int = 50,
            run: @escaping @MainActor () -> Void
        ) {
            list.append(PaletteItem(
                id: id,
                title: title,
                subtitle: subtitle,
                category: category,
                systemImage: icon,
                iconTint: category.tint,
                shortcut: shortcut,
                keywords: keywords,
                priority: priority,
                supportsOptionTwoUp: false,
                run: { _ in run() }
            ))
        }

        // 1. Core Files, Navigation & First-Look Workbench Actions
        addAction("open-files", "Open Files…", subtitle: "TIFF, OME-TIFF, .ims, OME-Zarr, .fgspatial, .fgproject", icon: "folder.badge.plus", shortcut: "⌘O", keywords: "open load browse image stack", priority: 95) {
            m.presentOpenPanel()
        }
        addAction("open-project", "Open Project…", subtitle: "Restore .fgproject workspace, ROIs & masks", icon: "shippingbox", shortcut: "⌃⌘O", keywords: "project restore session", priority: 60) {
            m.presentOpenProjectPanel()
        }
        addAction("open-sample", "Open Sample Dataset", subtitle: "Built-in 4-channel 16-bit fluorescence sample", icon: "photo.stack", keywords: "demo sample test image", priority: 40) {
            m.openSampleDataset()
        }
        addAction("folder-lightbox", "Folder Lightbox / Contact Sheet", subtitle: m.folderTIFFs.isEmpty ? "Browse & triage folder FOVs" : "\(m.folderTIFFs.count) images in folder", category: .window, icon: "square.grid.3x3", shortcut: "⇧G", keywords: "lightbox contact sheet gallery triage stars pick reject folder", priority: 92) {
            m.openFolderLightbox()
        }
        addAction("figure-composer", "Multi-FOV Publication Figure Composer…", subtitle: "Multi-panel figure board with synchronized scale bars, labels & 300 DPI PNG/PDF", category: .export, icon: "rectangle.3.group", keywords: "figure composer multi-fov panel board publication grid scale bar a b c d export", priority: 90) {
            m.openFigureComposer()
        }

        if hasBundle {
            // 2-Up Folder Compare Actions
            if m.folderTIFFs.count > 1 {
                addAction("two-up-compare", "2-Up Folder Compare (Next FOV)", subtitle: "Side-by-side compare with shared 60 fps B/W/γ lock", icon: "rectangle.split.2x1", shortcut: m.isSideBySideCompareActive ? "⌘]" : nil, keywords: "2-up side by side compare control treated folder locked contrast", priority: 90) {
                    m.stepComparePartnerInFolder(by: 1)
                }
            }
            addAction("compare-partner", "Compare Partner Image…", subtitle: "Load any second image for Wipe, Residual, or 2-Up Compare", icon: "square.on.square.intersection.dashed", shortcut: "⌃⌘D", keywords: "compare partner second image registration", priority: 75) {
                m.presentComparePartnerPanel()
            }
            if m.isSideBySideCompareActive {
                addAction("two-up-prev", "2-Up Compare: Previous Partner FOV", subtitle: "Cycle right pane backward in folder", icon: "chevron.left.square", shortcut: "⌘[", keywords: "2-up partner previous step", priority: 86) {
                    m.stepComparePartnerInFolder(by: -1)
                }
                addAction("two-up-swap", "Swap 2-Up Primary & Partner", subtitle: "Swap Left (Primary) and Right (Partner) panes", icon: "arrow.left.arrow.right", keywords: "swap flip left right 2-up compare", priority: 85) {
                    m.swapTwoUpPrimaryAndPartner()
                }
                addAction("two-up-lock", m.syncPartnerContrastWithPrimary ? "Unlock 2-Up Shared B/W/γ Contrast" : "Lock 2-Up Shared B/W/γ Contrast", subtitle: "Toggle 60 fps shared contrast between Left & Right panes", icon: m.syncPartnerContrastWithPrimary ? "lock.open" : "lock", keywords: "2-up lock sync contrast gamma brightness", priority: 84) {
                    m.syncPartnerContrastWithPrimary.toggle()
                    m.flashStatus(m.syncPartnerContrastWithPrimary ? "2-Up Contrast Locked to Primary" : "2-Up Contrast Independent")
                }
                addAction("two-up-close", "Close 2-Up Compare", subtitle: "Return to single-image view", icon: "xmark.rectangle", keywords: "close exit stop 2-up side by side compare", priority: 83) {
                    m.closeFolderTwoUpCompare()
                }
            }

            // Workbench Windows
            addAction("win-batch-qc", "Batch QC & Condition Stats", subtitle: "Multi-FOV intensity, SNR, vignetting & condition breakdown", category: .window, icon: "chart.bar.doc.horizontal", keywords: "batch qc condition stats folder comparison", priority: 88) {
                m.openBatchQCInAnalysisStudio()
            }
            addAction("win-roi-manager", "ROI Manager", subtitle: "\(m.managedROIs.count) ROIs · Multi-channel Measure, CTCF & RoiSet.zip", category: .window, icon: "selection.pin.in.out", shortcut: "⇧⌘R", keywords: "roi manager measure ctcf background counter", priority: 89) {
                m.openROIManager()
            }
            addAction("win-mask-manager", "Mask Manager", subtitle: "\(m.maskLayers.count) mask layers · Object stats & Cellpose", category: .window, icon: "square.on.square.dashed", shortcut: "⇧⌘M", keywords: "mask manager cellpose segmentation objects stats", priority: 87) {
                m.openMaskManager()
            }
            addAction("mask-scatter-gate", "Cell Scatter & Quadrant Gating", subtitle: "2D FACS-style cell scatter plot, quadrant gating & live canvas highlighting", category: .analysis, icon: "chart.dots.scatter", keywords: "cell scatter plot facs quadrant gate gating flow cytometry mask intensity area analysis", priority: 89) {
                m.openMaskScatterGate()
            }
            addAction(
                "mask-compare-segmentations",
                "Compare Segmentation Masks",
                subtitle: m.maskLayers.count >= 2
                    ? "Compare \(m.maskLayers.count) mask layers for splits, merges, IoU & spot stability"
                    : "Open Mask Manager to load or segment a second mask layer for comparison",
                category: .analysis,
                icon: "square.on.square.intersection.dashed",
                keywords: "compare segmentation masks sensitivity iou dice split merge mask manager",
                priority: 86
            ) {
                m.openMaskCompare()
            }
            addAction(
                "mask-predict-phenotypes",
                "Predict Cell Phenotypes (Random Forest)",
                subtitle: m.canRunCellPhenotypePrediction
                    ? "Train & predict remaining cells on active mask layer"
                    : m.cellPhenotypeTrainingHint,
                category: .analysis,
                icon: "cpu",
                keywords: "predict cell phenotypes random forest classify classifier active learning mask manager",
                priority: 85
            ) {
                m.openMaskManager()
                if m.canRunCellPhenotypePrediction && !m.isRunningPhenotypePrediction {
                    m.predictCellPhenotypes()
                } else {
                    m.flashStatus(m.cellPhenotypeTrainingHint)
                }
            }
            let activeBorderCount: Int = {
                guard let layer = m.activeMaskLayer,
                      let stats = m.lastMaskStats,
                      stats.layerName == layer.name else { return 0 }
                return stats.objects.reduce(0) { acc, obj in
                    acc + ((obj.touchesBorder && !layer.excludedCellIDs.contains(obj.id)) ? 1 : 0)
                }
            }()
            addAction(
                "mask-exclude-border-cells",
                "Exclude Border Cells",
                subtitle: activeBorderCount > 0
                    ? "Exclude \(Fmt.grouped(activeBorderCount)) edge-touching cell\(activeBorderCount == 1 ? "" : "s") from active mask (⌘Z to undo)"
                    : "Open Mask Manager to exclude edge-touching cells from the active mask",
                category: .analysis,
                icon: "square.dashed",
                keywords: "exclude border edge cells touch margin filter hide mask manager",
                priority: 84
            ) {
                m.openMaskManager()
                if let layer = m.activeMaskLayer,
                   let stats = m.lastMaskStats,
                   stats.layerName == layer.name {
                    let borderIDs = Set(
                        stats.objects
                            .filter { $0.touchesBorder && !layer.excludedCellIDs.contains($0.id) }
                            .map(\.id)
                    )
                    if !borderIDs.isEmpty {
                        m.excludeMaskCells(borderIDs, label: "Border")
                    } else {
                        m.flashStatus("0 edge-touching cells on “\(layer.name)”")
                    }
                } else if m.activeMaskLayer != nil {
                    m.extractActiveMaskStats()
                    m.flashStatus("Computing mask edge cells — use Actions → Exclude edge cells once ready")
                }
            }
            if !isLabelMask {
                addAction("win-spots", "Spots & PSF Manager", subtitle: "Layers, RS-FISH, DoG + Radial Symmetry & PSF table", category: .window, icon: "dot.scope", shortcut: "⇧⌘O", keywords: "spots spotiflow psf fwhm rs-fish puncta", priority: 85) {
                    m.openSpotManager()
                }
                addAction("win-spots-psf", "Spot PSF & Overlap Inspector", subtitle: "8× PSF loupe, FWHM size & cross-channel colocalization", category: .window, icon: "scope", shortcut: "⌥⌘O", keywords: "psf overlap loupe fwhm colocalization spots", priority: 68) {
                    m.openSpotiflowInvestigator()
                }
                addAction("win-analysis", "Analysis Studio", subtitle: "Live GPU Threshold, Particles, Colocalization & Batch QC", category: .window, icon: "waveform.path.ecg.rectangle", shortcut: "⇧⌘T", keywords: "analysis studio threshold particles colocalization manders pearson", priority: 86) {
                    m.openAnalysisStudio()
                }
                addAction("win-compartments", "Spatial Compartments", subtitle: "Multi-layer mask/spot compartment breakdown", category: .window, icon: "circle.hexagongrid", shortcut: "⌥⌘K", keywords: "compartments nuclei cytoplasm enrichment", priority: 62) {
                    m.openSpatialCompartments()
                }
            }
            if m.canOpenZOrtho {
                addAction("win-zortho", "3D Orthogonal Z-View", subtitle: "Pixel-aligned XY / XZ / YZ & Line-Z cross-sections", category: .window, icon: "cube", shortcut: "⌥⌘Z", keywords: "3d z ortho xz yz orthogonal cross section", priority: 82) {
                    m.openZOrthoForSelectedCell()
                }
            }
            if hasT {
                addAction("win-kymograph", "Kymograph (Line × T)", subtitle: m.ruler != nil ? "Space-time plot along active Ruler line" : "Draw a Ruler line (R) first", category: .window, icon: "chart.xyaxis.line", keywords: "kymograph space time ruler line timelapse", priority: 80) {
                    m.openKymographForRuler()
                }
            }
            addAction("win-export", "Export Studio", subtitle: "Publication figures, crops, 16-bit TIFF & CSV/TSV tables", category: .export, icon: "square.and.arrow.up", shortcut: "⌘E", keywords: "export figure png tiff csv publication scale bar", priority: 88) {
                m.presentExportPanel()
            }
            addAction("export-html-lab-report", "Export Self-Contained Lab Report (.html)…", subtitle: "Open Export Studio › Measurements to generate an interactive HTML lab report", category: .export, icon: "doc.text.image", keywords: "export html lab report web summary notebook measurements shareable self-contained", priority: 87) {
                m.presentExportPanel(mode: .dataStats)
            }
            addAction("quick-export-png", "Quick Export Composite PNG…", subtitle: "1-step composite or split-grid PNG save", category: .export, icon: "photo.badge.arrow.down", shortcut: "⇧⌘E", keywords: "quick export png save image", priority: 64) {
                m.presentQuickExportPNGPanel()
            }
            if m.hasSpatialCompanionContext || m.bundle?.stitchOverlay != nil {
                addAction("win-spatial", "Spatial / Registration Workbench", subtitle: "BigWarp landmarks, bUnwarpJ warp, dual masks & transcripts", category: .window, icon: "point.3.filled.connected.trianglepath.dotted", shortcut: "⌥⌘X", keywords: "spatial registration bigwarp landmarks transcripts alignment", priority: 76) {
                    m.openSpatialWorkbench()
                }
            }
            addAction("set-calibration", "Set Scale / Calibration…", subtitle: "Override XY µm/px & Z-step or calibrate from Ruler", icon: "ruler", shortcut: "⇧⌘K", keywords: "scale calibration micron pixel size um/px", priority: 78) {
                m.openCalibrationPopover()
            }

            // First-Look Analysis & Counting Actions
            if hasZ {
                addAction("best-focus-z", "Jump to Best-Focus Z-Slice", subtitle: m.isComputingFocusCurve ? "Computing Tenengrad focus curve…" : "Find sharpest focal plane via Tenengrad sharpness", icon: "viewfinder.circle", keywords: "best focus z slice sharpest autofocus tenengrad plane", priority: 86) {
                    m.computeFocusCurveAndJumpToBestZ(jumpToBest: true)
                }
            }
            addAction("toggle-cell-counter", m.isCellCounterMode ? "Exit Multi-Class Cell Counter Mode" : "Start Multi-Class Cell Counter Mode", subtitle: "Press 1–8 to switch class · click canvas to count · ⌫ undoes", icon: "plus.circle.dashed", keywords: "cell counter count manual click classes positive negative mitotic", priority: 85) {
                m.setCellCounterMode(!m.isCellCounterMode)
            }
            if let selID = m.selectedROIID,
               let selROI = m.managedROIs.first(where: { $0.id == selID }),
               (selROI.isBackground || (selROI.type.isClosedArea && !selROI.isCellCounter)) {
                addAction("toggle-bg-roi", selROI.isBackground ? "Unmark Background ROI (\(selROI.name))" : "Set Selected ROI as Background (CTCF)", subtitle: "Computes background-subtracted mean & CTCF for all ROIs and masks", icon: "circle.dashed", keywords: "background roi ctcf subtract fluorescence intensity", priority: 84) {
                    m.toggleROIBackground(selID)
                }
            } else {
                addAction("toggle-bg-roi-hint", "Toggle Background ROI (CTCF)", subtitle: "Select a closed-area ROI first to mark it as Background for CTCF", icon: "circle.dashed", keywords: "background roi ctcf subtract", priority: 44) {
                    m.flashStatus("Select a closed-area ROI first, then mark it as Background for live CTCF")
                }
            }
            addAction("measure-rois", "Measure All ROIs", subtitle: "Compute multi-channel intensities, areas & CTCF", icon: "tablecells", shortcut: "⌥⌘M", keywords: "measure roi intensity mean area intden ctcf", priority: 70) {
                m.measureManagedROIs()
                m.openROIManager()
            }
            addAction("promote-to-roi", "Promote Active Selection to ROI", subtitle: "Convert Crop Box or Ruler line into a managed ROI", icon: "plus.square.on.square", shortcut: "T", keywords: "promote crop ruler add roi", priority: 58) {
                m.addCurrentSelectionToROIManager()
            }

            // Display, Contrast & Overlays
            if m.canSplitGrid {
                addAction("split-grid", m.splitGrid ? "Exit Split Channel Grid" : "Split Channel Grid", subtitle: "Synchronized multi-channel grid view", icon: "square.grid.2x2", shortcut: "G", keywords: "split grid tiles channels view", priority: 77) {
                    m.toggleSplitGrid()
                }
            }
            if !isLabelMask && !isRGB {
                addAction("lock-contrast", m.isContrastLocked ? "Unlock Contrast Across FOVs" : "Lock Contrast Across FOVs", subtitle: "Carry exact B/W/γ display recipe when opening other FOVs", icon: m.isContrastLocked ? "lock.open" : "lock", shortcut: "⌘K", keywords: "lock contrast recipe fov display", priority: 76) {
                    m.toggleContrastLock()
                }
                addAction("smart-auto", "Smart Brightness (All Channels)", subtitle: "Background-suppressed fluorescence stretch", icon: "sun.max", shortcut: "⇧A", keywords: "smart auto contrast brightness stretch", priority: 79) {
                    m.smartBrightnessAll()
                }
                addAction("auto-1-99", "Auto 1–99% Contrast (All Channels)", subtitle: "Percentile contrast stretch", icon: "slider.horizontal.3", shortcut: "A", keywords: "auto contrast percentile 1 99", priority: 74) {
                    m.autoWindowAll()
                }
                addAction("log-gamma", "Toggle Log γ 0.45", subtitle: "Compress dynamic range for dim + bright structures", category: .display, icon: "function", shortcut: "L", keywords: "gamma log 0.45 dynamic range", priority: 63) {
                    m.toggleLogGamma()
                }
                addAction("enhance-despeckle", "Toggle Hot-Pixel Despeckle Preview", subtitle: m.enhanceConfig.despeckle3x3 ? "Currently ON · 3×3 median non-destructive display preview" : "Currently OFF · 3×3 median removes isolated hot pixels (display only)", category: .display, icon: "circle.grid.cross", keywords: "enhance despeckle median 3x3 hot pixel salt pepper noise filter display preview", priority: 84) {
                    let enabling = !m.enhanceConfig.despeckle3x3
                    m.updateEnhanceConfig { $0.despeckle3x3.toggle() }
                    m.flashStatus(enabling ? "Hot-Pixel Despeckle preview on (display only)" : "Hot-Pixel Despeckle preview off")
                }
                addAction("enhance-haze", "Toggle Background Haze Subtract Preview", subtitle: m.enhanceConfig.subtractHaze ? "Currently ON (r=\(Int(m.enhanceConfig.clampedHazeRadiusPx.rounded())) px) · Non-destructive display preview" : "Currently OFF · Smooth Gaussian background subtraction (display only)", category: .display, icon: "sun.haze", keywords: "enhance haze background subtract rolling ball flatfield illumination display preview", priority: 84) {
                    let enabling = !m.enhanceConfig.subtractHaze
                    m.updateEnhanceConfig { $0.subtractHaze.toggle() }
                    m.flashStatus(enabling ? "Background Haze Subtract preview on (display only)" : "Background Haze Subtract preview off")
                }
                addAction("enhance-clarity", "Toggle Unsharp Mask Clarity Preview", subtitle: m.enhanceConfig.unsharpClarity ? String(format: "Currently ON (%.2f, r=%.1f px) · Non-destructive display preview", m.enhanceConfig.clampedUnsharpAmount, m.enhanceConfig.clampedUnsharpRadiusPx) : "Currently OFF · Sharpen filaments & puncta (display only)", category: .display, icon: "camera.filters", keywords: "enhance unsharp mask clarity sharpen filaments puncta display preview", priority: 81) {
                    let enabling = !m.enhanceConfig.unsharpClarity
                    m.updateEnhanceConfig { $0.unsharpClarity.toggle() }
                    m.flashStatus(enabling ? "Unsharp Clarity preview on (display only)" : "Unsharp Clarity preview off")
                }
                if m.enhanceConfig.isActive {
                    addAction("enhance-before-after", m.enhanceBeforeAfterHold ? "Show Enhanced Display Preview" : "Compare Original (Before/After Enhance)", subtitle: "Instant 60 fps toggle between unmodified pixels and \(m.enhanceConfig.summaryLabel)", category: .display, icon: "eye.trianglebadge.exclamationmark", keywords: "enhance before after compare original toggle display preview", priority: 85) {
                        m.setEnhanceBeforeAfterHold(!m.enhanceBeforeAfterHold)
                    }
                }
                addAction("enhance-reset", "Reset Display Enhance Preview", subtitle: m.enhanceConfig.isActive ? "Turn off active preview (\(m.enhanceConfig.summaryLabel))" : "Display enhance preview is currently off", category: .display, icon: "arrow.uturn.backward.circle", keywords: "reset clear off enhance despeckle haze clarity display preview", priority: m.enhanceConfig.isActive ? 86 : 58) {
                    m.resetEnhancePreview()
                }
            }
            if !isLabelMask {
                addAction("clip-overlay", m.showClipOverlay ? "Hide Saturation Clip Overlay" : "Show Saturation Clip Overlay", subtitle: "Highlight saturated 65,535 pixels in red", icon: "exclamationmark.triangle", shortcut: "C", keywords: "clip saturation saturated 65535 red warning", priority: 72) {
                    m.toggleClipOverlay()
                }
                addAction("full-range", "Toggle Full Range (All Channels)", subtitle: "Stretch display across full min–max data range", icon: "arrow.left.and.right.square", shortcut: "⇧F", keywords: "full range min max stretch", priority: 56) {
                    m.toggleFullWindowAll()
                }
                addAction("reset-display", "Reset Display (All Channels)", subtitle: "Reset contrast, gamma, visibility & LUTs", icon: "arrow.counterclockwise", keywords: "reset display contrast default", priority: 71) {
                    m.resetDisplayAll()
                }
                addAction("cycle-lut", "Cycle Channel LUT", subtitle: "Tint, Gray, Fire, Viridis, Cyan Hot, Inverted", icon: "paintpalette", shortcut: "F", keywords: "lut colormap fire viridis grayscale tint", priority: 61) {
                    m.cycleLUT()
                }
                addAction("toggle-threshold", m.thresholdEnabled ? "Hide Live GPU Threshold" : "Toggle Live GPU Threshold", subtitle: "Interactive 60 fps intensity threshold overlay", icon: "circle.lefthalf.filled", keywords: "threshold gpu mask binary otsu", priority: 60) {
                    m.toggleThresholdOverlay()
                }
                addAction("find-spots", "Find Spots (DoG + Radial Symmetry)", subtitle: "Fast native subpixel spot detection", icon: "sparkle.magnifyingglass", keywords: "detect spots dog radial symmetry puncta", priority: 64) {
                    m.runInstantRadialSymmetryLayer()
                }
            }
            if m.bundle?.hasAnyRawSibling == true {
                addAction("toggle-raw", m.showRaw ? "Show Corrected Pixels" : "Show Raw Uncorrected Pixels", subtitle: "Blink between raw and DIPS-corrected pixels", icon: "eye.trianglebadge.exclamationmark", shortcut: "Space", keywords: "raw corrected blink original", priority: 70) {
                    m.toggleRawBlink()
                }
            }
            addAction("fit-window", "Fit Image to Window", subtitle: "Reset zoom & center canvas", icon: "arrow.up.left.and.arrow.down.right", shortcut: "0", keywords: "fit zoom reset center", priority: 66) {
                m.fit()
            }
            addAction("actual-size", "Actual Size (1:1 Pixels)", subtitle: "Map 1 image pixel to 1 device pixel", icon: "1.magnifyingglass", shortcut: "⌘1", keywords: "actual size 100% 1:1 zoom", priority: 55) {
                m.actualSize()
            }
            if m.canShowScaleBar {
                addAction("toggle-scale-bar", m.showScaleBar ? "Hide Scale Bar" : "Show Scale Bar", subtitle: "Calibrated µm overlay on canvas", icon: "ruler.fill", shortcut: "B", keywords: "scale bar micron overlay", priority: 57) {
                    m.toggleScaleBar()
                }
            }
            if !isLabelMask && (m.bundle?.hasMaskOverlay == true || m.bundle?.maskURL != nil || m.spatialMaskA != nil || !m.maskLayers.isEmpty) {
                addAction("toggle-masks", m.showMasks ? "Hide Segmentation Masks" : "Show Segmentation Masks", subtitle: "Toggle mask outlines & fills", icon: "hexagon", shortcut: "M", keywords: "masks segmentation cellpose outlines", priority: 65) {
                    m.toggleMasks()
                }
            }
            if m.canShowSpots {
                addAction("toggle-spots", m.showSpotiflowOverlay ? "Hide Spot Overlay" : "Show Spot Overlay", subtitle: "Toggle detected spot markers", icon: "smallcircle.filled.circle", shortcut: "O", keywords: "spots overlay markers", priority: 62) {
                    m.toggleSpots()
                }
            }
            if !m.splitGrid {
                addAction("toggle-ruler", m.rulerMode ? "Exit Ruler Mode" : "Ruler & Line Profile", subtitle: "Measure calibrated distance & 1D/2D intensity strip", icon: "pencil.and.ruler", shortcut: "R", keywords: "ruler line profile fwhm distance measure", priority: 69) {
                    m.toggleRulerMode()
                }
            }
            let cropTitle: String = m.spotROIRect != nil
                ? "Clear Crop / Region Box"
                : (m.spotROIMode ? "Exit Crop Box Mode" : "Crop / Region Box Tool")
            addAction("toggle-crop-box", cropTitle, subtitle: "Draw region for 3D Z-View, Export, or Fiji", icon: "crop", shortcut: "X", keywords: "crop region box roi", priority: 60) {
                m.toggleSpotROIMode(autoOpenInvestigator: false)
            }
            addAction("toggle-pixel-matrix", m.showPixelMatrix ? "Hide 9×9 Pixel Matrix" : "Show 9×9 Raw Pixel Matrix", subtitle: "Inspect exact 16-bit neighborhood values under cursor", icon: "grid", keywords: "pixel matrix raw uint16 values inspector", priority: 54) {
                m.togglePixelMatrix()
            }
            if m.supportsZProjectionModes {
                addAction("toggle-mip", m.isMIP ? "Exit Z-Projection (Single Slice)" : "Toggle Z-Projection (MIP)", subtitle: "Switch between single Z slice and \(m.zProjectionMode.rawValue)", icon: "square.stack.3d.up", shortcut: "P", keywords: "mip z projection max intensity stack", priority: 67) {
                    m.toggleMIP()
                }
            }
            if m.canPlayCine {
                addAction("toggle-cine", m.isPlaying ? "Pause Z / T Cine Playback" : "Play Z / T Cine Playback", subtitle: "Loop slices or time frames", icon: m.isPlaying ? "pause.circle" : "play.circle", shortcut: "\\", keywords: "play pause cine timelapse movie", priority: 56) {
                    m.toggleCine()
                }
            }
            addAction("clean-view", m.cleanView ? "Show Sidebar & Panels" : "Clean View (Hide Panels)", subtitle: "Distraction-free full-canvas microscopy view", icon: "sidebar.right", shortcut: "Tab", keywords: "clean view hide panels fullscreen", priority: 53) {
                m.toggleCleanView()
            }
            addAction("workspace-mode", m.isSimpleMode ? "Switch to Advanced Workspace Mode" : "Switch to Simple Workspace Mode", subtitle: "Toggle minimalist Simple vs full workbench sidebar", icon: "slider.horizontal.below.rectangle", shortcut: "⌥⌘E", keywords: "simple advanced mode workspace", priority: 52) {
                m.toggleWorkspaceMode()
            }
            addAction("image-info", "Image Info & Metadata Inspector", subtitle: "File path, pixel calibration, QC & raw metadata", icon: "info.circle", shortcut: "I", keywords: "info metadata ome xml tiff tags provenance calibration", priority: 68) {
                if m.cleanView { m.setCleanView(false) }
                m.showProvenancePopover.toggle()
            }

            // Export, Save & Fiji Handoff
            addAction("open-fiji", "Open Stack + ROIs in Fiji", subtitle: "Single-instance Fiji handoff with live file watch", icon: "arrow.up.forward.app", shortcut: "⇧⌘F", keywords: "fiji imagej handoff open", priority: 75) {
                m.openActiveInFiji()
            }
            addAction("save-dataset", "Save Image / Dataset…", subtitle: "ImageJ 16-bit TIFF, .fgproject, or split channels", icon: "externaldrive.badge.checkmark", shortcut: "⌘S", keywords: "save tiff dataset export", priority: 70) {
                m.presentSaveDatasetPanel()
            }
            addAction("save-project", "Save Project (.fgproject)…", subtitle: "Save full workspace with display recipe, ROIs & masks", icon: "shippingbox.fill", shortcut: "⌃⌘S", keywords: "save project fgproject session", priority: 73) {
                m.presentSaveProjectPanel()
            }
            addAction("copy-snapshot", "Copy Composite Snapshot PNG", subtitle: "Copy WYSIWYG composite image to macOS clipboard", icon: "doc.on.doc", shortcut: "⇧⌘C", keywords: "copy png snapshot clipboard composite", priority: 74) {
                m.copyCompositeToPasteboard()
            }
        }

        // Global Workbench Windows (available even when no file is open)
        addAction("win-runner", "Pipeline & AI Runner", subtitle: "DIPS process, denoise, stitch, Cellpose & Spotiflow", category: .window, icon: "cpu", shortcut: "⇧⌘D", keywords: "pipeline ai runner dips cellpose spotiflow", priority: 78) {
            m.openRunner()
        }
        addAction("win-cellpose", "Run Cellpose / CellposeSAM…", subtitle: "Segment nuclei or cytoplasm on full image or ROIs", category: .window, icon: "brain.head.profile", shortcut: "⌥⌘C", keywords: "cellpose sam segment nuclei cells ai", priority: 72) {
            m.openCellposeForActiveRegion(restrictToROI: false)
        }
        addAction("win-preferences", "Preferences / Settings…", subtitle: "Workspace defaults, GPU environment & Python suite", category: .window, icon: "gearshape", shortcut: "⌘,", keywords: "preferences settings config options", priority: 66) {
            m.openPreferences()
        }
        addAction("win-shortcuts", "Keyboard Shortcuts & Map…", subtitle: "Interactive keyboard visualizer & gesture reference", category: .window, icon: "keyboard", shortcut: "⌘/", keywords: "shortcuts hotkeys keys help", priority: 58) {
            m.openShortcuts()
        }

        // 2. Loaded Channels (Solo & Toggle immediately by wavelength or marker label!)
        if let b = m.bundle, !b.isLabelMask {
            for (i, ch) in b.channels.enumerated() {
                let chColor = ch.display.tint.color
                let wlHint = ch.wavelengthNm.map { "\($0)nm \($0) nm" } ?? ""
                let soloState = m.isSoloed(i)
                let soloKey = i < 9 ? "⌥\(i + 1)" : nil
                let toggleKey = i < 9 ? "\(i + 1)" : nil

                list.append(PaletteItem(
                    id: "ch-solo-\(ch.id.uuidString)",
                    title: soloState ? "Un-solo Channel: \(ch.label)" : "Solo Channel: \(ch.label)",
                    subtitle: "Channel \(i + 1) · \(ch.display.tint.name) · B \(ch.display.blackPoint)–W \(ch.display.whitePoint)",
                    category: .channel,
                    systemImage: soloState ? "sun.max.fill" : "sun.max",
                    iconTint: chColor,
                    shortcut: soloKey,
                    keywords: "solo channel isolate ch\(i + 1) \(ch.label) \(wlHint) \(ch.display.tint.name)",
                    priority: 62,
                    supportsOptionTwoUp: false,
                    run: { _ in m.solo(i) }
                ))

                list.append(PaletteItem(
                    id: "ch-toggle-\(ch.id.uuidString)",
                    title: "\(ch.display.isVisible ? "Hide" : "Show") Channel: \(ch.label)",
                    subtitle: "Toggle visibility of Channel \(i + 1)",
                    category: .channel,
                    systemImage: ch.display.isVisible ? "eye" : "eye.slash",
                    iconTint: chColor,
                    shortcut: toggleKey,
                    keywords: "toggle show hide channel ch\(i + 1) \(ch.label) \(wlHint) \(ch.display.tint.name)",
                    priority: 54,
                    supportsOptionTwoUp: false,
                    run: { _ in m.toggleVisibility(i) }
                ))
            }
        }

        // 3. Managed ROIs (Jump & zoom straight to any ROI by name!)
        for roi in m.managedROIs {
            let argb = roi.strokeColorARGB
            let r = Double((argb >> 16) & 0xFF) / 255.0
            let g = Double((argb >> 8) & 0xFF) / 255.0
            let b = Double(argb & 0xFF) / 255.0
            let roiColor = Color(red: r, green: g, blue: b)
            var badges: [String] = [roi.type.displayName]
            if roi.isBackground { badges.append("BG · CTCF") }
            if let cls = roi.counterClass { badges.append("Counter C\(cls) · \(roi.points.count) pts") }
            badges.append("\(Int(roi.bounds.width.rounded()))×\(Int(roi.bounds.height.rounded())) px")

            list.append(PaletteItem(
                id: "roi-\(roi.id.uuidString)",
                title: roi.name,
                subtitle: badges.joined(separator: " · "),
                category: .roi,
                systemImage: roi.isBackground ? "circle.dashed" : (roi.isCellCounter ? "smallcircle.filled.circle" : "scope"),
                iconTint: roiColor,
                shortcut: nil,
                keywords: "roi zoom jump \(roi.name) \(roi.type.displayName) \(roi.isBackground ? "background bg ctcf" : "") \(roi.counterClassName ?? "")",
                priority: 50,
                supportsOptionTwoUp: false,
                run: { _ in m.zoomToManagedROI(roi.id) }
            ))
        }

        // 4. All Folder Images (`model.folderTIFFs`) — `Return` opens, `⌥Return` opens in 2-Up Compare!
        let currentIdx = m.folderIndex
        let partnerIdx = m.comparePartnerFolderIndex
        for (idx, url) in m.folderTIFFs.enumerated() {
            let isCurrent = (idx == currentIdx)
            let isPartner = (idx == partnerIdx && m.isSideBySideCompareActive)
            let canTwoUp = hasBundle && !isCurrent
            let triage = m.folderTriageManifest.entry(for: url)
            var subParts: [String] = []
            if isCurrent {
                subParts.append("Current FOV")
            } else if isPartner {
                subParts.append("Right Pane (2-Up Partner)")
            } else {
                subParts.append("FOV \(idx + 1) / \(m.folderTIFFs.count)")
            }
            if let cond = triage.condition, !cond.isEmpty {
                subParts.append(cond)
            }
            if triage.rating > 0 {
                subParts.append(String(repeating: "★", count: triage.rating))
            }
            if triage.flag == .picked { subParts.append("Picked") }
            if triage.flag == .rejected { subParts.append("Rejected") }

            list.append(PaletteItem(
                id: "file-\(idx)-\(url.path)",
                title: url.lastPathComponent,
                subtitle: subParts.joined(separator: " · "),
                category: .file,
                systemImage: isCurrent ? "photo.fill" : (isPartner ? "rectangle.split.2x1.fill" : "photo"),
                iconTint: isCurrent ? WorkbenchPalette.emerald : Category.file.tint,
                shortcut: canTwoUp ? "⌥↩ 2-Up" : nil,
                keywords: "file image fov open compare 2-up \(url.lastPathComponent) \(triage.condition ?? "")",
                priority: isCurrent ? 30 : 35,
                supportsOptionTwoUp: canTwoUp,
                run: { optionHeld in
                    if optionHeld && canTwoUp {
                        m.openFolderTwoUpCompare(partnerURL: url, lockContrast: m.syncPartnerContrastWithPrimary)
                    } else {
                        m.openFolderImage(at: idx)
                    }
                }
            ))
        }

        return list
    }
}
