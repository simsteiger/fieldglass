import AppKit
import SwiftUI
import UniformTypeIdentifiers
import FieldglassCore

// MARK: - Masks Manager (⇧⌘M)
//
// Calm, zero-redundancy workbench for multi-layer segmentation masks (DIPS, Cellpose / SAM, Threshold,
// Imported *_mask.tif, and Spatial masks) with direct per-object quantification and 2-way canvas curation.

private enum MaskCurationFilter: String, CaseIterable, Identifiable {
    case active = "Active"
    case flagged = "Flagged"
    case hidden = "Hidden"
    var id: String { rawValue }
}

private enum MaskRightPaneMode: String, CaseIterable, Identifiable, Hashable {
    case detail = "Detail"
    case summary = "Summary"
    case scatterGate = "Scatter & Gate"
    case compare = "Compare"
    var id: String { rawValue }
}

private enum MaskManagerConfirmation: Identifiable {
    case trashLayerFile(SegmentationMaskLayer)
    case clearAllMasks(count: Int)
    case eraseAllHidden(count: Int, layerName: String, autoSaveUpdatesSidecar: Bool)

    var id: String {
        switch self {
        case .trashLayerFile(let layer):
            return "trash-\(layer.id.uuidString)"
        case .clearAllMasks(let count):
            return "clear-\(count)"
        case .eraseAllHidden(let count, let layerName, let sidecar):
            return "erase-\(count)-\(layerName)-\(sidecar)"
        }
    }
}

struct MaskManagerView: View {
    let model: AppModel
    var initialCompareMode: Bool = false
    @ViewState private var editingLayerID: UUID? = nil
    @ViewState private var renameDraft = ""
    @ViewState private var renameDidCancel = false
    @ViewState private var selectedLayerIDs: Set<UUID> = []
    @ViewState private var lastClickedLayerID: UUID? = nil
    @ViewState private var armedTrashLayerID: UUID? = nil
    @ViewState private var armedTrashDisarmTask: Task<Void, Never>? = nil
    @ViewState private var pendingConfirmation: MaskManagerConfirmation? = nil
    @FocusState private var focusedRenameLayerID: UUID?
    @ViewState private var colorPickerLayerID: UUID? = nil
    @ViewState private var showExportPopover = false
    @ViewState private var showDisplayPopover = false
    @ViewState private var showSegmentPopover = false
    @ViewState private var showLayersOverflowPopover = false
    @ViewState private var showObjectActionsPopover = false
    @ViewState private var objectFilterText = ""
    @FocusState private var isObjectSearchFocused: Bool
    @ViewState private var curationFilter: MaskCurationFilter = .active
    @ViewState private var excludeBorderObjects: Bool = false
    @ViewState private var selectedObjectID: UInt32? = nil
    @ViewState private var selectedHiddenID: UInt32? = nil
    @ViewState private var scrollToRowID: String? = nil
    @ViewState private var scrollToRowToken: Int = 0
    @ViewState private var tableSortSpec: ScientificSortSpec? = ScientificSortSpec(columnID: "id", direction: .ascending)
    @ViewState private var hiddenSortSpec: ScientificSortSpec? = ScientificSortSpec(columnID: "id", direction: .ascending)
    @ViewState private var summarySortSpec: ScientificSortSpec? = nil
    @ViewState private var paneMode: MaskRightPaneMode
    @ViewState private var compareState = SegmentationCompareState()
    @ViewState private var additionalLayerStatsCache: [MaskStatsSummary] = []
    @ViewState private var additionalLayerStatsKey: String = ""
    @ViewState private var additionalLayerStatsToken: Int = 0
    @ViewState private var multiLayerSummaryTask: Task<Void, Never>? = nil

    // Memoized object table, sorted rows, and summary cache (avoids rebuilding & re-sorting on every body pass)
    @ViewState private var cachedObjectTableColumns: [ScientificTableColumn] = []
    @ViewState private var cachedObjectTableByRowID: [String: MaskObjectStat] = [:]
    @ViewState private var cachedSortedRows: [ScientificTableRow] = []
    @ViewState private var cachedSortedObjects: [MaskObjectStat] = []
    @ViewState private var cachedObjectTableKey: String = ""
    @ViewState private var cachedObjectSummary: SummaryTableResult? = nil
    @ViewState private var cachedObjectSummaryKey: String = ""
    @ViewState private var cachedScatterStats: MaskStatsSummary? = nil
    @ViewState private var cachedScatterLayerID: UUID? = nil

    init(model: AppModel, initialCompareMode: Bool = false) {
        self.model = model
        self.initialCompareMode = initialCompareMode
        self._paneMode = ViewState(initialValue: (initialCompareMode && model.maskLayers.count >= 2) ? .compare : .detail)
    }

    private var needsMultiLayerSummary: Bool {
        model.sharedSummaryConfig.grouping == .byMaskLayer
            || model.sharedSummaryConfig.grouping == .byLayerAndChannel
            || model.sharedSummaryConfig.grouping == .perMaskLayerPivot
            || model.sharedSummaryConfig.grouping == .perMaskObjectPivot
    }

    private static func uint32SetSignature(_ ids: Set<UInt32>) -> String {
        guard !ids.isEmpty else { return "0" }
        var hash: UInt64 = 14695981039346656037
        for v in ids.sorted() {
            hash ^= UInt64(v)
            hash &*= 1099511628211
        }
        return "\(ids.count):\(hash)"
    }

    private var multiLayerSummaryKey: String {
        guard needsMultiLayerSummary else {
            return "off|\(model.sharedSummaryConfig.grouping.rawValue)"
        }
        let activeID = model.activeMaskLayer?.id
        let others = model.maskLayers.filter { $0.id != activeID && $0.isVisible }
        let sig = others.map { layer in
            let exclSig = Self.uint32SetSignature(layer.excludedCellIDs)
            let flagSig = Self.uint32SetSignature(layer.flaggedCellIDs)
            let has32 = model.maskPlanes32ByID[layer.id] != nil ? 1 : 0
            return "\(layer.id.uuidString):\(layer.name):\(layer.objectCount):e=\(exclSig):f=\(flagSig):p32=\(has32)"
        }.joined(separator: "|")
        let roiSig = model.managedROIs.map { "\($0.id.uuidString):\($0.isVisible ? 1 : 0):\($0.name)" }.joined(separator: ",")
        let selROISig = model.effectiveSelectedROIIDs.map(\.uuidString).sorted().joined(separator: ",")
        let spotRunID = model.activeSpotiflowRunID ?? ""
        let spotThreshStr = String(format: "%.3f", model.spotProbThreshold)
        let hiddenSpotSig = model.hiddenSpotChannels.sorted().joined(separator: ",")
        let perChThreshSig = model.spotChannelThresholds.keys.sorted().map { ch in
            "\(ch)=\(String(format: "%.3f", model.spotChannelThresholds[ch] ?? model.spotProbThreshold))"
        }.joined(separator: ",")
        let spotSig = "\(spotRunID):\(model.spotRevisionToken):\(model.allSpotiflowRuns.count):\(model.hiddenSpotLayerIDs.count):\(spotThreshStr):\(hiddenSpotSig):\(perChThreshSig):\(model.spotCellFilter.rawValue)"
        return "\(model.sharedSummaryConfig.grouping.rawValue)|\(model.maskStatsScope.rawValue)|\(model.roiGeometryRevision)|\(roiSig)|\(selROISig)|\(curationFilter.rawValue)|\(excludeBorderObjects ? 1 : 0)|\(objectFilterText)|\(model.imagePixelGeneration)|\(model.showRaw ? 1 : 0)|\(model.maskLayerVersionToken)|\(sig)|\(spotSig)"
    }

    private var objectTableCacheKey: String {
        let statsSig: String = {
            guard let s = model.lastMaskStats else { return "nil" }
            let fp = model.lastMaskStatsFingerprint ?? ""
            let hasStatsCTCF = s.objects.contains { $0.channels.contains { $0.ctcf != nil || $0.correctedMean != nil } } ? 1 : 0
            let hasCalPerim = s.objects.contains { $0.perimeterUm != nil } ? 1 : 0
            return "\(s.objectCount)|\(s.totalAreaPx)|\(s.layerName)|\(s.scopeLabel)|\(s.channelLabels.count)|\(String(format: "%.3f", s.elapsedMs))|\(fp)|\(hasStatsCTCF)|\(hasCalPerim)"
        }()
        let sortSig = tableSortSpec.map { "\($0.columnID):\($0.direction.rawValue)" } ?? "none"
        let tintSig = model.bundle?.channels.map(\.display.tint.name).joined(separator: ",") ?? ""
        let classNamesSig = (1...8).map { "\($0)=\(model.counterClassName(for: $0))" }.joined(separator: ",")
        let predElapsed = model.lastActivePhenotypeResult.map { String(format: "%.3f", $0.elapsedMs) } ?? "nil"
        return "\(statsSig)|\(model.maskLayerVersionToken)|\(model.imagePixelGeneration)|\(model.showRaw ? 1 : 0)|\(model.hasBackgroundROI ? 1 : 0)|\(curationFilter.rawValue)|\(excludeBorderObjects ? 1 : 0)|\(objectFilterText)|\(sortSig)|\(tintSig)|\(classNamesSig)|\(model.manualCellLabelCountOnActiveLayer)|\(model.predictedCellCountOnActiveLayer)|\(predElapsed)"
    }

    private var objectSummaryCacheKey: String {
        let sumSig = model.sharedSummaryConfig.cacheSignature
        let extraSig = needsMultiLayerSummary
            ? "\(multiLayerSummaryKey)|\(additionalLayerStatsKey):\(additionalLayerStatsCache.count)"
            : "single"
        let hasCellTable = (model.bundle?.cellTable != nil) ? 1 : 0
        return "\(objectTableCacheKey)||\(sumSig)|\(extraSig)|\(hasCellTable)"
    }

    private var isLabelMask: Bool {
        model.bundle?.isLabelMask == true
    }

    private var modelSelectedCellID32: UInt32? {
        model.selectedCellID32 ?? model.selectedCellID.map(UInt32.init)
    }

    private var confirmationAlertTitle: String {
        switch pendingConfirmation {
        case .trashLayerFile(let layer):
            return model.isProtectedMaskLayer(layer)
                ? "Move Primary Mask File to Trash?"
                : "Move Mask File to Trash?"
        case .clearAllMasks(let count):
            return "Clear All \(count) Mask Layer\(count == 1 ? "" : "s")?"
        case .eraseAllHidden(let count, _, _):
            return "Erase All \(count) Hidden Object\(count == 1 ? "" : "s")?"
        case nil:
            return ""
        }
    }

    var body: some View {
        attachKeyboardObservers(attachSecondaryObservers(attachPrimaryObservers(rootContent)))
            .alert(
                confirmationAlertTitle,
                isPresented: Binding(
                    get: { pendingConfirmation != nil },
                    set: { if !$0 { pendingConfirmation = nil } }
                ),
                presenting: pendingConfirmation
            ) { confirmation in
                switch confirmation {
                case .trashLayerFile(let layer):
                    Button("Move File to Trash", role: .destructive) {
                        pendingConfirmation = nil
                        model.trashMaskLayerFile(layer.id)
                    }
                    Button("Remove from View Only") {
                        pendingConfirmation = nil
                        model.removeMaskLayer(layer.id)
                    }
                    Button("Cancel", role: .cancel) {
                        pendingConfirmation = nil
                    }
                case .clearAllMasks:
                    Button("Clear All Masks", role: .destructive) {
                        pendingConfirmation = nil
                        model.clearAllMaskLayers()
                    }
                    Button("Cancel", role: .cancel) {
                        pendingConfirmation = nil
                    }
                case .eraseAllHidden:
                    Button("Erase All Hidden", role: .destructive) {
                        pendingConfirmation = nil
                        selectedHiddenID = nil
                        model.eraseHiddenMaskCells()
                        curationFilter = .active
                    }
                    Button("Cancel", role: .cancel) {
                        pendingConfirmation = nil
                    }
                }
            } message: { confirmation in
                switch confirmation {
                case .trashLayerFile(let layer):
                    let fname = layer.url?.lastPathComponent ?? layer.name
                    let folder = layer.url?.deletingLastPathComponent().lastPathComponent ?? ""
                    let location = folder.isEmpty ? "" : " in \(folder)/"
                    if model.isProtectedMaskLayer(layer) {
                        Text(verbatim: "“\(fname)”\(location) is an upstream or external segmentation mask. Moving it to Trash is recoverable via Finder Trash, or you can safely remove it from Fieldglass without touching the file.")
                    } else {
                        Text(verbatim: "“\(fname)”\(location) is a mask file on disk. Moving it to Trash removes the layer and moves the TIFF to Finder Trash, or you can remove it from view only.")
                    }
                case .clearAllMasks(let count):
                    Text(verbatim: "Removes all \(count) mask layer\(count == 1 ? "" : "s") from this session without deleting original files on disk (⌘Z to undo).")
                case .eraseAllHidden(let count, let layerName, let autoSaveUpdatesSidecar):
                    if autoSaveUpdatesSidecar {
                        Text(verbatim: "Erases all \(count) hidden object\(count == 1 ? "" : "s") from “\(layerName)”. Auto-Save is ON and will update the Fieldglass sidecar TIFF in _fieldglass_masks/ on disk (⌘Z still undoes).")
                    } else {
                        Text(verbatim: "Erases all \(count) hidden object\(count == 1 ? "" : "s") from “\(layerName)” in this session (⌘Z to undo; disk files are untouched).")
                    }
                }
            }
    }

    private var rootContent: some View {
        VStack(spacing: 0) {
            headerBar
            Divider().overlay(Darkroom.hairline)
            HStack(spacing: 0) {
                layersPane
                    .frame(width: 304)
                    .clipped()
                Divider().overlay(Darkroom.hairline)
                objectStatsPane
                    .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Darkroom.canvas)
        .preferredColorScheme(.dark)
        .onAppear {
            model.syncMaskLayersFromBundle()
            selectedObjectID = modelSelectedCellID32
            if compareState.lastLoadToken != nil && compareState.lastLoadToken != model.loadToken {
                compareState.resetForDatasetChange()
            }
            compareState.lastLoadToken = model.loadToken
            if initialCompareMode && model.maskLayers.count >= 2 && curationFilter != .hidden && !model.pendingOpenMaskScatterTab {
                paneMode = .compare
            }
            if model.pendingOpenMaskScatterTab {
                model.pendingOpenMaskScatterTab = false
                if curationFilter == .hidden { curationFilter = .active }
                paneMode = .scatterGate
            }
            if model.pendingOpenMaskCompareTab {
                model.pendingOpenMaskCompareTab = false
                if curationFilter == .hidden { curationFilter = .active }
                if model.maskLayers.count >= 2 {
                    paneMode = .compare
                } else {
                    model.flashStatus("Load at least 2 mask layers to compare segmentations")
                }
            }
            model.registerSubwindowEscapeHandler(for: .maskManager) {
                if armedTrashLayerID != nil {
                    disarmTrashLayer()
                    return true
                }
                return false
            }
            if model.lastMaskStats == nil && !model.maskLayers.isEmpty && !model.isExtractingMaskStats {
                model.extractActiveMaskStats()
            }
            refreshObjectTableCache()
            refreshMultiLayerSummaryIfNeeded()
        }
        .onDisappear {
            model.unregisterSubwindowEscapeHandler(for: .maskManager)
            disarmTrashLayer()
            compareState.cancelComputation()
            multiLayerSummaryTask?.cancel()
            multiLayerSummaryTask = nil
        }
        .onExitCommand {
            if armedTrashLayerID != nil {
                disarmTrashLayer()
            }
        }
    }

    private func attachPrimaryObservers<V: View>(_ content: V) -> some View {
        content
            .onChange(of: modelSelectedCellID32) { _, newID in
                selectedObjectID = newID
            }
            .onChange(of: model.pendingOpenMaskScatterTab) { _, shouldOpen in
                guard shouldOpen else { return }
                model.pendingOpenMaskScatterTab = false
                if curationFilter == .hidden { curationFilter = .active }
                paneMode = .scatterGate
            }
            .onChange(of: model.pendingOpenMaskCompareTab) { _, shouldOpen in
                guard shouldOpen else { return }
                model.pendingOpenMaskCompareTab = false
                if curationFilter == .hidden { curationFilter = .active }
                if model.maskLayers.count >= 2 {
                    paneMode = .compare
                } else {
                    model.flashStatus("Load at least 2 mask layers to compare segmentations")
                }
            }
            .onChange(of: model.maskLayers.count) { _, newCount in
                if newCount < 2 && paneMode == .compare {
                    paneMode = .detail
                }
            }
            .onChange(of: model.activeMaskLayerID) { _, newID in
                if selectedLayerIDs.count <= 1 {
                    selectedLayerIDs = newID.map { [$0] } ?? []
                    lastClickedLayerID = newID
                }
                selectedObjectID = nil
                selectedHiddenID = nil
                cachedScatterStats = nil
                cachedScatterLayerID = nil
                model.setSelectedCell(id32: nil)
                if model.lastMaskStats == nil && model.activeMaskLayer != nil && !model.isExtractingMaskStats {
                    model.extractActiveMaskStats()
                }
                refreshMultiLayerSummaryIfNeeded()
            }
            .onChange(of: model.loadToken) { _, newToken in
                disarmTrashLayer()
                pendingConfirmation = nil
                compareState.resetForDatasetChange()
                compareState.lastLoadToken = newToken
                curationFilter = .active
                if model.maskLayers.count < 2 {
                    paneMode = .detail
                }
                selectedObjectID = nil
                selectedHiddenID = nil
                editingLayerID = nil
                renameDidCancel = false
                colorPickerLayerID = nil
                showObjectActionsPopover = false
                cachedScatterStats = nil
                cachedScatterLayerID = nil
                selectedLayerIDs = model.activeMaskLayerID.map { [$0] } ?? []
                lastClickedLayerID = model.activeMaskLayerID
            }
            .onChange(of: model.maskLayers.isEmpty) { _, isEmpty in
                if isEmpty {
                    disarmTrashLayer()
                    pendingConfirmation = nil
                    compareState.resetForDatasetChange()
                    curationFilter = .active
                    paneMode = .detail
                    selectedObjectID = nil
                    selectedHiddenID = nil
                    editingLayerID = nil
                    renameDidCancel = false
                    colorPickerLayerID = nil
                    showObjectActionsPopover = false
                    cachedScatterStats = nil
                    cachedScatterLayerID = nil
                    selectedLayerIDs = []
                    lastClickedLayerID = nil
                }
            }
            .onChange(of: model.maskLayers.map(\.id)) { _, ids in
                let valid = Set(ids)
                if !selectedLayerIDs.isSubset(of: valid) {
                    selectedLayerIDs = selectedLayerIDs.intersection(valid)
                }
                if let last = lastClickedLayerID, !valid.contains(last) {
                    lastClickedLayerID = nil
                }
                if let armed = armedTrashLayerID, !valid.contains(armed) {
                    disarmTrashLayer()
                }
            }
            .onChange(of: model.imagePixelGeneration) { _, _ in
                selectedObjectID = modelSelectedCellID32
                if !model.maskLayers.isEmpty {
                    model.extractActiveMaskStats()
                }
            }
            .onChange(of: model.showRaw) { _, _ in
                if !model.maskLayers.isEmpty {
                    model.extractActiveMaskStats()
                }
            }
    }

    private func attachSecondaryObservers<V: View>(_ content: V) -> some View {
        content
            .onChange(of: model.roiGeometryRevision) { _, _ in
                let hasStaleCTCF = !model.hasBackgroundROI && (model.lastMaskStats?.objects.contains { obj in
                    obj.channels.contains { $0.ctcf != nil || $0.correctedMean != nil }
                } == true)
                if (model.maskStatsScope != .fullImage || model.hasBackgroundROI || hasStaleCTCF) && !model.maskLayers.isEmpty {
                    model.extractActiveMaskStats()
                }
                refreshMultiLayerSummaryIfNeeded()
            }
            .onChange(of: focusedRenameLayerID) { oldID, newID in
                if let lostID = oldID, newID != lostID, editingLayerID == lostID {
                    if !renameDidCancel {
                        model.renameMaskLayer(lostID, to: renameDraft)
                    }
                    editingLayerID = nil
                    renameDidCancel = false
                }
            }
            .onChange(of: multiLayerSummaryKey) { _, _ in
                refreshMultiLayerSummaryIfNeeded()
            }
            .onChange(of: objectSummaryCacheKey) { _, _ in
                refreshObjectTableCache()
            }
    }

    private func attachKeyboardObservers<V: View>(_ content: V) -> some View {
        content
            .onChange(of: model.focusSearchSignal) { _, _ in
                guard model.focusSearchTargetKind == .maskManager else { return }
                isObjectSearchFocused = true
            }
            .onChange(of: model.maskStepRowSignal) { _, _ in
                stepSelectedObjectRow(delta: model.maskStepRowDelta)
            }
            .onChange(of: model.maskDeleteKeySignal) { _, _ in
                guard !isObjectSearchFocused, focusedRenameLayerID == nil else { return }
                if curationFilter == .hidden {
                    if let hid = selectedHiddenID {
                        selectedHiddenID = nil
                        model.toggleExcludeMaskCell(hid)
                    }
                } else if let objID = selectedObjectID ?? modelSelectedCellID32 {
                    selectedObjectID = nil
                    model.toggleExcludeMaskCell(objID)
                }
            }
            .onChange(of: model.maskLayerDeleteKeySignal) { _, _ in
                guard !isObjectSearchFocused, focusedRenameLayerID == nil, !isLabelMask else { return }
                let targetIDs: Set<UUID>
                if !selectedLayerIDs.isEmpty {
                    targetIDs = selectedLayerIDs
                } else if let active = model.activeMaskLayer?.id {
                    targetIDs = [active]
                } else {
                    return
                }
                selectedLayerIDs = []
                lastClickedLayerID = nil
                model.removeMaskLayers(targetIDs, trashGeneratedFiles: true)
            }
    }

    private func stepSelectedObjectRow(delta rawDelta: Int) {
        let delta = rawDelta >= 0 ? 1 : -1
        if curationFilter == .hidden {
            let allHiddenIDs = (model.activeMaskLayer?.excludedCellIDs ?? []).sorted()
            let visibleHidden = filteredHiddenIDs(allHiddenIDs)
            let activeLayerName = model.activeMaskLayer?.name ?? model.lastMaskStats?.layerName ?? "Primary Mask"
            let hiddenRows = ScientificDataTableSorter.sort(
                buildHiddenTableModel(hiddenIDs: visibleHidden, layerName: activeLayerName).rows,
                by: hiddenSortSpec
            )
            guard !hiddenRows.isEmpty else { return }
            let nextIdx: Int = {
                if let cur = selectedHiddenID,
                   let curIdx = hiddenRows.firstIndex(where: { $0.id == "\(cur)" }) {
                    return min(max(0, curIdx + delta), hiddenRows.count - 1)
                }
                return delta > 0 ? 0 : (hiddenRows.count - 1)
            }()
            if let cid = UInt32(hiddenRows[nextIdx].id) {
                selectedHiddenID = cid
                scrollToRowID = hiddenRows[nextIdx].id
                scrollToRowToken &+= 1
            }
            return
        }

        guard paneMode == .detail, !cachedSortedRows.isEmpty else { return }
        let currentID = selectedObjectID ?? modelSelectedCellID32
        let nextIdx: Int = {
            if let cur = currentID,
               let curIdx = cachedSortedRows.firstIndex(where: { $0.id == "\(cur)" }) {
                return min(max(0, curIdx + delta), cachedSortedRows.count - 1)
            }
            return delta > 0 ? 0 : (cachedSortedRows.count - 1)
        }()
        let nextRow = cachedSortedRows[nextIdx]
        if let obj = cachedObjectTableByRowID[nextRow.id] {
            selectedObjectID = obj.id
            model.setSelectedCell(id32: obj.id)
            if !model.showMasks { model.showMasks = true }
            model.requestRedraw()
            scrollToRowID = nextRow.id
            scrollToRowToken &+= 1
        }
    }

    private func refreshObjectTableCache() {
        let tableKey = objectTableCacheKey
        let summaryKey = objectSummaryCacheKey
        let stats = model.lastMaskStats

        if tableKey != cachedObjectTableKey {
            let objects = filteredObjects
            let chLabels = stats?.channelLabels ?? (model.bundle?.channels.map(\.label) ?? [])
            let table = buildObjectTableModel(objects: objects, chLabels: chLabels)
            let sortedRows = ScientificDataTableSorter.sort(table.rows, by: tableSortSpec)
            let sortedObjs = sortedRows.compactMap { table.objectByRowID[$0.id] }
            cachedObjectTableColumns = table.columns
            cachedObjectTableByRowID = table.objectByRowID
            cachedSortedRows = sortedRows
            cachedSortedObjects = sortedObjs
            cachedObjectTableKey = tableKey
        }

        if summaryKey != cachedObjectSummaryKey {
            let extraSummaries: [MaskStatsSummary] = (needsMultiLayerSummary && additionalLayerStatsKey == multiLayerSummaryKey)
                ? additionalLayerStatsCache
                : []
            cachedObjectSummary = stats.map { s in
                let filteredSummary = buildFilteredMaskStatsSummary(from: s, objects: cachedSortedObjects)
                return SummaryTableEngine.summarizeMaskObjects(
                    filteredSummary,
                    additionalLayers: extraSummaries,
                    cellTable: model.bundle?.cellTable,
                    config: model.sharedSummaryConfig
                )
            }
            cachedObjectSummaryKey = summaryKey
        }

        let activeLayerID = model.activeMaskLayer?.id
        if model.maskLayers.isEmpty || (cachedScatterLayerID != nil && cachedScatterLayerID != activeLayerID) {
            cachedScatterStats = nil
            cachedScatterLayerID = nil
        }
        if let s = stats, !model.maskLayers.isEmpty {
            cachedScatterStats = buildFilteredMaskStatsSummary(from: s, objects: cachedSortedObjects)
            cachedScatterLayerID = activeLayerID
        }
    }

    private func armTrashLayer(_ layerID: UUID) {
        armedTrashDisarmTask?.cancel()
        armedTrashLayerID = layerID
        armedTrashDisarmTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            if armedTrashLayerID == layerID {
                armedTrashLayerID = nil
                armedTrashDisarmTask = nil
            }
        }
    }

    private func disarmTrashLayer() {
        armedTrashDisarmTask?.cancel()
        armedTrashDisarmTask = nil
        armedTrashLayerID = nil
    }

    private func beginRename(for layer: SegmentationMaskLayer) {
        if let prevID = editingLayerID, prevID != layer.id, !renameDidCancel {
            model.renameMaskLayer(prevID, to: renameDraft)
        }
        renameDidCancel = false
        renameDraft = layer.name
        editingLayerID = layer.id
        focusedRenameLayerID = layer.id
    }

    private func refreshMultiLayerSummaryIfNeeded() {
        multiLayerSummaryTask?.cancel()
        guard needsMultiLayerSummary,
              model.maskLayers.count > 1,
              let b = model.bundle,
              !model.isDepthColorProjectionActive else {
            if !additionalLayerStatsCache.isEmpty { additionalLayerStatsCache = [] }
            if !additionalLayerStatsKey.isEmpty { additionalLayerStatsKey = "" }
            return
        }
        let activeID = model.activeMaskLayer?.id
        let otherLayers = model.maskLayers.filter { $0.id != activeID && $0.isVisible }
        let key = multiLayerSummaryKey
        guard !otherLayers.isEmpty else {
            additionalLayerStatsCache = []
            additionalLayerStatsKey = key
            return
        }
        if key == additionalLayerStatsKey && !additionalLayerStatsCache.isEmpty {
            return
        }

        let resolved = model.resolveROIsForScope(model.maskStatsScope)
        let rawFlag = model.showRaw
        let bgMeans: [Int: Double]? = model.hasBackgroundROI ? model.backgroundMeanByChannel : nil
        let spots = model.effectiveSpotiflow != nil ? model.filteredSpotiflowSpots(ignoringImageSync: true) : nil
        let planes32Snapshot = model.resolvedMaskPlanes32ByID()
        let activeCuration = curationFilter
        let excludeBorder = excludeBorderObjects
        let filterQuery = objectFilterText
        let classNamesSnap = model.counterClassNames
        additionalLayerStatsToken &+= 1
        let token = additionalLayerStatsToken

        multiLayerSummaryTask = Task {
            let summaries = await Task.detached(priority: .userInitiated) { () -> [MaskStatsSummary] in
                otherLayers.map { layer in
                    let extracted: MaskStatsSummary
                    if let plane32 = planes32Snapshot[layer.id],
                       plane32.width == layer.plane.width,
                       plane32.height == layer.plane.height {
                        extracted = MaskStatsEngine.extract(
                            maskPlane32: plane32,
                            layerName: layer.name,
                            bundle: b,
                            showRaw: rawFlag,
                            scopeROIs: resolved.rois,
                            scopeLabel: resolved.label,
                            spots: spots,
                            excludedIDs: layer.excludedCellIDs,
                            flaggedIDs: layer.flaggedCellIDs,
                            backgroundMeanByChannel: bgMeans,
                            cellClasses: layer.cellClasses,
                            counterClassNames: classNamesSnap,
                            predictedCellIDs: layer.predictedCellIDs,
                            predictedCellConfidences: layer.predictedCellConfidences
                        )
                    } else {
                        extracted = MaskStatsEngine.extract(
                            maskPlane: layer.plane,
                            layerName: layer.name,
                            bundle: b,
                            showRaw: rawFlag,
                            scopeROIs: resolved.rois,
                            scopeLabel: resolved.label,
                            spots: spots,
                            excludedIDs: layer.excludedCellIDs,
                            flaggedIDs: layer.flaggedCellIDs,
                            backgroundMeanByChannel: bgMeans,
                            cellClasses: layer.cellClasses,
                            counterClassNames: classNamesSnap,
                            predictedCellIDs: layer.predictedCellIDs,
                            predictedCellConfidences: layer.predictedCellConfidences
                        )
                    }
                    let matchingObjects = Self.filterMaskObjects(
                        extracted.objects,
                        curationFilter: activeCuration,
                        excludeBorder: excludeBorder,
                        query: filterQuery,
                        cellClasses: layer.cellClasses,
                        classNames: classNamesSnap
                    )
                    return Self.buildFilteredSummary(from: extracted, objects: matchingObjects)
                }
            }.value
            await MainActor.run {
                guard token == additionalLayerStatsToken, !Task.isCancelled else { return }
                additionalLayerStatsCache = summaries
                additionalLayerStatsKey = key
            }
        }
    }

    // MARK: Header Bar

    private var headerBar: some View {
        ViewThatFits(in: .horizontal) {
            maskHeaderRow(compact: false)
            maskHeaderRow(compact: true)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Darkroom.sidebar)
    }

    private func maskHeaderRow(compact: Bool) -> some View {
        HStack(spacing: compact ? 6 : 8) {
            Image(systemName: "circle.hexagongrid")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Darkroom.secondary)
            Text("Masks")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Darkroom.text)
                .lineLimit(1)
                .fixedSize()

            Divider().frame(height: 16).overlay(Darkroom.hairline)

            if !isLabelMask {
                Button {
                    showSegmentPopover.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "brain.head.profile").font(.system(size: 10.5))
                        Text("Segment…")
                        Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold))
                    }
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                .fixedSize()
                .disabled(model.bundle == nil)
                .help("Segment a new mask layer, merge ROI into active layer, or create from Threshold")
                .popover(isPresented: $showSegmentPopover, arrowEdge: .bottom) {
                    let hasAreaROIs = model.managedROIs.contains {
                        $0.isVisible && $0.type.isClosedArea && !$0.isBackground && !$0.isCellCounter
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        exportMenuRow(
                            title: "New Cellpose / SAM Layer…",
                            symbol: "square.stack.3d.up",
                            enabled: model.bundle != nil
                        ) {
                            showSegmentPopover = false
                            model.openCellposeForActiveRegion(
                                restrictToROI: false,
                                scope: hasAreaROIs ? .allManagedROIs : .fullImage,
                                outputMode: .addNewLayer
                            )
                        }
                        exportMenuRow(
                            title: "Segment ROI & Merge into Active…",
                            symbol: "plus.circle",
                            enabled: model.bundle != nil && model.activeMaskLayer != nil
                        ) {
                            showSegmentPopover = false
                            model.openCellposeForActiveRegion(
                                restrictToROI: true,
                                scope: model.effectiveSelectedROIIDs.count > 1 ? .selectedROIs : .activeRegion,
                                outputMode: .mergeIntoActive
                            )
                        }
                        Divider().overlay(Darkroom.hairline).padding(.vertical, 2)
                        exportMenuRow(
                            title: "Create from Threshold…",
                            symbol: "waveform.path.ecg",
                            enabled: model.bundle != nil
                        ) {
                            showSegmentPopover = false
                            model.analysisStudioTab = .threshold
                            model.openAnalysisStudio()
                        }
                    }
                    .padding(8)
                    .frame(width: 248)
                    .background(Darkroom.card)
                    .preferredColorScheme(.dark)
                }

                Button {
                    model.presentImportMaskLayerPanel()
                } label: {
                    Label("Import…", systemImage: "square.and.arrow.down")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .fixedSize()
                .disabled(model.bundle == nil)
                .help("Import a label mask TIFF (*_mask.tif)")
            }

            if !model.maskLayers.isEmpty {
                Button {
                    model.openSpatialCompartments()
                } label: {
                    Label(compact ? "Comp." : "Compartments…", systemImage: "circle.lefthalf.filled.righthalf.striped.horizontal")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .fixedSize()
                .help("Configure spatial mask compartments (Inside A, Cytoplasm A−B, Overlap A∩B, Rim)")
            }

            Spacer(minLength: 6)

            Button {
                showExportPopover.toggle()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "square.and.arrow.up").font(.system(size: 10.5))
                    Text("Export")
                    Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold))
                }
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, active: showExportPopover))
            .fixedSize()
            .disabled(model.bundle == nil)
            .popover(isPresented: $showExportPopover, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 3) {
                    exportMenuRow(
                        title: "Save Active Mask .tif…",
                        symbol: "square.and.arrow.down",
                        enabled: model.activeMaskLayer != nil
                    ) {
                        showExportPopover = false
                        if let active = model.activeMaskLayer {
                            model.saveMaskLayer(active.id)
                        }
                    }
                    exportMenuRow(
                        title: "Save ROIs + Masks Bundle…",
                        symbol: "externaldrive.badge.plus",
                        enabled: model.bundle != nil
                    ) {
                        showExportPopover = false
                        model.presentSaveROIsAndMasksPackagePanel()
                    }
                    exportMenuRow(
                        title: "Export Measurements…",
                        symbol: "folder.badge.plus",
                        enabled: model.bundle != nil
                    ) {
                        showExportPopover = false
                        ExportDataBridge.presentDataBundleFolderExport(model: model)
                    }
                    Divider().overlay(Darkroom.hairline).padding(.vertical, 2)
                    exportMenuRow(
                        title: "Export Image…",
                        symbol: "photo",
                        enabled: model.bundle != nil
                    ) {
                        showExportPopover = false
                        if let active = model.activeMaskLayer {
                            model.selectMaskLayer(active.id)
                        }
                        model.presentExportPanel(mode: .imageFigure)
                    }
                }
                .padding(8)
                .frame(width: 236)
                .background(Darkroom.card)
                .preferredColorScheme(.dark)
            }

            WorkbenchWindowTrailingControls(model: model, kind: .maskManager)
        }
    }

    private func exportMenuRow(title: String, symbol: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 11))
                    .foregroundStyle(enabled ? Darkroom.secondary : Darkroom.tertiary)
                    .frame(width: 16)
                Text(verbatim: title)
                    .font(.system(size: 12))
                    .foregroundStyle(enabled ? Darkroom.text : Darkroom.tertiary)
                Spacer()
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }

    // MARK: Left Pane — Layer Stack & Overlay Style

    private var layersPane: some View {
        VStack(spacing: 0) {
            HStack(spacing: 5) {
                Text(verbatim: "Layers (\(model.maskLayers.count))")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Darkroom.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)

                if !isLabelMask {
                    Button {
                        showDisplayPopover.toggle()
                    } label: {
                        HStack(spacing: 3.5) {
                            Image(systemName: "slider.horizontal.3")
                                .font(.system(size: 10))
                            Text("Display")
                        }
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: showDisplayPopover))
                    .fixedSize()
                    .disabled(model.maskLayers.isEmpty)
                    .help("Mask render style and opacity")
                    .popover(isPresented: $showDisplayPopover, arrowEdge: .bottom) {
                        maskDisplayPopoverContent
                    }

                    DarkroomEyeToggle(
                        isVisible: model.showMasks,
                        bordered: true,
                        helpText: model.showMasks
                            ? "Masks visible on canvas — click to hide (M)"
                            : "Masks hidden — click to show (M)"
                    ) {
                        model.toggleMasks()
                    }
                    .fixedSize()
                    .disabled(model.maskLayers.isEmpty)
                }

                Button {
                    showLayersOverflowPopover.toggle()
                } label: {
                    ZStack(alignment: .topTrailing) {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 10.5, weight: .semibold))
                            .frame(width: 14, height: 14)
                        if model.hasRemovedDiscoveredMaskLayers {
                            Circle()
                                .fill(Darkroom.amber)
                                .frame(width: 4.5, height: 4.5)
                                .offset(x: 2, y: -1)
                        }
                    }
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: showLayersOverflowPopover))
                .fixedSize()
                .help(
                    !model.autoSaveROIsAndMasks && model.hasRemovedDiscoveredMaskLayers
                        ? "Layer actions · Auto-Save OFF · Restorable masks available"
                        : (model.hasRemovedDiscoveredMaskLayers
                           ? "Layer actions · Restorable masks available"
                           : (model.autoSaveROIsAndMasks
                              ? "Layer actions & Auto-Save (ON)"
                              : "Layer actions · Auto-Save ROIs & Masks is OFF"))
                )
                .popover(isPresented: $showLayersOverflowPopover, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 3) {
                        DarkroomSwitchToggle(
                            "Auto-Save Sidecar",
                            isOn: Binding(
                                get: { model.autoSaveROIsAndMasks },
                                set: { model.setAutoSaveROIsAndMasks($0) }
                            ),
                            helpText: "Automatically save ROI & mask edits to sidecar files next to the image",
                            fill: true
                        )

                        if model.hasRemovedDiscoveredMaskLayers {
                            exportMenuRow(
                                title: "Restore Discovered Masks",
                                symbol: "arrow.counterclockwise",
                                enabled: true
                            ) {
                                showLayersOverflowPopover = false
                                model.restoreDiscoveredMaskLayers()
                            }
                        }

                        if !isLabelMask && !model.maskLayers.isEmpty {
                            let emptyLayerIDs = Set(model.maskLayers.filter { $0.objectCount == 0 }.map(\.id))
                            let generatedLayerIDs = Set(model.maskLayers.filter { !model.isProtectedMaskLayer($0) && $0.url != nil }.map(\.id))
                            if !emptyLayerIDs.isEmpty || !generatedLayerIDs.isEmpty {
                                Divider().overlay(Darkroom.hairline).padding(.vertical, 2)
                            }
                            if !emptyLayerIDs.isEmpty {
                                exportMenuRow(
                                    title: "Remove Empty Layers (\(emptyLayerIDs.count))",
                                    symbol: "minus.circle",
                                    enabled: true
                                ) {
                                    showLayersOverflowPopover = false
                                    selectedLayerIDs.subtract(emptyLayerIDs)
                                    model.removeMaskLayers(emptyLayerIDs, trashGeneratedFiles: true)
                                }
                            }
                            if !generatedLayerIDs.isEmpty {
                                exportMenuRow(
                                    title: "Trash Generated Masks (\(generatedLayerIDs.count))",
                                    symbol: "trash",
                                    enabled: true
                                ) {
                                    showLayersOverflowPopover = false
                                    selectedLayerIDs.subtract(generatedLayerIDs)
                                    model.removeMaskLayers(generatedLayerIDs, trashGeneratedFiles: true)
                                }
                            }
                            Divider().overlay(Darkroom.hairline).padding(.vertical, 2)
                            Button {
                                showLayersOverflowPopover = false
                                pendingConfirmation = .clearAllMasks(count: model.maskLayers.count)
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: "trash")
                                        .font(.system(size: 11))
                                        .foregroundStyle(Darkroom.clipRed)
                                        .frame(width: 16)
                                    Text("Clear All Masks")
                                        .font(.system(size: 12))
                                        .foregroundStyle(Darkroom.clipRed)
                                    Spacer()
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(8)
                    .frame(width: 236)
                    .background(Darkroom.card)
                    .preferredColorScheme(.dark)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Darkroom.sidebar.opacity(0.6))

            Divider().overlay(Darkroom.hairline)

            if model.maskLayers.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "circle.hexagongrid")
                        .font(.system(size: 28, weight: .light))
                        .foregroundStyle(Darkroom.tertiary)
                    Text("No segmentation masks")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Darkroom.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("Use Segment… or Import… above to add a mask layer.")
                        .font(.system(size: 11))
                        .foregroundStyle(Darkroom.tertiary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 18)
                    if !isLabelMask && model.bundle != nil {
                        VStack(spacing: 6) {
                            if model.bundle?.maskURL != nil {
                                Button {
                                    model.toggleMasks()
                                } label: {
                                    HStack(spacing: 5) {
                                        if model.isMaskLoading {
                                            ProgressView().controlSize(.mini)
                                        } else {
                                            Image(systemName: "circle.hexagongrid")
                                        }
                                        Text(model.isMaskLoading ? "Loading Mask…" : "Load Mask")
                                    }
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true, active: true, fill: true))
                                .disabled(model.isMaskLoading)
                                .frame(maxWidth: 204)
                            }
                            if model.hasRemovedDiscoveredMaskLayers {
                                Button {
                                    model.restoreDiscoveredMaskLayers()
                                } label: {
                                    Label("Restore Discovered Masks", systemImage: "arrow.counterclockwise")
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true, fill: true))
                                .frame(maxWidth: 204)
                            }
                        }
                        .padding(.top, 2)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(model.maskLayers) { layer in
                            layerRow(layer)
                        }
                    }
                    .padding(8)
                }
            }

            Divider().overlay(Darkroom.hairline)
            if !isLabelMask && selectedLayerIDs.count >= 2 {
                let validSelected = model.maskLayers.filter { selectedLayerIDs.contains($0.id) }
                let generatedCount = validSelected.filter { !model.isProtectedMaskLayer($0) && $0.url != nil }.count
                HStack(spacing: 5) {
                    Text(verbatim: "\(validSelected.count) selected")
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Darkroom.text)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Button("Clear") {
                        selectedLayerIDs = []
                        lastClickedLayerID = nil
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .fixedSize()
                    Button("Remove") {
                        let ids = Set(validSelected.map(\.id))
                        selectedLayerIDs = []
                        lastClickedLayerID = nil
                        model.removeMaskLayers(ids, trashGeneratedFiles: false)
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .fixedSize()
                    .help("Remove \(validSelected.count) selected layers from view without deleting files (⌘Z to undo)")
                    if generatedCount > 0 {
                        Button {
                            let ids = Set(validSelected.map(\.id))
                            selectedLayerIDs = []
                            lastClickedLayerID = nil
                            model.removeMaskLayers(ids, trashGeneratedFiles: true)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "trash")
                                    .foregroundStyle(Darkroom.clipRed)
                                Text(verbatim: "Trash \(generatedCount)")
                            }
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
                        .fixedSize()
                        .help("Move \(generatedCount) Fieldglass-generated mask file(s) to Trash & remove selected layers (protected upstream files stay on disk · ⌘Z to undo)")
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Darkroom.card)
            } else {
                Text(verbatim: "⌘/⇧-click select · ⌘⌫ delete · 2×-click rename")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Darkroom.tertiary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Darkroom.sidebar.opacity(0.5))
            }
        }
        .background(Darkroom.sidebar.opacity(0.35))
    }

    private var maskDisplayPopoverContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Mask Display")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(Darkroom.text)

            VStack(alignment: .leading, spacing: 5) {
                Text("Style")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Darkroom.secondary)
                DarkroomSegmentedSwitch(
                    options: [(value: 0, title: "Both"), (value: 1, title: "Outlines"), (value: 2, title: "Solid")],
                    selection: model.maskRenderStyle,
                    compact: true,
                    fill: true
                ) { code in
                    model.setMaskRenderStyle(code)
                }
            }

            HStack(spacing: 8) {
                Text("Opacity")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Darkroom.secondary)
                Slider(
                    value: Binding(
                        get: { Double(model.maskOpacity) },
                        set: { model.setMaskOpacity(Float($0)) }
                    ),
                    in: 0.15...1.0
                )
                .controlSize(.mini)
                Text(verbatim: "\(Int((model.maskOpacity * 100).rounded()))%")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(Darkroom.secondary)
                    .monospacedDigit()
                    .frame(width: 36, alignment: .trailing)
            }
        }
        .padding(12)
        .frame(width: 268)
        .background(Darkroom.card)
        .preferredColorScheme(.dark)
    }

    private func layerRow(_ layer: SegmentationMaskLayer) -> some View {
        let isActive = model.activeMaskLayer?.id == layer.id
        let isMultiSelected = selectedLayerIDs.contains(layer.id)
        let isPerCellRainbow = !model.customColoredMaskLayerIDs.contains(layer.id)
        let flaggedCount = layer.flaggedCellIDs.subtracting(layer.excludedCellIDs).count
        let hiddenCount = layer.excludedCellIDs.count
        let col = Color(
            red: Double((layer.colorARGB >> 16) & 0xFF) / 255.0,
            green: Double((layer.colorARGB >> 8) & 0xFF) / 255.0,
            blue: Double(layer.colorARGB & 0xFF) / 255.0
        )
        let rainbowGradient = AngularGradient(
            colors: [.red, .yellow, .green, .cyan, .blue, .purple, .red],
            center: .center
        )
        return HStack(spacing: 7) {
            Button {
                colorPickerLayerID = (colorPickerLayerID == layer.id) ? nil : layer.id
            } label: {
                Circle()
                    .fill(isPerCellRainbow ? AnyShapeStyle(rainbowGradient) : AnyShapeStyle(col))
                    .opacity(isPerCellRainbow ? 0.82 : 1.0)
                    .frame(width: 11, height: 11)
                    .overlay(Circle().strokeBorder(Color.white.opacity(0.4), lineWidth: 0.8))
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Change layer tint or restore Per-Cell Rainbow colors")
            .popover(isPresented: Binding(
                get: { colorPickerLayerID == layer.id },
                set: { if !$0 { colorPickerLayerID = nil } }
            ), arrowEdge: .trailing) {
                VStack(alignment: .leading, spacing: 8) {
                    Button {
                        model.resetMaskLayerColorToPerCell(layer.id)
                        colorPickerLayerID = nil
                    } label: {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(rainbowGradient)
                                .opacity(0.82)
                                .frame(width: 12, height: 12)
                                .overlay(Circle().strokeBorder(Color.white.opacity(0.35), lineWidth: 0.7))
                            Text("Per-Cell Rainbow")
                                .font(.system(size: 11, weight: isPerCellRainbow ? .semibold : .medium))
                                .foregroundStyle(Darkroom.text)
                            Spacer(minLength: 6)
                            if isPerCellRainbow {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(Darkroom.text)
                            }
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 4.5)
                        .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl).fill(isPerCellRainbow ? Color.white.opacity(0.10) : Color.white.opacity(0.04)))
                        .overlay(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl).strokeBorder(Darkroom.hairline))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Color each cell with a distinct golden-ratio hue")

                    HStack(spacing: 6) {
                        ForEach(AppModel.roiPaletteNamed, id: \.argb) { sw in
                            let c = Color(
                                red: Double((sw.argb >> 16) & 0xFF) / 255.0,
                                green: Double((sw.argb >> 8) & 0xFF) / 255.0,
                                blue: Double(sw.argb & 0xFF) / 255.0
                            )
                            let isSelectedSwatch = !isPerCellRainbow && layer.colorARGB == sw.argb
                            Button {
                                model.setMaskLayerColor(layer.id, argb: sw.argb)
                                colorPickerLayerID = nil
                            } label: {
                                Circle().fill(c).frame(width: 16, height: 16)
                                    .overlay(Circle().strokeBorder(
                                        isSelectedSwatch ? Color.white : Color.white.opacity(0.2),
                                        lineWidth: isSelectedSwatch ? 2 : 0.8
                                    ))
                                    .frame(width: 20, height: 20)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help(sw.name)
                        }
                    }
                }
                .padding(9)
                .background(Darkroom.card)
                .preferredColorScheme(.dark)
            }

            VStack(alignment: .leading, spacing: 2) {
                if editingLayerID == layer.id {
                    TextField("Layer name", text: $renameDraft)
                        .textFieldStyle(.plain)
                        .font(.system(size: 11.5, weight: .semibold))
                        .focused($focusedRenameLayerID, equals: layer.id)
                        .onAppear {
                            renameDidCancel = false
                            focusedRenameLayerID = layer.id
                        }
                        .onSubmit {
                            renameDidCancel = false
                            model.renameMaskLayer(layer.id, to: renameDraft)
                            editingLayerID = nil
                            focusedRenameLayerID = nil
                        }
                        .onExitCommand {
                            renameDidCancel = true
                            editingLayerID = nil
                            focusedRenameLayerID = nil
                        }
                } else {
                    Text(verbatim: layer.name)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(Darkroom.text)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(layer.name)
                }

                HStack(spacing: 4) {
                    Text(verbatim: "\(Fmt.grouped(layer.activeObjectCount)) object\(layer.activeObjectCount == 1 ? "" : "s")")
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(Darkroom.secondary)
                        .lineLimit(1)
                        .layoutPriority(1)
                    Text(verbatim: "·")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(Darkroom.tertiary)
                        .fixedSize()
                    Text(verbatim: layer.source.rawValue)
                        .font(.system(size: 10, weight: .semibold, design: .rounded))
                        .foregroundStyle(Darkroom.secondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                    if let scope = layer.roiScopeLabel, !scope.isEmpty {
                        Text(verbatim: "·")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(Darkroom.tertiary)
                            .fixedSize()
                        Text(verbatim: scope)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(Darkroom.tertiary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }

                if flaggedCount > 0 || hiddenCount > 0 {
                    HStack(spacing: 4) {
                        if flaggedCount > 0 {
                            Text(verbatim: "\(flaggedCount) flagged")
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .foregroundStyle(Darkroom.amber)
                                .padding(.horizontal, 5).padding(.vertical, 1)
                                .background(Capsule().fill(Darkroom.amber.opacity(0.14)))
                        }
                        if hiddenCount > 0 {
                            Text(verbatim: "\(hiddenCount) hidden")
                                .font(.system(size: 10, weight: .medium, design: .monospaced))
                                .foregroundStyle(Darkroom.secondary)
                                .padding(.horizontal, 5).padding(.vertical, 1)
                                .background(Capsule().fill(Color.white.opacity(0.08)))
                        }
                    }
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 4) {
                if !isActive && !isLabelMask && model.activeMaskLayer != nil {
                    Button { model.mergeMaskLayerIntoActive(layer.id) } label: {
                        Image(systemName: "square.stack.3d.down.right")
                            .font(.system(size: 10.5))
                            .foregroundStyle(Darkroom.secondary)
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Merge \(layer.name) into active layer")
                }

                if !isLabelMask {
                    DarkroomEyeToggle(
                        isVisible: layer.isVisible && model.showMasks,
                        bordered: false,
                        helpText: (layer.isVisible && model.showMasks)
                            ? "Hide \(layer.name) on canvas"
                            : "Show \(layer.name) on canvas"
                    ) {
                        model.toggleMaskLayerVisibility(layer.id)
                    }

                    let isProtected = model.isProtectedMaskLayer(layer)
                    let canTrashGenerated = !isProtected && layer.url != nil
                    let isTrashArmed = canTrashGenerated && armedTrashLayerID == layer.id
                    if isTrashArmed {
                        Button {
                            disarmTrashLayer()
                            selectedLayerIDs.remove(layer.id)
                            model.trashMaskLayerFile(layer.id)
                        } label: {
                            Text("Trash?")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(Darkroom.clipRed)
                                .padding(.horizontal, 6)
                                .frame(height: 22)
                                .background(
                                    RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl)
                                        .fill(Darkroom.clipRed.opacity(0.16))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl)
                                        .strokeBorder(Darkroom.clipRed.opacity(0.55), lineWidth: 0.75)
                                )
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .fixedSize()
                        .help("Click again to move generated mask in _fieldglass_masks/ to Trash (Esc to cancel · ⌘Z to undo)")
                    } else {
                        Button {
                            if canTrashGenerated {
                                armTrashLayer(layer.id)
                            } else {
                                disarmTrashLayer()
                                selectedLayerIDs.remove(layer.id)
                                model.removeMaskLayer(layer.id)
                            }
                        } label: {
                            Image(systemName: canTrashGenerated ? "trash" : "xmark")
                                .font(.system(size: 10.5, weight: canTrashGenerated ? .regular : .semibold))
                                .foregroundStyle(Darkroom.tertiary)
                                .frame(width: 22, height: 22)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(canTrashGenerated
                            ? "Click once to arm, then click again to move generated mask in _fieldglass_masks/ to Trash (⌘Z to undo)"
                            : "Remove mask layer from view without deleting original file (⌘Z to undo)")
                    }
                }
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .background(isActive ? Color.white.opacity(0.10) : (isMultiSelected ? Color.white.opacity(0.065) : Darkroom.card))
        .overlay(alignment: .leading) {
            if isActive {
                Rectangle()
                    .fill(isPerCellRainbow ? Color.white.opacity(0.85) : col)
                    .frame(width: 2)
            } else if isMultiSelected {
                Rectangle()
                    .fill(Color.white.opacity(0.50))
                    .frame(width: 2)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard))
        .contentShape(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard))
        .onTapGesture(count: 2) {
            guard !isLabelMask, editingLayerID != layer.id else { return }
            disarmTrashLayer()
            beginRename(for: layer)
        }
        .onTapGesture(count: 1) {
            guard editingLayerID != layer.id else { return }
            if armedTrashLayerID != nil && armedTrashLayerID != layer.id {
                disarmTrashLayer()
            }
            let mods = NSEvent.modifierFlags
            if !isLabelMask && mods.contains(.command) {
                if selectedLayerIDs.isEmpty, let activeID = model.activeMaskLayer?.id {
                    selectedLayerIDs.insert(activeID)
                }
                if selectedLayerIDs.contains(layer.id) {
                    selectedLayerIDs.remove(layer.id)
                } else {
                    selectedLayerIDs.insert(layer.id)
                }
                lastClickedLayerID = layer.id
                return
            }
            if !isLabelMask && mods.contains(.shift),
               let anchorID = lastClickedLayerID ?? model.activeMaskLayer?.id,
               let aIdx = model.maskLayers.firstIndex(where: { $0.id == anchorID }),
               let bIdx = model.maskLayers.firstIndex(where: { $0.id == layer.id }) {
                let lo = min(aIdx, bIdx), hi = max(aIdx, bIdx)
                selectedLayerIDs = Set(model.maskLayers[lo...hi].map(\.id))
                lastClickedLayerID = layer.id
                return
            }
            selectedLayerIDs = [layer.id]
            lastClickedLayerID = layer.id
            guard !isActive || model.lastMaskStats == nil else { return }
            model.selectMaskLayer(layer.id)
            model.extractActiveMaskStats()
        }
        .contextMenu {
            Button("Rename…") {
                beginRename(for: layer)
            }
            Button("Save Mask .tif…") {
                model.saveMaskLayer(layer.id)
            }
            if !isActive && !isLabelMask && model.activeMaskLayer != nil {
                Button("Merge into Active") {
                    model.mergeMaskLayerIntoActive(layer.id)
                }
            }
            if !isLabelMask {
                Button(layer.excludedCellIDs.isEmpty ? "Duplicate Layer" : "Duplicate Clean Layer") {
                    model.duplicateMaskLayer(layer.id)
                }
                Button("Reset to Per-Cell Rainbow") {
                    model.resetMaskLayerColorToPerCell(layer.id)
                }
                .disabled(isPerCellRainbow)
                Divider()
                Button("Remove from View (Keep File)") {
                    model.removeMaskLayer(layer.id)
                }
                if let url = layer.url, FileManager.default.fileExists(atPath: url.path) {
                    let isProtected = model.isProtectedMaskLayer(layer)
                    Button(isProtected ? "Move File to Trash…" : "Move File to Trash", role: .destructive) {
                        if isProtected {
                            pendingConfirmation = .trashLayerFile(layer)
                        } else {
                            selectedLayerIDs.remove(layer.id)
                            model.trashMaskLayerFile(layer.id)
                        }
                    }
                }
            }
        }
    }

    // MARK: Right Pane — Direct Mask Object Quantification & Curation

    nonisolated private static func filterMaskObjects(
        _ objects: [MaskObjectStat],
        curationFilter: MaskCurationFilter,
        excludeBorder: Bool = false,
        query: String,
        cellClasses: [UInt32: Int] = [:],
        classNames: [Int: String] = [:]
    ) -> [MaskObjectStat] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return objects.filter { obj in
            if curationFilter == .flagged && !obj.isFlagged { return false }
            if excludeBorder && obj.touchesBorder { return false }
            guard !q.isEmpty else { return true }
            if "\(obj.id)".contains(q)
                || "#\(obj.id)".contains(q)
                || (obj.roiName?.lowercased().contains(q) == true) {
                return true
            }
            if let cls = cellClasses[obj.id] {
                let name = (classNames[cls]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                    ? classNames[cls]!
                    : CellCounterClassSummary.defaultClassName(forClass: cls)).lowercased()
                if name.contains(q) {
                    return true
                }
            }
            return false
        }
    }

    nonisolated private static func buildFilteredSummary(
        from stats: MaskStatsSummary,
        objects: [MaskObjectStat]
    ) -> MaskStatsSummary {
        guard objects.count != stats.objects.count else { return stats }
        let totalPx = objects.reduce(0) { $0 + $1.areaPx }
        let umAreas = objects.compactMap(\.areaUm2)
        let totalUm2: Double? = (!objects.isEmpty && umAreas.count == objects.count) ? umAreas.reduce(0, +) : nil
        return MaskStatsSummary(
            layerName: stats.layerName,
            scopeLabel: stats.scopeLabel,
            objectCount: objects.count,
            totalAreaPx: totalPx,
            totalAreaUm2: totalUm2,
            objects: objects,
            channelLabels: stats.channelLabels,
            elapsedMs: stats.elapsedMs
        )
    }

    private var filteredObjects: [MaskObjectStat] {
        guard let stats = model.lastMaskStats else { return [] }
        let classes = model.activeMaskLayer?.cellClasses ?? [:]
        var names: [Int: String] = [:]
        if !classes.isEmpty {
            for cls in 1...8 {
                names[cls] = model.counterClassName(for: cls)
            }
        }
        return Self.filterMaskObjects(
            stats.objects,
            curationFilter: curationFilter,
            excludeBorder: excludeBorderObjects,
            query: objectFilterText,
            cellClasses: classes,
            classNames: names
        )
    }

    private func filteredHiddenIDs(_ hiddenIDs: [UInt32]) -> [UInt32] {
        let q = objectFilterText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return hiddenIDs }
        return hiddenIDs.filter { cid in
            "\(cid)".contains(q) || "#\(cid)".contains(q)
        }
    }

    private func activeLayerAutoSaveUpdatesSidecar() -> Bool {
        guard model.autoSaveROIsAndMasks, let layer = model.activeMaskLayer else { return false }
        if let url = layer.url {
            return AppModel.isFieldglassGeneratedMaskURL(url)
        }
        return !model.isProtectedMaskLayer(layer)
    }

    private func confirmEraseMaskCell(_ cellID: UInt32) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Erase Cell #\(cellID)?"
        if activeLayerAutoSaveUpdatesSidecar() {
            alert.informativeText = "Removes Cell #\(cellID) from this mask layer. Auto-Save is ON and will update the Fieldglass sidecar TIFF in _fieldglass_masks/ on disk (⌘Z still undoes)."
        } else {
            alert.informativeText = "Removes Cell #\(cellID) from this mask layer in session (⌘Z to undo; disk files are untouched)."
        }
        alert.addButton(withTitle: "Erase")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn {
            if selectedObjectID == cellID {
                selectedObjectID = nil
                model.setSelectedCell(id32: nil)
            }
            if selectedHiddenID == cellID {
                selectedHiddenID = nil
            }
            model.eraseMaskCellPermanently(cellID)
        }
    }

    private func channelAccentColor(at idx: Int) -> Color? {
        guard let channels = model.bundle?.channels, channels.indices.contains(idx) else { return nil }
        return channels[idx].display.tint.color
    }

    private func shortChannelColumnHeader(_ label: String) -> String {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        if let range = trimmed.range(of: "·") {
            let after = trimmed[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            if !after.isEmpty { return after }
        }
        return trimmed
    }

    private static func formatGroupedDecimal(_ value: Double, decimals: Int = 1) -> String {
        let raw = String(format: "%.\(decimals)f", value)
        let isNegative = raw.hasPrefix("-")
        let body = isNegative ? raw.dropFirst() : raw[...]
        let dotIdx = body.firstIndex(of: ".")
        let intPart = dotIdx.map { body[..<$0] } ?? body
        guard intPart.count >= 4, intPart.allSatisfy(\.isASCII), intPart.allSatisfy(\.isNumber) else {
            return raw
        }
        var grouped = String()
        grouped.reserveCapacity(raw.count + (intPart.count - 1) / 3)
        if isNegative { grouped.append("-") }
        for (offset, ch) in intPart.enumerated() {
            if offset > 0 && (intPart.count - offset) % 3 == 0 {
                grouped.append(",")
            }
            grouped.append(ch)
        }
        if let dotIdx {
            grouped.append(contentsOf: body[dotIdx...])
        }
        return grouped
    }

    private func buildObjectTableModel(
        objects: [MaskObjectStat],
        chLabels: [String]
    ) -> (
        columns: [ScientificTableColumn],
        rows: [ScientificTableRow],
        objectByRowID: [String: MaskObjectStat]
    ) {
        let hasROI = objects.contains { $0.roiName != nil }
        let hasSpots = objects.contains { $0.spotCount != nil || $0.channels.contains { $0.spotCount != nil } }
        let hasCalibratedArea = objects.contains { $0.areaUm2 != nil }
        let hasCalibratedPerim = hasCalibratedArea && objects.contains { $0.perimeterUm != nil }
        let hasCTCF = model.hasBackgroundROI || objects.contains { obj in
            obj.channels.contains { $0.ctcf != nil || $0.correctedMean != nil }
        }

        let hasPredictedStatus = model.predictedCellCountOnActiveLayer > 0 || objects.contains(where: \.isPredictedClass)
        let activeCellClasses = model.activeMaskLayer?.cellClasses ?? [:]
        let hasAnyStatusContent = hasPredictedStatus
            || !activeCellClasses.isEmpty
            || objects.contains(where: { $0.isFlagged || $0.touchesBorder })
        var columns: [ScientificTableColumn] = [
            ScientificTableColumn(id: "id", title: "ID", width: .fixed(64), alignment: .leading),
        ]
        if hasAnyStatusContent {
            columns.append(ScientificTableColumn(
                id: "status",
                title: "Status",
                width: .fixed(hasPredictedStatus ? 146 : 92),
                alignment: .center,
                help: "Assigned / predicted phenotype class, flag status, or border-touching edge indicator"
            ))
        }
        if hasROI {
            columns.append(ScientificTableColumn(
                id: "roi",
                title: "ROI",
                width: .flexible(min: 80, ideal: 102, max: 160),
                alignment: .leading
            ))
        }
        columns.append(ScientificTableColumn(
            id: "area",
            title: hasCalibratedArea ? "Area (µm²)" : "Area (px)",
            width: .fixed(80),
            alignment: .trailing
        ))
        columns.append(ScientificTableColumn(
            id: "perim",
            title: hasCalibratedPerim ? "Perim (µm)" : "Perim (px)",
            width: .fixed(76),
            alignment: .trailing,
            help: hasCalibratedPerim ? "Perimeter (µm)" : "Perimeter (px)"
        ))
        columns.append(ScientificTableColumn(
            id: "circ",
            title: "Circ",
            width: .fixed(50),
            alignment: .trailing,
            help: "Circularity (4π·Area / Perimeter²)"
        ))
        if hasSpots {
            columns.append(ScientificTableColumn(
                id: "totalSpots",
                title: "Total Spots",
                width: .fixed(74),
                alignment: .trailing
            ))
        }
        for (idx, lbl) in chLabels.enumerated() {
            let accent = channelAccentColor(at: idx)
            let shortName = shortChannelColumnHeader(lbl)
            columns.append(ScientificTableColumn(
                id: "chMean_\(idx)",
                title: "\(shortName) Mean",
                width: .fixed(100),
                alignment: .trailing,
                accentColor: accent,
                help: "Mean 16-bit intensity in \(lbl)"
            ))
            if hasCTCF {
                columns.append(ScientificTableColumn(
                    id: "chCorr_\(idx)",
                    title: "\(shortName) Corr Mean",
                    width: .fixed(104),
                    alignment: .trailing,
                    accentColor: accent,
                    help: "Background-subtracted mean intensity in \(lbl) (Mean − BG Mean)"
                ))
                columns.append(ScientificTableColumn(
                    id: "chCTCF_\(idx)",
                    title: "\(shortName) CTCF",
                    width: .fixed(106),
                    alignment: .trailing,
                    accentColor: accent,
                    help: "Corrected Total Cell Fluorescence in \(lbl) (RawIntDen − Area × BG Mean)"
                ))
            }
            if hasSpots {
                columns.append(ScientificTableColumn(
                    id: "chSpots_\(idx)",
                    title: "\(shortName) Spots",
                    width: .fixed(106),
                    alignment: .trailing,
                    accentColor: accent,
                    help: "Per-channel spots inside object for \(lbl)"
                ))
            }
        }

        var rows: [ScientificTableRow] = []
        rows.reserveCapacity(objects.count)
        var objectByRowID: [String: MaskObjectStat] = [:]
        objectByRowID.reserveCapacity(objects.count)

        for obj in objects {
            let rowID = "\(obj.id)"
            let areaText: String = {
                if hasCalibratedArea {
                    if let a = obj.areaUm2 { return Self.formatGroupedDecimal(a, decimals: 1) }
                    return "\(Fmt.grouped(obj.areaPx)) px"
                }
                return Fmt.grouped(obj.areaPx)
            }()
            let areaSort = obj.areaUm2 ?? Double(obj.areaPx)
            let perimText: String = {
                if hasCalibratedPerim {
                    if let p = obj.perimeterUm { return Self.formatGroupedDecimal(p, decimals: 1) }
                    return "\(Self.formatGroupedDecimal(obj.perimeterPx, decimals: 1)) px"
                }
                return Self.formatGroupedDecimal(obj.perimeterPx, decimals: 1)
            }()
            let perimSort = hasCalibratedPerim ? (obj.perimeterUm ?? obj.perimeterPx) : obj.perimeterPx

            let statusCell: ScientificCellContent = {
                let isPred = model.isPredictedCellClass(obj.id)
                let pred = isPred ? model.cellPrediction(for: obj.id) : nil
                if let cls = activeCellClasses[obj.id] ?? pred?.predictedClass, (1...8).contains(cls) {
                    let argb = CellCounterClassSummary.defaultColorARGB(forClass: cls)
                    let col = Color(
                        red: Double((argb >> 16) & 0xFF) / 255.0,
                        green: Double((argb >> 8) & 0xFF) / 255.0,
                        blue: Double(argb & 0xFF) / 255.0
                    )
                    let name = model.counterClassName(for: cls)
                    if isPred || (activeCellClasses[obj.id] == nil && obj.isPredictedClass) {
                        let conf = pred?.confidence ?? obj.cellClassConfidence
                        let pct = conf.map { Int(($0 * 100.0).rounded()) }
                        let badgeTitle = pct.map { "\(name) · \($0)% pred" } ?? "\(name) · pred"
                        let helpBase = pct.map {
                            "Predicted by Random Forest (\($0)% confidence) — click in Classify mode to confirm or relabel"
                        } ?? "Predicted by Random Forest — click in Classify mode to confirm or relabel"
                        return ScientificCellContent(
                            "",
                            dotColor: obj.isFlagged ? Darkroom.amber : nil,
                            badge: ScientificCellBadge(badgeTitle, color: col.opacity(0.90), isOutlined: true),
                            sortNumber: Double(cls) + (conf.map { (1.0 - $0) * 0.4 } ?? 0.25) + (obj.isFlagged ? 0.5 : 0.0),
                            sortText: obj.isFlagged ? "\(cls) \(badgeTitle) Flagged" : "\(cls) \(badgeTitle)",
                            help: obj.isFlagged ? "\(helpBase) (Flagged)" : helpBase
                        )
                    }
                    return ScientificCellContent(
                        "",
                        dotColor: obj.isFlagged ? Darkroom.amber : nil,
                        badge: ScientificCellBadge(name, color: col),
                        sortNumber: Double(cls) + (obj.isFlagged ? 0.5 : 0.0),
                        sortText: obj.isFlagged ? "\(cls) \(name) Flagged" : "\(cls) \(name)",
                        help: obj.isFlagged ? "Class \(cls): \(name) (Flagged)" : "Class \(cls): \(name)"
                    )
                }
                if obj.isFlagged {
                    return ScientificCellContent(
                        "",
                        badge: ScientificCellBadge("Flagged", color: Darkroom.amber),
                        sortNumber: 9,
                        sortText: "Flagged",
                        help: obj.touchesBorder ? "Flagged (touches image/ROI border)" : "Flagged"
                    )
                }
                if obj.touchesBorder {
                    return ScientificCellContent(
                        "",
                        badge: ScientificCellBadge("Edge", color: Darkroom.secondary),
                        sortNumber: 0.5,
                        sortText: "Edge",
                        help: "Touches image, stitch-pad, or ROI border"
                    )
                }
                return ScientificCellContent(
                    "—",
                    textColor: Darkroom.tertiary,
                    isMonospaced: true,
                    sortNumber: 0,
                    sortText: ""
                )
            }()

            var cells: [String: ScientificCellContent] = [
                "id": ScientificCellContent(
                    "#\(obj.id)",
                    textColor: Darkroom.text,
                    isMonospaced: true,
                    isBold: false,
                    sortNumber: Double(obj.id)
                ),
                "area": ScientificCellContent(
                    areaText,
                    textColor: Darkroom.secondary,
                    isMonospaced: true,
                    sortNumber: areaSort
                ),
                "perim": ScientificCellContent(
                    perimText,
                    textColor: Darkroom.secondary,
                    isMonospaced: true,
                    sortNumber: perimSort
                ),
                "circ": ScientificCellContent(
                    String(format: "%.2f", obj.circularity),
                    textColor: Darkroom.secondary,
                    isMonospaced: true,
                    sortNumber: obj.circularity
                ),
                "status": statusCell,
            ]
            if hasROI {
                cells["roi"] = ScientificCellContent(
                    obj.roiName ?? "—",
                    textColor: obj.roiName != nil ? Darkroom.secondary : Darkroom.tertiary
                )
            }
            if hasSpots {
                let sc = obj.spotCount ?? 0
                cells["totalSpots"] = ScientificCellContent(
                    obj.spotCount.map(String.init) ?? "0",
                    textColor: sc > 0 ? Darkroom.text : Darkroom.tertiary,
                    isMonospaced: true,
                    sortNumber: Double(sc)
                )
            }
            for (idx, _) in chLabels.enumerated() {
                if idx < obj.channels.count {
                    let ch = obj.channels[idx]
                    cells["chMean_\(idx)"] = ScientificCellContent(
                        Self.formatGroupedDecimal(ch.mean, decimals: 1),
                        textColor: Darkroom.text,
                        isMonospaced: true,
                        sortNumber: ch.mean
                    )
                    if hasCTCF {
                        if let cm = ch.correctedMean, cm.isFinite {
                            cells["chCorr_\(idx)"] = ScientificCellContent(
                                Self.formatGroupedDecimal(cm, decimals: 1),
                                textColor: cm >= 0 ? Darkroom.text : Darkroom.secondary,
                                isMonospaced: true,
                                sortNumber: cm
                            )
                        } else {
                            cells["chCorr_\(idx)"] = .dash
                        }
                        if let ctcfVal = ch.ctcf, ctcfVal.isFinite {
                            let formattedCTCF = abs(ctcfVal) >= 100
                                ? Fmt.grouped(Int(ctcfVal.rounded()))
                                : String(format: "%.1f", ctcfVal)
                            cells["chCTCF_\(idx)"] = ScientificCellContent(
                                formattedCTCF,
                                textColor: ctcfVal >= 0 ? WorkbenchPalette.emerald : Darkroom.secondary,
                                isMonospaced: true,
                                sortNumber: ctcfVal
                            )
                        } else {
                            cells["chCTCF_\(idx)"] = .dash
                        }
                    }
                    if hasSpots {
                        let chSc = ch.spotCount ?? 0
                        cells["chSpots_\(idx)"] = ScientificCellContent(
                            ch.spotCount.map(String.init) ?? "0",
                            textColor: chSc > 0 ? Darkroom.text : Darkroom.tertiary,
                            isMonospaced: true,
                            sortNumber: Double(chSc)
                        )
                    }
                } else {
                    cells["chMean_\(idx)"] = .dash
                    if hasCTCF {
                        cells["chCorr_\(idx)"] = .dash
                        cells["chCTCF_\(idx)"] = .dash
                    }
                    if hasSpots { cells["chSpots_\(idx)"] = .dash }
                }
            }

            objectByRowID[rowID] = obj
            rows.append(ScientificTableRow(
                id: rowID,
                cells: cells,
                isFlagged: false,
                rowTint: nil
            ))
        }
        return (columns, rows, objectByRowID)
    }

    private func buildHiddenTableModel(
        hiddenIDs: [UInt32],
        layerName: String
    ) -> (columns: [ScientificTableColumn], rows: [ScientificTableRow]) {
        let columns: [ScientificTableColumn] = [
            ScientificTableColumn(id: "id", title: "Object_ID", width: .fixed(84), alignment: .leading),
            ScientificTableColumn(id: "layer", title: "Mask_Layer", width: .flexible(min: 120, ideal: 180, max: 280), alignment: .leading),
            ScientificTableColumn(id: "status", title: "Status", width: .fixed(84), alignment: .center),
            ScientificTableColumn(id: "flagged", title: "Flagged", width: .fixed(76), alignment: .center),
        ]
        let rows: [ScientificTableRow] = hiddenIDs.map { cid in
            let isFlagged = model.isMaskCellFlagged(cid)
            return ScientificTableRow(
                id: "\(cid)",
                cells: [
                    "id": ScientificCellContent("\(cid)", textColor: Darkroom.text, isMonospaced: true, isBold: true, sortNumber: Double(cid)),
                    "layer": ScientificCellContent(layerName, textColor: Darkroom.secondary),
                    "status": ScientificCellContent(
                        "",
                        badge: ScientificCellBadge("Hidden", color: Darkroom.secondary),
                        sortText: "Hidden"
                    ),
                    "flagged": isFlagged
                        ? ScientificCellContent("Yes", textColor: Darkroom.amber, sortNumber: 1, sortText: "Yes")
                        : ScientificCellContent("No", textColor: Darkroom.tertiary, sortNumber: 0, sortText: "No"),
                ],
                isFlagged: false,
                isDimmed: true
            )
        }
        return (columns, rows)
    }

    private func buildFilteredMaskStatsSummary(from stats: MaskStatsSummary, objects: [MaskObjectStat]) -> MaskStatsSummary {
        Self.buildFilteredSummary(from: stats, objects: objects)
    }

    private var objectStatsPane: some View {
        let stats = model.lastMaskStats
        let chLabels = stats?.channelLabels ?? (model.bundle?.channels.map(\.label) ?? [])
        let activeFlaggedIDs = model.activeMaskLayer.map { $0.flaggedCellIDs.subtracting($0.excludedCellIDs) } ?? []
        let flaggedCount = activeFlaggedIDs.count
        let excludedIDSet = model.activeMaskLayer?.excludedCellIDs ?? []
        let allHiddenIDs = excludedIDSet.sorted()
        let borderTouchingIDs = Set(
            (stats?.objects ?? [])
                .filter { $0.touchesBorder && !excludedIDSet.contains($0.id) }
                .map(\.id)
        )
        let visibleHiddenIDs = filteredHiddenIDs(allHiddenIDs)
        let activeLayerName = model.activeMaskLayer?.name ?? stats?.layerName ?? "Primary Mask"

        let objectColumns = cachedObjectTableColumns
        let objectByRowID = cachedObjectTableByRowID
        let sortedObjectRows = cachedSortedRows
        let sortedObjects = cachedSortedObjects

        let hiddenTable = buildHiddenTableModel(hiddenIDs: visibleHiddenIDs, layerName: activeLayerName)
        let sortedHiddenRows = ScientificDataTableSorter.sort(hiddenTable.rows, by: hiddenSortSpec)

        let effectiveSelectedID32 = selectedObjectID ?? modelSelectedCellID32
        let selectedObject: MaskObjectStat? = {
            guard curationFilter != .hidden, let sid = effectiveSelectedID32 else { return nil }
            return objectByRowID["\(sid)"] ?? stats?.objects.first(where: { $0.id == sid })
        }()

        // Fix [P2 1.5]: Honest fallback indicator when ROI-scoped with 0 visible ROIs
        let roiScopeFallbackText: String? = {
            guard model.maskStatsScope != .fullImage else { return nil }
            let visibleROIs = model.managedROIs.filter(\.isVisible)
            let resolved = model.resolveROIsForScope(model.maskStatsScope)
            if resolved.rois.isEmpty {
                return "No visible ROIs — showing Full Image"
            }
            if model.maskStatsScope != .activeRegion && visibleROIs.isEmpty {
                return "No visible ROIs — showing \(resolved.label)"
            }
            return nil
        }()

        let availableSummaryGroupings: [SummaryGrouping] = {
            var list: [SummaryGrouping] = [
                .overall, .byChannel, .byROI, .byFlagStatus,
                .byMaskLayer, .byLayerAndChannel,
                .perMaskLayerPivot, .perMaskObjectPivot
            ]
            if model.bundle?.cellTable != nil {
                list.append(.bySignalProfile)
            }
            return list
        }()

        let summaryResult = cachedObjectSummary
        let stem = model.bundle?.title ?? "Fieldglass"
        let isHiddenTab = (curationFilter == .hidden)
        let showingSummary = !isHiddenTab && paneMode == .summary && (summaryResult != nil) && !sortedObjects.isEmpty
        let showingScatterGate = !isHiddenTab && paneMode == .scatterGate
        let showingCompare = !isHiddenTab && paneMode == .compare && model.maskLayers.count >= 2
        let canExportCurrentTab: Bool = {
            if isHiddenTab { return !sortedHiddenRows.isEmpty }
            if showingSummary, let summaryResult { return !summaryResult.rows.isEmpty }
            return !sortedObjects.isEmpty
        }()

        return VStack(spacing: 0) {
            // Row 1: Adaptive header with Objects count, curation shortcuts, refresh & filtered export
            let titleAndBadge = HStack(spacing: 6) {
                Text("Objects")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Darkroom.text)
                    .fixedSize()
                if isHiddenTab {
                    Text(verbatim: "\(Fmt.grouped(visibleHiddenIDs.count))/\(Fmt.grouped(allHiddenIDs.count)) hidden")
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .padding(.horizontal, 6.5).padding(.vertical, 2)
                        .foregroundStyle(Darkroom.amber)
                        .background(Capsule().fill(Darkroom.amber.opacity(0.14)))
                        .lineLimit(1)
                        .fixedSize()
                } else if let s = stats {
                    let countText = (sortedObjects.count < s.objectCount)
                        ? "\(Fmt.grouped(sortedObjects.count))/\(Fmt.grouped(s.objectCount)) active"
                        : "\(Fmt.grouped(s.objectCount)) active"
                    Text(verbatim: countText)
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(Darkroom.secondary)
                        .lineLimit(1)
                        .fixedSize()
                        .help(String(format: "Extracted in %.0f ms", s.elapsedMs))
                }
            }

            let showModeSwitch = !isHiddenTab && (stats != nil || paneMode == .scatterGate || paneMode == .compare || model.maskLayers.count >= 2)
            let modeSwitchView = paneModeSwitch(hasSortedObjects: !sortedObjects.isEmpty)

            let isClassifyingMasks = model.isCellCounterMode && model.cellCounterTarget == .masks
            let showPhenotypeStrip = !isHiddenTab
                && !model.maskLayers.isEmpty
                && model.activeMaskLayer != nil
                && (isClassifyingMasks || model.predictedCellCountOnActiveLayer > 0)

            let curationAndExportButtons: (Bool) -> AnyView = { compact in
                let hasActionBadge = (flaggedCount > 0 || !borderTouchingIDs.isEmpty || !allHiddenIDs.isEmpty || model.canRunCellPhenotypePrediction)
                return AnyView(
                    HStack(spacing: compact ? 4 : 5) {
                        if !model.maskLayers.isEmpty {
                            DarkroomTogglePill(
                                "Classify",
                                systemImage: "number.circle",
                                isOn: isClassifyingMasks,
                                compact: true,
                                helpText: isClassifyingMasks
                                    ? "Exit Cell Mask Classification mode (Esc)"
                                    : "Classify segmented cells on canvas (1–8 picks class, click cells to tag, ⌫ undoes)"
                            ) {
                                if isClassifyingMasks {
                                    model.setCellCounterMode(false)
                                } else {
                                    if !model.isCellCounterMode {
                                        model.setCellCounterMode(true)
                                    } else {
                                        model.setCellCounterTarget(.masks)
                                    }
                                    model.window?.makeKeyAndOrderFront(nil)
                                    model.window?.makeFirstResponder(model.canvas)
                                }
                            }
                            .fixedSize()
                            .disabled(model.activeMaskLayer == nil)

                            Button {
                                showObjectActionsPopover.toggle()
                            } label: {
                                HStack(spacing: 4) {
                                    Text("Actions")
                                    Image(systemName: "chevron.down")
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(Darkroom.tertiary)
                                }
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: showObjectActionsPopover))
                            .fixedSize()
                            .disabled(model.activeMaskLayer == nil)
                            .help(hasActionBadge ? "Border exclusion, flagged cell actions, highlight, and phenotype prediction" : "Mask curation actions")
                            .popover(isPresented: $showObjectActionsPopover, arrowEdge: .bottom) {
                                objectActionsPopover(
                                    borderTouchingIDs: borderTouchingIDs,
                                    activeFlaggedIDs: activeFlaggedIDs,
                                    allHiddenIDs: allHiddenIDs
                                )
                            }
                        }

                        Button {
                            model.extractActiveMaskStats()
                        } label: {
                            if model.isExtractingMaskStats {
                                ProgressView().controlSize(.mini)
                            } else {
                                Image(systemName: "arrow.clockwise")
                            }
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
                        .fixedSize()
                        .disabled(model.maskLayers.isEmpty || model.isExtractingMaskStats)
                        .help("Refresh object stats")

                        if !showingCompare && !showingScatterGate {
                            TableExportToolbarButtons(
                                showSummary: !isHiddenTab && showingSummary,
                                isDisabled: !canExportCurrentTab,
                                detailCopyLabel: compact ? "TSV" : (isHiddenTab ? "Copy Hidden TSV" : "Copy TSV"),
                                summaryCopyLabel: compact ? "TSV" : "Copy Summary TSV",
                                detailCSVLabel: compact ? "CSV…" : (isHiddenTab ? "Hidden CSV…" : "CSV…"),
                                summaryCSVLabel: compact ? "CSV…" : "Summary CSV…",
                                copyHelp: isHiddenTab
                                    ? "Copy visible hidden/excluded objects as tab-separated values"
                                    : (showingSummary
                                       ? "Copy the displayed mask summary table as tab-separated values"
                                       : "Copy visible filtered & sorted table rows as tab-separated values"),
                                csvHelp: isHiddenTab
                                    ? "Export visible hidden/excluded objects as CSV"
                                    : (showingSummary
                                       ? "Export the displayed mask summary table as CSV"
                                       : "Export visible filtered & sorted table rows as CSV"),
                                onCopyTSV: {
                                    if isHiddenTab {
                                        let tsv = ScientificDataTableExporter.format(
                                            columns: hiddenTable.columns,
                                            rows: sortedHiddenRows,
                                            delimiter: "\t"
                                        )
                                        ClipboardAndSaveHelper.copyText(
                                            tsv,
                                            status: "Copied \(Fmt.grouped(sortedHiddenRows.count)) hidden object\(sortedHiddenRows.count == 1 ? "" : "s") (TSV)",
                                            model: model
                                        )
                                    } else if showingSummary, let summaryResult {
                                        ClipboardAndSaveHelper.exportSummaryOrDetailTSV(
                                            showSummary: true,
                                            summary: summaryResult,
                                            summarySortSpec: summarySortSpec,
                                            detailTSV: { "" },
                                            summaryStatus: "Copied mask summary TSV (\(summaryResult.rows.count) rows)",
                                            detailStatus: "",
                                            model: model
                                        )
                                    } else {
                                        model.copyMaskStatsTSV(objects: sortedObjects)
                                    }
                                },
                                onExportCSV: {
                                    if isHiddenTab {
                                        let csv = ScientificDataTableExporter.format(
                                            columns: hiddenTable.columns,
                                            rows: sortedHiddenRows,
                                            delimiter: ","
                                        )
                                        let safeLayer = FilenameSlugifier.slug(from: activeLayerName, fallback: "mask")
                                        ClipboardAndSaveHelper.presentTextSavePanel(
                                            title: "Export Hidden Mask Objects (CSV)",
                                            defaultFilename: "\(stem)_\(safeLayer)_hidden_objects.csv",
                                            allowedContentTypes: [.commaSeparatedText],
                                            content: csv,
                                            successStatus: { url in
                                                "Exported \(Fmt.grouped(sortedHiddenRows.count)) hidden objects to \(url.lastPathComponent)"
                                            },
                                            model: model
                                        )
                                    } else if showingSummary, let summaryResult {
                                        ClipboardAndSaveHelper.exportSummaryOrDetailCSV(
                                            showSummary: true,
                                            summary: summaryResult,
                                            summarySortSpec: summarySortSpec,
                                            detailCSV: { "" },
                                            summaryFilename: "\(stem)_mask_summary.csv",
                                            detailFilename: "\(stem)_mask_stats.csv",
                                            summaryTitle: "Export Mask Summary (CSV)",
                                            summarySuccessStatus: { url, count in
                                                "Exported mask summary (\(count) rows) to \(url.lastPathComponent)"
                                            },
                                            model: model
                                        )
                                    } else {
                                        model.exportMaskStatsCSV(objects: sortedObjects)
                                    }
                                }
                            )
                        }
                    }
                )
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    titleAndBadge
                    if showModeSwitch {
                        modeSwitchView
                    }
                    Spacer(minLength: 4)
                    curationAndExportButtons(false)
                }
                HStack(spacing: 6) {
                    titleAndBadge
                    if showModeSwitch {
                        modeSwitchView
                    }
                    Spacer(minLength: 4)
                    curationAndExportButtons(true)
                }
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        titleAndBadge
                        if showModeSwitch {
                            modeSwitchView
                        }
                        Spacer(minLength: 4)
                    }
                    HStack {
                        Spacer(minLength: 0)
                        curationAndExportButtons(true)
                    }
                }
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        titleAndBadge
                        Spacer(minLength: 4)
                    }
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            if showModeSwitch {
                                modeSwitchView
                            }
                            curationAndExportButtons(true)
                        }
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Darkroom.sidebar.opacity(0.6))

            // Row 2: Compact Recessed Curation Switch + Scope + Single No Border Filter + 24 pt Search
            if !showingCompare {
                let curationPills = DarkroomSegmentedSwitch(
                    options: [
                        (value: MaskCurationFilter.active, title: "Active"),
                        (value: MaskCurationFilter.flagged, title: flaggedCount > 0 ? "Flagged (\(flaggedCount))" : "Flagged"),
                        (value: MaskCurationFilter.hidden, title: allHiddenIDs.isEmpty ? "Hidden" : "Hidden (\(allHiddenIDs.count))"),
                    ],
                    selection: Binding(
                        get: { curationFilter },
                        set: { next in
                            curationFilter = next
                            if next == .flagged && flaggedCount > 0 && (model.gatedCellHighlightIDs == nil || model.isHighlightingFlaggedCells) {
                                model.setFlaggedCellHighlight(true)
                            }
                        }
                    ),
                    compact: true
                )
                .fixedSize()

                let scopePicker = DarkroomPopUp(
                    options: ROIRunScope.allCases.map { (value: $0, title: $0.rawValue) },
                    selection: model.maskStatsScope,
                    compact: true
                ) { next in
                    model.extractActiveMaskStats(scope: next)
                }
                .fixedSize()

                let searchBox = HStack(spacing: 5) {
                    Image(systemName: "magnifyingglass").font(.system(size: 10)).foregroundStyle(Darkroom.tertiary)
                    TextField("Filter #ID or ROI…", text: $objectFilterText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 11))
                        .foregroundStyle(Darkroom.text)
                        .focused($isObjectSearchFocused)
                        .onSubmit {
                            isObjectSearchFocused = false
                        }
                        .onExitCommand {
                            isObjectSearchFocused = false
                        }
                    if !objectFilterText.isEmpty {
                        Button { objectFilterText = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(Darkroom.tertiary)
                                .frame(width: 18, height: 18)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 8)
                .frame(height: 24)
                .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl).fill(Darkroom.well))
                .overlay(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl).strokeBorder(Color.white.opacity(0.08), lineWidth: 0.5))

                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) {
                        curationPills
                        if !isHiddenTab {
                            scopePicker
                            if stats != nil {
                                borderFilterControls(borderTouchingIDs: borderTouchingIDs)
                            }
                            if let fallback = roiScopeFallbackText {
                                scopeFallbackPill(fallback)
                            }
                        }
                        Spacer(minLength: 4)
                        searchBox.frame(minWidth: 120, maxWidth: 220)
                    }
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 6) {
                            curationPills
                            Spacer(minLength: 4)
                            if !isHiddenTab {
                                scopePicker
                            }
                        }
                        if !isHiddenTab && (stats != nil || roiScopeFallbackText != nil) {
                            HStack(spacing: 6) {
                                if stats != nil {
                                    borderFilterControls(borderTouchingIDs: borderTouchingIDs)
                                }
                                if let fallback = roiScopeFallbackText {
                                    scopeFallbackPill(fallback)
                                }
                            }
                        }
                        searchBox.frame(minWidth: 0, maxWidth: .infinity)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(Darkroom.sidebar.opacity(0.35))
            }

            if model.isDepthColorProjectionActive {
                Divider().overlay(Darkroom.hairline)
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(Darkroom.amber)
                    Text("Depth-Color Z-projection is visual-only — switch to Max Intensity (MIP) to extract fluorescence stats.")
                        .font(.system(size: 11))
                        .foregroundStyle(Darkroom.text)
                        .lineLimit(2)
                    Spacer(minLength: 4)
                    Button("Switch to Max (MIP)") {
                        model.setZProjectionMode(.max)
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: true))
                    .fixedSize()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(Darkroom.amber.opacity(0.11))
            }

            // Live Summary Controls (only shown in Summary mode when objects exist)
            if !isHiddenTab && paneMode == .summary, let summaryResult, !sortedObjects.isEmpty {
                Divider().overlay(Darkroom.hairline)
                ScientificSummaryBar(
                    summary: summaryResult,
                    config: Binding(
                        get: { model.sharedSummaryConfig },
                        set: { model.sharedSummaryConfig = $0 }
                    ),
                    availableGroupings: availableSummaryGroupings,
                    availableChannels: chLabels,
                    effectiveGrouping: summaryResult.effectiveGrouping,
                    showCategoryToggles: true,
                    showModeToggle: false,
                    showSummaryTable: .constant(true),
                    summarySortSpec: summarySortSpec,
                    hideDuplicateTSVCSV: true,
                    suggestedCSVFilename: "\(stem)_mask_summary.csv",
                    exportDirectoryURL: model.bundle?.sourceDirectory,
                    onFeedback: { model.flashStatus($0) }
                )
            }

            // Contextual Phenotyping Strip (only visible while actively classifying or reviewing Random Forest predictions)
            if showPhenotypeStrip {
                Divider().overlay(Darkroom.hairline)
                contextualPhenotypeStrip
            }

            // 2-Way Synced Selected-Object Action Strip
            if let sel = selectedObject, paneMode == .detail {
                Divider().overlay(Darkroom.hairline)
                selectedObjectActionStrip(sel)
            }

            Divider().overlay(Darkroom.hairline)

            ScrollViewReader { proxy in
                Group {
                    if isHiddenTab {
                        hiddenObjectsPane(
                            allHiddenCount: allHiddenIDs.count,
                            hiddenColumns: hiddenTable.columns,
                            hiddenRows: sortedHiddenRows
                        )
                    } else if showingCompare {
                        SegmentationCompareView(model: model, state: compareState)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if showingScatterGate {
                        let effectiveScatterStats: MaskStatsSummary? = {
                            if let s = stats {
                                return buildFilteredMaskStatsSummary(from: s, objects: sortedObjects)
                            }
                            return model.maskLayers.isEmpty ? nil : cachedScatterStats
                        }()
                        if let scatterStats = effectiveScatterStats {
                            CellScatterGatingView(model: model, stats: scatterStats)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        } else if !model.maskLayers.isEmpty && model.isExtractingMaskStats {
                            VStack(spacing: 10) {
                                ProgressView()
                                    .controlSize(.small)
                                Text(verbatim: "Quantifying object intensities…")
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(Darkroom.secondary)
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        } else {
                            VStack(spacing: 8) {
                                Image(systemName: "chart.dots.scatter")
                                    .font(.system(size: 28, weight: .light))
                                    .foregroundStyle(Darkroom.tertiary)
                                Text(verbatim: model.maskLayers.isEmpty ? "No segmentation masks loaded" : "No object statistics yet")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(Darkroom.secondary)
                                Text(verbatim: "Segment or import a mask layer to inspect 2D scatter & quadrant gating.")
                                    .font(.system(size: 11))
                                    .foregroundStyle(Darkroom.tertiary)
                                    .multilineTextAlignment(.center)
                                    .padding(.horizontal, 24)
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    } else if showingSummary, let summaryResult, !sortedObjects.isEmpty {
                        ScientificSummaryTableView(result: summaryResult, sortSpec: $summarySortSpec)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if !isHiddenTab && paneMode == .summary {
                        if !model.maskLayers.isEmpty && model.isExtractingMaskStats && stats == nil {
                            VStack(spacing: 10) {
                                ProgressView()
                                    .controlSize(.small)
                                Text(verbatim: "Quantifying object intensities…")
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(Darkroom.secondary)
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(Darkroom.canvas)
                        } else {
                            VStack(spacing: 10) {
                                Image(systemName: "function")
                                    .font(.system(size: 26, weight: .light))
                                    .foregroundStyle(Darkroom.tertiary)
                                Text(verbatim: model.maskLayers.isEmpty
                                     ? "No segmentation masks loaded"
                                     : (stats == nil ? "No object statistics yet" : "No objects to summarize"))
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(Darkroom.secondary)
                                Text(verbatim: model.maskLayers.isEmpty
                                     ? "Segment or import a mask layer on the left to compute summary statistics."
                                     : (stats == nil
                                        ? "Select a mask layer or click refresh to compute summary statistics."
                                        : "No active objects match the current scope or filter. Clear the filter or return to Detail."))
                                    .font(.system(size: 11))
                                    .foregroundStyle(Darkroom.tertiary)
                                    .multilineTextAlignment(.center)
                                    .padding(.horizontal, 24)
                                HStack(spacing: 6) {
                                    if !objectFilterText.isEmpty || curationFilter == .flagged || excludeBorderObjects {
                                        Button("Clear Filter") {
                                            objectFilterText = ""
                                            excludeBorderObjects = false
                                            if curationFilter == .flagged { curationFilter = .active }
                                        }
                                        .buttonStyle(DarkroomButtonStyle(compact: true, active: true))
                                    }
                                    Button("Back to Detail") {
                                        paneMode = .detail
                                    }
                                    .buttonStyle(DarkroomButtonStyle(compact: true))
                                }
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(Darkroom.canvas)
                        }
                    } else if model.isExtractingMaskStats && (stats == nil || sortedObjectRows.isEmpty) {
                        VStack(spacing: 10) {
                            ProgressView()
                                .controlSize(.small)
                            Text(verbatim: "Quantifying object intensities…")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(Darkroom.secondary)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Darkroom.canvas)
                    } else if !model.maskLayers.isEmpty && stats != nil && sortedObjectRows.isEmpty && (!objectFilterText.isEmpty || curationFilter == .flagged || excludeBorderObjects) {
                        VStack(spacing: 10) {
                            Text(verbatim: "No objects match the current scope or filter")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(Darkroom.secondary)
                                .multilineTextAlignment(.center)
                            Text(verbatim: "Clear the filter or broaden your scope to see objects.")
                                .font(.system(size: 11))
                                .foregroundStyle(Darkroom.tertiary)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 24)
                            Button("Clear Filter") {
                                objectFilterText = ""
                                excludeBorderObjects = false
                                if curationFilter == .flagged { curationFilter = .active }
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: true))
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Darkroom.canvas)
                    } else {
                        let displayObjectRows: [ScientificTableRow] = {
                            guard let selID = effectiveSelectedID32 else { return sortedObjectRows }
                            let selKey = "\(selID)"
                            return sortedObjectRows.map { row in
                                guard row.id == selKey else { return row }
                                var updatedCells = row.cells
                                if let existing = updatedCells["id"] {
                                    updatedCells["id"] = ScientificCellContent(
                                        existing.text,
                                        dotColor: WorkbenchPalette.emerald,
                                        textColor: Darkroom.text,
                                        isMonospaced: true,
                                        isBold: true,
                                        sortNumber: existing.sortNumber
                                    )
                                }
                                return ScientificTableRow(
                                    id: row.id,
                                    cells: updatedCells,
                                    isFlagged: false,
                                    isDimmed: row.isDimmed,
                                    rowTint: WorkbenchPalette.emerald.opacity(0.08)
                                )
                            }
                        }()

                        ScientificDataTable(
                            columns: objectColumns,
                            rows: displayObjectRows,
                            sortSpec: $tableSortSpec,
                            selectedRowID: effectiveSelectedID32.map { "\($0)" },
                            onSelectRow: { row in
                                if let obj = objectByRowID[row.id] {
                                    selectedObjectID = obj.id
                                    model.setSelectedCell(id32: obj.id)
                                    if !model.showMasks { model.showMasks = true }
                                    model.requestRedraw()
                                }
                            },
                            onDoubleClickRow: { row in
                                if let obj = objectByRowID[row.id] {
                                    selectedObjectID = obj.id
                                    model.zoomToMaskObject(obj)
                                }
                            },
                            emptyTitle: model.maskLayers.isEmpty
                                ? "No segmentation masks loaded"
                                : (stats == nil ? "No object statistics yet" : "No objects match the current scope or filter"),
                            emptySubtitle: model.maskLayers.isEmpty
                                ? "Segment or import a mask layer on the left to inspect per-object area, circularity, and channel intensities."
                                : (stats == nil
                                   ? "Select a mask layer or click refresh to measure segmented objects."
                                   : "Broaden your scope to see objects."),
                            preSorted: true,
                            rowContextMenu: { row in
                                if let obj = objectByRowID[row.id] {
                                    Button {
                                        selectedObjectID = obj.id
                                        model.zoomToMaskObject(obj)
                                    } label: {
                                        Text(verbatim: "Zoom to Object #\(obj.id)")
                                    }
                                    Button {
                                        model.toggleFlagMaskCell(obj.id)
                                    } label: {
                                        Text(verbatim: obj.isFlagged ? "Unflag Object #\(obj.id)" : "Flag Object #\(obj.id)")
                                    }
                                    Button {
                                        model.toggleExcludeMaskCell(obj.id)
                                    } label: {
                                        Text(verbatim: "Hide / Exclude Object #\(obj.id)")
                                    }
                                    if obj.isFlagged && activeFlaggedIDs.count >= 2, let mergeTargetID = activeFlaggedIDs.min() {
                                        Button {
                                            model.mergeMaskCells(activeFlaggedIDs)
                                        } label: {
                                            Text(verbatim: "Merge \(activeFlaggedIDs.count) Flagged Cells into #\(mergeTargetID)")
                                        }
                                    }
                                    Button("Split Along Ruler…") {
                                        if model.canSplitCellAlongRuler(obj.id) {
                                            model.splitMaskCellAlongRuler(obj.id)
                                        } else {
                                            model.flashStatus("Draw a Ruler line (R) across this cell first")
                                        }
                                    }
                                    Divider()
                                    Button {
                                        model.openCropInNewWindow(obj.bbox.insetBy(dx: -24, dy: -24), title: "Cell-\(obj.id)")
                                    } label: {
                                        Text(verbatim: "Open Object #\(obj.id) in New Window")
                                    }
                                    if model.canOpenZOrtho {
                                        Button {
                                            model.openZOrthoForRect(obj.bbox.insetBy(dx: -36, dy: -36), title: "Object #\(obj.id)")
                                        } label: {
                                            Text(verbatim: "3D Orthogonal Z-View of Object #\(obj.id)")
                                        }
                                    }
                                    Button {
                                        model.promoteMaskCellToROI(cellID: obj.id)
                                    } label: {
                                        Text(verbatim: "Promote Object #\(obj.id) → Contour ROI")
                                    }
                                    Button("Copy Cropped PNG") {
                                        model.copyCroppedImageToClipboard(obj.bbox.insetBy(dx: -20, dy: -20), title: "Obj-\(obj.id)")
                                    }
                                    Divider()
                                    Button(role: .destructive) {
                                        confirmEraseMaskCell(obj.id)
                                    } label: {
                                        Text(verbatim: "Erase Object #\(obj.id) from Mask…")
                                    }
                                }
                            }
                        )
                        .contentMargins(.bottom, 14, for: .scrollContent)
                        .overlay(alignment: .bottom) {
                            LinearGradient(
                                colors: [.clear, Darkroom.canvas],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                            .frame(height: 14)
                            .allowsHitTesting(false)
                        }
                    }
                }
                .onChange(of: scrollToRowToken) { _, _ in
                    guard let targetID = scrollToRowID else { return }
                    withAnimation(.easeOut(duration: 0.1)) {
                        proxy.scrollTo(targetID, anchor: nil)
                    }
                }
            }
        }
    }

    private func paneModeSwitch(hasSortedObjects: Bool) -> some View {
        let gateLive: Bool = {
            guard model.gatedCellHighlightIDs != nil,
                  case .gate = model.cellHighlightSource else { return false }
            return true
        }()
        let compareLive: Bool = {
            guard model.gatedCellHighlightIDs != nil,
                  case .compare = model.cellHighlightSource else { return false }
            return true
        }()
        var richOptions: [(value: MaskRightPaneMode, title: String, systemImage: String?, dotColor: Color?)] = [
            (value: MaskRightPaneMode.detail, title: "Detail", systemImage: nil, dotColor: nil),
            (value: MaskRightPaneMode.summary, title: "Summary", systemImage: nil, dotColor: nil),
            (value: MaskRightPaneMode.scatterGate, title: "Scatter & Gate", systemImage: nil, dotColor: gateLive ? WorkbenchPalette.emerald : nil),
        ]
        if model.maskLayers.count >= 2 {
            richOptions.append((value: MaskRightPaneMode.compare, title: "Compare", systemImage: nil, dotColor: compareLive ? Darkroom.amber : nil))
        }
        return DarkroomSegmentedSwitch(
            richOptions: richOptions,
            selection: paneMode,
            compact: true,
            disabledValues: (hasSortedObjects || paneMode == .summary) ? [] : [.summary],
            helpText: model.maskLayers.count >= 2
                ? "Switch between individual objects, summary statistics, 2D cytometry gating, and segmentation comparison"
                : "Switch between individual objects, summary statistics, and interactive 2D cytometry gating"
        ) { next in
            paneMode = next
        }
        .fixedSize()
    }

    @ViewBuilder
    private func borderFilterControls(borderTouchingIDs: Set<UInt32>) -> some View {
        let count = borderTouchingIDs.count
        if count == 0 {
            HStack(spacing: 5) {
                Image(systemName: "square.dashed")
                    .font(.system(size: 10.5, weight: .medium))
                Text(verbatim: "Filter edges (0)")
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(Darkroom.tertiary)
            .padding(.horizontal, 7.5)
            .frame(height: 24)
            .overlay(
                RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl)
                    .strokeBorder(Darkroom.hairline, lineWidth: 0.75)
            )
            .fixedSize()
            .help("0 cells currently touch the image, stitch-pad, or ROI border")
        } else {
            DarkroomTogglePill(
                title: "Filter edges (\(count))",
                systemImage: "square.dashed",
                isOn: excludeBorderObjects,
                activeTint: Darkroom.amber,
                compact: true,
                helpText: "Hide \(count) edge-touching cell\(count == 1 ? "" : "s") from table, summary, scatter & export only (use Actions → Exclude edge cells to hide on canvas)"
            ) {
                excludeBorderObjects.toggle()
            }
            .fixedSize()
        }
    }

    private func objectActionsPopover(
        borderTouchingIDs: Set<UInt32>,
        activeFlaggedIDs: Set<UInt32>,
        allHiddenIDs: [UInt32]
    ) -> some View {
        let borderCount = borderTouchingIDs.count
        let flaggedCount = activeFlaggedIDs.count
        let canPredict = model.canRunCellPhenotypePrediction
        let predCount = model.predictedCellCountOnActiveLayer
        let manualCount = model.manualCellLabelCountOnActiveLayer

        return VStack(alignment: .leading, spacing: 8) {
            Group {
                Text("Border & Edge Cells")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Darkroom.tertiary)

                Button {
                    showObjectActionsPopover = false
                    model.excludeMaskCells(borderTouchingIDs, label: "Border")
                    excludeBorderObjects = false
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "square.dashed")
                        Text(verbatim: borderCount > 0 ? "Exclude edge cells (\(borderCount))" : "Exclude edge cells (0)")
                        Spacer(minLength: 8)
                    }
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, fill: true))
                .disabled(borderCount == 0)
                .help(borderCount > 0
                    ? "Non-destructively exclude \(borderCount) edge-touching cell\(borderCount == 1 ? "" : "s") from the active mask layer & canvas (⌘Z to undo)"
                    : "0 cells touch the image, stitch-pad, or ROI border")
            }

            Divider().overlay(Darkroom.hairline)

            Group {
                Text("Flagged Cells")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Darkroom.tertiary)

                Button {
                    model.toggleFlaggedCellHighlight()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: model.isHighlightingFlaggedCells ? "flag.fill" : "flag")
                            .foregroundStyle(model.isHighlightingFlaggedCells ? Darkroom.amber : Darkroom.secondary)
                        Text(verbatim: model.isHighlightingFlaggedCells
                            ? "Stop Highlighting Flagged"
                            : "Highlight Flagged on Canvas (\(flaggedCount))")
                        Spacer(minLength: 8)
                    }
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: model.isHighlightingFlaggedCells, fill: true))
                .disabled(flaggedCount == 0 && !model.isHighlightingFlaggedCells)

                if model.gatedCellHighlightIDs != nil {
                    HStack(spacing: 6) {
                        Text("Emphasis")
                            .font(.system(size: 10.5))
                            .foregroundStyle(Darkroom.secondary)
                        Spacer(minLength: 4)
                        DarkroomSegmentedSwitch(
                            options: AppModel.CellHighlightEmphasis.allCases.map { (value: $0, title: $0.title) },
                            selection: Binding(
                                get: { model.cellHighlightEmphasis },
                                set: { model.setCellHighlightEmphasis($0) }
                            ),
                            compact: true
                        )
                        .fixedSize()
                    }
                }

                if activeFlaggedIDs.count >= 2, let mergeTarget = activeFlaggedIDs.min() {
                    Button {
                        showObjectActionsPopover = false
                        model.mergeMaskCells(activeFlaggedIDs)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "arrow.triangle.merge")
                            Text(verbatim: "Merge Flagged (\(activeFlaggedIDs.count)) → #\(mergeTarget)")
                            Spacer(minLength: 8)
                        }
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, fill: true))
                }

                if flaggedCount > 0 {
                    Button {
                        showObjectActionsPopover = false
                        model.hideFlaggedMaskCells()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "eye.slash")
                            Text(verbatim: "Exclude Flagged (\(flaggedCount))")
                            Spacer(minLength: 8)
                        }
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, fill: true))
                }

                if !allHiddenIDs.isEmpty {
                    Divider().overlay(Darkroom.hairline)
                    Button {
                        showObjectActionsPopover = false
                        model.bakeCleanMaskLayer()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "square.stack.3d.up")
                            Text("Bake Clean Layer (Remove Hidden)")
                            Spacer(minLength: 8)
                        }
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, fill: true))
                }
            }

            Divider().overlay(Darkroom.hairline)

            Group {
                Text("Interactive Phenotyping")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Darkroom.tertiary)

                Button {
                    showObjectActionsPopover = false
                    model.predictCellPhenotypes()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "cpu")
                        Text("Predict All Cells (Random Forest)")
                        Spacer(minLength: 8)
                    }
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: canPredict, fill: true))
                .disabled(!canPredict || model.isRunningPhenotypePrediction)
                .help(model.cellPhenotypeTrainingHint)

                if predCount > 0 {
                    HStack(spacing: 6) {
                        Button {
                            showObjectActionsPopover = false
                            model.jumpToNextUncertainCell()
                        } label: {
                            Label("Next Uncertain", systemImage: "scope")
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, fill: true))

                        Button("Clear Pred.") {
                            showObjectActionsPopover = false
                            model.clearPredictedCellClasses()
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
                        .help("Keep \(manualCount) manual labels")
                    }
                } else if let savedModel = model.lastTrainedPhenotypeModel {
                    Button {
                        showObjectActionsPopover = false
                        model.applyCellPhenotypeModel(savedModel)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "play.fill")
                            Text(verbatim: "Apply Last Classifier (\(savedModel.trainingCount) cells)")
                            Spacer(minLength: 8)
                        }
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: true, fill: true))
                    .disabled(model.activeMaskLayer == nil || model.isRunningPhenotypePrediction)
                    .help("Apply active session classifier (\(savedModel.trainedClasses.count) classes, \(savedModel.trainingCount) training cells) to this mask layer")
                } else {
                    Text(verbatim: model.cellPhenotypeTrainingHint)
                        .font(.system(size: 10))
                        .foregroundStyle(Darkroom.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack(spacing: 6) {
                    Button {
                        showObjectActionsPopover = false
                        model.saveCellPhenotypeModel()
                    } label: {
                        Label("Save Model…", systemImage: "square.and.arrow.down")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, fill: true))
                    .disabled(model.lastActivePhenotypeResult?.trainedModel == nil && model.lastTrainedPhenotypeModel == nil)
                    .help("Save trained Random Forest classifier as a portable .fgclassifier.json file")

                    Button {
                        showObjectActionsPopover = false
                        model.loadAndApplyCellPhenotypeModel()
                    } label: {
                        Label("Load & Apply…", systemImage: "folder")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, fill: true))
                    .disabled(model.activeMaskLayer == nil || model.isRunningPhenotypePrediction)
                    .help("Load a .fgclassifier.json model and apply it to the active mask layer")
                }
            }
        }
        .padding(12)
        .frame(width: 268)
        .background(Darkroom.sidebar)
        .preferredColorScheme(.dark)
    }

    private var contextualPhenotypeStrip: some View {
        let canPredict = model.canRunCellPhenotypePrediction
        let isPredicting = model.isRunningPhenotypePrediction
        let manualCount = model.manualCellLabelCountOnActiveLayer
        let predCount = model.predictedCellCountOnActiveLayer
        let oobText: String? = model.lastActivePhenotypeResult?.oobAccuracy.map {
            "OOB \(Int(($0 * 100.0).rounded()))%"
        }
        let statusLine: String = {
            if predCount > 0 {
                let parts = ["\(manualCount) manual", "\(predCount) predicted", oobText].compactMap { $0 }
                return parts.joined(separator: " · ")
            }
            return model.cellPhenotypeTrainingHint
        }()
        let topFeatHelp: String = {
            guard let feats = model.lastActivePhenotypeResult?.topFeatures, !feats.isEmpty else {
                return model.cellPhenotypeTrainingHint
            }
            let summary = feats.prefix(3).map { "\($0.name) (\(Int(($0.importance * 100).rounded()))%)" }.joined(separator: ", ")
            return "Top features: \(summary)"
        }()

        return HStack(spacing: 8) {
            Text(verbatim: statusLine)
                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(Darkroom.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(topFeatHelp)

            Spacer(minLength: 4)

            Button {
                model.predictCellPhenotypes()
            } label: {
                if isPredicting {
                    HStack(spacing: 4) {
                        ProgressView()
                            .controlSize(.mini)
                            .scaleEffect(0.72)
                            .frame(width: 10, height: 10)
                        Text("Predict All")
                    }
                } else {
                    Label("Predict All", systemImage: "cpu")
                }
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, active: canPredict && !isPredicting))
            .fixedSize()
            .disabled(!canPredict || isPredicting)
            .help(model.cellPhenotypeTrainingHint)

            if predCount > 0 {
                Button {
                    model.jumpToNextUncertainCell()
                } label: {
                    Label("Next Uncertain", systemImage: "scope")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .fixedSize()
                .help("Jump to the most ambiguous predicted cell to verify or relabel it")

                Button("Clear Pred.") {
                    model.clearPredictedCellClasses()
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
                .fixedSize()
                .help("Clear predicted classes while keeping your \(manualCount) manual training label\(manualCount == 1 ? "" : "s")")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(Darkroom.sidebar.opacity(0.45))
    }

    private func scopeFallbackPill(_ text: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "info.circle")
                .font(.system(size: 10))
                .foregroundStyle(Darkroom.amber)
            Text(verbatim: text)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(Darkroom.amber)
                .lineLimit(1)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(Capsule().fill(Darkroom.amber.opacity(0.12)))
        .overlay(Capsule().strokeBorder(Darkroom.amber.opacity(0.28)))
        .fixedSize()
    }

    private func selectedObjectActionStrip(_ obj: MaskObjectStat) -> some View {
        let areaStr = obj.areaUm2.map { String(format: "%.1f µm²", $0) } ?? "\(Fmt.grouped(obj.areaPx)) px"
        let info = HStack(spacing: 6) {
            Text(verbatim: "Cell #\(obj.id)")
                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(Darkroom.text)
            Text(verbatim: "· \(areaStr) · Circ \(String(format: "%.2f", obj.circularity))")
                .font(.system(size: 11, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(Darkroom.secondary)
        }.fixedSize()

        let actions = HStack(spacing: 3) {
            Button {
                model.zoomToMaskObject(obj)
            } label: {
                Label("Zoom", systemImage: "scope")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
            .fixedSize()

            if model.canSplitCellAlongRuler(obj.id) {
                Button {
                    model.splitMaskCellAlongRuler(obj.id)
                } label: {
                    Label("Split (Ruler)", systemImage: "scissors")
                        .foregroundStyle(WorkbenchPalette.emerald)
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: true))
                .fixedSize()
                .help("Split Cell #\(obj.id) along the active Ruler line (⌘Z to undo)")
            }

            Button {
                model.promoteMaskCellToROI(cellID: obj.id)
            } label: {
                Label("→ ROI", systemImage: "selection.pin.in.out")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
            .fixedSize()
            .help("Promote Cell #\(obj.id) exact contour into ROI Manager")

            Button {
                model.openCropInNewWindow(obj.bbox.insetBy(dx: -24, dy: -24), title: "Cell-\(obj.id)")
            } label: {
                Label("Pop Out", systemImage: "macwindow.badge.plus")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
            .fixedSize()
            .help("Open Cell #\(obj.id) crop in a new Darkroom window")

            if model.canOpenZOrtho {
                Button {
                    model.openZOrthoForRect(obj.bbox.insetBy(dx: -36, dy: -36), title: "Cell #\(obj.id)")
                } label: {
                    Label("3D Z", systemImage: "cube")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
                .fixedSize()
            }

            Button {
                model.toggleFlagMaskCell(obj.id)
            } label: {
                Label(obj.isFlagged ? "Flagged" : "Flag", systemImage: obj.isFlagged ? "flag.fill" : "flag")
                    .foregroundStyle(obj.isFlagged ? Darkroom.amber : Darkroom.text)
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, active: obj.isFlagged, ghost: !obj.isFlagged))
            .fixedSize()
            .help(obj.isFlagged ? "Remove flag from Cell #\(obj.id)" : "Flag Cell #\(obj.id) for review")

            Button {
                model.toggleExcludeMaskCell(obj.id)
            } label: {
                Label("Hide", systemImage: "eye.slash")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
            .fixedSize()

            Rectangle()
                .fill(Darkroom.hairline)
                .frame(width: 1, height: 14)
                .padding(.horizontal, 2)

            Button {
                confirmEraseMaskCell(obj.id)
            } label: {
                Label("Erase", systemImage: "trash")
                    .foregroundStyle(Darkroom.clipRed)
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
            .fixedSize()
            .help("Permanently erase Cell #\(obj.id) from mask")

            Button {
                selectedObjectID = nil
                model.setSelectedCell(id32: nil)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Darkroom.secondary)
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
            .fixedSize()
            .help("Clear object selection")
        }

        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                info
                Spacer(minLength: 4)
                actions
            }
            VStack(alignment: .leading, spacing: 5) {
                info
                ScrollView(.horizontal, showsIndicators: false) {
                    actions
                        .padding(.trailing, 4)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(Darkroom.card)
    }

    private func hiddenObjectsPane(
        allHiddenCount: Int,
        hiddenColumns: [ScientificTableColumn],
        hiddenRows: [ScientificTableRow]
    ) -> some View {
        VStack(spacing: 0) {
            if allHiddenCount > 0 {
                let hiddenSummaryText = Text(verbatim: "\(allHiddenCount) hidden object\(allHiddenCount == 1 ? "" : "s") excluded from overlay, stats, and exports")
                    .font(.system(size: 11))
                    .foregroundStyle(Darkroom.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                let hiddenActionButtons = HStack(spacing: 6) {
                    if let selHidden = selectedHiddenID {
                        Button {
                            selectedHiddenID = nil
                            model.toggleExcludeMaskCell(selHidden)
                        } label: {
                            Text(verbatim: "Restore #\(selHidden)")
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
                        .fixedSize()
                        Button {
                            confirmEraseMaskCell(selHidden)
                        } label: {
                            Label {
                                Text(verbatim: "Erase #\(selHidden)")
                            } icon: {
                                Image(systemName: "trash")
                            }
                            .foregroundStyle(Darkroom.clipRed)
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
                        .fixedSize()
                    }
                    Button("Restore All") {
                        selectedHiddenID = nil
                        model.unhideAllMaskCells()
                        curationFilter = .active
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .fixedSize()

                    Button {
                        let layerName = model.activeMaskLayer?.name ?? model.lastMaskStats?.layerName ?? "Active Mask"
                        pendingConfirmation = .eraseAllHidden(
                            count: allHiddenCount,
                            layerName: layerName,
                            autoSaveUpdatesSidecar: activeLayerAutoSaveUpdatesSidecar()
                        )
                    } label: {
                        Label("Erase All Hidden", systemImage: "trash")
                            .foregroundStyle(Darkroom.clipRed)
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .fixedSize()
                    .help("Erase all \(allHiddenCount) hidden object\(allHiddenCount == 1 ? "" : "s") from the active mask layer (⌘Z to undo)")
                }

                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        hiddenSummaryText
                        Spacer(minLength: 4)
                        hiddenActionButtons
                    }
                    VStack(alignment: .leading, spacing: 5) {
                        hiddenSummaryText
                            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                        HStack {
                            Spacer(minLength: 0)
                            hiddenActionButtons
                        }
                    }
                }
                .padding(.horizontal, 12).padding(.vertical, 7)
                .background(Darkroom.sidebar.opacity(0.45))
                Divider().overlay(Darkroom.hairline)
            }

            if hiddenRows.isEmpty && !objectFilterText.isEmpty {
                VStack(spacing: 10) {
                    Text(verbatim: allHiddenCount == 0
                         ? "No hidden objects in the active mask layer"
                         : "No hidden objects match the search filter")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Darkroom.secondary)
                        .multilineTextAlignment(.center)
                    Text(verbatim: allHiddenCount == 0
                         ? "Hide an object from the table or canvas to exclude it non-destructively from overlays, stats, and exports."
                         : "Clear the search filter to view all \(allHiddenCount) hidden object\(allHiddenCount == 1 ? "" : "s").")
                        .font(.system(size: 11))
                        .foregroundStyle(Darkroom.tertiary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                    Button("Clear Filter") {
                        objectFilterText = ""
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: true))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Darkroom.canvas)
            } else {
                ScientificDataTable(
                    columns: hiddenColumns,
                    rows: hiddenRows,
                    sortSpec: $hiddenSortSpec,
                    selectedRowID: selectedHiddenID.map { "\($0)" },
                    onSelectRow: { row in
                        selectedHiddenID = UInt32(row.id)
                    },
                    onDoubleClickRow: { row in
                        if let cid = UInt32(row.id) {
                            selectedHiddenID = nil
                            model.toggleExcludeMaskCell(cid)
                        }
                    },
                    emptyTitle: allHiddenCount == 0
                        ? "No hidden objects in the active mask layer"
                        : "No hidden objects match the search filter",
                    emptySubtitle: allHiddenCount == 0
                        ? "Hide an object from the table or canvas to exclude it non-destructively from overlays, stats, and exports."
                        : "Clear the search box to view all \(allHiddenCount) hidden objects.",
                    preSorted: true,
                    rowContextMenu: { row in
                        if let cid = UInt32(row.id) {
                            Button {
                                if selectedHiddenID == cid { selectedHiddenID = nil }
                                model.toggleExcludeMaskCell(cid)
                            } label: {
                                Text(verbatim: "Restore Cell #\(cid)")
                            }
                            Button {
                                model.toggleFlagMaskCell(cid)
                            } label: {
                                Text(verbatim: model.isMaskCellFlagged(cid) ? "Unflag Cell #\(cid)" : "Flag Cell #\(cid)")
                            }
                            Divider()
                            Button(role: .destructive) {
                                confirmEraseMaskCell(cid)
                            } label: {
                                Text(verbatim: "Erase Cell #\(cid) from Mask…")
                            }
                        }
                    }
                )
                .contentMargins(.bottom, 14, for: .scrollContent)
                .overlay(alignment: .bottom) {
                    LinearGradient(
                        colors: [.clear, Darkroom.canvas],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: 14)
                    .allowsHitTesting(false)
                }
            }
        }
    }
}
