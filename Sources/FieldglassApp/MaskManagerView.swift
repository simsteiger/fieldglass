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

struct MaskManagerView: View {
    let model: AppModel
    @ViewState private var editingLayerID: UUID?
    @ViewState private var renameDraft = ""
    @ViewState private var pendingTrashLayer: SegmentationMaskLayer? = nil
    @FocusState private var renameFieldFocused: Bool
    @ViewState private var colorPickerLayerID: UUID?
    @ViewState private var showExportPopover = false
    @ViewState private var showDisplayPopover = false
    @ViewState private var showSegmentPopover = false
    @ViewState private var showLayersOverflowPopover = false
    @ViewState private var objectFilterText = ""
    @FocusState private var isObjectSearchFocused: Bool
    @ViewState private var curationFilter: MaskCurationFilter = .active
    @ViewState private var selectedObjectID: UInt32?
    @ViewState private var selectedHiddenID: UInt32?
    @ViewState private var scrollToRowID: String? = nil
    @ViewState private var scrollToRowToken: Int = 0
    @ViewState private var tableSortSpec: ScientificSortSpec? = ScientificSortSpec(columnID: "id", direction: .ascending)
    @ViewState private var hiddenSortSpec: ScientificSortSpec? = ScientificSortSpec(columnID: "id", direction: .ascending)
    @ViewState private var summarySortSpec: ScientificSortSpec? = nil
    @ViewState private var showSummaryTable = false
    @ViewState private var additionalLayerStatsCache: [MaskStatsSummary] = []
    @ViewState private var additionalLayerStatsKey: String = ""
    @ViewState private var additionalLayerStatsToken: Int = 0
    @ViewState private var multiLayerSummaryTask: Task<Void, Never>?

    // Memoized object table, sorted rows, and summary cache (avoids rebuilding & re-sorting on every body pass)
    @ViewState private var cachedObjectTableColumns: [ScientificTableColumn] = []
    @ViewState private var cachedObjectTableByRowID: [String: MaskObjectStat] = [:]
    @ViewState private var cachedSortedRows: [ScientificTableRow] = []
    @ViewState private var cachedSortedObjects: [MaskObjectStat] = []
    @ViewState private var cachedObjectTableKey: String = ""
    @ViewState private var cachedObjectSummary: SummaryTableResult? = nil
    @ViewState private var cachedObjectSummaryKey: String = ""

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
        return "\(model.sharedSummaryConfig.grouping.rawValue)|\(model.maskStatsScope.rawValue)|\(model.roiGeometryRevision)|\(roiSig)|\(selROISig)|\(curationFilter.rawValue)|\(objectFilterText)|\(model.imagePixelGeneration)|\(model.showRaw ? 1 : 0)|\(model.maskLayerVersionToken)|\(sig)|\(spotSig)"
    }

    private var objectTableCacheKey: String {
        let statsSig: String = {
            guard let s = model.lastMaskStats else { return "nil" }
            let fp = model.lastMaskStatsFingerprint ?? ""
            return "\(s.objectCount)|\(s.totalAreaPx)|\(s.layerName)|\(s.scopeLabel)|\(s.channelLabels.count)|\(String(format: "%.3f", s.elapsedMs))|\(fp)"
        }()
        let sortSig = tableSortSpec.map { "\($0.columnID):\($0.direction.rawValue)" } ?? "none"
        let tintSig = model.bundle?.channels.map(\.display.tint.name).joined(separator: ",") ?? ""
        return "\(statsSig)|\(model.maskLayerVersionToken)|\(model.imagePixelGeneration)|\(model.showRaw ? 1 : 0)|\(curationFilter.rawValue)|\(objectFilterText)|\(sortSig)|\(tintSig)"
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

    var body: some View {
        attachKeyboardObservers(attachSecondaryObservers(attachPrimaryObservers(rootContent)))
            .alert(
                "Move Primary Mask File to Trash?",
                isPresented: Binding(
                    get: { pendingTrashLayer != nil },
                    set: { if !$0 { pendingTrashLayer = nil } }
                ),
                presenting: pendingTrashLayer
            ) { layer in
                Button("Remove from View Only") {
                    pendingTrashLayer = nil
                    model.removeMaskLayer(layer.id)
                }
                Button("Move File to Trash", role: .destructive) {
                    pendingTrashLayer = nil
                    model.trashMaskLayerFile(layer.id)
                }
                Button("Cancel", role: .cancel) {
                    pendingTrashLayer = nil
                }
            } message: { layer in
                let fname = layer.url?.lastPathComponent ?? layer.name
                let folder = layer.url?.deletingLastPathComponent().lastPathComponent ?? ""
                Text("“\(fname)”\(folder.isEmpty ? "" : " in \(folder)/") is an upstream or external segmentation mask. Moving it to Trash is recoverable via Finder Trash, or you can safely remove it from Fieldglass without touching the file.")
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
            if model.lastMaskStats == nil && !model.maskLayers.isEmpty && !model.isExtractingMaskStats {
                model.extractActiveMaskStats()
            }
            refreshObjectTableCache()
            refreshMultiLayerSummaryIfNeeded()
        }
        .onDisappear {
            multiLayerSummaryTask?.cancel()
            multiLayerSummaryTask = nil
        }
    }

    private func attachPrimaryObservers<V: View>(_ content: V) -> some View {
        content
            .onChange(of: modelSelectedCellID32) { _, newID in
                selectedObjectID = newID
            }
            .onChange(of: model.activeMaskLayerID) { _, _ in
                selectedObjectID = nil
                selectedHiddenID = nil
                model.setSelectedCell(id32: nil)
                refreshMultiLayerSummaryIfNeeded()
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
                if model.maskStatsScope != .fullImage && !model.maskLayers.isEmpty {
                    model.extractActiveMaskStats()
                }
                refreshMultiLayerSummaryIfNeeded()
            }
            .onChange(of: renameFieldFocused) { _, focused in
                if !focused {
                    editingLayerID = nil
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
                guard !isObjectSearchFocused, !renameFieldFocused else { return }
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

        guard !showSummaryTable, !cachedSortedRows.isEmpty else { return }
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
        let spots = model.effectiveSpotiflow != nil ? model.filteredSpotiflowSpots(ignoringImageSync: true) : nil
        let planes32Snapshot = model.resolvedMaskPlanes32ByID()
        let activeCuration = curationFilter
        let filterQuery = objectFilterText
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
                            flaggedIDs: layer.flaggedCellIDs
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
                            flaggedIDs: layer.flaggedCellIDs
                        )
                    }
                    let matchingObjects = Self.filterMaskObjects(
                        extracted.objects,
                        curationFilter: activeCuration,
                        query: filterQuery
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
            Image(systemName: "circle.hexagongrid.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(WorkbenchPalette.emerald)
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
                        Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
                    }
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                .fixedSize()
                .disabled(model.bundle == nil)
                .help("Segment a new mask layer, merge ROI into active layer, or create from Threshold")
                .popover(isPresented: $showSegmentPopover, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 3) {
                        exportMenuRow(
                            title: "New Cellpose / SAM Layer…",
                            symbol: "square.stack.3d.up",
                            enabled: model.bundle != nil
                        ) {
                            showSegmentPopover = false
                            model.openCellposeForActiveRegion(
                                restrictToROI: false,
                                scope: model.managedROIs.isEmpty ? .fullImage : .allManagedROIs,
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
                    Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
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

                if model.hasRemovedDiscoveredMaskLayers {
                    Button("Restore") {
                        model.restoreDiscoveredMaskLayers()
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .fixedSize()
                    .help("Restore removed discovered mask layers from disk")
                }

                if !isLabelMask {
                    Button {
                        showDisplayPopover.toggle()
                    } label: {
                        HStack(spacing: 3.5) {
                            Image(systemName: "slider.horizontal.3")
                                .font(.system(size: 9.5))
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
                        if !model.autoSaveROIsAndMasks {
                            Circle()
                                .fill(Darkroom.amber)
                                .frame(width: 4.5, height: 4.5)
                                .offset(x: 2, y: -1)
                        }
                    }
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: showLayersOverflowPopover))
                .fixedSize()
                .help(model.autoSaveROIsAndMasks
                      ? "Layer actions & Auto-Save (ON)"
                      : "Layer actions · Auto-Save ROIs & Masks is OFF")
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
                            Divider().overlay(Darkroom.hairline).padding(.vertical, 2)
                            Button {
                                showLayersOverflowPopover = false
                                model.clearAllMaskLayers()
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
                                .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true, fill: true))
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
            Text("Double-click name to rename · Right-click for layer actions")
                .font(.system(size: 10.5))
                .foregroundStyle(Darkroom.tertiary)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Darkroom.sidebar.opacity(0.5))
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
                HStack(spacing: 4) {
                    ForEach([(0, "Both"), (1, "Outlines"), (2, "Solid")], id: \.0) { code, label in
                        Button(label) {
                            model.setMaskRenderStyle(code)
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: model.maskRenderStyle == code, fill: true))
                    }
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
        let isPerCellRainbow = !model.customColoredMaskLayerIDs.contains(layer.id)
        let flaggedCount = layer.flaggedCellIDs.subtracting(layer.excludedCellIDs).count
        let hiddenCount = layer.excludedCellIDs.count
        let col = Color(
            red: Double((layer.colorARGB >> 16) & 0xFF) / 255.0,
            green: Double((layer.colorARGB >> 8) & 0xFF) / 255.0,
            blue: Double(layer.colorARGB & 0xFF) / 255.0
        )
        return HStack(spacing: 7) {
            Button {
                colorPickerLayerID = (colorPickerLayerID == layer.id) ? nil : layer.id
            } label: {
                Circle()
                    .fill(col)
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
                                .fill(AngularGradient(
                                    colors: [.red, .yellow, .green, .cyan, .blue, .purple, .red],
                                    center: .center
                                ))
                                .frame(width: 12, height: 12)
                                .overlay(Circle().strokeBorder(Color.white.opacity(0.35), lineWidth: 0.7))
                            Text("Per-Cell Rainbow")
                                .font(.system(size: 11, weight: isPerCellRainbow ? .semibold : .medium))
                                .foregroundStyle(Darkroom.text)
                            Spacer(minLength: 6)
                            if isPerCellRainbow {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 9.5, weight: .bold))
                                    .foregroundStyle(WorkbenchPalette.emerald)
                            }
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 4.5)
                        .background(RoundedRectangle(cornerRadius: 5).fill(isPerCellRainbow ? WorkbenchPalette.emerald.opacity(0.14) : Color.white.opacity(0.05)))
                        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(isPerCellRainbow ? WorkbenchPalette.emerald.opacity(0.45) : Darkroom.hairline))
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
                        .focused($renameFieldFocused)
                        .onAppear { renameFieldFocused = true }
                        .onSubmit {
                            model.renameMaskLayer(layer.id, to: renameDraft)
                            editingLayerID = nil
                            renameFieldFocused = false
                        }
                        .onExitCommand {
                            editingLayerID = nil
                            renameFieldFocused = false
                        }
                } else {
                    HStack(spacing: 5) {
                        Text(verbatim: layer.name)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(Darkroom.text)
                            .lineLimit(1)
                        Text(verbatim: layer.source.rawValue)
                            .font(.system(size: 8.5, weight: .bold, design: .rounded))
                            .padding(.horizontal, 4.5).padding(.vertical, 1)
                            .foregroundStyle(col)
                            .background(Capsule().fill(col.opacity(0.15)))
                    }
                    .onTapGesture(count: 2) {
                        renameDraft = layer.name
                        editingLayerID = layer.id
                        renameFieldFocused = true
                    }
                }

                HStack(spacing: 5) {
                    Text(verbatim: "\(Fmt.grouped(layer.activeObjectCount)) object\(layer.activeObjectCount == 1 ? "" : "s")")
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(WorkbenchPalette.emerald)
                    if let scope = layer.roiScopeLabel, !scope.isEmpty {
                        Text(verbatim: scope)
                            .font(.system(size: 9.5, design: .monospaced))
                            .foregroundStyle(Darkroom.tertiary)
                            .padding(.horizontal, 5).padding(.vertical, 0.5)
                            .background(Capsule().fill(Color.white.opacity(0.06)))
                            .lineLimit(1)
                    }
                }

                if flaggedCount > 0 || hiddenCount > 0 {
                    HStack(spacing: 4) {
                        if flaggedCount > 0 {
                            Text(verbatim: "\(flaggedCount) flagged")
                                .font(.system(size: 9, weight: .semibold, design: .monospaced))
                                .foregroundStyle(Darkroom.amber)
                                .padding(.horizontal, 5).padding(.vertical, 1)
                                .background(Capsule().fill(Darkroom.amber.opacity(0.14)))
                        }
                        if hiddenCount > 0 {
                            Text(verbatim: "\(hiddenCount) hidden")
                                .font(.system(size: 9, weight: .medium, design: .monospaced))
                                .foregroundStyle(Darkroom.secondary)
                                .padding(.horizontal, 5).padding(.vertical, 1)
                                .background(Capsule().fill(Color.white.opacity(0.08)))
                        }
                    }
                }
            }

            Spacer(minLength: 4)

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
                    Button {
                        if canTrashGenerated {
                            model.trashMaskLayerFile(layer.id)
                        } else {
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
                        ? "Remove generated mask and move file in _fieldglass_masks/ to Trash"
                        : "Remove mask layer from view without deleting original file (⌘Z to undo)")
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 7).fill(isActive ? Color.white.opacity(0.11) : Darkroom.card))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(isActive ? col.opacity(0.75) : Darkroom.hairline))
        .contentShape(RoundedRectangle(cornerRadius: 7))
        .onTapGesture {
            guard !isActive || model.lastMaskStats == nil else { return }
            model.selectMaskLayer(layer.id)
            model.extractActiveMaskStats()
        }
        .contextMenu {
            Button("Rename…") {
                renameDraft = layer.name
                editingLayerID = layer.id
                renameFieldFocused = true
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
                    if model.isProtectedMaskLayer(layer) {
                        Button("Move File to Trash…", role: .destructive) {
                            pendingTrashLayer = layer
                        }
                    } else {
                        Button("Remove & Move File to Trash", role: .destructive) {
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
        query: String
    ) -> [MaskObjectStat] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return objects.filter { obj in
            if curationFilter == .flagged && !obj.isFlagged { return false }
            guard !q.isEmpty else { return true }
            return "\(obj.id)".contains(q)
                || "#\(obj.id)".contains(q)
                || (obj.roiName?.lowercased().contains(q) == true)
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
        return Self.filterMaskObjects(stats.objects, curationFilter: curationFilter, query: objectFilterText)
    }

    private func filteredHiddenIDs(_ hiddenIDs: [UInt32]) -> [UInt32] {
        let q = objectFilterText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return hiddenIDs }
        return hiddenIDs.filter { cid in
            "\(cid)".contains(q) || "#\(cid)".contains(q)
        }
    }

    private func confirmEraseMaskCell(_ cellID: UInt32) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Erase Cell #\(cellID)?"
        alert.informativeText = "Removes Cell #\(cellID) from this mask layer in session (⌘Z to undo; disk files are untouched)."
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

        var columns: [ScientificTableColumn] = [
            ScientificTableColumn(id: "id", title: "ID", width: .fixed(64), alignment: .leading),
        ]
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
            title: "Perim (px)",
            width: .fixed(72),
            alignment: .trailing
        ))
        columns.append(ScientificTableColumn(
            id: "circ",
            title: "Circ",
            width: .fixed(50),
            alignment: .trailing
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
                width: .fixed(94),
                alignment: .trailing,
                accentColor: accent,
                help: "Mean 16-bit intensity in \(lbl)"
            ))
            if hasSpots {
                columns.append(ScientificTableColumn(
                    id: "chSpots_\(idx)",
                    title: "\(shortName) Spots",
                    width: .fixed(90),
                    alignment: .trailing,
                    accentColor: accent,
                    help: "Per-channel spots inside object for \(lbl)"
                ))
            }
        }
        columns.append(ScientificTableColumn(
            id: "status",
            title: "Status",
            width: .fixed(72),
            alignment: .center
        ))

        var rows: [ScientificTableRow] = []
        rows.reserveCapacity(objects.count)
        var objectByRowID: [String: MaskObjectStat] = [:]
        objectByRowID.reserveCapacity(objects.count)

        for obj in objects {
            let rowID = "\(obj.id)"
            let areaText: String = {
                if hasCalibratedArea {
                    if let a = obj.areaUm2 { return String(format: "%.1f", a) }
                    return "\(obj.areaPx) px"
                }
                return Fmt.grouped(obj.areaPx)
            }()
            let areaSort = obj.areaUm2 ?? Double(obj.areaPx)

            var cells: [String: ScientificCellContent] = [
                "id": ScientificCellContent(
                    "#\(obj.id)",
                    textColor: obj.isFlagged ? Darkroom.amber : Darkroom.text,
                    isMonospaced: true,
                    isBold: obj.isFlagged,
                    sortNumber: Double(obj.id)
                ),
                "area": ScientificCellContent(
                    areaText,
                    textColor: Darkroom.secondary,
                    isMonospaced: true,
                    sortNumber: areaSort
                ),
                "perim": ScientificCellContent(
                    String(format: "%.1f", obj.perimeterPx),
                    textColor: Darkroom.secondary,
                    isMonospaced: true,
                    sortNumber: obj.perimeterPx
                ),
                "circ": ScientificCellContent(
                    String(format: "%.2f", obj.circularity),
                    textColor: Darkroom.secondary,
                    isMonospaced: true,
                    sortNumber: obj.circularity
                ),
                "status": obj.isFlagged
                    ? ScientificCellContent(
                        "",
                        badge: ScientificCellBadge("Flagged", color: Darkroom.amber),
                        sortNumber: 1,
                        sortText: "Flagged"
                    )
                    : ScientificCellContent(
                        "—",
                        textColor: Darkroom.tertiary,
                        isMonospaced: true,
                        sortNumber: 0,
                        sortText: ""
                    ),
            ]
            if hasROI {
                cells["roi"] = ScientificCellContent(
                    obj.roiName ?? "—",
                    textColor: obj.roiName != nil ? Color(red: 0.14, green: 0.92, blue: 1.0) : Darkroom.tertiary
                )
            }
            if hasSpots {
                let sc = obj.spotCount ?? 0
                cells["totalSpots"] = ScientificCellContent(
                    obj.spotCount.map(String.init) ?? "0",
                    textColor: sc > 0 ? Color(red: 0.14, green: 0.92, blue: 1.0) : Darkroom.tertiary,
                    isMonospaced: true,
                    sortNumber: Double(sc)
                )
            }
            for (idx, _) in chLabels.enumerated() {
                if idx < obj.channels.count {
                    let ch = obj.channels[idx]
                    cells["chMean_\(idx)"] = ScientificCellContent(
                        String(format: "%.1f", ch.mean),
                        textColor: Darkroom.text,
                        isMonospaced: true,
                        sortNumber: ch.mean
                    )
                    if hasSpots {
                        let chSc = ch.spotCount ?? 0
                        cells["chSpots_\(idx)"] = ScientificCellContent(
                            ch.spotCount.map(String.init) ?? "0",
                            textColor: chSc > 0 ? Color(red: 0.14, green: 0.92, blue: 1.0) : Darkroom.tertiary,
                            isMonospaced: true,
                            sortNumber: Double(chSc)
                        )
                    }
                } else {
                    cells["chMean_\(idx)"] = .dash
                    if hasSpots { cells["chSpots_\(idx)"] = .dash }
                }
            }

            objectByRowID[rowID] = obj
            rows.append(ScientificTableRow(
                id: rowID,
                cells: cells,
                isFlagged: obj.isFlagged,
                rowTint: obj.isFlagged ? Darkroom.amber.opacity(0.05) : nil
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
                isFlagged: isFlagged,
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
        let flaggedCount = model.activeMaskFlaggedCount
        let allHiddenIDs = (model.activeMaskLayer?.excludedCellIDs ?? []).sorted()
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
        let showingSummary = !isHiddenTab && showSummaryTable && (summaryResult != nil) && !sortedObjects.isEmpty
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
                        ? "\(Fmt.grouped(sortedObjects.count))/\(Fmt.grouped(s.objectCount)) · \(String(format: "%.0f ms", s.elapsedMs))"
                        : "\(Fmt.grouped(s.objectCount)) active · \(String(format: "%.0f ms", s.elapsedMs))"
                    Text(verbatim: countText)
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .padding(.horizontal, 6.5).padding(.vertical, 2)
                        .foregroundStyle(WorkbenchPalette.emerald)
                        .background(Capsule().fill(WorkbenchPalette.emerald.opacity(0.14)))
                        .lineLimit(1)
                        .fixedSize()
                }
            }

            let curationAndExportButtons = HStack(spacing: 5) {
                if flaggedCount > 0 {
                    Button {
                        model.hideFlaggedMaskCells()
                    } label: {
                        Label("Exclude Flagged (\(flaggedCount))", systemImage: "eye.slash")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .fixedSize()
                    .help("Exclude all visible flagged objects from overlay, stats, and exports")
                }

                if !allHiddenIDs.isEmpty {
                    Button {
                        model.bakeCleanMaskLayer()
                    } label: {
                        Label("Bake Clean Layer", systemImage: "square.stack.3d.up")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .fixedSize()
                    .help("Create a new mask layer with hidden objects permanently removed")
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

                TableExportToolbarButtons(
                    showSummary: !isHiddenTab && showingSummary,
                    isDisabled: !canExportCurrentTab,
                    detailCopyLabel: isHiddenTab ? "Copy Hidden TSV" : "Copy TSV",
                    detailCSVLabel: isHiddenTab ? "Hidden CSV…" : "CSV…",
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

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    titleAndBadge
                    Spacer(minLength: 4)
                    curationAndExportButtons
                }
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        titleAndBadge
                        Spacer(minLength: 4)
                    }
                    HStack {
                        Spacer(minLength: 0)
                        curationAndExportButtons
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Darkroom.sidebar.opacity(0.6))

            // Row 2: Adaptive Curation Filter Pills + Scope + Search
            let curationPills = HStack(spacing: 3) {
                Button("Active") { curationFilter = .active }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: curationFilter == .active))
                Button("Flagged\(flaggedCount > 0 ? " (\(flaggedCount))" : "")") { curationFilter = .flagged }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: curationFilter == .flagged))
                Button("Hidden\(allHiddenIDs.isEmpty ? "" : " (\(allHiddenIDs.count))")") { curationFilter = .hidden }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: curationFilter == .hidden))
            }.fixedSize()

            let scopePicker = Picker("", selection: Binding(
                get: { model.maskStatsScope },
                set: { model.extractActiveMaskStats(scope: $0) }
            )) {
                ForEach(ROIRunScope.allCases) { sc in
                    Text(sc.rawValue).tag(sc)
                }
            }
            .labelsHidden()
            .controlSize(.small)
            .frame(width: 112)

            let searchBox = HStack(spacing: 4) {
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
            .padding(.horizontal, 7).padding(.vertical, 3.5)
            .background(RoundedRectangle(cornerRadius: 5).fill(Color.black.opacity(0.28)))
            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Darkroom.hairline))

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    curationPills
                    if !isHiddenTab {
                        scopePicker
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
                    if !isHiddenTab, let fallback = roiScopeFallbackText {
                        scopeFallbackPill(fallback)
                    }
                    searchBox.frame(minWidth: 0, maxWidth: .infinity)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Darkroom.sidebar.opacity(0.35))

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
                    .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                    .fixedSize()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(Darkroom.amber.opacity(0.11))
            }

            // Live Summary Bar for active / flagged objects
            if !isHiddenTab, let summaryResult, !sortedObjects.isEmpty {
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
                    showSummaryTable: $showSummaryTable,
                    summarySortSpec: summarySortSpec,
                    hideDuplicateTSVCSV: showSummaryTable,
                    suggestedCSVFilename: "\(stem)_mask_summary.csv",
                    exportDirectoryURL: model.bundle?.sourceDirectory,
                    onFeedback: { model.flashStatus($0) }
                )
            }

            // 2-Way Synced Selected-Object Action Strip
            if let sel = selectedObject, !showSummaryTable {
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
                    } else if showSummaryTable, let summaryResult, !sortedObjects.isEmpty {
                        ScientificSummaryTableView(result: summaryResult, sortSpec: $summarySortSpec)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        ScientificDataTable(
                            columns: objectColumns,
                            rows: sortedObjectRows,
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
                                : (stats == nil ? "Measuring objects…" : "No objects match the current scope or filter"),
                            emptySubtitle: model.maskLayers.isEmpty
                                ? "Segment or import a mask layer on the left to inspect per-object area, circularity, and channel intensities."
                                : (stats == nil
                                   ? "Select a mask layer or click refresh to measure segmented objects."
                                   : "Clear the search filter or broaden your scope to see objects."),
                            preSorted: true,
                            rowContextMenu: { row in
                                if let obj = objectByRowID[row.id] {
                                    Button("Zoom to Object #\(obj.id)") {
                                        selectedObjectID = obj.id
                                        model.zoomToMaskObject(obj)
                                    }
                                    Button(obj.isFlagged ? "Unflag Object #\(obj.id)" : "Flag Object #\(obj.id)") {
                                        model.toggleFlagMaskCell(obj.id)
                                    }
                                    Button("Hide / Exclude Object #\(obj.id)") {
                                        model.toggleExcludeMaskCell(obj.id)
                                    }
                                    Divider()
                                    Button("Open Object #\(obj.id) in New Window") {
                                        model.openCropInNewWindow(obj.bbox.insetBy(dx: -24, dy: -24), title: "Cell-\(obj.id)")
                                    }
                                    if model.canOpenZOrtho {
                                        Button("3D Orthogonal Z-View of Object #\(obj.id)") {
                                            model.openZOrthoForRect(obj.bbox.insetBy(dx: -36, dy: -36), title: "Object #\(obj.id)")
                                        }
                                    }
                                    Button("Promote Object #\(obj.id) → Contour ROI") {
                                        model.promoteMaskCellToROI(cellID: obj.id)
                                    }
                                    Button("Copy Cropped PNG") {
                                        model.copyCroppedImageToClipboard(obj.bbox.insetBy(dx: -20, dy: -20), title: "Obj-\(obj.id)")
                                    }
                                    Divider()
                                    Button("Erase Object #\(obj.id) from Mask…", role: .destructive) {
                                        confirmEraseMaskCell(obj.id)
                                    }
                                }
                            }
                        )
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
                .foregroundStyle(WorkbenchPalette.emerald)
            Text(verbatim: "· \(areaStr) · Circ \(String(format: "%.2f", obj.circularity))")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(Darkroom.secondary)
        }.fixedSize()

        let actions = HStack(spacing: 5) {
            Button {
                model.zoomToMaskObject(obj)
            } label: {
                Label("Zoom", systemImage: "scope")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .fixedSize()

            Button {
                model.promoteMaskCellToROI(cellID: obj.id)
            } label: {
                Label("→ ROI", systemImage: "selection.pin.in.out")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .fixedSize()
            .help("Promote Cell #\(obj.id) exact contour into ROI Manager")

            Button {
                model.openCropInNewWindow(obj.bbox.insetBy(dx: -24, dy: -24), title: "Cell-\(obj.id)")
            } label: {
                Label("Pop Out", systemImage: "macwindow.badge.plus")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .fixedSize()
            .help("Open Cell #\(obj.id) crop in a new Darkroom window")

            if model.canOpenZOrtho {
                Button {
                    model.openZOrthoForRect(obj.bbox.insetBy(dx: -36, dy: -36), title: "Cell #\(obj.id)")
                } label: {
                    Label("3D Z", systemImage: "cube")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .fixedSize()
            }

            DarkroomTogglePill(
                "Flagged",
                systemImage: obj.isFlagged ? "flag.fill" : "flag",
                isOn: obj.isFlagged,
                activeTint: Darkroom.amber,
                helpText: obj.isFlagged ? "Remove flag from Cell #\(obj.id)" : "Flag Cell #\(obj.id) for review"
            ) {
                model.toggleFlagMaskCell(obj.id)
            }
            .fixedSize()

            Button {
                model.toggleExcludeMaskCell(obj.id)
            } label: {
                Label("Hide", systemImage: "eye.slash")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .fixedSize()

            Button {
                confirmEraseMaskCell(obj.id)
            } label: {
                Label("Erase", systemImage: "trash")
                    .foregroundStyle(Darkroom.clipRed)
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .fixedSize()
            .help("Permanently erase Cell #\(obj.id) from mask")

            Button {
                selectedObjectID = nil
                model.setSelectedCell(id32: nil)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .semibold))
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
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
        .padding(.vertical, 6)
        .background(WorkbenchPalette.emerald.opacity(0.08))
    }

    private func hiddenObjectsPane(
        allHiddenCount: Int,
        hiddenColumns: [ScientificTableColumn],
        hiddenRows: [ScientificTableRow]
    ) -> some View {
        VStack(spacing: 0) {
            if allHiddenCount > 0 {
                HStack(spacing: 8) {
                    Text(verbatim: "\(allHiddenCount) hidden object\(allHiddenCount == 1 ? "" : "s") excluded from overlay, stats, and exports")
                        .font(.system(size: 11))
                        .foregroundStyle(Darkroom.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if let selHidden = selectedHiddenID {
                        Button("Restore #\(selHidden)") {
                            selectedHiddenID = nil
                            model.toggleExcludeMaskCell(selHidden)
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
                        Button {
                            confirmEraseMaskCell(selHidden)
                        } label: {
                            Label("Erase #\(selHidden)", systemImage: "trash")
                                .foregroundStyle(Darkroom.clipRed)
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
                    }
                    Button("Restore All") {
                        selectedHiddenID = nil
                        model.unhideAllMaskCells()
                        curationFilter = .active
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))

                    Button {
                        selectedHiddenID = nil
                        model.eraseHiddenMaskCells()
                        curationFilter = .active
                    } label: {
                        Label("Erase All Hidden", systemImage: "trash")
                            .foregroundStyle(Darkroom.clipRed)
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .help("Erase all \(allHiddenCount) hidden object\(allHiddenCount == 1 ? "" : "s") from the active mask layer (⌘Z to undo)")
                }
                .padding(.horizontal, 12).padding(.vertical, 7)
                .background(Darkroom.sidebar.opacity(0.45))
                Divider().overlay(Darkroom.hairline)
            }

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
                        Button("Restore Cell #\(cid)") {
                            if selectedHiddenID == cid { selectedHiddenID = nil }
                            model.toggleExcludeMaskCell(cid)
                        }
                        Button(model.isMaskCellFlagged(cid) ? "Unflag Cell #\(cid)" : "Flag Cell #\(cid)") {
                            model.toggleFlagMaskCell(cid)
                        }
                        Divider()
                        Button("Erase Cell #\(cid) from Mask…", role: .destructive) {
                            confirmEraseMaskCell(cid)
                        }
                    }
                }
            )
        }
    }
}
