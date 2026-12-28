import AppKit
import CoreGraphics
import SwiftUI
import FieldglassCore

// MARK: - Shared Condition Accent Palette (Consistent Across Lightbox & Batch QC)

enum ConditionAccentPalette {
    private static let swatches: [Color] = [
        Color(red: 0.31, green: 0.66, blue: 0.87), // Sky cyan
        Color(red: 0.21, green: 0.79, blue: 0.56), // Emerald mint
        Color(red: 0.96, green: 0.65, blue: 0.14), // Warm amber
        Color(red: 0.93, green: 0.42, blue: 0.48), // Coral rose
        Color(red: 0.65, green: 0.55, blue: 0.98), // Soft lavender
        Color(red: 0.18, green: 0.83, blue: 0.75), // Teal
        Color(red: 0.98, green: 0.57, blue: 0.24), // Apricot
        Color(red: 0.51, green: 0.55, blue: 0.97), // Periwinkle
    ]

    private static let baselineNames: Set<String> = [
        "control", "ctrl", "wt", "wildtype", "wild_type", "wild-type",
        "vehicle", "veh", "dmso", "untreated", "mock", "basal", "baseline",
        "scramble", "scrambled", "non-targeting", "nt", "neg", "negative"
    ]

    static func sortedConditions(_ names: Set<String>) -> [String] {
        names.sorted { lhs, rhs in
            let lBase = baselineNames.contains(lhs.lowercased())
            let rBase = baselineNames.contains(rhs.lowercased())
            if lBase != rBase { return lBase }
            return lhs.localizedStandardCompare(rhs) == .orderedAscending
        }
    }

    static func color(forCondition name: String, in orderedConditions: [String]) -> Color {
        if let idx = orderedConditions.firstIndex(of: name) {
            return swatches[idx % swatches.count]
        }
        return color(at: abs(name.hashValue))
    }

    static func color(at index: Int) -> Color {
        swatches[abs(index) % swatches.count]
    }
}

// MARK: - Folder Contact Sheet & Triage Studio

private enum LightboxThumbSize: String, CaseIterable, Hashable {
    case small = "S"
    case medium = "M"
    case large = "L"

    var minTileWidth: CGFloat {
        switch self {
        case .small: return 156
        case .medium: return 212
        case .large: return 288
        }
    }

    var maxTileWidth: CGFloat {
        switch self {
        case .small: return 204
        case .medium: return 276
        case .large: return 380
        }
    }

    var imageHeight: CGFloat {
        switch self {
        case .small: return 118
        case .medium: return 162
        case .large: return 224
        }
    }

    var maxEdgePx: Int {
        switch self {
        case .small: return 240
        case .medium: return 340
        case .large: return 460
        }
    }
}

private enum LightboxFlagFilter: String, CaseIterable, Hashable {
    case all = "All"
    case picked = "Picked"
    case unflagged = "Unflagged"
    case rejected = "Rejected"
    case rated = "★ Rated"
}

struct FolderLightboxView: View {
    let model: AppModel

    @ViewState private var thumbSize: LightboxThumbSize = .medium
    @ViewState private var flagFilter: LightboxFlagFilter = .all
    @ViewState private var conditionFilter: String = ""
    @ViewState private var searchText: String = ""
    @ViewState private var useLockedRecipe: Bool = false
    @ViewState private var snapshotRecipe: DisplayRecipe? = nil

    @ViewState private var selectedPaths: Set<String> = []
    @ViewState private var lastClickedPath: String? = nil

    @ViewState private var showConditionPopover: Bool = false
    @ViewState private var conditionDraft: String = ""
    @ViewState private var conditionTargetURLs: [URL] = []
    @ViewState private var showFigureComposerSheet: Bool = false
    @ViewState private var figureComposerSeedURLs: [URL] = []
    @ViewState private var keyMonitor: Any? = nil
    @ViewState private var gridContainerWidth: CGFloat = 0

    @FocusState private var isSearchFocused: Bool

    // MARK: Derived Folder & Triage Data

    private var allURLs: [URL] {
        if !model.folderTIFFs.isEmpty {
            return model.folderTIFFs
        }
        if let first = model.bundle?.sourceURLs.first ?? model.bundle?.channels.first?.plane.url {
            return [first]
        }
        return []
    }

    private var activeFolderURL: URL? {
        model.activeFolderURL ?? allURLs.first?.deletingLastPathComponent()
    }

    private var folderTitle: String {
        if let name = activeFolderURL?.lastPathComponent, !name.isEmpty {
            return name
        }
        return model.bundle?.title ?? "Folder Lightbox"
    }

    private var activeDarkroomStdPath: String? {
        guard let url = model.bundle?.sourceURLs.first ?? model.bundle?.channels.first?.plane.url else {
            return nil
        }
        return url.standardizedFileURL.resolvingSymlinksInPath().path
    }

    private func resolvedCondition(for url: URL) -> String {
        let explicit = model.folderTriageManifest.entry(for: url).condition?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let explicit, !explicit.isEmpty {
            return explicit
        }
        return FolderTriageStore.inferCondition(for: url, relativeTo: activeFolderURL)
    }

    private var orderedConditions: [String] {
        var names = Set<String>()
        for url in allURLs {
            names.insert(resolvedCondition(for: url))
        }
        return ConditionAccentPalette.sortedConditions(names)
    }

    private var triageCounts: (picked: Int, rejected: Int) {
        var picked = 0
        var rejected = 0
        let manifest = model.folderTriageManifest
        for url in allURLs {
            switch manifest.entry(for: url).flag {
            case .picked: picked += 1
            case .rejected: rejected += 1
            case .none: break
            }
        }
        return (picked, rejected)
    }

    private var filteredURLs: [URL] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let manifest = model.folderTriageManifest
        return allURLs.filter { url in
            let entry = manifest.entry(for: url)
            switch flagFilter {
            case .all: break
            case .picked:
                guard entry.flag == .picked else { return false }
            case .unflagged:
                guard entry.flag == .none else { return false }
            case .rejected:
                guard entry.flag == .rejected else { return false }
            case .rated:
                guard entry.rating > 0 else { return false }
            }
            if !conditionFilter.isEmpty {
                guard resolvedCondition(for: url) == conditionFilter else { return false }
            }
            if !query.isEmpty {
                let nameHit = url.lastPathComponent.lowercased().contains(query)
                let condHit = resolvedCondition(for: url).lowercased().contains(query)
                guard nameHit || condHit else { return false }
            }
            return true
        }
    }

    private var selectedURLsInOrder: [URL] {
        filteredURLs.filter { selectedPaths.contains($0.path) }
    }

    private var currentGridColumnCount: Int {
        let spacing: CGFloat = 12
        let horizontalPadding: CGFloat = 28
        let availableWidth = max(thumbSize.minTileWidth, gridContainerWidth - horizontalPadding)
        return max(1, Int(floor((availableWidth + spacing) / (thumbSize.minTileWidth + spacing))))
    }

    private var effectiveLockedRecipe: DisplayRecipe? {
        guard useLockedRecipe else { return nil }
        _ = model.displayRevision
        return model.lockedRecipe ?? snapshotRecipe ?? model.currentDisplayRecipe()
    }

    private var effectiveRecipeCacheKey: String {
        LightboxThumbnailEngine.cacheKey(for: effectiveLockedRecipe)
    }

    private var canToggleLockedRecipe: Bool {
        if model.lockedRecipe != nil || snapshotRecipe != nil { return true }
        guard let b = model.bundle else { return false }
        return !b.isLabelMask
    }

    private var canCompareTwoUp: Bool {
        let sel = selectedURLsInOrder
        if sel.count == 2 { return true }
        if sel.count == 1, model.bundle != nil {
            let selStd = sel[0].standardizedFileURL.resolvingSymlinksInPath().path
            return selStd != activeDarkroomStdPath
        }
        return false
    }

    private var compareTwoUpHelp: String {
        let sel = selectedURLsInOrder
        if sel.count == 2 {
            return "Open first tile as Primary and second as locked-contrast 2-Up partner (C)"
        }
        if sel.count == 1, model.bundle != nil {
            let selStd = sel[0].standardizedFileURL.resolvingSymlinksInPath().path
            if selStd != activeDarkroomStdPath {
                return "Compare selected FOV side-by-side against current Darkroom image with locked B/W/γ (C)"
            }
            return "Selected FOV is already open in Darkroom — pick a second FOV to compare 2-Up"
        }
        return "Select 1 other FOV or 2 FOVs to compare side-by-side (C)"
    }

    // MARK: Body

    var body: some View {
        let conditions = orderedConditions
        let visibleURLs = filteredURLs
        let selectedURLs = selectedURLsInOrder

        VStack(spacing: 0) {
            headerBar
            Rectangle().fill(Darkroom.hairline).frame(height: 1)

            filterStrip(conditions: conditions, visibleCount: visibleURLs.count)
            Rectangle().fill(Darkroom.hairline).frame(height: 1)

            if !selectedURLs.isEmpty {
                contextualSelectionBar(selectedURLs: selectedURLs, conditions: conditions)
                Rectangle().fill(Darkroom.hairline).frame(height: 1)
            }

            gridContent(visibleURLs: visibleURLs, conditions: conditions)

            Rectangle().fill(Darkroom.hairline).frame(height: 1)
            shortcutFooterBar(visibleCount: visibleURLs.count)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Darkroom.canvas)
        .preferredColorScheme(.dark)
        .sheet(isPresented: Binding(
            get: {
                showFigureComposerSheet
                    || (model.showFigureComposer && !model.openWorkbenchWindows.contains(.exportStudio))
            },
            set: { active in
                if !active {
                    showFigureComposerSheet = false
                    if !model.openWorkbenchWindows.contains(.exportStudio) {
                        model.showFigureComposer = false
                    }
                }
            }
        )) {
            FigureComposerSheetView(
                model: model,
                seedURLs: showFigureComposerSheet ? figureComposerSeedURLs : []
            )
        }
        .onAppear {
            model.reloadFolderTriage()
            if model.isContrastLocked {
                useLockedRecipe = true
                snapshotRecipe = model.lockedRecipe
            }
            model.registerSubwindowEscapeHandler(for: .folderLightbox) {
                if showConditionPopover {
                    showConditionPopover = false
                    return true
                }
                if !selectedPaths.isEmpty {
                    selectedPaths.removeAll()
                    lastClickedPath = nil
                    return true
                }
                if isSearchFocused || !searchText.isEmpty {
                    searchText = ""
                    isSearchFocused = false
                    NSApp.keyWindow?.makeFirstResponder(nil)
                    return true
                }
                return false
            }
            installKeyMonitor()
        }
        .onDisappear {
            model.unregisterSubwindowEscapeHandler(for: .folderLightbox)
            removeKeyMonitor()
        }
        .onChange(of: model.focusSearchSignal) { _, _ in
            guard model.focusSearchTargetKind == .folderLightbox else { return }
            isSearchFocused = true
            Task { @MainActor in
                isSearchFocused = true
            }
        }
        .onChange(of: activeFolderURL) { _, _ in
            model.reloadFolderTriage()
            conditionFilter = ""
            selectedPaths.removeAll()
            lastClickedPath = nil
            snapshotRecipe = nil
            useLockedRecipe = model.isContrastLocked
        }
        .onChange(of: flagFilter) { _, _ in
            pruneSelectionToVisible()
        }
        .onChange(of: conditionFilter) { _, _ in
            pruneSelectionToVisible()
        }
        .onChange(of: searchText) { _, _ in
            pruneSelectionToVisible()
        }
        .onChange(of: model.folderTriageManifest) { _, _ in
            pruneSelectionToVisible()
        }
        .onChange(of: model.isContrastLocked) { _, locked in
            if locked {
                useLockedRecipe = true
                snapshotRecipe = model.lockedRecipe
            }
        }
    }

    // MARK: Header Bar

    private var headerBar: some View {
        let counts = triageCounts
        let fullCountSummary = "\(allURLs.count) FOV\(allURLs.count == 1 ? "" : "s") · \(counts.picked) picked · \(counts.rejected) rejected"
        let compactCountSummary = "\(allURLs.count) FOV · \(counts.picked)✓ · \(counts.rejected)✕"
        return HStack(spacing: 8) {
            HStack(spacing: 7) {
                Image(systemName: "square.grid.2x2")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Darkroom.secondary)
                Text(verbatim: folderTitle)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Darkroom.text)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .frame(minWidth: 0, alignment: .leading)
            .layoutPriority(1)

            ViewThatFits(in: .horizontal) {
                // Full layout (>= ~940 px)
                HStack(spacing: 8) {
                    Text(verbatim: fullCountSummary)
                        .font(.system(size: 11, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(Darkroom.secondary)
                        .lineLimit(1)
                        .fixedSize()

                    Spacer(minLength: 6)

                    headerControls(compact: false, ultraCompact: false)
                }

                // Compact layout (< ~940 px): concise count pill + icon-only Figure Panel, keeping "Batch & Conditions…" crisp
                HStack(spacing: 7) {
                    Text(verbatim: compactCountSummary)
                        .font(.system(size: 10.5, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(Darkroom.secondary)
                        .lineLimit(1)
                        .fixedSize()
                        .help(fullCountSummary)

                    Spacer(minLength: 4)

                    headerControls(compact: true, ultraCompact: false)
                }

                // Ultra-compact fallback (< ~740 px)
                HStack(spacing: 6) {
                    Spacer(minLength: 2)
                    headerControls(compact: true, ultraCompact: true)
                }
            }

            WorkbenchWindowTrailingControls(
                model: model,
                kind: .folderLightbox,
                showPin: true,
                onClose: nil
            )
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(Darkroom.sidebar)
    }

    @ViewBuilder
    private func headerControls(compact: Bool, ultraCompact: Bool) -> some View {
        DarkroomSwitchToggle(
            compact ? "Lock B/W" : "Locked B/W/γ",
            isOn: useLockedRecipe,
            compact: true,
            accent: WorkbenchPalette.emerald,
            helpText: useLockedRecipe
                ? "Applying active image's exact B/W/γ/LUT recipe across every thumbnail"
                : "Lock the active image's B/W/γ/LUT recipe across every thumbnail so intensity differences pop out"
        ) {
            toggleLockedRecipe()
        }
        .fixedSize()
        .disabled(!canToggleLockedRecipe)

        DarkroomSegmentedSwitch(
            options: LightboxThumbSize.allCases.map { (value: $0, title: $0.rawValue) },
            selection: $thumbSize,
            compact: true,
            helpText: "Thumbnail size (Small / Medium / Large)"
        )
        .fixedSize()

        Button {
            openFigureComposerFromHeader()
        } label: {
            if compact {
                Image(systemName: "rectangle.3.group")
            } else {
                Label("Figure Panel…", systemImage: "rectangle.3.group")
            }
        }
        .buttonStyle(DarkroomButtonStyle(compact: true))
        .fixedSize()
        .disabled(allURLs.isEmpty)
        .help("Compose a locked-contrast multi-FOV publication figure")

        Button {
            model.openBatchQCInAnalysisStudio()
        } label: {
            if ultraCompact {
                Label("Batch…", systemImage: "chart.bar.xaxis")
            } else {
                Label("Batch & Conditions…", systemImage: "chart.bar.xaxis")
            }
        }
        .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
        .fixedSize()
        .disabled(allURLs.isEmpty)
        .help("Open Batch & Conditions Statistics in Analysis Studio")
    }

    // MARK: Filter Strip

    private func filterStrip(conditions: [String], visibleCount: Int) -> some View {
        let conditionOptions: [(value: String, title: String)] =
            [("", "All Conditions")] + conditions.map { ($0, $0) }
        let isFiltered = (flagFilter != .all || !conditionFilter.isEmpty || !searchText.isEmpty)

        return ViewThatFits(in: .horizontal) {
            // Wide single-row layout (>= ~900 px)
            HStack(spacing: 8) {
                DarkroomSegmentedSwitch(
                    options: LightboxFlagFilter.allCases.map { (value: $0, title: $0.rawValue) },
                    selection: $flagFilter,
                    compact: true
                )
                .fixedSize()

                DarkroomPopUp(
                    options: conditionOptions,
                    selection: Binding(
                        get: { conditions.contains(conditionFilter) ? conditionFilter : "" },
                        set: { conditionFilter = $0 }
                    ),
                    prefix: "Condition",
                    compact: true,
                    helpText: "Filter thumbnails by inferred or assigned condition"
                )
                .frame(minWidth: 165, maxWidth: 210)
                .fixedSize(horizontal: true, vertical: false)

                filterSearchField
                    .frame(minWidth: 160, maxWidth: 230)

                Spacer(minLength: 6)

                if isFiltered {
                    filterCountAndReset(visibleCount: visibleCount)
                }
            }

            // Compact 2-row fallback (< ~900 px) so filter controls never crowd or clip
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    DarkroomSegmentedSwitch(
                        options: LightboxFlagFilter.allCases.map { (value: $0, title: $0.rawValue) },
                        selection: $flagFilter,
                        compact: true
                    )
                    .fixedSize()

                    Spacer(minLength: 6)

                    if isFiltered {
                        filterCountAndReset(visibleCount: visibleCount)
                    }
                }

                HStack(spacing: 8) {
                    DarkroomPopUp(
                        options: conditionOptions,
                        selection: Binding(
                            get: { conditions.contains(conditionFilter) ? conditionFilter : "" },
                            set: { conditionFilter = $0 }
                        ),
                        prefix: "Condition",
                        compact: true,
                        helpText: "Filter thumbnails by inferred or assigned condition"
                    )
                    .frame(maxWidth: 220)

                    filterSearchField
                        .frame(maxWidth: .infinity)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(Darkroom.sidebar.opacity(0.55))
    }

    private var filterSearchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 10.5))
                .foregroundStyle(Darkroom.tertiary)
            TextField("Filter filenames…", text: $searchText)
                .textFieldStyle(.plain)
                .font(.system(size: 11.5))
                .foregroundStyle(Darkroom.text)
                .focused($isSearchFocused)
                .onSubmit {
                    isSearchFocused = false
                }
                .onExitCommand {
                    isSearchFocused = false
                }
            if !searchText.isEmpty {
                Button {
                    searchText = ""
                    isSearchFocused = false
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Darkroom.tertiary)
                        .frame(width: 16, height: 16)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Clear filename search")
            }
        }
        .darkroomField(height: 24)
    }

    @ViewBuilder
    private func filterCountAndReset(visibleCount: Int) -> some View {
        Text(verbatim: "\(visibleCount) of \(allURLs.count)")
            .font(.system(size: 11, design: .monospaced))
            .monospacedDigit()
            .foregroundStyle(Darkroom.secondary)
            .fixedSize()

        Button("Reset") {
            flagFilter = .all
            conditionFilter = ""
            searchText = ""
            isSearchFocused = false
        }
        .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
        .fixedSize()
    }

    // MARK: Contextual Selection Action Bar

    private func contextualSelectionBar(selectedURLs: [URL], conditions: [String]) -> some View {
        let entries = selectedURLs.map { model.folderTriageManifest.entry(for: $0) }
        let allPicked = !entries.isEmpty && entries.allSatisfy { $0.flag == .picked }
        let allRejected = !entries.isEmpty && entries.allSatisfy { $0.flag == .rejected }
        let sharedRating: Int = {
            guard let first = entries.first?.rating else { return 0 }
            return entries.allSatisfy { $0.rating == first } ? first : 0
        }()

        return HStack(spacing: 8) {
            HStack(spacing: 5) {
                Text(verbatim: "\(selectedURLs.count) selected")
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(Darkroom.text)
                Button {
                    selectedPaths.removeAll()
                    lastClickedPath = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Darkroom.tertiary)
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Clear selection")
            }

            Button {
                openSelectedInDarkroom()
            } label: {
                Label("Open", systemImage: "arrow.up.forward.square")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
            .fixedSize()
            .help("Open selected FOV in Darkroom (Return)")

            Button {
                compareSelectedTwoUp()
            } label: {
                Label("Compare 2-Up", systemImage: "rectangle.split.2x1")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .fixedSize()
            .disabled(!canCompareTwoUp)
            .help(compareTwoUpHelp)

            if selectedURLs.count >= 2 {
                Button {
                    figureComposerSeedURLs = Array(selectedURLs.prefix(MultiFOVFigureEngine.maxPanels))
                    showFigureComposerSheet = true
                } label: {
                    Label("Figure Panel…", systemImage: "rectangle.3.group")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .fixedSize()
                .help("Compose a locked-contrast publication figure from the \(min(selectedURLs.count, MultiFOVFigureEngine.maxPanels)) selected FOVs")
            }

            Rectangle()
                .fill(Darkroom.hairlineStrong)
                .frame(width: 1, height: 14)

            DarkroomTogglePill(
                "Pick",
                systemImage: "checkmark",
                isOn: allPicked,
                activeTint: WorkbenchPalette.emerald,
                compact: true,
                helpText: allPicked ? "Unflag selected FOV(s) (P)" : "Mark selected FOV(s) as Picked (P)"
            ) {
                toggleFlag(.picked, for: selectedURLs)
            }

            DarkroomTogglePill(
                "Reject",
                systemImage: "xmark",
                isOn: allRejected,
                activeTint: WorkbenchPalette.red,
                compact: true,
                helpText: allRejected ? "Unflag selected FOV(s) (X)" : "Mark selected FOV(s) as Rejected (X)"
            ) {
                toggleFlag(.rejected, for: selectedURLs)
            }

            Button("Unflag") {
                setFlag(.none, for: selectedURLs)
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
            .fixedSize()
            .help("Clear Pick / Reject flag (U)")

            Rectangle()
                .fill(Darkroom.hairlineStrong)
                .frame(width: 1, height: 14)

            HStack(spacing: 2) {
                ForEach(1...5, id: \.self) { star in
                    let isFilled = star <= sharedRating
                    Button {
                        let next = (sharedRating == star) ? 0 : star
                        setRating(next, for: selectedURLs)
                    } label: {
                        Image(systemName: isFilled ? "star.fill" : "star")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(isFilled ? WorkbenchPalette.gold : Darkroom.tertiary)
                            .frame(width: 20, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Rate \(star) star\(star == 1 ? "" : "s") (press \(star), or 0 to clear)")
                }
            }
            .padding(.horizontal, 4)
            .background(
                RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl)
                    .fill(Darkroom.well)
            )

            Spacer(minLength: 4)

            Button {
                openConditionPopover(for: selectedURLs)
            } label: {
                Label("Set Condition…", systemImage: "tag")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, active: showConditionPopover))
            .fixedSize()
            .popover(isPresented: $showConditionPopover, arrowEdge: .bottom) {
                conditionAssignmentPopover(conditions: conditions)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(Darkroom.card)
    }

    private func conditionAssignmentPopover(conditions: [String]) -> some View {
        let targets = conditionTargetURLs.isEmpty ? selectedURLsInOrder : conditionTargetURLs
        return VStack(alignment: .leading, spacing: 9) {
            Text(verbatim: "Set Condition (\(targets.count) FOV\(targets.count == 1 ? "" : "s"))")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Darkroom.text)

            HStack(spacing: 6) {
                TextField("e.g. Control, Treated, KO…", text: $conditionDraft)
                    .darkroomField(height: 26)
                    .font(.system(size: 12))
                    .foregroundStyle(Darkroom.text)
                    .onSubmit {
                        commitConditionDraft(for: targets)
                    }
                    .onExitCommand {
                        showConditionPopover = false
                    }
                Button("Apply") {
                    commitConditionDraft(for: targets)
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                .fixedSize()
                .disabled(conditionDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            if !conditions.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Existing in folder")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(Darkroom.tertiary)

                    ScrollView {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(conditions, id: \.self) { cond in
                                let accent = ConditionAccentPalette.color(forCondition: cond, in: conditions)
                                Button {
                                    applyCondition(cond, for: targets)
                                    showConditionPopover = false
                                } label: {
                                    HStack(spacing: 7) {
                                        Circle()
                                            .fill(accent)
                                            .frame(width: 7, height: 7)
                                        Text(verbatim: cond)
                                            .font(.system(size: 11.5, weight: .medium))
                                            .foregroundStyle(Darkroom.text)
                                            .lineLimit(1)
                                        Spacer(minLength: 4)
                                    }
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 5)
                                    .background(
                                        RoundedRectangle(cornerRadius: 5)
                                            .fill(Color.white.opacity(0.05))
                                    )
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .frame(maxHeight: 160)
                }
            }

            Rectangle().fill(Darkroom.hairline).frame(height: 1)

            HStack {
                Button("Reset to Auto") {
                    applyCondition(nil, for: targets)
                    showConditionPopover = false
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
                .help("Revert to filename/subfolder auto-inferred condition")
                Spacer()
                Button("Cancel") {
                    showConditionPopover = false
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
            }
        }
        .padding(12)
        .frame(width: 276)
        .background(Darkroom.card)
        .preferredColorScheme(.dark)
    }

    // MARK: Thumbnail Contact Sheet Grid

    private func gridContent(visibleURLs: [URL], conditions: [String]) -> some View {
        let locked = effectiveLockedRecipe
        let cacheKey = effectiveRecipeCacheKey
        let activeStd = activeDarkroomStdPath
        let gridColumns = [
            GridItem(.adaptive(minimum: thumbSize.minTileWidth, maximum: thumbSize.maxTileWidth), spacing: 12)
        ]

        return Group {
            if allURLs.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "photo.stack")
                        .font(.system(size: 30, weight: .light))
                        .foregroundStyle(Darkroom.tertiary)
                    Text("No images in folder")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(Darkroom.secondary)
                    Text("Open a microscopy image or folder to inspect thumbnails, triage FOVs, and compare side-by-side.")
                        .font(.system(size: 12))
                        .foregroundStyle(Darkroom.tertiary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 380)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if visibleURLs.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "line.3.horizontal.decrease.circle")
                        .font(.system(size: 28, weight: .light))
                        .foregroundStyle(Darkroom.tertiary)
                    Text("No FOVs match current filters")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Darkroom.secondary)
                    Button("Show All FOVs") {
                        flagFilter = .all
                        conditionFilter = ""
                        searchText = ""
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVGrid(columns: gridColumns, spacing: 12) {
                            ForEach(Array(visibleURLs.enumerated()), id: \.element.path) { idx, url in
                                let triage = model.folderTriageManifest.entry(for: url)
                                let cond = resolvedCondition(for: url)
                                let showCondPill = !(cond == "Default" && conditions == ["Default"])
                                let condColor = ConditionAccentPalette.color(forCondition: cond, in: conditions)
                                let isActive = (url.standardizedFileURL.resolvingSymlinksInPath().path == activeStd)
                                let isSelected = selectedPaths.contains(url.path)

                                LightboxFOVTileView(
                                    url: url,
                                    displayIndex: idx + 1,
                                    triage: triage,
                                    condition: cond,
                                    showConditionPill: showCondPill,
                                    conditionColor: condColor,
                                    isSelected: isSelected,
                                    isActiveInDarkroom: isActive,
                                    thumbSize: thumbSize,
                                    lockedRecipe: locked,
                                    recipeCacheKey: cacheKey,
                                    canCompareWithCurrent: model.bundle != nil && !isActive,
                                    onSingleClick: {
                                        handleTileClick(url: url, visibleURLs: visibleURLs)
                                    },
                                    onDoubleClick: {
                                        openInDarkroom(url: url)
                                    },
                                    onOpenInDarkroom: {
                                        openInDarkroom(url: url)
                                    },
                                    onCompareWithCurrent: {
                                        compareWithCurrent(url: url)
                                    },
                                    onSetFlag: { flag in
                                        let targets = selectedPaths.contains(url.path) ? selectedURLsInOrder : [url]
                                        setFlag(flag, for: targets)
                                    },
                                    onSetRating: { rating in
                                        let targets = selectedPaths.contains(url.path) ? selectedURLsInOrder : [url]
                                        setRating(rating, for: targets)
                                    },
                                    onRequestSetCondition: {
                                        let wasEmpty = selectedPaths.isEmpty
                                        let targets = selectedPaths.contains(url.path) ? selectedURLsInOrder : [url]
                                        if !selectedPaths.contains(url.path) {
                                            selectedPaths = [url.path]
                                            lastClickedPath = url.path
                                        }
                                        openConditionPopover(for: targets, deferPresentation: wasEmpty)
                                    },
                                    onRevealInFinder: {
                                        NSWorkspace.shared.activateFileViewerSelecting([url])
                                    }
                                )
                                .id(url.path)
                            }
                        }
                        .padding(14)
                    }
                    .background(
                        GeometryReader { geo in
                            Color.clear
                                .onAppear { gridContainerWidth = geo.size.width }
                                .onChange(of: geo.size.width) { _, w in gridContainerWidth = w }
                        }
                    )
                    .onChange(of: lastClickedPath) { _, newPath in
                        if let newPath {
                            withAnimation(.easeOut(duration: 0.14)) {
                                proxy.scrollTo(newPath)
                            }
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Bottom Shortcut Legend Strip

    private func shortcutFooterBar(visibleCount: Int) -> some View {
        HStack(spacing: 12) {
            Text(verbatim: useLockedRecipe ? "Locked B/W/γ active" : "Auto-contrast (1–99%) per FOV")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(useLockedRecipe ? WorkbenchPalette.emerald : Darkroom.tertiary)

            Spacer(minLength: 8)

            Text("P Pick · X Reject · U Unflag · 0–5 Stars · C Compare 2-Up · Return Open · ⌘Click Multi-Select")
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(Darkroom.tertiary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(.horizontal, 14)
        .frame(height: 26)
        .background(Darkroom.sidebar.opacity(0.75))
    }

    // MARK: Actions

    private func toggleLockedRecipe() {
        if useLockedRecipe {
            useLockedRecipe = false
            return
        }
        if let locked = model.lockedRecipe {
            snapshotRecipe = locked
            useLockedRecipe = true
        } else if let current = model.currentDisplayRecipe() {
            snapshotRecipe = current
            useLockedRecipe = true
        }
    }

    private func pruneSelectionToVisible() {
        let visiblePaths = Set(filteredURLs.map(\.path))
        selectedPaths.formIntersection(visiblePaths)
        if let last = lastClickedPath, !visiblePaths.contains(last) {
            lastClickedPath = selectedURLsInOrder.last?.path
        }
    }

    private func handleTileClick(url: URL, visibleURLs: [URL]) {
        isSearchFocused = false
        let flags = NSEvent.modifierFlags
        if flags.contains(.shift), let anchorPath = lastClickedPath,
           let aIdx = visibleURLs.firstIndex(where: { $0.path == anchorPath }),
           let bIdx = visibleURLs.firstIndex(where: { $0.path == url.path }) {
            let lo = min(aIdx, bIdx)
            let hi = max(aIdx, bIdx)
            let rangePaths = Set(visibleURLs[lo...hi].map(\.path))
            if flags.contains(.command) {
                selectedPaths.formUnion(rangePaths)
            } else {
                selectedPaths = rangePaths
            }
        } else if flags.contains(.command) {
            if selectedPaths.contains(url.path) {
                selectedPaths.remove(url.path)
            } else {
                selectedPaths.insert(url.path)
            }
            lastClickedPath = url.path
        } else {
            selectedPaths = [url.path]
            lastClickedPath = url.path
        }
    }

    private func openInDarkroom(url: URL) {
        let std = url.standardizedFileURL.resolvingSymlinksInPath().path
        if let idx = model.folderTIFFs.firstIndex(where: {
            $0.standardizedFileURL.resolvingSymlinksInPath().path == std
        }) {
            model.openFolderImage(at: idx)
            model.bringMainWindowToFront()
        } else {
            let appModel = model
            model.confirmDiscardUnsavedWorkIfNeeded {
                appModel.open(urls: [url], isFolderStep: true)
                appModel.bringMainWindowToFront()
            }
        }
    }

    private func openSelectedInDarkroom() {
        guard let first = selectedURLsInOrder.first else { return }
        openInDarkroom(url: first)
    }

    private func compareWithCurrent(url: URL) {
        model.openFolderTwoUpCompare(partnerURL: url, lockContrast: true)
        model.bringMainWindowToFront()
    }

    private func compareSelectedTwoUp() {
        let sel = selectedURLsInOrder
        if sel.count == 2 {
            let first = sel[0]
            let second = sel[1]
            let firstStd = first.standardizedFileURL.resolvingSymlinksInPath().path
            let secondStd = second.standardizedFileURL.resolvingSymlinksInPath().path
            if firstStd == activeDarkroomStdPath {
                model.openFolderTwoUpCompare(partnerURL: second, lockContrast: true)
                model.bringMainWindowToFront()
            } else if secondStd == activeDarkroomStdPath {
                model.openFolderTwoUpCompare(partnerURL: first, lockContrast: true)
                model.bringMainWindowToFront()
            } else if let firstIdx = model.folderTIFFs.firstIndex(where: {
                $0.standardizedFileURL.resolvingSymlinksInPath().path == firstStd
            }) {
                model.pendingTwoUpPartnerAfterLoad = (url: second, lockContrast: true)
                model.openFolderImage(at: firstIdx)
                model.bringMainWindowToFront()
            } else {
                let appModel = model
                model.confirmDiscardUnsavedWorkIfNeeded {
                    appModel.pendingTwoUpPartnerAfterLoad = (url: second, lockContrast: true)
                    appModel.open(urls: [first], isFolderStep: true)
                    appModel.bringMainWindowToFront()
                }
            }
        } else if sel.count == 1, model.bundle != nil {
            let candidate = sel[0]
            let std = candidate.standardizedFileURL.resolvingSymlinksInPath().path
            guard std != activeDarkroomStdPath else { return }
            compareWithCurrent(url: candidate)
        }
    }

    private func openFigureComposerFromHeader() {
        let selected = selectedURLsInOrder
        if selected.count >= 2 {
            figureComposerSeedURLs = Array(selected.prefix(MultiFOVFigureEngine.maxPanels))
            showFigureComposerSheet = true
            return
        }

        let targetCount = min(4, MultiFOVFigureEngine.maxPanels)
        var seeds: [URL] = []
        var seen = Set<String>()

        func appendIfNew(_ url: URL) {
            guard seeds.count < targetCount else { return }
            let std = url.standardizedFileURL.resolvingSymlinksInPath().path
            guard seen.insert(std).inserted else { return }
            seeds.append(url)
        }

        for url in selected {
            appendIfNew(url)
        }
        let manifest = model.folderTriageManifest
        let visible = filteredURLs
        for url in visible where manifest.entry(for: url).flag == .picked {
            appendIfNew(url)
        }
        for url in allURLs where manifest.entry(for: url).flag == .picked {
            appendIfNew(url)
        }
        if let activeStd = activeDarkroomStdPath,
           let activeURL = allURLs.first(where: { $0.standardizedFileURL.resolvingSymlinksInPath().path == activeStd }) {
            appendIfNew(activeURL)
        }
        let pool = visible.isEmpty ? allURLs : visible
        if !pool.isEmpty, seeds.count < targetCount {
            let anchorIdx: Int = {
                if let first = selected.first, let idx = pool.firstIndex(where: { $0.path == first.path }) {
                    return idx
                }
                if let activeStd = activeDarkroomStdPath,
                   let idx = pool.firstIndex(where: { $0.standardizedFileURL.resolvingSymlinksInPath().path == activeStd }) {
                    return idx
                }
                return 0
            }()
            for offset in 0..<pool.count where seeds.count < targetCount {
                appendIfNew(pool[(anchorIdx + offset) % pool.count])
            }
        }

        figureComposerSeedURLs = seeds
        showFigureComposerSheet = true
    }

    private func toggleFlag(_ flag: FOVTriageFlag, for urls: [URL]) {
        guard !urls.isEmpty else { return }
        let allAlreadySet = urls.allSatisfy { model.folderTriageManifest.entry(for: $0).flag == flag }
        setFlag(allAlreadySet ? .none : flag, for: urls)
    }

    private func setFlag(_ flag: FOVTriageFlag, for urls: [URL]) {
        guard !urls.isEmpty else { return }
        for url in urls {
            model.updateTriageEntry(for: url) { entry in
                entry.flag = flag
            }
        }
        let label: String = switch flag {
        case .picked: "Picked"
        case .rejected: "Rejected"
        case .none: "Unflagged"
        }
        model.flashStatus("\(label) \(urls.count) FOV\(urls.count == 1 ? "" : "s")")
    }

    private func setRating(_ rating: Int, for urls: [URL]) {
        guard !urls.isEmpty else { return }
        let clamped = min(5, max(0, rating))
        for url in urls {
            model.updateTriageEntry(for: url) { entry in
                entry.rating = clamped
            }
        }
    }

    private func openConditionPopover(for urls: [URL], deferPresentation: Bool = false) {
        conditionTargetURLs = urls
        if let first = urls.first {
            let conds = Set(urls.map { resolvedCondition(for: $0) })
            conditionDraft = (conds.count == 1) ? resolvedCondition(for: first) : ""
        } else {
            conditionDraft = ""
        }
        if deferPresentation {
            DispatchQueue.main.async {
                showConditionPopover = true
            }
        } else {
            showConditionPopover = true
        }
    }

    private func commitConditionDraft(for urls: [URL]) {
        let trimmed = conditionDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        applyCondition(trimmed, for: urls)
        showConditionPopover = false
    }

    private func applyCondition(_ condition: String?, for urls: [URL]) {
        guard !urls.isEmpty else { return }
        let cleaned = condition?.trimmingCharacters(in: .whitespacesAndNewlines)
        let stored = (cleaned?.isEmpty == false) ? cleaned : nil
        for url in urls {
            model.updateTriageEntry(for: url) { entry in
                entry.condition = stored
            }
        }
        if let stored {
            model.flashStatus("Condition “\(stored)” assigned to \(urls.count) FOV\(urls.count == 1 ? "" : "s")")
        } else {
            model.flashStatus("Reset condition to auto-inferred (\(urls.count) FOV\(urls.count == 1 ? "" : "s"))")
        }
    }

    // MARK: Scoped Keyboard Monitor (`P` / `X` / `U` / `0–5` / `Return` / `C` / Arrows / `⌘A`)

    private func installKeyMonitor() {
        removeKeyMonitor()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let keyCode = event.keyCode
            let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
            let lower = (event.charactersIgnoringModifiers ?? "").lowercased()
            let consumed: Bool = MainActor.assumeIsolated {
                guard let lbWin = self.model.windowManager?.window(for: .folderLightbox),
                      NSApp.keyWindow === lbWin else {
                    return false
                }
                let isEditingText = (lbWin.firstResponder as? NSText)?.isEditable == true
                    || (lbWin.firstResponder as? NSTextField)?.isEditable == true
                if self.isSearchFocused || self.showConditionPopover || self.showFigureComposerSheet || self.model.showFigureComposer || isEditingText {
                    return false
                }
                let visible = self.filteredURLs

                // ⌘A: Select all visible filtered tiles
                if modifiers == [.command], lower == "a" {
                    self.selectedPaths = Set(visible.map(\.path))
                    self.lastClickedPath = visible.last?.path
                    return true
                }

                // Only plain (or Shift+Arrow) keys below
                let nonShift = modifiers.intersection([.command, .control, .option])
                guard nonShift.isEmpty else { return false }

                // Left (123) / Right (124) / Down (125) / Up (126) arrow grid navigation
                if keyCode == 123 || keyCode == 124 || keyCode == 125 || keyCode == 126 {
                    guard !visible.isEmpty else { return true }
                    let cols = self.currentGridColumnCount
                    let delta: Int
                    switch keyCode {
                    case 124: delta = 1
                    case 123: delta = -1
                    case 125: delta = cols
                    case 126: delta = -cols
                    default: delta = 0
                    }
                    let currentIdx: Int? = {
                        if let last = self.lastClickedPath,
                           let idx = visible.firstIndex(where: { $0.path == last }) {
                            return idx
                        }
                        if let firstSel = self.selectedURLsInOrder.first,
                           let idx = visible.firstIndex(where: { $0.path == firstSel.path }) {
                            return idx
                        }
                        return nil
                    }()
                    let nextIdx: Int
                    if let idx = currentIdx {
                        nextIdx = min(max(0, idx + delta), visible.count - 1)
                    } else {
                        nextIdx = (delta >= 0) ? 0 : (visible.count - 1)
                    }
                    let nextPath = visible[nextIdx].path
                    if modifiers.contains(.shift) {
                        if let idx = currentIdx {
                            let lo = min(idx, nextIdx)
                            let hi = max(idx, nextIdx)
                            for i in lo...hi {
                                self.selectedPaths.insert(visible[i].path)
                            }
                        } else {
                            self.selectedPaths.insert(nextPath)
                        }
                    } else {
                        self.selectedPaths = [nextPath]
                    }
                    self.lastClickedPath = nextPath
                    return true
                }

                guard modifiers.isEmpty else { return false }

                // Esc is routed via model.registerSubwindowEscapeHandler(for: .folderLightbox)
                if keyCode == 53 {
                    return false
                }

                // Return / Enter: Open selected FOV in Darkroom
                if keyCode == 36 || keyCode == 76 {
                    guard !self.selectedURLsInOrder.isEmpty else { return false }
                    self.openSelectedInDarkroom()
                    return true
                }

                let selected = self.selectedURLsInOrder
                switch lower {
                case "p":
                    guard !selected.isEmpty else { return true }
                    self.toggleFlag(.picked, for: selected)
                    return true
                case "x":
                    guard !selected.isEmpty else { return true }
                    self.toggleFlag(.rejected, for: selected)
                    return true
                case "u":
                    guard !selected.isEmpty else { return true }
                    self.setFlag(.none, for: selected)
                    return true
                case "c":
                    if self.canCompareTwoUp {
                        self.compareSelectedTwoUp()
                    } else {
                        self.model.flashStatus("Select 1 other FOV or 2 FOVs to compare 2-Up")
                    }
                    return true
                case "0", "1", "2", "3", "4", "5":
                    guard !selected.isEmpty, let rating = Int(lower) else { return true }
                    self.setRating(rating, for: selected)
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
}

// MARK: - Responsive Contact-Sheet Tile Card

private struct LightboxFOVTileView: View {
    let url: URL
    let displayIndex: Int
    let triage: FOVTriageEntry
    let condition: String
    let showConditionPill: Bool
    let conditionColor: Color
    let isSelected: Bool
    let isActiveInDarkroom: Bool
    let thumbSize: LightboxThumbSize
    let lockedRecipe: DisplayRecipe?
    let recipeCacheKey: String
    let canCompareWithCurrent: Bool
    let onSingleClick: () -> Void
    let onDoubleClick: () -> Void
    let onOpenInDarkroom: () -> Void
    let onCompareWithCurrent: () -> Void
    let onSetFlag: (FOVTriageFlag) -> Void
    let onSetRating: (Int) -> Void
    let onRequestSetCondition: () -> Void
    let onRevealInFinder: () -> Void

    @ViewState private var thumbResult: LightboxThumbnailResult? = nil
    @ViewState private var isLoading: Bool = true
    @ViewState private var isHovered: Bool = false

    private var taskKey: String {
        "\(url.path)|\(thumbSize.maxEdgePx)|\(recipeCacheKey)"
    }

    private var dimsCaption: String {
        guard let res = thumbResult else {
            return "FOV \(displayIndex)"
        }
        let dimStr = (res.widthPx == res.heightPx)
            ? "\(res.widthPx)²"
            : "\(res.widthPx)×\(res.heightPx)"
        var parts = [dimStr, "\(res.channelCount) ch"]
        if let um = res.physicalSizeXUm, um.isFinite, um > 0 {
            parts.append(String(format: "%.2f µm", um))
        }
        return parts.joined(separator: " · ")
    }

    private var accentBarColor: Color? {
        if isSelected { return Color.white.opacity(0.90) }
        if isActiveInDarkroom { return WorkbenchPalette.emerald }
        return nil
    }

    var body: some View {
        let isRejected = (triage.flag == .rejected)
        let isSaturated = (thumbResult?.saturatedFraction ?? 0.0) > 0.005

        VStack(alignment: .leading, spacing: 0) {
            ZStack {
                Darkroom.well

                if let res = thumbResult {
                    Image(decorative: res.cgImage, scale: 1.0)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fit)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if isLoading {
                    ProgressView()
                        .controlSize(.small)
                        .tint(Darkroom.secondary)
                } else {
                    VStack(spacing: 4) {
                        Image(systemName: "photo")
                            .font(.system(size: 18, weight: .light))
                            .foregroundStyle(Darkroom.tertiary)
                        Text("No preview")
                            .font(.system(size: 10))
                            .foregroundStyle(Darkroom.tertiary)
                    }
                }
            }
            .frame(height: thumbSize.imageHeight)
            .clipped()
            .overlay(alignment: .topLeading) {
                HStack(spacing: 4) {
                    if triage.flag == .picked {
                        Image(systemName: "checkmark")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(WorkbenchPalette.emerald)
                            .frame(width: 20, height: 20)
                            .background(Circle().fill(Darkroom.canvas.opacity(0.84)))
                            .help("Picked")
                    } else if triage.flag == .rejected {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(WorkbenchPalette.red)
                            .frame(width: 20, height: 20)
                            .background(Circle().fill(Darkroom.canvas.opacity(0.84)))
                            .help("Rejected")
                    }

                    if isActiveInDarkroom {
                        Text("OPEN")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundStyle(WorkbenchPalette.emerald)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(
                                RoundedRectangle(cornerRadius: DarkroomMetrics.radiusBadge)
                                    .fill(Darkroom.canvas.opacity(0.84))
                            )
                            .help("Currently open in main Darkroom")
                    }
                }
                .padding(6)
            }
            .overlay(alignment: .topTrailing) {
                if isSaturated, let sat = thumbResult?.saturatedFraction {
                    Circle()
                        .fill(Darkroom.amber)
                        .frame(width: 8, height: 8)
                        .padding(3)
                        .background(Circle().fill(Darkroom.canvas.opacity(0.82)))
                        .padding(6)
                        .help(String(format: "Saturated pixels: %.2f%%", sat * 100.0))
                }
            }
            .overlay(alignment: .bottom) {
                if showConditionPill || triage.rating > 0 || isHovered {
                    HStack(spacing: 4) {
                        if showConditionPill {
                            HStack(spacing: 4) {
                                Circle()
                                    .fill(conditionColor)
                                    .frame(width: 5.5, height: 5.5)
                                Text(verbatim: condition)
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(Darkroom.text)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2.5)
                            .background(
                                RoundedRectangle(cornerRadius: DarkroomMetrics.radiusBadge)
                                    .fill(Darkroom.canvas.opacity(0.82))
                            )
                            .frame(minWidth: 0, alignment: .leading)
                        }

                        Spacer(minLength: 4)

                        if triage.rating > 0 || isHovered {
                            HStack(spacing: 1) {
                                ForEach(1...5, id: \.self) { star in
                                    let filled = star <= triage.rating
                                    Button {
                                        onSetRating(triage.rating == star ? 0 : star)
                                    } label: {
                                        Image(systemName: filled ? "star.fill" : "star")
                                            .font(.system(size: 10, weight: .medium))
                                            .foregroundStyle(filled ? WorkbenchPalette.gold : Darkroom.tertiary.opacity(0.75))
                                            .frame(width: 13, height: 16)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1.5)
                            .background(
                                RoundedRectangle(cornerRadius: DarkroomMetrics.radiusBadge)
                                    .fill(Darkroom.canvas.opacity(0.80))
                            )
                            .fixedSize()
                        }
                    }
                    .padding(6)
                }
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: url.lastPathComponent)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(isSelected ? Color.white.opacity(0.98) : Darkroom.text)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(url.lastPathComponent)

                Text(verbatim: dimsCaption)
                    .font(.system(size: 10, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(Darkroom.tertiary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(isSelected ? Darkroom.raised : Darkroom.card)
        }
        .background(Darkroom.card)
        .clipShape(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard))
        .overlay(alignment: .top) {
            if let accent = accentBarColor {
                Rectangle()
                    .fill(accent)
                    .frame(height: 2)
                    .clipShape(RoundedRectangle(cornerRadius: 1))
            }
        }
        .overlay(alignment: .leading) {
            if let accent = accentBarColor {
                Rectangle()
                    .fill(accent)
                    .frame(width: 2)
                    .clipShape(RoundedRectangle(cornerRadius: 1))
            }
        }
        .overlay {
            if isHovered && !isSelected {
                RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard)
                    .fill(Color.white.opacity(0.03))
                    .allowsHitTesting(false)
            }
        }
        .opacity(isRejected ? 0.50 : 1.0)
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .onTapGesture {
            if NSApp.currentEvent?.clickCount == 2 {
                onDoubleClick()
            } else {
                onSingleClick()
            }
        }
        .contextMenu {
            Button("Open in Darkroom") { onOpenInDarkroom() }
            Button("Compare 2-Up with Current") { onCompareWithCurrent() }
                .disabled(!canCompareWithCurrent)
            Divider()
            Button("Pick (P)") { onSetFlag(.picked) }
            Button("Reject (X)") { onSetFlag(.rejected) }
            Button("Unflag (U)") { onSetFlag(.none) }
            Menu("Set Rating") {
                Button("No Rating (0)") { onSetRating(0) }
                Divider()
                ForEach(1...5, id: \.self) { star in
                    Button(String(repeating: "★", count: star)) { onSetRating(star) }
                }
            }
            Button("Set Condition…") { onRequestSetCondition() }
            Divider()
            Button("Reveal in Finder") { onRevealInFinder() }
        }
        .task(id: taskKey) {
            isLoading = (thumbResult == nil)
            let result = await LightboxThumbnailEngine.shared.thumbnail(
                for: url,
                maxEdgePx: thumbSize.maxEdgePx,
                lockedRecipe: lockedRecipe,
                recipeCacheKey: recipeCacheKey
            )
            guard !Task.isCancelled else { return }
            thumbResult = result
            isLoading = false
        }
    }
}
