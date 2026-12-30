import AppKit
import SwiftUI
import FieldglassCore

// MARK: - Unified Spots & RS-FISH Workspace (⇧⌘O Layers & Table · ⌥⌘O PSF & Overlap)
//
// Single cohesive window combining:
//  - Tab 1 (Layers & Table): Multi-layer spot stack (Spotiflow, Instant DoG + Radial Symmetry,
//    Fiji RS-FISH, TrackMate, Big-FISH CSV), channel-targeted instant & Fiji RS-FISH detection
//    with exact ROI crop-offset support, display style/color, A↔B consensus comparison,
//    unified sortable ScientificDataTable, 1-click PSF evaluation, multi-color overlap badges,
//    and custom scientific summarization.
//  - Tab 2 (PSF & Overlap): Spatial-scoped 8× PSF loupe, honest neighborhood PSF visualizer,
//    cross-channel check at selected spot, and 2-color/3-color/N-color Spot Overlap Finder.

private enum SpotQuickFilterChip: String, CaseIterable, Identifiable {
    case all = "All"
    case inCells = "In Cells"
    case outside = "Outside"
    case confident = "Confident"
    case multiColor = "Multi-Color"
    var id: String { rawValue }
}

private enum SpotDetectEngine: String, CaseIterable, Identifiable {
    case dogRS = "DoG+RS"
    case rsFish = "RS-FISH"
    case spotiflow = "Spotiflow"
    var id: String { rawValue }
}

private struct SyncedHiddenChannelDiagnosis {
    let hiddenSpotCount: Int
    let channelLabels: [String]
    let imageChannelIndices: [Int]
}

struct SpotManagerView: View {
    let model: AppModel
    var onTableReady: (() -> Void)? = nil
    @ViewState private var editingRunID: String?
    @ViewState private var renameDraft = ""
    @ViewState private var renameDidCancel = false
    @FocusState private var focusedRenameRunID: String?
    @FocusState private var isSpotSearchFocused: Bool
    @ViewState private var colorPickerRunID: String?
    @ViewState private var showExportPopover = false
    @ViewState private var showDisplayPopover = false
    @ViewState private var showFiltersPopover = false
    @ViewState private var spotFilterText = ""
    @ViewState private var quickChip: SpotQuickFilterChip = .all
    @ViewState private var tableSortSpec: ScientificSortSpec? = ScientificSortSpec(columnID: "prob", direction: .descending)
    @ViewState private var spotRunScope: ROIRunScope = .fullImage
    @ViewState private var selectedDetectEngine: SpotDetectEngine = .dogRS
    @ViewState private var instantSigma: Double = 1.5
    @ViewState private var instantSNR: Double = 5.0
    @ViewState private var detectFeedback: String?
    @ViewState private var rsInstalled: Bool = FijiRSFishLauncher.isRSFishInstalledCached ?? false
    @ViewState private var rsStatus: String?
    @ViewState private var rsError: String?
    @ViewState private var showRSFishSettings = false
    @ViewState private var rsInteractiveMode = false
    @ViewState private var rsCustomThresholdEnabled = false
    @ViewState private var rsCustomThreshold: Double = 0.007
    @ViewState private var rsCustomSpotMinEnabled = false
    @ViewState private var rsCustomSpotMin: Double = 0.0
    @ViewState private var rsSupportRadius: Int = 3
    @ViewState private var rsMaxError: Double = 1.5
    @ViewState private var rsMinInlierRatio: Double = 0.10
    @ViewState private var rsBackgroundMethod: FijiRSFishParams.BackgroundMethod = .none
    @ViewState private var rsIntensityMethod: FijiRSFishParams.IntensityMethod = .linear
    @ViewState private var cachedRSFishBaseline: FijiRSFishParams? = nil
    @ViewState private var cachedRSFishBaselineKey: String = ""
    @ViewState private var rsFishCalibrationTask: Task<Void, Never>? = nil
    @ViewState private var rsFishCalibrationInFlightKey: String = ""
    @ViewState private var rsFishCalibrationPendingApplyToFields = false

    // Async off-main-thread spot table, overlap & summary pipeline cache
    @ViewState private var overlapCacheKey = ""
    @ViewState private var overlapResult: SpotOverlapAnalysisResult?
    @ViewState private var displayRows: [ScientificTableRow] = []
    @ViewState private var displaySpotsByID: [String: SpotiflowSpot] = [:]
    @ViewState private var sortedFilteredSpotsCache: [SpotiflowSpot] = []
    @ViewState private var topPSFCandidatesCache: [SpotiflowSpot] = []
    @ViewState private var topPSFFingerprintCache: UInt64 = 0
    @ViewState private var totalFilteredCount: Int = 0
    @ViewState private var cachedSpotSummary: SummaryTableResult?
    @ViewState private var isComputingTable = false
    @ViewState private var hasCompletedInitialTableLoad = false
    @ViewState private var tableComputeTask: Task<Void, Never>?
    @ViewState private var tableComputeToken = 0

    // 1-click inline PSF evaluation cache (async up to 500 prioritized visible spots)
    @ViewState private var evaluatePSFEnabled = false
    @ViewState private var isEvaluatingPSF = false
    @ViewState private var evaluatedPSFCacheKey = ""
    @ViewState private var evaluatedPSFBySpotID: [Int: SpotPSFFit] = [:]
    @ViewState private var psfEvalToken = 0

    // Custom Scientific Summarization (shared via model.sharedSummaryConfig)
    @ViewState private var showSummaryTable = false
    @ViewState private var summarySortSpec: ScientificSortSpec? = nil
    // Multi-selection for non-destructive batch spot rejection / restoration
    @ViewState private var selectedSpotIDs: Set<Int> = []
    @ViewState private var lastSelectedSpotID: Int? = nil
    @ViewState private var compartmentHighlightEnabled = false

    private var tablePipelineTrigger: String {
        let runID = model.activeSpotiflowRun?.id ?? "none"
        let total = model.activeSpotiflowRun?.dataset.totalCount ?? 0
        let sortKey = tableSortSpec.map { "\($0.columnID):\($0.direction.rawValue)" } ?? "none"
        let compKey = model.cachedCompartmentAnalysis.map {
            "\($0.allAnnotatedSpots.count)|\($0.config.rule.rawValue)|\($0.config.clampedRimWidthPx)|\($0.primaryMaskName ?? "")|\($0.secondaryMaskName ?? "")"
        } ?? "nocomp"
        let compFilterKey = model.activeCompartmentFilter?.rawValue ?? "all"
        let sumMetrics = model.sharedSummaryConfig.effectiveMetrics.map(\.rawValue).joined(separator: ",")
        let sumCh = model.sharedSummaryConfig.selectedChannelLabels.map { $0.sorted().joined(separator: ",") } ?? "all"
        let sumKey = "\(model.sharedSummaryConfig.grouping.rawValue)|\(sumMetrics)|\(model.sharedSummaryConfig.includeGeometry)|\(model.sharedSummaryConfig.includeIntensity)|\(model.sharedSummaryConfig.includeSpots)|\(sumCh)"
        let colocKey = model.spotColocOnlyOverlay
            ? "coloc:\(model.spotColocPairLabels?.0 ?? ""):\(model.spotColocHighlightIDs.count)"
            : "all"
        let perChKey = model.spotChannelThresholds.isEmpty
            ? "u"
            : model.spotChannelThresholds.keys.sorted().map { "\($0)=\(String(format: "%.2f", model.spotChannelThresholds[$0] ?? model.spotProbThreshold))" }.joined(separator: ";")
        let hiddenKey = model.hiddenSpotChannels.sorted().joined(separator: ",")
        let visMask = model.spotSyncWithImageChannels
            ? (model.bundle?.channels.map { $0.display.isVisible ? "1" : "0" }.joined() ?? "")
            : "indep"
        let calX = model.bundle?.physicalSizeXUm.map { String(format: "%.6g", $0) } ?? "none"
        let calY = model.bundle?.physicalSizeYUm.map { String(format: "%.6g", $0) } ?? "none"
        return "\(model.textureGeneration)|\(model.maskLayerVersionToken)|\(model.spotRevisionToken)|\(model.spotCurationVersion)|\(model.showExcludedSpotsInTable ? 1 : 0)|\(runID)|\(total)|\(model.allSpotiflowRuns.count)|\(String(format: "%.3f", model.spotProbThreshold))|\(perChKey)|\(hiddenKey)|\(model.spotSyncWithImageChannels)|\(visMask)|\(model.spotCellFilter.rawValue)|\(quickChip.rawValue)|\(spotFilterText)|\(sortKey)|\(String(format: "%.2f", model.spotOverlapRadiusPx))|\(compKey)|\(compFilterKey)|\(sumKey)|\(colocKey)|\(evaluatePSFEnabled)|\(evaluatedPSFBySpotID.count)|\(psfEvalToken)|\(calX)|\(calY)"
    }

    var body: some View {
        attachTertiaryObservers(attachSecondaryObservers(attachPrimaryObservers(rootContent)))
    }

    private var rootContent: some View {
        VStack(spacing: 0) {
            headerBar
            Divider().overlay(Darkroom.hairline)

            if model.activeSpotsTab == .inspector {
                SpotiflowInvestigatorView(model: model, embedded: true)
                    .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack(spacing: 0) {
                    layersPane
                        .frame(width: 304)
                        .clipped()
                    Divider().overlay(Darkroom.hairline)
                    spotExplorerPane
                        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
                        .clipped()
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Darkroom.canvas)
        .preferredColorScheme(.dark)
        .onAppear {
            model.ensureSpotDetectionChannelsInitialized()
            if model.showExcludedSpotsInTable {
                let activeExcluded = model.activeSpotiflowRun.map { model.excludedSpotCount(inRun: $0.id) } ?? 0
                if activeExcluded == 0 {
                    model.showExcludedSpotsInTable = false
                }
            }
            if !model.spotCompartmentHighlightIDs.isEmpty,
               model.spotCompartmentHighlightRunID == nil || model.spotCompartmentHighlightRunID == model.activeSpotiflowRun?.id {
                compartmentHighlightEnabled = true
            }
            sanitizeUnavailableQuickFilters()
            syncQuickChipFromCellFilter()
            scheduleTablePipeline(immediate: true, forceOverlap: true)
        }
        .task {
            rsInstalled = await FijiRSFishLauncher.checkRSFishInstalledAsync()
        }
        .onDisappear {
            tableComputeTask?.cancel()
            tableComputeTask = nil
            rsFishCalibrationTask?.cancel()
            rsFishCalibrationTask = nil
            rsFishCalibrationInFlightKey = ""
            rsFishCalibrationPendingApplyToFields = false
            psfEvalToken &+= 1
            isEvaluatingPSF = false
        }
    }

    private func attachPrimaryObservers<V: View>(_ content: V) -> some View {
        content
            .onChange(of: model.loadToken) { _, _ in
                selectedSpotIDs = []
                lastSelectedSpotID = nil
                editingRunID = nil
                renameDraft = ""
                renameDidCancel = false
                focusedRenameRunID = nil
                colorPickerRunID = nil
                showExportPopover = false
                showDisplayPopover = false
                showFiltersPopover = false
                showRSFishSettings = false
                rsFishCalibrationTask?.cancel()
                rsFishCalibrationTask = nil
                rsFishCalibrationInFlightKey = ""
                rsFishCalibrationPendingApplyToFields = false
                cachedRSFishBaseline = nil
                cachedRSFishBaselineKey = ""
                detectFeedback = nil
                rsStatus = nil
                rsError = nil
                overlapCacheKey = ""
                overlapResult = nil
                compartmentHighlightEnabled = false
                quickChip = .all
                psfEvalToken &+= 1
                isEvaluatingPSF = false
                evaluatedPSFCacheKey = ""
                evaluatedPSFBySpotID = [:]
                if model.isLoading {
                    tableComputeTask?.cancel()
                    tableComputeTask = nil
                    tableComputeToken &+= 1
                    isComputingTable = false
                } else if model.activeSpotsTab == .layers {
                    scheduleTablePipeline(immediate: true, forceOverlap: true)
                }
            }
            .onChange(of: model.textureGeneration) { _, _ in
                model.ensureSpotDetectionChannelsInitialized()
                sanitizeUnavailableQuickFilters()
                if evaluatePSFEnabled { refreshEvaluatedPSFIfNeeded(force: true) }
            }
            .onChange(of: model.maskLayerVersionToken) { _, _ in
                sanitizeUnavailableQuickFilters()
            }
            .onChange(of: model.spotCurationVersion) { _, _ in
                sanitizeUnavailableQuickFilters()
            }
            .onChange(of: model.activeSpotiflowRun?.dataset.channels.count) { _, _ in
                sanitizeUnavailableQuickFilters()
            }
            .onChange(of: model.imagePixelGeneration) { _, _ in
                if evaluatePSFEnabled { refreshEvaluatedPSFIfNeeded(force: true) }
            }
            .onChange(of: model.showRaw) { _, _ in
                if evaluatePSFEnabled { refreshEvaluatedPSFIfNeeded(force: true) }
            }
            .onChange(of: model.allSpotiflowRuns.count) { oldCount, newCount in
                if newCount > oldCount,
                   rsStatus != nil,
                   let newest = model.allSpotiflowRuns.last,
                   newest.id.hasPrefix("rsfish-") {
                    rsStatus = nil
                }
            }
            .onChange(of: model.spotCellFilter) { _, _ in
                syncQuickChipFromCellFilter()
            }
            .onChange(of: selectedDetectEngine) { _, engine in
                if engine != .rsFish {
                    showRSFishSettings = false
                }
            }
            .onChange(of: model.focusSearchSignal) { _, _ in
                guard model.focusSearchTargetKind == .spotManager else { return }
                if model.activeSpotsTab != .layers {
                    model.activeSpotsTab = .layers
                }
                if showSummaryTable {
                    showSummaryTable = false
                }
                isSpotSearchFocused = true
                Task { @MainActor in
                    isSpotSearchFocused = true
                }
            }
    }

    private func attachSecondaryObservers<V: View>(_ content: V) -> some View {
        content
            .onChange(of: tablePipelineTrigger) { _, _ in
                guard model.activeSpotsTab == .layers else { return }
                let shouldDebounce = !spotFilterText.isEmpty || model.spotProbThreshold > 0
                scheduleTablePipeline(immediate: !shouldDebounce, forceOverlap: false)
            }
            .onChange(of: model.activeSpotsTab) { _, tab in
                if tab == .layers {
                    scheduleTablePipeline(immediate: true, forceOverlap: false)
                } else {
                    tableComputeTask?.cancel()
                    tableComputeTask = nil
                    isComputingTable = false
                }
            }
            .onChange(of: evaluatePSFEnabled) { _, on in
                if on {
                    refreshEvaluatedPSFIfNeeded(force: true)
                } else {
                    psfEvalToken &+= 1
                    isEvaluatingPSF = false
                    evaluatedPSFBySpotID = [:]
                    evaluatedPSFCacheKey = ""
                    model.cachedInlineSpotPSFResults = []
                    if let col = tableSortSpec?.columnID,
                       ["fwhm", "snr", "flux", "ellip", "r2"].contains(col) {
                        tableSortSpec = ScientificSortSpec(columnID: "prob", direction: .descending)
                    }
                    scheduleTablePipeline(immediate: true, forceOverlap: false)
                }
            }
            .onChange(of: model.activeSpotiflowRun?.id) { _, _ in
                psfEvalToken &+= 1
                isEvaluatingPSF = false
                selectedSpotIDs = []
                lastSelectedSpotID = nil
                compartmentHighlightEnabled = false
                if let newRunID = model.activeSpotiflowRun?.id {
                    if model.excludedSpotCount(inRun: newRunID) == 0 && model.showExcludedSpotsInTable {
                        model.showExcludedSpotsInTable = false
                    }
                } else if model.showExcludedSpotsInTable {
                    model.showExcludedSpotsInTable = false
                }
                quickChip = .all
                sanitizeUnavailableQuickFilters()
                syncQuickChipFromCellFilter()
                overlapCacheKey = ""
                evaluatedPSFCacheKey = ""
                evaluatedPSFBySpotID = [:]
                model.cachedInlineSpotPSFResults = []
                scheduleTablePipeline(immediate: true, forceOverlap: true)
            }
            .onChange(of: model.spotOverlapRadiusPx) { _, _ in
                overlapCacheKey = ""
                scheduleTablePipeline(immediate: true, forceOverlap: true)
            }
            .onChange(of: model.spotStepRowSignal) { _, _ in
                stepVisibleSpot(by: model.spotStepRowDelta)
            }
    }

    private func attachTertiaryObservers<V: View>(_ content: V) -> some View {
        content
            .onChange(of: focusedRenameRunID) { oldID, newID in
                if let lostID = oldID, newID != lostID, editingRunID == lostID {
                    if !renameDidCancel, model.allSpotiflowRuns.contains(where: { $0.id == lostID }) {
                        model.renameSpotLayer(lostID, to: renameDraft)
                    }
                    editingRunID = nil
                    renameDidCancel = false
                }
            }
            .onChange(of: activeRSFishBaselineTrigger) { _, newKey in
                guard showRSFishSettings else { return }
                if newKey.isEmpty {
                    rsFishCalibrationTask?.cancel()
                    rsFishCalibrationTask = nil
                    rsFishCalibrationInFlightKey = ""
                    rsFishCalibrationPendingApplyToFields = false
                    cachedRSFishBaseline = nil
                    cachedRSFishBaselineKey = ""
                } else {
                    refreshRSFishBaselineAsync(applyToCustomFields: false)
                }
            }
            .onChange(of: showRSFishSettings) { _, isOpen in
                if !isOpen {
                    rsFishCalibrationTask?.cancel()
                    rsFishCalibrationTask = nil
                    rsFishCalibrationInFlightKey = ""
                    rsFishCalibrationPendingApplyToFields = false
                }
            }
            .onChange(of: model.spotDeleteKeySignal) { _, _ in
                guard !isSpotSearchFocused, focusedRenameRunID == nil,
                      !showSummaryTable,
                      model.activeSpotsTab == .layers,
                      let activeRunID = model.activeSpotiflowRun?.id else { return }
                let visibleSpotIDs = Set(displaySpotsByID.values.map(\.id))
                let rawTargets: Set<Int> = {
                    if !selectedSpotIDs.isEmpty { return selectedSpotIDs }
                    if let sid = model.selectedSpotID,
                       model.selectedSpotRunID == nil || model.selectedSpotRunID == activeRunID {
                        return [sid]
                    }
                    return []
                }()
                let targets = rawTargets.intersection(visibleSpotIDs)
                guard !targets.isEmpty else { return }
                selectedSpotIDs = []
                lastSelectedSpotID = nil
                let viewingExcluded = model.showExcludedSpotsInTable && model.excludedSpotCount(inRun: activeRunID) > 0
                if viewingExcluded {
                    model.restoreSpots(targets, inRun: activeRunID)
                } else {
                    model.rejectSpots(targets, inRun: activeRunID)
                }
            }
            .onChange(of: model.showExcludedSpotsInTable) { _, _ in
                selectedSpotIDs = []
                lastSelectedSpotID = nil
            }
            .onChange(of: model.spotCompartmentHighlightIDs.isEmpty) { _, isEmpty in
                if isEmpty && totalFilteredCount > 0 {
                    compartmentHighlightEnabled = false
                }
            }
            .onChange(of: model.cachedCompartmentAnalysis == nil) { _, isNil in
                if isNil {
                    compartmentHighlightEnabled = false
                }
            }
    }

    private func stepVisibleSpot(by delta: Int) {
        guard model.activeSpotsTab == .layers, !showSummaryTable, delta != 0 else { return }
        let ordered: [SpotiflowSpot] = !displayRows.isEmpty
            ? displayRows.compactMap { displaySpotsByID[$0.id] }
            : sortedFilteredSpotsCache
        guard !ordered.isEmpty else { return }
        let activeRunID = model.activeSpotiflowRun?.id
        let curIdx: Int = {
            guard let sid = model.selectedSpotID,
                  model.selectedSpotRunID == nil || model.selectedSpotRunID == activeRunID else { return -1 }
            return ordered.firstIndex(where: { $0.id == sid }) ?? -1
        }()
        let nextIdx: Int
        if curIdx < 0 {
            nextIdx = delta >= 0 ? 0 : ordered.count - 1
        } else {
            nextIdx = (curIdx + (delta % ordered.count) + ordered.count) % ordered.count
        }
        let spot = ordered[nextIdx]
        model.selectedSpotID = spot.id
        model.selectedSpotRunID = activeRunID
        if case .spotNeighborhood(let prevID, _, _, let rad) = model.spotInvestigationScope, prevID != spot.id {
            model.spotInvestigationScope = .spotNeighborhood(
                spotID: spot.id,
                centerX: spot.xPx,
                centerY: spot.yPx,
                radiusPx: rad
            )
        }
        model.zoomToSpot(spot, runID: activeRunID)
    }

    private func sanitizeUnavailableQuickFilters() {
        let activeDS = model.activeSpotiflowRun?.dataset
        let hasMultiChannel = (activeDS?.channels.count ?? 0) >= 2
        if quickChip == .multiColor && !hasMultiChannel {
            quickChip = .all
        }
        let hasCellMembership = (model.bundle?.hasMaskOverlay == true)
            || (activeDS?.channels.contains(where: { $0.spotsInCells > 0 }) == true)
        if !hasCellMembership {
            if model.spotCellFilter != .all {
                model.spotCellFilter = .all
                model.invalidateSpotCaches()
            }
            if quickChip == .inCells || quickChip == .outside {
                quickChip = .all
            }
        }
    }

    private func syncQuickChipFromCellFilter() {
        switch model.spotCellFilter {
        case .inCell:
            if quickChip != .inCells { quickChip = .inCells }
        case .outsideCell:
            if quickChip != .outside { quickChip = .outside }
        case .all:
            if quickChip == .inCells || quickChip == .outside {
                quickChip = .all
            }
        }
    }

    // MARK: - Instant Detection & Fiji RS-FISH (Exact ROI Crop-Offset + Displayed Plane)

    private func runInstantDetect(scope: ROIRunScope) {
        NSApp.keyWindow?.makeFirstResponder(nil)
        Task { @MainActor in
            let clampedSigma = min(max(instantSigma, 0.8), 5.0)
            let clampedSNR = min(max(instantSNR, 1.5), 20.0)
            instantSigma = clampedSigma
            instantSNR = clampedSNR
            detectFeedback = nil
            rsStatus = nil
            rsError = nil
            model.runInstantRadialSymmetryLayer(scope: scope, sigma: clampedSigma, snr: clampedSNR) { summary in
                detectFeedback = summary
            }
        }
    }

    private func resolvedFijiRSFishTargetChannel() -> LoadedChannel? {
        guard let b = model.bundle, !b.channels.isEmpty else { return nil }
        let picked = model.resolvedSpotDetectionChannelIndices()
        if let firstIdx = picked.first, b.channels.indices.contains(firstIdx) {
            return b.channels[firstIdx]
        }
        return b.channels.first(where: \.display.isVisible) ?? b.channels[0]
    }

    private func displayedPlane(for ch: LoadedChannel) -> TIFFPlane {
        (model.showRaw ? ch.rawPlane : nil) ?? ch.plane
    }

    private func shortChannelTag(for ch: LoadedChannel) -> String {
        ch.wavelengthNm.map { "\($0) nm" } ?? ch.label
    }

    private func fijiRSFishButtonLabel(selectedChIndices: Set<Int>) -> String {
        guard rsInstalled else { return "Fiji RS-FISH (Install)" }
        if selectedChIndices.count > 1 {
            return "Fiji RS-FISH (\(selectedChIndices.count) ch)"
        }
        if let ch = resolvedFijiRSFishTargetChannel() {
            return "Fiji RS-FISH (\(shortChannelTag(for: ch)))"
        }
        return "Fiji RS-FISH"
    }

    private func spotiflowButtonLabel(selectedChIndices: Set<Int>) -> String {
        if selectedChIndices.count > 1 {
            return "Spotiflow (\(selectedChIndices.count) ch)…"
        }
        if let ch = resolvedFijiRSFishTargetChannel() {
            return "Spotiflow (\(shortChannelTag(for: ch)))…"
        }
        return "Spotiflow…"
    }

    /// Opens the Spotiflow AI runner pre-populated with the selected channels and ROI scope
    /// from the Detect Spots panel so DoG + RS, Fiji RS-FISH, and Spotiflow share one unified workflow.
    private func openSpotiflowWithSelectedChannels() {
        guard let b = model.bundle, !b.isLabelMask else { return }
        model.openRunner(.spots)
        model.runner.spotiflowROIScope = spotRunScope
        let selectedIndices = model.resolvedSpotDetectionChannelIndices()
            .filter { b.channels.indices.contains($0) }
            .sorted()
        guard !selectedIndices.isEmpty else { return }
        let selectedWavelengths = selectedIndices.compactMap { b.channels[$0].wavelengthNm }
        guard selectedWavelengths.count == selectedIndices.count, !selectedWavelengths.isEmpty else { return }
        if model.runner.spotiflowRuns.isEmpty {
            model.runner.spotiflowRuns = SpotiflowRunner.singleDefaultPreset(for: b)
        }
        for idx in model.runner.spotiflowRuns.indices where model.runner.spotiflowRuns[idx].enabled {
            model.runner.spotiflowRuns[idx].channels = selectedWavelengths
        }
    }

    private func selectVisibleNonNuclearSpotChannels() {
        guard let b = model.bundle, !b.channels.isEmpty else { return }
        let nonNuclear = model.defaultSpotDetectionChannels(for: b)
        let visible = Set(b.channels.indices.filter { b.channels[$0].display.isVisible })
        let intersection = visible.intersection(nonNuclear)
        model.spotDetectionChannelsInitialized = true
        if !intersection.isEmpty {
            model.spotDetectionChannelIndices = intersection
        } else if !visible.isEmpty {
            model.spotDetectionChannelIndices = visible
        } else {
            model.spotDetectionChannelIndices = nonNuclear
        }
    }

    private func addManualPeakSpotFromActiveAnchor() {
        guard let b = model.bundle, !b.isLabelMask, !b.channels.isEmpty else { return }
        let anchorPt: CGPoint = {
            if let ctx = model.activeRegionContext {
                let r = ctx.rect
                return CGPoint(x: r.midX, y: r.midY)
            }
            if let r = model.ruler {
                return CGPoint(x: (r.start.x + r.end.x) * 0.5, y: (r.start.y + r.end.y) * 0.5)
            }
            return model.center
        }()
        let targetChannelIndex: Int = {
            let selectedIdx = model.selectedChannelID.flatMap { selID in
                b.channels.firstIndex(where: { $0.id == selID })
            }
            let pickedDetectionIndices = model.resolvedSpotDetectionChannelIndices().filter { b.channels.indices.contains($0) }
            let activeSpotChannelIndices: [Int] = {
                guard let activeDS = model.activeSpotiflowRun?.dataset else { return [] }
                let hiddenLabels = model.effectiveHiddenSpotChannelLabels(for: activeDS, ignoringImageSync: false)
                let visibleSummaries = activeDS.channels.filter { !hiddenLabels.contains($0.label) }
                let targetSummaries = visibleSummaries.isEmpty ? activeDS.channels : visibleSummaries
                return b.channels.indices.filter { idx in
                    let ch = b.channels[idx]
                    return targetSummaries.contains { SpotiflowReader.summaryMatchesChannel($0, channel: ch) }
                }
            }()
            if !activeSpotChannelIndices.isEmpty {
                if let sel = selectedIdx, activeSpotChannelIndices.contains(sel) {
                    return sel
                }
                if let pickedMatch = pickedDetectionIndices.first(where: { activeSpotChannelIndices.contains($0) }) {
                    return pickedMatch
                }
                if let visibleMatch = activeSpotChannelIndices.first(where: { b.channels[$0].display.isVisible }) {
                    return visibleMatch
                }
                return activeSpotChannelIndices[0]
            }
            if !pickedDetectionIndices.isEmpty {
                if let sel = selectedIdx, pickedDetectionIndices.contains(sel) {
                    return sel
                }
                return pickedDetectionIndices[0]
            }
            if let sel = selectedIdx {
                return sel
            }
            return b.channels.firstIndex(where: \.display.isVisible) ?? 0
        }()
        model.addManualSpotAtLocalPeak(near: anchorPt, channelIndex: targetChannelIndex)
    }

    private func beginRename(for run: SpotiflowRun, displayName: String) {
        if let prevID = editingRunID, prevID != run.id, !renameDidCancel,
           model.allSpotiflowRuns.contains(where: { $0.id == prevID }) {
            model.renameSpotLayer(prevID, to: renameDraft)
        }
        renameDidCancel = false
        renameDraft = displayName
        editingRunID = run.id
        focusedRenameRunID = run.id
    }

    private func rsFishBaselineKey(for ch: LoadedChannel) -> String {
        let clampedSigma = min(max(instantSigma, 0.8), 5.0)
        let clampedSNR = min(max(instantSNR, 1.5), 20.0)
        return "\(ch.id.uuidString)|\(model.imagePixelGeneration)|\(model.showRaw ? 1 : 0)|\(String(format: "%.3f", clampedSigma))|\(String(format: "%.3f", clampedSNR))"
    }

    private var activeRSFishBaselineTrigger: String {
        guard showRSFishSettings, let ch = resolvedFijiRSFishTargetChannel() else { return "" }
        return rsFishBaselineKey(for: ch)
    }

    private func refreshRSFishBaselineAsync(applyToCustomFields: Bool) {
        guard let ch = resolvedFijiRSFishTargetChannel() else {
            rsFishCalibrationTask?.cancel()
            rsFishCalibrationTask = nil
            rsFishCalibrationInFlightKey = ""
            rsFishCalibrationPendingApplyToFields = false
            cachedRSFishBaseline = nil
            cachedRSFishBaselineKey = ""
            return
        }
        let key = rsFishBaselineKey(for: ch)
        if cachedRSFishBaselineKey == key, let baseline = cachedRSFishBaseline {
            if applyToCustomFields {
                if !rsCustomThresholdEnabled { rsCustomThreshold = baseline.dogThreshold }
                if !rsCustomSpotMinEnabled { rsCustomSpotMin = baseline.spotIntensityThreshold }
            }
            return
        }
        if rsFishCalibrationTask != nil, rsFishCalibrationInFlightKey == key {
            if applyToCustomFields {
                rsFishCalibrationPendingApplyToFields = true
            }
            return
        }

        rsFishCalibrationTask?.cancel()
        rsFishCalibrationInFlightKey = key
        rsFishCalibrationPendingApplyToFields = applyToCustomFields

        let plane = displayedPlane(for: ch)
        let clampedSigma = min(max(instantSigma, 0.8), 5.0)
        let clampedSNR = min(max(instantSNR, 1.5), 20.0)

        rsFishCalibrationTask = Task { @MainActor in
            let calibrated = await Task.detached(priority: .userInitiated) {
                FijiRSFishParams.calibrated(
                    for: plane,
                    sigma: clampedSigma,
                    snr: clampedSNR
                )
            }.value
            guard !Task.isCancelled else { return }
            if rsFishCalibrationInFlightKey == key {
                rsFishCalibrationTask = nil
                rsFishCalibrationInFlightKey = ""
            }
            let shouldApply = rsFishCalibrationPendingApplyToFields
            rsFishCalibrationPendingApplyToFields = false
            guard let currentCh = resolvedFijiRSFishTargetChannel(),
                  rsFishBaselineKey(for: currentCh) == key else { return }
            cachedRSFishBaseline = calibrated
            cachedRSFishBaselineKey = key
            if shouldApply {
                if !rsCustomThresholdEnabled { rsCustomThreshold = calibrated.dogThreshold }
                if !rsCustomSpotMinEnabled { rsCustomSpotMin = calibrated.spotIntensityThreshold }
            }
        }
    }

    private func buildFijiRSFishPreviewParams(for ch: LoadedChannel, interactiveOverride: Bool? = nil) -> FijiRSFishParams {
        let key = rsFishBaselineKey(for: ch)
        let clampedSigma = min(max(instantSigma, 0.8), 5.0)
        var params: FijiRSFishParams = {
            if let cached = cachedRSFishBaseline, cachedRSFishBaselineKey == key {
                return cached
            }
            if let cached = cachedRSFishBaseline,
               cachedRSFishBaselineKey.hasPrefix("\(ch.id.uuidString)|\(model.imagePixelGeneration)|") {
                return cached
            }
            return FijiRSFishParams(
                interactive: interactiveOverride ?? rsInteractiveMode,
                sigma: clampedSigma,
                dogThreshold: rsCustomThreshold,
                spotIntensityThreshold: rsCustomSpotMin,
                backgroundMethod: rsBackgroundMethod,
                intensityMethod: rsIntensityMethod
            )
        }()
        params.interactive = interactiveOverride ?? rsInteractiveMode
        params.sigma = clampedSigma
        params.backgroundMethod = rsBackgroundMethod
        params.intensityMethod = rsIntensityMethod
        if rsCustomThresholdEnabled {
            params.dogThreshold = min(max(rsCustomThreshold, 0.0001), 0.95)
        }
        if rsCustomSpotMinEnabled {
            params.spotIntensityThreshold = max(0.0, rsCustomSpotMin)
        }
        params.supportRadius = max(1, min(10, rsSupportRadius))
        params.maxError = min(max(rsMaxError, 0.1), 10.0)
        params.minInlierRatio = min(max(rsMinInlierRatio, 0.01), 0.99)
        return params
    }

    private func launchFijiRSFish(interactiveOverride: Bool? = nil, channelIndicesOverride: [Int]? = nil) {
        NSApp.keyWindow?.makeFirstResponder(nil)
        Task { @MainActor in
            guard let b = model.bundle, !b.isLabelMask else { return }
            let targets: [Int] = {
                if let explicit = channelIndicesOverride, !explicit.isEmpty { return explicit }
                let picked = model.resolvedSpotDetectionChannelIndices()
                if !picked.isEmpty { return picked }
                if let ch = resolvedFijiRSFishTargetChannel() { return [ch.index] }
                return []
            }()
            guard !targets.isEmpty else { return }

            rsError = nil
            detectFeedback = nil
            rsStatus = nil
            rsInstalled = await FijiRSFishLauncher.checkRSFishInstalledAsync(forceRefresh: true)

            model.runFijiRSFISHBatch(
                channelIndices: targets,
                scope: spotRunScope,
                sigma: instantSigma,
                snr: instantSNR,
                interactive: interactiveOverride ?? rsInteractiveMode,
                customThreshold: rsCustomThresholdEnabled ? rsCustomThreshold : nil,
                customSpotMin: rsCustomSpotMinEnabled ? rsCustomSpotMin : nil,
                supportRadius: rsSupportRadius,
                maxError: rsMaxError,
                minInlierRatio: rsMinInlierRatio,
                backgroundMethod: rsBackgroundMethod,
                intensityMethod: rsIntensityMethod,
                onError: { msg in
                    rsError = msg
                }
            )
        }
    }

    // MARK: - Async Off-Main-Thread Table, Overlap, Compartment & PSF Pipeline

    nonisolated private static let maxDisplayedRows = 1_500

    nonisolated private static func compartmentRecordMatches(
        _ rec: CompartmentalizedSpotRecord,
        rule: CompartmentRule,
        rimWidth: Int
    ) -> Bool {
        switch rule {
        case .all:
            return true
        case .insidePrimary:
            return rec.primaryMaskID > 0
        case .outsidePrimary:
            return rec.primaryMaskID == 0
        case .cytoplasm:
            return rec.primaryMaskID > 0 && rec.secondaryMaskID == 0
        case .both:
            return rec.primaryMaskID > 0 && rec.secondaryMaskID > 0
        case .primaryRim:
            return rec.primaryMaskID > 0 && (rec.distanceToPrimaryEdgePx ?? Int.max) <= rimWidth
        case .primaryInterior:
            return rec.primaryMaskID > 0 && (rec.distanceToPrimaryEdgePx ?? 0) > rimWidth
        }
    }

    nonisolated private static func shortSpotChannelDisplayName(_ label: String) -> String {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        if let range = trimmed.range(of: "·") {
            let after = trimmed[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            if !after.isEmpty { return after }
        }
        return trimmed
    }

    nonisolated private static func compartmentDisplayBadge(_ compartment: String) -> (text: String, color: Color) {
        switch compartment {
        case "Overlap (A∩B)":
            return ("A∩B", WorkbenchPalette.gold)
        case "Cytoplasm (A−B)":
            return ("A−B", Color(hex: 0x56B4D3))
        case "Rim":
            return ("Rim", WorkbenchPalette.amber)
        case "Interior":
            return ("Interior", WorkbenchPalette.emerald)
        case "Inside A":
            return ("Inside A", WorkbenchPalette.emerald)
        default:
            return ("Outside", Darkroom.tertiary)
        }
    }

    nonisolated private static func compartmentHelpText(
        for compartment: String,
        maskAName: String,
        maskBName: String?,
        rimWidth: Int
    ) -> String {
        let maskB = maskBName ?? "Mask B"
        switch compartment {
        case "Overlap (A∩B)":
            return "Overlap (A∩B): inside both Mask A (\(maskAName)) and Mask B (\(maskB))"
        case "Cytoplasm (A−B)":
            return "Cytoplasm (A−B): inside Mask A (\(maskAName)) and outside Mask B (\(maskB))"
        case "Rim":
            return "Rim: within \(rimWidth) px of Mask A (\(maskAName)) boundary"
        case "Interior":
            return "Interior: deeper than \(rimWidth) px inside Mask A (\(maskAName))"
        case "Inside A":
            return "Inside A: inside Mask A (\(maskAName))"
        default:
            return "Outside Mask A (\(maskAName))"
        }
    }

    nonisolated private static func prioritizeTopPSFCandidates(from spots: [SpotiflowSpot], limit: Int = 500) -> (spots: [SpotiflowSpot], fingerprint: UInt64) {
        guard !spots.isEmpty else { return ([], 0) }
        @inline(__always)
        func isBetter(_ a: SpotiflowSpot, _ b: SpotiflowSpot) -> Bool {
            if a.probability != b.probability { return a.probability > b.probability }
            let pa = a.peakIntensity ?? 0
            let pb = b.peakIntensity ?? 0
            if pa != pb { return pa > pb }
            return a.id < b.id
        }
        let chosen: [SpotiflowSpot]
        if spots.count <= limit {
            chosen = spots.sorted(by: isBetter)
        } else {
            // Fast O(N) top-K with worst-element gate (avoids full O(N log N) sort on 118k+ spots)
            var top = Array(spots.prefix(limit))
            top.sort(by: isBetter)
            for sp in spots.dropFirst(limit) {
                guard let worst = top.last, isBetter(sp, worst) else { continue }
                var lo = 0
                var hi = top.count - 1
                while lo < hi {
                    let mid = (lo + hi) >> 1
                    if isBetter(sp, top[mid]) {
                        hi = mid
                    } else {
                        lo = mid + 1
                    }
                }
                top.insert(sp, at: lo)
                top.removeLast()
            }
            chosen = top
        }
        var hash: UInt64 = 14695981039346656037
        for sp in chosen {
            hash ^= UInt64(bitPattern: Int64(sp.id))
            hash &*= 1099511628211
        }
        return (chosen, hash)
    }

    private func computeOverlapCacheKey(for ds: SpotiflowDataset, radiusPx: Double) -> String {
        let baseKey = model.spotFilterKey(for: ds, ignoringImageSync: false)
        let calX = model.bundle?.physicalSizeXUm.map { String(format: "%.6g", $0) } ?? "none"
        let calY = model.bundle?.physicalSizeYUm.map { String(format: "%.6g", $0) } ?? "none"
        let maskVer = model.spotCellFilter == .all ? 0 : model.maskLayerVersionToken
        return "\(baseKey)|\(ds.channels.count)|r=\(String(format: "%.2f", radiusPx))|cal=\(calX)x\(calY)|m=\(maskVer)"
    }

    private struct SpotTablePipelineOutput: Sendable {
        let overlapKey: String
        let overlapResult: SpotOverlapAnalysisResult?
        let sortedSpots: [SpotiflowSpot]
        let displayRows: [ScientificTableRow]
        let displaySpotsByID: [String: SpotiflowSpot]
        let topPSFCandidates: [SpotiflowSpot]
        let topPSFFingerprint: UInt64
        let summary: SummaryTableResult
        let compartmentMatchingIDs: Set<Int>
    }

    private func scheduleTablePipeline(immediate: Bool, forceOverlap: Bool) {
        tableComputeTask?.cancel()
        guard model.activeSpotsTab == .layers else {
            tableComputeTask = nil
            isComputingTable = false
            return
        }
        guard let activeRun = model.activeSpotiflowRun else {
            overlapCacheKey = ""
            overlapResult = nil
            displayRows = []
            displaySpotsByID = [:]
            sortedFilteredSpotsCache = []
            topPSFCandidatesCache = []
            topPSFFingerprintCache = 0
            totalFilteredCount = 0
            cachedSpotSummary = nil
            isComputingTable = false
            hasCompletedInitialTableLoad = true
            onTableReady?()
            return
        }

        let ds = activeRun.dataset
        let activeRunID = activeRun.id
        let viewingExcluded = model.showExcludedSpotsInTable && model.excludedSpotCount(inRun: activeRunID) > 0
        let allSpots = viewingExcluded ? model.excludedSpots(inRun: activeRunID) : ds.spots
        let manualIDs = model.manualSpotIDs(inRun: activeRunID)
        let hiddenLabels = model.effectiveHiddenSpotChannelLabels(for: ds, ignoringImageSync: false)
        let isCompartmentHighlight = compartmentHighlightEnabled
            || (!model.spotCompartmentHighlightIDs.isEmpty
                && (model.spotCompartmentHighlightRunID == nil || model.spotCompartmentHighlightRunID == activeRunID))
        let colocOnly = model.spotColocOnlyOverlay
        let colocIDs = model.spotColocHighlightIDs
        let overrides = model.spotChannelThresholds
        let globalP = model.spotProbThreshold
        let cellFilter = model.spotCellFilter
        let chip = quickChip
        let rawFilterText = spotFilterText
        let managedROIs = model.managedROIs
        let sortSpec = tableSortSpec
        let hasMultiChannel = ds.channels.count >= 2
        let overlapRadiusPx = model.spotOverlapRadiusPx
        let nextOverlapKey = hasMultiChannel ? computeOverlapCacheKey(for: ds, radiusPx: overlapRadiusPx) : ""
        let reusableOverlap: SpotOverlapAnalysisResult? = (!forceOverlap && hasMultiChannel && nextOverlapKey == overlapCacheKey)
            ? overlapResult
            : nil

        let b = model.bundle
        let bundleW = b?.width ?? 0
        let bundleH = b?.height ?? 0
        let areaPx2: Double? = b.map { Double($0.width * $0.height) }
        let loadedChannelsSnapshot = b?.channels ?? []
        let chOrder = loadedChannelsSnapshot.map(\.label)
        let umX = b?.physicalSizeXUm
        let umY = b?.physicalSizeYUm
        let hasCalibration = (umX ?? 0) > 0
        let summaryConfig = model.sharedSummaryConfig
        let evalPSF = evaluatePSFEnabled
        let fitsSnapshot = evaluatedPSFBySpotID

        // Expected active spot channels so 0-spot channels remain visible in the summary table
        let visibleSpotChannels = ds.channels.map(\.label).filter { !hiddenLabels.contains($0) }
        let expectedChannelLabels: [String] = visibleSpotChannels.isEmpty ? ds.channels.map(\.label) : visibleSpotChannels

        // Precompute immutable Sendable channel color map on MainActor (O(channels))
        let channelColors: [String: Color] = Dictionary(
            ds.channels.map { ($0.label, model.spotChannelColor(wavelengthNm: $0.wavelengthNm, label: $0.label)) },
            uniquingKeysWith: { first, _ in first }
        )
        let defaultSpotColor = WorkbenchPalette.emerald

        let compAnalysis = model.cachedCompartmentAnalysis
        let activeCompRule = model.activeCompartmentFilter
        let hasCompartmentCol = (compAnalysis != nil)
        let compMaskAName = compAnalysis?.primaryMaskName ?? "Mask A"
        let compMaskBName = compAnalysis?.secondaryMaskName
        let activeMaskName = model.activeMaskLayer?.name ?? "Active Mask"

        // Spatial area snapshots for accurate scoped spot density & CSR enrichment denominators
        let cachedFullMaskAreaPx: Int? = (model.maskStatsScope == .fullImage) ? model.lastMaskStats?.totalAreaPx : nil
        let activeCellMaskPlane: TIFFPlane? = (cellFilter != .all)
            ? (model.activeMaskLayer?.effectivePlane() ?? b?.maskPlane)
            : nil
        let activeCellMaskPlane32: MaskPlane? = (cellFilter != .all)
            ? b.flatMap { model.activeMask32Plane(for: $0) }
            : nil
        let planes32Snapshot = model.resolvedMaskPlanes32ByID()
        let compPrimaryMaskLayer: SegmentationMaskLayer? = {
            guard let comp = compAnalysis,
                  let rule = activeCompRule,
                  rule == .primaryRim || rule == .primaryInterior else { return nil }
            if let pid = comp.config.primaryMaskLayerID,
               let match = model.maskLayers.first(where: { $0.id == pid }) {
                return match
            }
            if let name = comp.primaryMaskName,
               let match = model.maskLayers.first(where: { $0.name == name }) {
                return match
            }
            return model.activeMaskLayer ?? model.maskLayers.first
        }()
        let compPrimaryPlane16: TIFFPlane? = compPrimaryMaskLayer?.effectivePlane()
        let compPrimaryPlane32: MaskPlane? = compPrimaryMaskLayer.flatMap { layer in
            guard let p32 = planes32Snapshot[layer.id],
                  p32.width == layer.plane.width,
                  p32.height == layer.plane.height else { return nil }
            return p32
        }
        let compPrimaryExcludedIDs: Set<UInt32> = compPrimaryMaskLayer?.excludedCellIDs ?? []

        tableComputeToken &+= 1
        let token = tableComputeToken
        isComputingTable = true

        tableComputeTask = Task {
            if !immediate {
                try? await Task.sleep(for: .milliseconds(65))
            }
            guard !Task.isCancelled else { return }

            let output = await Task.detached(priority: .userInitiated) { () -> SpotTablePipelineOutput in
                // 1. Base channel/prob/cell/coloc filter (bypassed when reviewing rejected spots so all remain restorable)
                var baseSpots: [SpotiflowSpot] = []
                if viewingExcluded {
                    baseSpots = allSpots
                } else {
                    baseSpots.reserveCapacity(min(allSpots.count, 16_384))
                    for spot in allSpots {
                        let thresh = overrides[spot.channelLabel] ?? globalP
                        guard spot.probability >= thresh else { continue }
                        if colocOnly && !colocIDs.contains(spot.id) { continue }
                        if hiddenLabels.contains(spot.channelLabel) { continue }
                        switch cellFilter {
                        case .all: break
                        case .inCell: if !spot.isInsideCell { continue }
                        case .outsideCell: if spot.isInsideCell { continue }
                        }
                        baseSpots.append(spot)
                    }
                }

                // 2. Multi-color overlap analysis (cached when base filter + radius + calibration + domain unchanged!)
                let exactCSRAreaPx2: Double? = {
                    guard bundleW > 0, bundleH > 0 else { return areaPx2 }
                    let fullArea = bundleW * bundleH
                    switch cellFilter {
                    case .all:
                        return Double(fullArea)
                    case .inCell:
                        if let cached = cachedFullMaskAreaPx, cached > 0 { return Double(cached) }
                        if let m32 = activeCellMaskPlane32 {
                            var pos = 0
                            for lbl in m32.labels where lbl > 0 { pos += 1 }
                            return pos > 0 ? Double(pos) : nil
                        }
                        if let m16 = activeCellMaskPlane {
                            var pos = 0
                            for v in m16.pixels where v > 0 { pos += 1 }
                            return pos > 0 ? Double(pos) : nil
                        }
                        return nil
                    case .outsideCell:
                        let inCellPx: Int? = {
                            if let cached = cachedFullMaskAreaPx, cached > 0 { return cached }
                            if let m32 = activeCellMaskPlane32 {
                                var pos = 0
                                for lbl in m32.labels where lbl > 0 { pos += 1 }
                                return pos
                            }
                            if let m16 = activeCellMaskPlane {
                                var pos = 0
                                for v in m16.pixels where v > 0 { pos += 1 }
                                return pos
                            }
                            return nil
                        }()
                        guard let inCellPx else { return nil }
                        let outside = max(0, fullArea - inCellPx)
                        return outside > 0 ? Double(outside) : nil
                    }
                }()
                let resolvedOverlap: SpotOverlapAnalysisResult? = {
                    if let reusableOverlap { return reusableOverlap }
                    guard hasMultiChannel else { return nil }
                    return SpotOverlapClusterEngine.analyze(
                        spots: baseSpots,
                        maxDistancePx: overlapRadiusPx,
                        physicalSizeXUm: umX,
                        physicalSizeYUm: umY,
                        scopeAreaPx2: exactCSRAreaPx2,
                        channelOrder: chOrder
                    )
                }()
                let clustersBySpot = resolvedOverlap?.clusterBySpotID ?? [:]

                // 3. Compartment annotation index (from shared AppModel.cachedCompartmentAnalysis)
                var compBySpotID: [Int: CompartmentalizedSpotRecord] = [:]
                let rimWidth = compAnalysis?.config.clampedRimWidthPx ?? 3
                if let comp = compAnalysis {
                    compBySpotID.reserveCapacity(comp.allAnnotatedSpots.count)
                    var matchedLayer = false
                    for rec in comp.allAnnotatedSpots where rec.spotLayerID == activeRunID {
                        compBySpotID[rec.spot.id] = rec
                        matchedLayer = true
                    }
                    if !matchedLayer {
                        for rec in comp.allAnnotatedSpots {
                            if compBySpotID[rec.spot.id] == nil {
                                compBySpotID[rec.spot.id] = rec
                            }
                        }
                    }
                }

                // 4. Quick chip + compartment filter
                var chipFiltered: [SpotiflowSpot] = []
                var compMatchedIDs = Set<Int>()
                if viewingExcluded {
                    chipFiltered = baseSpots
                } else {
                    chipFiltered.reserveCapacity(baseSpots.count)
                    for sp in baseSpots {
                        switch chip {
                        case .all, .inCells, .outside:
                            break
                        case .confident:
                            guard sp.probability >= 0.85 else { continue }
                        case .multiColor:
                            guard clustersBySpot[sp.id] != nil else { continue }
                        }
                        if let rule = activeCompRule, rule != .all, compAnalysis != nil {
                            guard let rec = compBySpotID[sp.id],
                                  Self.compartmentRecordMatches(rec, rule: rule, rimWidth: rimWidth) else {
                                continue
                            }
                            compMatchedIDs.insert(sp.id)
                        } else if let rec = compBySpotID[sp.id], rec.primaryMaskID > 0 {
                            compMatchedIDs.insert(sp.id)
                        }
                        chipFiltered.append(sp)
                    }
                }

                // 5. Text search filter
                @inline(__always)
                func effectiveCellID(for sp: SpotiflowSpot) -> UInt32? {
                    if let cid = sp.cellID, cid > 0 { return cid }
                    if let rec = compBySpotID[sp.id], rec.primaryMaskID > 0 { return rec.primaryMaskID }
                    return nil
                }

                let rawQ = rawFilterText.trimmingCharacters(in: .whitespacesAndNewlines)
                let filtered: [SpotiflowSpot]
                if rawQ.isEmpty {
                    filtered = chipFiltered
                } else {
                    let q = rawQ.lowercased()
                    if q.hasPrefix("cell:") {
                        let target = String(q.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                        filtered = target.isEmpty ? chipFiltered : chipFiltered.filter { sp in
                            guard let cid = effectiveCellID(for: sp) else { return false }
                            return "\(cid)" == target || "\(cid)".contains(target)
                        }
                    } else {
                        let matchingROIs = managedROIs.filter { $0.name.lowercased().contains(q) }
                        let normalizedCompact = q.replacingOccurrences(of: " ", with: "")
                        let wantsAnyOverlap = (normalizedCompact == "overlap" || normalizedCompact == "multi" || normalizedCompact == "multicolor" || normalizedCompact == "multi-color")
                        let wantedColorCount: Int? = {
                            if normalizedCompact == "2-color" || normalizedCompact == "2color" { return 2 }
                            if normalizedCompact == "3-color" || normalizedCompact == "3color" { return 3 }
                            if normalizedCompact == "4-color" || normalizedCompact == "4color" { return 4 }
                            return nil
                        }()
                        let numericQ = q.hasPrefix("#") ? String(q.dropFirst()) : q

                        filtered = chipFiltered.filter { sp in
                            let cluster = clustersBySpot[sp.id]
                            if wantsAnyOverlap { return cluster != nil }
                            if let k = wantedColorCount { return cluster?.colorCount == k }
                            if sp.channelLabel.lowercased().contains(q) { return true }
                            if !numericQ.isEmpty && "\(sp.id)".contains(numericQ) { return true }
                            if let cid = effectiveCellID(for: sp),
                               (!numericQ.isEmpty && "\(cid)".contains(numericQ)) || "cell \(cid)".contains(q) || "cell:\(cid)".contains(q) {
                                return true
                            }
                            if let compRec = compBySpotID[sp.id], compRec.compartment.lowercased().contains(q) {
                                return true
                            }
                            if let cluster {
                                let sigNorm = cluster.shortSignature.lowercased().replacingOccurrences(of: " ", with: "")
                                if cluster.signature.lowercased().contains(q) || sigNorm.contains(normalizedCompact) {
                                    return true
                                }
                            }
                            if !matchingROIs.isEmpty {
                                let pt = CGPoint(x: sp.xPx, y: sp.yPx)
                                if matchingROIs.contains(where: { ROIMeasurementEngine.contains(point: pt, in: $0) }) {
                                    return true
                                }
                            }
                            return false
                        }
                    }
                }

                // 6. Off-main-thread sort
                let sorted: [SpotiflowSpot]
                if let spec = sortSpec {
                    let asc = (spec.direction == .ascending)
                    func cmpOpt(_ a: Double?, _ b: Double?, fallback: () -> Bool) -> Bool {
                        switch (a, b) {
                        case let (x?, y?) where x != y:
                            return asc ? (x < y) : (x > y)
                        case (_?, nil):
                            return true
                        case (nil, _?):
                            return false
                        default:
                            return fallback()
                        }
                    }
                    sorted = filtered.sorted { a, b in
                        switch spec.columnID {
                        case "id":
                            return asc ? (a.id < b.id) : (a.id > b.id)
                        case "channel":
                            let cmp = a.channelLabel.localizedStandardCompare(b.channelLabel)
                            if cmp != .orderedSame { return asc ? (cmp == .orderedAscending) : (cmp == .orderedDescending) }
                            return a.probability > b.probability
                        case "x":
                            return a.xPx != b.xPx ? (asc ? a.xPx < b.xPx : a.xPx > b.xPx) : (a.id < b.id)
                        case "y":
                            return a.yPx != b.yPx ? (asc ? a.yPx < b.yPx : a.yPx > b.yPx) : (a.id < b.id)
                        case "prob":
                            if a.probability != b.probability {
                                return asc ? (a.probability < b.probability) : (a.probability > b.probability)
                            }
                            let pa = a.peakIntensity.map(Int.init) ?? -1
                            let pb = b.peakIntensity.map(Int.init) ?? -1
                            if pa != pb { return pa > pb }
                            return a.id < b.id
                        case "peak":
                            return cmpOpt(a.peakIntensity.map(Double.init), b.peakIntensity.map(Double.init)) { a.probability > b.probability }
                        case "cell":
                            return cmpOpt(effectiveCellID(for: a).map(Double.init), effectiveCellID(for: b).map(Double.init)) { a.probability > b.probability }
                        case "compartment":
                            let ca = compBySpotID[a.id]?.compartment ?? "Outside"
                            let cb = compBySpotID[b.id]?.compartment ?? "Outside"
                            let cmp = ca.localizedStandardCompare(cb)
                            if cmp != .orderedSame { return asc ? (cmp == .orderedAscending) : (cmp == .orderedDescending) }
                            return a.probability > b.probability
                        case "overlap":
                            let ca = clustersBySpot[a.id].map { Double($0.colorCount) }
                            let cb = clustersBySpot[b.id].map { Double($0.colorCount) }
                            return cmpOpt(ca, cb) { a.probability > b.probability }
                        case "fwhm":
                            let fa = fitsSnapshot[a.id].map { $0.fwhmXYNm ?? $0.fwhmXYPx }
                            let fb = fitsSnapshot[b.id].map { $0.fwhmXYNm ?? $0.fwhmXYPx }
                            return cmpOpt(fa, fb) { a.probability > b.probability }
                        case "snr":
                            return cmpOpt(fitsSnapshot[a.id]?.snr, fitsSnapshot[b.id]?.snr) { a.probability > b.probability }
                        case "flux":
                            return cmpOpt(fitsSnapshot[a.id]?.integratedFlux, fitsSnapshot[b.id]?.integratedFlux) { a.probability > b.probability }
                        case "ellip":
                            return cmpOpt(fitsSnapshot[a.id]?.ellipticity, fitsSnapshot[b.id]?.ellipticity) { a.probability > b.probability }
                        case "r2":
                            return cmpOpt(fitsSnapshot[a.id]?.rSquared, fitsSnapshot[b.id]?.rSquared) { a.probability > b.probability }
                        default:
                            return a.probability > b.probability
                        }
                    }
                } else {
                    sorted = filtered
                }

                // 7. Pre-slice display rows (prefix 1,500) + build ScientificTableRow off-main-thread
                let slice = Array(sorted.prefix(Self.maxDisplayedRows))
                var rows: [ScientificTableRow] = []
                rows.reserveCapacity(slice.count)
                var byID: [String: SpotiflowSpot] = [:]
                byID.reserveCapacity(slice.count)

                for spot in slice {
                    let rowID = "\(spot.id)"
                    byID[rowID] = spot
                    let chCol = channelColors[spot.channelLabel] ?? defaultSpotColor
                    let spotThresh = overrides[spot.channelLabel] ?? globalP
                    let probCol: Color = spot.probability < max(0.50, spotThresh)
                        ? Darkroom.tertiary
                        : Darkroom.text

                    let compRec = compBySpotID[spot.id]
                    let spotCellID32 = spot.cellID
                    let cellContent: ScientificCellContent = {
                        if let cid = spotCellID32, cid > 0 {
                            let helpText: String = {
                                if let rec = compRec, rec.primaryMaskID > 0, rec.primaryMaskID != cid {
                                    return "Inside \(activeMaskName) Cell #\(cid) · Mask A (\(compMaskAName)) Cell #\(rec.primaryMaskID)"
                                }
                                return "Inside Cell #\(cid)"
                            }()
                            return ScientificCellContent(
                                "#\(cid)",
                                textColor: Darkroom.text,
                                isMonospaced: true,
                                sortNumber: Double(cid),
                                help: helpText
                            )
                        }
                        if let rec = compRec, rec.primaryMaskID > 0 {
                            return ScientificCellContent(
                                "#\(rec.primaryMaskID)",
                                badge: ScientificCellBadge("A", color: WorkbenchPalette.emerald),
                                textColor: Darkroom.text,
                                isMonospaced: true,
                                sortNumber: Double(rec.primaryMaskID),
                                help: "Inside Mask A (\(compMaskAName)) Cell #\(rec.primaryMaskID) · outside active mask (\(activeMaskName))"
                            )
                        }
                        return ScientificCellContent("—", textColor: Darkroom.tertiary, isMonospaced: true)
                    }()

                    let idBadge: ScientificCellBadge? = {
                        if viewingExcluded {
                            return ScientificCellBadge("Rej", color: Darkroom.amber)
                        }
                        if manualIDs.contains(spot.id) {
                            return ScientificCellBadge("Manual", color: Color(hex: 0x38BDF8))
                        }
                        return nil
                    }()

                    var cells: [String: ScientificCellContent] = [
                        "id": ScientificCellContent(
                            "#\(spot.id)",
                            badge: idBadge,
                            textColor: Darkroom.text,
                            isMonospaced: true,
                            isBold: false,
                            sortNumber: Double(spot.id)
                        ),
                        "channel": ScientificCellContent(
                            Self.shortSpotChannelDisplayName(spot.channelLabel),
                            dotColor: chCol,
                            textColor: Darkroom.text,
                            isMonospaced: false,
                            sortText: spot.channelLabel,
                            help: spot.channelLabel
                        ),
                        "x": ScientificCellContent(
                            String(format: "%.2f", spot.xPx),
                            textColor: Darkroom.secondary,
                            isMonospaced: true,
                            sortNumber: spot.xPx
                        ),
                        "y": ScientificCellContent(
                            String(format: "%.2f", spot.yPx),
                            textColor: Darkroom.secondary,
                            isMonospaced: true,
                            sortNumber: spot.yPx
                        ),
                        "prob": ScientificCellContent(
                            String(format: "%.3f", spot.probability),
                            textColor: probCol,
                            isMonospaced: true,
                            sortNumber: spot.probability
                        ),
                        "peak": ScientificCellContent(
                            spot.peakIntensity.map { Fmt.grouped(Int($0)) } ?? "—",
                            textColor: spot.peakIntensity != nil ? Darkroom.text : Darkroom.tertiary,
                            isMonospaced: true,
                            sortNumber: spot.peakIntensity.map(Double.init)
                        ),
                        "cell": cellContent,
                    ]

                    if hasCompartmentCol {
                        if let rec = compRec, rec.primaryMaskID > 0, rec.compartment != "Outside" {
                            let badge = Self.compartmentDisplayBadge(rec.compartment)
                            let compHelp = Self.compartmentHelpText(
                                for: rec.compartment,
                                maskAName: compMaskAName,
                                maskBName: compMaskBName,
                                rimWidth: rimWidth
                            )
                            cells["compartment"] = ScientificCellContent(
                                "",
                                badge: ScientificCellBadge(badge.text, color: badge.color),
                                isMonospaced: true,
                                sortText: rec.compartment,
                                help: compHelp
                            )
                        } else {
                            cells["compartment"] = ScientificCellContent(
                                "—",
                                textColor: Darkroom.tertiary,
                                isMonospaced: true,
                                sortText: "Outside",
                                help: "Outside Mask A (\(compMaskAName))"
                            )
                        }
                    }

                    if hasMultiChannel {
                        if let cluster = clustersBySpot[spot.id] {
                            let badgeCol: Color = cluster.colorCount >= 3 ? WorkbenchPalette.gold : WorkbenchPalette.emerald
                            let compactCombo = Self.compactOverlapSignature(cluster)
                            cells["overlap"] = ScientificCellContent(
                                compactCombo,
                                badge: ScientificCellBadge("\(cluster.colorCount)-color", color: badgeCol),
                                textColor: Darkroom.text,
                                isMonospaced: true,
                                sortNumber: Double(cluster.colorCount),
                                sortText: cluster.shortSignature,
                                help: "\(cluster.colorCount)-color overlap: \(cluster.signature)"
                            )
                        } else {
                            cells["overlap"] = ScientificCellContent("—", textColor: Darkroom.tertiary, isMonospaced: true)
                        }
                    }

                    if evalPSF {
                        if let fit = fitsSnapshot[spot.id] {
                            let fwhmVal = hasCalibration ? (fit.fwhmXYNm ?? fit.fwhmXYPx) : fit.fwhmXYPx
                            let fwhmStr = hasCalibration && fit.fwhmXYNm != nil
                                ? String(format: "%.0f", fwhmVal)
                                : String(format: "%.2f", fit.fwhmXYPx)
                            let r2Col: Color = fit.rSquared >= 0.80
                                ? WorkbenchPalette.emerald
                                : (fit.isReliable ? WorkbenchPalette.amber : Darkroom.tertiary)
                            cells["fwhm"] = ScientificCellContent(
                                fwhmStr,
                                textColor: fit.isReliable ? Color(hex: 0x38BDF8) : Darkroom.tertiary,
                                isMonospaced: true,
                                sortNumber: fwhmVal
                            )
                            cells["snr"] = ScientificCellContent(
                                String(format: "%.1f", fit.snr),
                                textColor: fit.snr >= 5.0 ? WorkbenchPalette.emerald : Darkroom.secondary,
                                isMonospaced: true,
                                sortNumber: fit.snr
                            )
                            cells["flux"] = ScientificCellContent(
                                Fmt.grouped(Int(fit.integratedFlux.rounded())),
                                textColor: Darkroom.text,
                                isMonospaced: true,
                                sortNumber: fit.integratedFlux
                            )
                            cells["ellip"] = ScientificCellContent(
                                String(format: "%.2f×", fit.ellipticity),
                                textColor: fit.ellipticity <= 1.35 ? Darkroom.text : WorkbenchPalette.amber,
                                isMonospaced: true,
                                sortNumber: fit.ellipticity
                            )
                            cells["r2"] = ScientificCellContent(
                                String(format: "%.2f", fit.rSquared),
                                textColor: r2Col,
                                isMonospaced: true,
                                sortNumber: fit.rSquared
                            )
                        } else if SpotPSFAnalyzer.matchingChannel(for: spot, in: loadedChannelsSnapshot) == nil {
                            cells["fwhm"] = ScientificCellContent(
                                "Unmatched",
                                textColor: WorkbenchPalette.amber,
                                isMonospaced: false,
                                help: "Channel unmatched — no loaded image channel matches '\(spot.channelLabel)'"
                            )
                            cells["snr"] = .dash
                            cells["flux"] = .dash
                            cells["ellip"] = .dash
                            cells["r2"] = .dash
                        } else {
                            cells["fwhm"] = .dash
                            cells["snr"] = .dash
                            cells["flux"] = .dash
                            cells["ellip"] = .dash
                            cells["r2"] = .dash
                        }
                    }

                    rows.append(ScientificTableRow(id: rowID, cells: cells, isDimmed: viewingExcluded))
                }

                // 8. Prioritize top-500 spots by probability/peak for PSF cache fingerprint
                let prioritized = Self.prioritizeTopPSFCandidates(from: sorted, limit: 500)

                // 9. Compute TRUE spatial area denominator matching the active filter
                let (scopedAreaUm2, densityNote): (Double?, String?) = {
                    guard let ux = umX, ux > 0, bundleW > 0, bundleH > 0 else {
                        return (nil, nil)
                    }
                    let uy = (umY ?? ux) > 0 ? (umY ?? ux) : ux
                    let pxAreaUm2 = ux * uy
                    let fullImagePx = bundleW * bundleH
                    let fullImageUm2 = Double(fullImagePx) * pxAreaUm2

                    if !rawQ.isEmpty {
                        return (nil, "Spot density omitted while free-text search filters a non-spatial subset.")
                    }
                    if colocOnly {
                        return (nil, "Spot density omitted while overlap-only highlight filter is active.")
                    }
                    if chip == .multiColor {
                        return (nil, "Spot density omitted for multi-color overlap subset.")
                    }

                    // Active Compartment spatial area
                    if let rule = activeCompRule, rule != .all, let comp = compAnalysis {
                        let roiScopePx: Int = {
                            guard comp.config.restrictToROIs else { return fullImagePx }
                            let visROIs = managedROIs.filter { roi in
                                guard roi.isVisible else { return false }
                                if let sel = comp.config.selectedROIIDs { return sel.contains(roi.id) }
                                return true
                            }
                            guard !visROIs.isEmpty else { return fullImagePx }
                            var unionMask = Set<Int>()
                            for roi in visROIs {
                                for idx in ROIMeasurementEngine.samplePixelIndices(for: roi, width: bundleW, height: bundleH) {
                                    unionMask.insert(idx)
                                }
                            }
                            return unionMask.count
                        }()
                        let totalPrimaryPx = comp.cells.reduce(0) { $0 + $1.areaPx }
                        let totalOverlapPx = comp.cells.reduce(0) { $0 + $1.secondaryOverlapAreaPx }
                        let compPx: Int = {
                            switch rule {
                            case .all:
                                return roiScopePx
                            case .insidePrimary:
                                return totalPrimaryPx
                            case .outsidePrimary:
                                return max(0, roiScopePx - totalPrimaryPx)
                            case .both:
                                return totalOverlapPx
                            case .cytoplasm:
                                return max(0, totalPrimaryPx - totalOverlapPx)
                            case .primaryRim, .primaryInterior:
                                let distMap: [UInt8]
                                if let p32 = compPrimaryPlane32 {
                                    var filteredLabels = p32.labels
                                    if !compPrimaryExcludedIDs.isEmpty {
                                        for i in filteredLabels.indices where compPrimaryExcludedIDs.contains(filteredLabels[i]) {
                                            filteredLabels[i] = 0
                                        }
                                    }
                                    let eff32 = MaskPlane(url: p32.url, width: p32.width, height: p32.height, labels: filteredLabels, sourceFormat: p32.sourceFormat)
                                    distMap = CompartmentAnalysisEngine.computeBoundaryDistanceMap(maskPlane32: eff32, rimWidthPx: rimWidth)
                                } else if let p16 = compPrimaryPlane16 {
                                    distMap = CompartmentAnalysisEngine.computeBoundaryDistanceMap(maskPlane: p16, rimWidthPx: rimWidth)
                                } else {
                                    return totalPrimaryPx
                                }
                                let rimU8 = UInt8(clamping: rimWidth)
                                var roiPixels: Set<Int>? = nil
                                if comp.config.restrictToROIs {
                                    let visROIs = managedROIs.filter { roi in
                                        guard roi.isVisible else { return false }
                                        if let sel = comp.config.selectedROIIDs { return sel.contains(roi.id) }
                                        return true
                                    }
                                    if !visROIs.isEmpty {
                                        var set = Set<Int>()
                                        for roi in visROIs {
                                            for idx in ROIMeasurementEngine.samplePixelIndices(for: roi, width: bundleW, height: bundleH) {
                                                set.insert(idx)
                                            }
                                        }
                                        roiPixels = set
                                    }
                                }
                                var count = 0
                                if let roiPixels {
                                    for idx in roiPixels where idx >= 0 && idx < distMap.count {
                                        let d = distMap[idx]
                                        guard d > 0 else { continue }
                                        if rule == .primaryRim ? (d <= rimU8) : (d > rimU8) { count += 1 }
                                    }
                                } else {
                                    for d in distMap where d > 0 {
                                        if rule == .primaryRim ? (d <= rimU8) : (d > rimU8) { count += 1 }
                                    }
                                }
                                return count
                            }
                        }()
                        guard compPx > 0 else {
                            return (nil, "Spot density omitted: \(rule.shortLabel) compartment area is 0 µm².")
                        }
                        let area = Double(compPx) * pxAreaUm2
                        return (area, String(format: "Density denominator: %@ compartment area (%.1f µm²).", rule.shortLabel, area))
                    }

                    // Active Cell / Outside Cell spatial area
                    if cellFilter == .inCell || cellFilter == .outsideCell {
                        let cellPx: Int = {
                            if let cached = cachedFullMaskAreaPx { return cached }
                            guard let plane = activeCellMaskPlane else { return 0 }
                            var nz = 0
                            for v in plane.pixels where v != 0 { nz += 1 }
                            return nz
                        }()
                        if cellFilter == .inCell {
                            guard cellPx > 0 else {
                                return (nil, "Spot density omitted: active cell mask area is 0 µm².")
                            }
                            let area = Double(cellPx) * pxAreaUm2
                            return (area, String(format: "Density denominator: In Cells mask area (%.1f µm²).", area))
                        } else {
                            let outPx = max(0, fullImagePx - cellPx)
                            guard outPx > 0 else {
                                return (nil, "Spot density omitted: outside-cell area is 0 µm².")
                            }
                            let area = Double(outPx) * pxAreaUm2
                            return (area, String(format: "Density denominator: Outside Cells area (%.1f µm²).", area))
                        }
                    }

                    return (fullImageUm2, nil)
                }()

                // 10. Off-main-thread SummaryTableEngine summarization
                let psfs: [SpotPSFResult]? = {
                    guard evalPSF && !fitsSnapshot.isEmpty else { return nil }
                    let sortedIDs = Set(sorted.map(\.id))
                    let filteredFits = fitsSnapshot.filter { sortedIDs.contains($0.key) }.values
                    return filteredFits.isEmpty ? nil : Array(filteredFits)
                }()
                let spotLayerIDs = Array(repeating: activeRunID, count: sorted.count)
                var summary = SummaryTableEngine.summarizeSpots(
                    sorted,
                    physicalSizeXUm: umX,
                    physicalSizeYUm: umY,
                    areaUm2: scopedAreaUm2,
                    psfResults: psfs,
                    config: summaryConfig,
                    expectedChannelLabels: expectedChannelLabels,
                    spotLayerIDByIndex: spotLayerIDs
                )
                if let densityNote {
                    summary.notes.append(densityNote)
                }

                return SpotTablePipelineOutput(
                    overlapKey: nextOverlapKey,
                    overlapResult: resolvedOverlap,
                    sortedSpots: sorted,
                    displayRows: rows,
                    displaySpotsByID: byID,
                    topPSFCandidates: prioritized.spots,
                    topPSFFingerprint: prioritized.fingerprint,
                    summary: summary,
                    compartmentMatchingIDs: compMatchedIDs
                )
            }.value

            await MainActor.run {
                guard token == tableComputeToken, !Task.isCancelled else { return }
                overlapCacheKey = output.overlapKey
                overlapResult = output.overlapResult
                sortedFilteredSpotsCache = output.sortedSpots
                displayRows = output.displayRows
                displaySpotsByID = output.displaySpotsByID
                totalFilteredCount = output.sortedSpots.count
                topPSFCandidatesCache = output.topPSFCandidates
                topPSFFingerprintCache = output.topPSFFingerprint
                cachedSpotSummary = output.summary
                isComputingTable = false
                hasCompletedInitialTableLoad = true
                onTableReady?()

                // If compartment canvas highlight is active, keep model.spotCompartmentHighlightIDs synced
                // (NEVER overwrite model.spotColocHighlightIDs!).
                // Skip syncing while compartment analysis is still computing (`compAnalysis == nil`)
                // so unfiltered spots never flash onto the canvas, and avoid `invalidateSpotCaches()`
                // which would invalidate `cachedCompartmentAnalysis` and re-trigger a refresh loop.
                if (compartmentHighlightEnabled || isCompartmentHighlight),
                   let rule = model.activeCompartmentFilter, rule != .all,
                   compAnalysis != nil, model.cachedCompartmentAnalysis != nil {
                    let ids = Set(output.sortedSpots.map(\.id))
                    let expectedRunID: String? = ids.isEmpty ? nil : activeRunID
                    if model.spotCompartmentHighlightIDs != ids || model.spotCompartmentHighlightRunID != expectedRunID {
                        model.setSpotCompartmentHighlight(runID: activeRunID, spotIDs: ids)
                    }
                }

                if evaluatePSFEnabled {
                    refreshEvaluatedPSFIfNeeded()
                }
            }
        }
    }

    private func refreshEvaluatedPSFIfNeeded(force: Bool = false) {
        guard evaluatePSFEnabled,
              let run = model.activeSpotiflowRun,
              let b = model.bundle else {
            psfEvalToken &+= 1
            isEvaluatingPSF = false
            return
        }
        let subset = topPSFCandidatesCache
        let fingerprint = topPSFFingerprintCache
        let calXKey = b.physicalSizeXUm.map { String(format: "%.6g", $0) } ?? "none"
        let calYKey = b.physicalSizeYUm.map { String(format: "%.6g", $0) } ?? "none"
        let key = "\(run.id)|\(model.imagePixelGeneration)|\(model.showRaw)|\(calXKey)|\(calYKey)|\(totalFilteredCount)|\(fingerprint)"
        if !force && key == evaluatedPSFCacheKey && !evaluatedPSFBySpotID.isEmpty { return }

        evaluatedPSFCacheKey = key
        guard !subset.isEmpty else {
            psfEvalToken &+= 1
            evaluatedPSFBySpotID = [:]
            model.cachedInlineSpotPSFResults = []
            isEvaluatingPSF = false
            return
        }

        let runID = run.id
        let useRaw = model.showRaw
        let effectiveChannels: [LoadedChannel] = b.channels.map { ch in
            let p = (useRaw ? ch.rawPlane : nil) ?? ch.plane
            return LoadedChannel(
                id: ch.id, index: ch.index, label: ch.label, wavelengthNm: ch.wavelengthNm,
                plane: p, stats: ch.stats, rawSiblingURL: ch.rawSiblingURL, rawPlane: ch.rawPlane, display: ch.display
            )
        }
        let um = b.physicalSizeXUm
        let umY = b.physicalSizeYUm
        psfEvalToken &+= 1
        let token = psfEvalToken
        isEvaluatingPSF = true

        Task.detached(priority: .userInitiated) {
            var fits: [Int: SpotPSFFit] = [:]
            fits.reserveCapacity(subset.count)
            var unmatchedCount = 0
            for sp in subset {
                guard let ch = SpotPSFAnalyzer.matchingChannel(for: sp, in: effectiveChannels) else {
                    unmatchedCount += 1
                    continue
                }
                if let fit = SpotPSFAnalyzer.fitSpot(plane: ch.plane, spot: sp, physicalSizeXUm: um, physicalSizeYUm: umY, halfRadiusPx: 7, layerID: runID) {
                    fits[sp.id] = fit
                }
            }
            let orderedResults = subset.compactMap { fits[$0.id] }
            let skippedUnmatched = unmatchedCount
            await MainActor.run {
                guard token == psfEvalToken else { return }
                evaluatedPSFBySpotID = fits
                model.cachedInlineSpotPSFResults = orderedResults
                isEvaluatingPSF = false
                if skippedUnmatched > 0 {
                    model.flashStatus("PSF fit skipped \(skippedUnmatched) spot\(skippedUnmatched == 1 ? "" : "s") with unmatched channel")
                }
                scheduleTablePipeline(immediate: true, forceOverlap: false)
            }
        }
    }

    private func filteredCount(for run: SpotiflowRun) -> Int {
        model.filteredSpots(in: run.dataset, ignoringImageSync: false, applyColocFilter: false).count
    }

    private func scopedExportForActiveInspector() -> (run: SpotiflowRun, spots: [SpotiflowSpot], scopeDescriptor: String)? {
        guard let active = model.activeSpotiflowRun else { return nil }
        let scope = model.spotInvestigationScope
        let spotsA = model.filteredSpots(in: active.dataset, ignoringImageSync: false, applyColocFilter: false)
            .filter { scope.contains($0) }
        if let runB = model.compareSpotiflowRun, model.spotCompareFilter != .all {
            let spotsB = model.filteredSpots(in: runB.dataset, ignoringImageSync: false, applyColocFilter: false)
                .filter { scope.contains($0) }
            let cmp = SpotiflowReader.compare(
                runAName: model.spotLayerDisplayName(active),
                spotsA: spotsA,
                runBName: model.spotLayerDisplayName(runB),
                spotsB: spotsB,
                matchRadiusPx: model.spotMatchRadiusPx
            )
            switch model.spotCompareFilter {
            case .all:
                return (active, spotsA, scope.shortLabel)
            case .consensus:
                return (active, spotsA.filter { cmp.sharedIDsA.contains($0.id) }, "\(scope.shortLabel) · Consensus")
            case .onlyA:
                return (active, cmp.onlyInA, "\(scope.shortLabel) · A Only")
            case .onlyB:
                return (runB, cmp.onlyInB, "\(scope.shortLabel) · B Only")
            }
        }
        return (active, spotsA, scope.shortLabel)
    }

    private func formatVisibleSpotsTable(
        spots: [SpotiflowSpot],
        runID: String?,
        hasMultiChannel: Bool,
        hasCompartment: Bool,
        delimiter: String
    ) -> String {
        func escape(_ raw: String) -> String {
            if delimiter == "," {
                if raw.contains(",") || raw.contains("\"") || raw.contains("\n") || raw.contains("\r") {
                    return "\"\(raw.replacingOccurrences(of: "\"", with: "\"\""))\""
                }
                return raw
            }
            return raw
                .replacingOccurrences(of: "\t", with: " ")
                .replacingOccurrences(of: "\r", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
        }

        var compBySpotID: [Int: CompartmentalizedSpotRecord] = [:]
        if hasCompartment, let comp = model.cachedCompartmentAnalysis {
            compBySpotID.reserveCapacity(comp.allAnnotatedSpots.count)
            var matchedLayer = false
            if let runID {
                for rec in comp.allAnnotatedSpots where rec.spotLayerID == runID {
                    compBySpotID[rec.spot.id] = rec
                    matchedLayer = true
                }
            }
            if !matchedLayer {
                for rec in comp.allAnnotatedSpots where compBySpotID[rec.spot.id] == nil {
                    compBySpotID[rec.spot.id] = rec
                }
            }
        }
        let clustersBySpot = hasMultiChannel ? (overlapResult?.clusterBySpotID ?? [:]) : [:]
        let fitsBySpot = evaluatePSFEnabled ? evaluatedPSFBySpotID : [:]

        var headers = ["ID", "Channel", "X_px", "Y_px", "Prob", "Peak", "Cell_ID"]
        if hasCompartment { headers.append("Compartment") }
        if hasMultiChannel {
            headers.append("Overlap")
            headers.append("Overlap_Combination")
        }
        if evaluatePSFEnabled {
            headers.append(contentsOf: ["FWHM_nm", "FWHM_px", "SNR", "Flux", "Ellip", "R2"])
        }

        var lines: [String] = [headers.map(escape).joined(separator: delimiter)]
        lines.reserveCapacity(spots.count + 1)

        let sx: Double = model.bundle.map { Double($0.originalWidth ?? $0.width) / Double(max(1, $0.width)) } ?? 1.0
        let sy: Double = model.bundle.map { Double($0.originalHeight ?? $0.height) / Double(max(1, $0.height)) } ?? 1.0

        for sp in spots {
            let xOut = sx == 1.0 ? sp.xPx : ((sp.xPx + 0.5) * sx - 0.5)
            let yOut = sy == 1.0 ? sp.yPx : ((sp.yPx + 0.5) * sy - 0.5)
            var cols: [String] = [
                "\(sp.id)",
                sp.channelLabel,
                String(format: "%.4f", xOut),
                String(format: "%.4f", yOut),
                String(format: "%.5f", sp.probability),
                sp.peakIntensity.map(String.init) ?? "",
                sp.cellID.map(String.init) ?? "",
            ]
            if hasCompartment {
                cols.append(compBySpotID[sp.id]?.compartment ?? "Outside")
            }
            if hasMultiChannel {
                if let cluster = clustersBySpot[sp.id] {
                    cols.append("\(cluster.colorCount)-color")
                    cols.append(cluster.shortSignature)
                } else {
                    cols.append("")
                    cols.append("")
                }
            }
            if evaluatePSFEnabled {
                if let fit = fitsBySpot[sp.id] {
                    cols.append(fit.fwhmXYNm.map { String(format: "%.1f", $0) } ?? "")
                    cols.append(String(format: "%.3f", fit.fwhmXYPx))
                    cols.append(String(format: "%.2f", fit.snr))
                    cols.append(String(format: "%.1f", fit.integratedFlux))
                    cols.append(String(format: "%.3f", fit.ellipticity))
                    cols.append(String(format: "%.4f", fit.rSquared))
                } else {
                    cols.append(contentsOf: ["", "", "", "", "", ""])
                }
            }
            lines.append(cols.map(escape).joined(separator: delimiter))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private func exportFilteredRSFishCSV(for run: SpotiflowRun, spotsOverride: [SpotiflowSpot]? = nil) {
        let count = spotsOverride?.count ?? filteredCount(for: run)
        guard count > 0 else {
            if spotsOverride != nil {
                model.flashStatus("0 spots match the current filter in “\(model.spotLayerDisplayName(run))”")
            } else {
                model.flashStatus(String(format: "0 spots pass prob ≥ %.2f in “%@” — lower threshold to export", model.spotProbThreshold, model.spotLayerDisplayName(run)))
            }
            return
        }
        model.exportSpotLayerRSFishCSV(run.id, spotsOverride: spotsOverride)
    }

    private func colorFromARGB(_ argb: UInt32) -> Color {
        Color(
            red: Double((argb >> 16) & 0xFF) / 255.0,
            green: Double((argb >> 8) & 0xFF) / 255.0,
            blue: Double(argb & 0xFF) / 255.0
        )
    }

    private func syncedHiddenImageChannelDiagnosis(for ds: SpotiflowDataset) -> SyncedHiddenChannelDiagnosis? {
        guard model.spotSyncWithImageChannels, let b = model.bundle else { return nil }
        var indices: [Int] = []
        var labels: [String] = []
        var hiddenSpotLabels = Set<String>()
        for idx in b.channels.indices {
            let imgCh = b.channels[idx]
            guard !imgCh.display.isVisible else { continue }
            let matchingSpotChs = ds.channels.filter { SpotiflowReader.summaryMatchesChannel($0, channel: imgCh) }
            if !matchingSpotChs.isEmpty {
                indices.append(idx)
                labels.append(imgCh.label)
                for sCh in matchingSpotChs {
                    hiddenSpotLabels.insert(sCh.label)
                }
            }
        }
        guard !indices.isEmpty else { return nil }
        let unfilteredSync = model.filteredSpots(in: ds, ignoringImageSync: true)
        let hiddenCount = unfilteredSync.filter { hiddenSpotLabels.contains($0.channelLabel) }.count
        guard hiddenCount > 0 else { return nil }
        return SyncedHiddenChannelDiagnosis(
            hiddenSpotCount: hiddenCount,
            channelLabels: labels,
            imageChannelIndices: indices
        )
    }

    // MARK: - Unified Calm Header Bar (Zero Overflow at Any Width)

    private var headerBar: some View {
        ViewThatFits(in: .horizontal) {
            headerBarRow(compact: false)
            headerBarRow(compact: true)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(Darkroom.sidebar)
    }

    private func headerBarRow(compact: Bool) -> some View {
        let isLabelMask = (model.bundle?.isLabelMask == true)
        let canDetectSpots = (model.bundle != nil && !isLabelMask)
        return HStack(spacing: compact ? 5 : 8) {
            Image(systemName: "dot.scope")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Darkroom.secondary)
            Text("Spots")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Darkroom.text)
                .lineLimit(1)
                .fixedSize()

            DarkroomSegmentedSwitch(
                options: SpotsWorkspaceTab.allCases.map { (value: $0, title: $0.rawValue) },
                selection: Binding(
                    get: { model.activeSpotsTab },
                    set: { model.activeSpotsTab = $0 }
                ),
                compact: true
            )
            .fixedSize()

            Spacer(minLength: 6)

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

            if model.activeSpotsTab != .layers {
                Button {
                    openSpotiflowWithSelectedChannels()
                } label: {
                    Label(compact ? "Spotiflow" : "Spotiflow…", systemImage: "play.rectangle")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .fixedSize()
                .disabled(!canDetectSpots)
                .help(isLabelMask
                      ? "Spot detection requires a fluorescence image"
                      : "Open Spotiflow AI spot detection runner (MPS/GPU)")
            }

            Button {
                model.presentLoadSpotiflowCSVPanel()
            } label: {
                Label(compact ? "Import" : "Import CSV…", systemImage: "square.and.arrow.down")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .fixedSize()
            .disabled(!canDetectSpots)
            .help(isLabelMask
                  ? "Spot detection and CSV import require a fluorescence image"
                  : "Import Fiji RS-FISH, TrackMate, Big-FISH, or Spotiflow CSV detections as a new spot layer")

            Button {
                showExportPopover.toggle()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "square.and.arrow.up")
                    Text("Export")
                    Image(systemName: "chevron.down").font(.system(size: 10, weight: .bold))
                }
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, active: showExportPopover))
            .fixedSize()
            .disabled(model.bundle == nil)
            .help("Copy TSV, export RS-FISH CSV, or export measurements folder")
            .popover(isPresented: $showExportPopover, arrowEdge: .bottom) {
                exportPopoverContent
            }

            WorkbenchWindowTrailingControls(model: model, kind: .spotManager, showPin: true, onClose: nil)
        }
    }

    private var exportPopoverContent: some View {
        let isInspectorTab = model.activeSpotsTab == .inspector
        let inspectorExport = isInspectorTab ? scopedExportForActiveInspector() : nil
        return VStack(alignment: .leading, spacing: 5) {
            if let active = inspectorExport?.run ?? model.activeSpotiflowRun {
                let activeSpots: [SpotiflowSpot] = isInspectorTab
                    ? (inspectorExport?.spots ?? [])
                    : sortedFilteredSpotsCache
                let countBadge = Fmt.grouped(activeSpots.count)

                if isInspectorTab, let scopeDesc = inspectorExport?.scopeDescriptor {
                    Text(verbatim: "All Passing Spots in Scope · \(scopeDesc)")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Darkroom.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .padding(.horizontal, 2)
                }

                Button {
                    showExportPopover = false
                    if isInspectorTab {
                        model.copySpotLayerTSV(active.id, spotsOverride: activeSpots)
                    } else {
                        let hasMultiCh = active.dataset.channels.count >= 2
                        let hasComp = (model.cachedCompartmentAnalysis != nil)
                        let tsv = formatVisibleSpotsTable(
                            spots: activeSpots,
                            runID: active.id,
                            hasMultiChannel: hasMultiCh,
                            hasCompartment: hasComp,
                            delimiter: "\t"
                        )
                        ClipboardAndSaveHelper.copyText(
                            tsv,
                            status: "Copied \(Fmt.grouped(activeSpots.count)) spots (TSV) from “\(model.spotLayerDisplayName(active))”",
                            model: model
                        )
                    }
                } label: {
                    Label(
                        isInspectorTab ? "Copy All Passing Spots TSV (\(countBadge))" : "Copy Filtered TSV (\(countBadge))",
                        systemImage: "doc.on.doc"
                    )
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .disabled(activeSpots.isEmpty)

                Button {
                    showExportPopover = false
                    exportFilteredRSFishCSV(for: active, spotsOverride: activeSpots)
                } label: {
                    Label(
                        isInspectorTab ? "Export All Passing Spots RS-FISH CSV…" : "Export Filtered RS-FISH CSV…",
                        systemImage: "tablecells"
                    )
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .disabled(activeSpots.isEmpty)

                if !isInspectorTab, let summary = cachedSpotSummary {
                    Button {
                        showExportPopover = false
                        let ordered = ScientificSummaryTableSorter.sortedResult(summary, by: summarySortSpec)
                        ClipboardAndSaveHelper.copyText(
                            ordered.formatTSV(),
                            status: "Copied spot summary TSV (\(ordered.rows.count) rows)",
                            model: model
                        )
                    } label: {
                        Label("Copy Custom Summary TSV", systemImage: "function")
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .disabled(summary.rows.isEmpty)
                }
            }
            Button {
                showExportPopover = false
                ExportDataBridge.presentDataBundleFolderExport(model: model)
            } label: {
                Label("Export Measurements…", systemImage: "folder.badge.plus")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .disabled(model.bundle == nil)
        }
        .padding(8)
        .frame(width: 242)
        .background(Darkroom.card)
    }

    // MARK: - Left Pane: Multi-Layer Spot Stack, Overlay Style & Channel-Targeted Instant Detection

    private var layersPane: some View {
        let runs = model.allSpotiflowRuns
        let isLabelMask = (model.bundle?.isLabelMask == true)
        let canDetectSpots = (model.bundle != nil && !isLabelMask)
        let channels = model.bundle?.channels ?? []
        let selectedChIndices = Set(model.resolvedSpotDetectionChannelIndices())
        let scopeROIs = model.resolveROIGeometries(for: spotRunScope)
        let scopeNeedsROI = (spotRunScope != .fullImage && scopeROIs.isEmpty)

        return VStack(spacing: 0) {
            // Top Visualizer Controls: Layers + Display popover + Overlay eye toggle
            HStack(spacing: 5) {
                Text(verbatim: "Layers (\(runs.count))")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Darkroom.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if model.hasRemovedDiscoveredSpotLayers {
                    Button("Restore") {
                        model.restoreDiscoveredSpotLayers()
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .fixedSize()
                    .help("Restore auto-discovered disk spot layers hidden in this session")
                }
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
                .disabled(runs.isEmpty)
                .help("Spot marker style and color mode")
                .popover(isPresented: $showDisplayPopover, arrowEdge: .bottom) {
                    spotDisplayPopoverContent(hasRuns: !runs.isEmpty)
                }

                DarkroomEyeToggle(
                    isVisible: model.showSpotiflowOverlay,
                    bordered: true,
                    helpText: model.showSpotiflowOverlay
                        ? "Spots visible on canvas — click to hide (O)"
                        : "Spots hidden — click to show (O)"
                ) {
                    model.toggleSpots()
                }
                .fixedSize()
                .disabled(runs.isEmpty)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Darkroom.sidebar.opacity(0.6))

            Divider().overlay(Darkroom.hairline)

            // Detect Spots: unified engine picker (DoG+RS / RS-FISH / Spotiflow) + contextual params + single CTA
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text("Detect Spots")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Darkroom.text)
                        .lineLimit(1)
                        .help("Detect subpixel spots with native DoG + RS, Fiji RS-FISH, or Spotiflow AI")
                    Spacer(minLength: 4)
                    DarkroomPopUp(
                        options: ROIRunScope.allCases.map { (value: $0, title: $0.rawValue) },
                        selection: $spotRunScope,
                        compact: true
                    )
                    .fixedSize()
                }

                // Channel selector pills (shows exact target channels before running!)
                if !channels.isEmpty {
                    HStack(spacing: 4) {
                        Text("Ch")
                            .font(.system(size: 10))
                            .foregroundStyle(Darkroom.tertiary)
                            .fixedSize()
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 3.5) {
                                ForEach(channels) { ch in
                                    let on = selectedChIndices.contains(ch.index)
                                    let chipLabel = ch.wavelengthNm.map { "\($0)" } ?? ch.label
                                    Button {
                                        model.toggleSpotDetectionChannel(ch.index)
                                    } label: {
                                        HStack(spacing: 4) {
                                            Circle()
                                                .fill(ch.display.tint.color)
                                                .frame(width: 6.5, height: 6.5)
                                                .opacity(on ? 1.0 : 0.32)
                                            Text(verbatim: chipLabel)
                                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                                .lineLimit(1)
                                        }
                                    }
                                    .buttonStyle(DarkroomButtonStyle(compact: true, active: on))
                                    .overlay {
                                        if on {
                                            RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl)
                                                .strokeBorder(ch.display.tint.color.opacity(0.65), lineWidth: 0.8)
                                                .allowsHitTesting(false)
                                        }
                                    }
                                    .fixedSize()
                                    .help(ch.label)
                                }
                            }
                            .padding(.trailing, channels.count > 4 ? 10 : 0)
                        }
                        .clipped()
                        .overlay(alignment: .trailing) {
                            if channels.count > 4 {
                                LinearGradient(
                                    colors: [.clear, Darkroom.card.opacity(0.92)],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                )
                                .frame(width: 14)
                                .allowsHitTesting(false)
                            }
                        }
                        .frame(minWidth: 0, maxWidth: .infinity)

                        if channels.count > 1 {
                            Button {
                                model.selectSpotDetectionChannelsVisibleOnly()
                            } label: {
                                Image(systemName: "eye")
                                    .font(.system(size: 10.5, weight: .medium))
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true))
                            .fixedSize()
                            .layoutPriority(1)
                            .help("Match visible image channels")
                        }
                    }
                }

                DarkroomSegmentedSwitch(
                    options: SpotDetectEngine.allCases.map { (value: $0, title: $0.rawValue) },
                    selection: $selectedDetectEngine,
                    compact: true,
                    fill: true,
                    helpText: "Select spot detection engine: native instant DoG+RS, Fiji RS-FISH, or Spotiflow AI (MPS/GPU)"
                )

                detectEngineParametersRow(
                    canDetectSpots: canDetectSpots,
                    isLabelMask: isLabelMask,
                    scopeNeedsROI: scopeNeedsROI
                )

                detectPrimaryCTAButton(
                    canDetectSpots: canDetectSpots,
                    isLabelMask: isLabelMask,
                    selectedChIndices: selectedChIndices,
                    scopeNeedsROI: scopeNeedsROI
                )

                if let rsStatus, model.fijiRSFISHQueueProgress == nil {
                    Text(verbatim: rsStatus)
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(WorkbenchPalette.emerald)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .help(rsStatus)
                }

                if let queueProgress = model.fijiRSFISHQueueProgress {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text(verbatim: queueProgress)
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundStyle(WorkbenchPalette.emerald)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                            .help(queueProgress)
                        Button("Cancel") {
                            model.cancelFijiRSFISHBatch()
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
                        .fixedSize()
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                    .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl).fill(WorkbenchPalette.emerald.opacity(0.10)))
                    .overlay(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl).strokeBorder(WorkbenchPalette.emerald.opacity(0.30)))
                }

                if isLabelMask {
                    Text("Spot detection requires a fluorescence image.")
                        .font(.system(size: 10))
                        .foregroundStyle(Darkroom.amber)
                        .fixedSize(horizontal: false, vertical: true)
                } else if selectedChIndices.isEmpty && !channels.isEmpty {
                    Text("Select at least one channel above.")
                        .font(.system(size: 10))
                        .foregroundStyle(Darkroom.amber)
                } else if scopeNeedsROI {
                    Text("Draw a crop box (X) or add an ROI, or switch scope to Full Image.")
                        .font(.system(size: 10))
                        .foregroundStyle(Darkroom.amber)
                        .fixedSize(horizontal: false, vertical: true)
                } else if let feedback = detectFeedback {
                    Text(verbatim: feedback)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(feedback.hasPrefix("0 ") ? Darkroom.amber : WorkbenchPalette.emerald)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let rsError {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 10.5))
                            .foregroundStyle(Darkroom.amber)
                            .padding(.top, 1)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: rsError)
                                .font(.system(size: 10))
                                .foregroundStyle(Darkroom.text)
                                .fixedSize(horizontal: false, vertical: true)
                            if !rsInstalled {
                                HStack(spacing: 5) {
                                    Button {
                                        FijiRSFishLauncher.openFijiApp { msg, isErr in
                                            if isErr {
                                                self.rsError = msg
                                                model.errorMessage = msg
                                            } else {
                                                self.rsStatus = msg
                                                model.flashStatus(msg)
                                            }
                                        }
                                    } label: {
                                        Label("Open Fiji…", systemImage: "arrow.up.forward.app")
                                    }
                                    .buttonStyle(DarkroomButtonStyle(compact: true))
                                    Text("Enable Radial Symmetry update site.")
                                        .font(.system(size: 10))
                                        .foregroundStyle(Darkroom.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                        Spacer(minLength: 2)
                        Button { self.rsError = nil } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(Darkroom.secondary)
                                .frame(width: 20, height: 20)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("Dismiss RS-FISH notice")
                    }
                    .padding(6)
                    .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl).fill(Darkroom.card))
                    .overlay(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl).strokeBorder(Darkroom.hairlineStrong))
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Darkroom.card.opacity(0.45))

            Divider().overlay(Darkroom.hairline)

            if runs.isEmpty {
                ScrollView {
                    VStack(spacing: 10) {
                        Image(systemName: "dot.scope")
                            .font(.system(size: 26, weight: .light))
                            .foregroundStyle(Darkroom.tertiary)
                        Text("No spot layers loaded")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Darkroom.secondary)
                        Text(isLabelMask
                             ? "Open a fluorescence image to detect or import spots (standalone label mask active)."
                             : "Pick channels above and click Find Spots, run Spotiflow, or import a CSV (RS-FISH, TrackMate, Big-FISH).")
                            .font(.system(size: 10.5))
                            .foregroundStyle(isLabelMask ? Darkroom.amber : Darkroom.tertiary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 14)
                        VStack(spacing: 6) {
                            Button {
                                model.openRunner(.spots)
                            } label: {
                                Label("Run Spotiflow…", systemImage: "play.rectangle")
                                    .frame(maxWidth: 210)
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true))
                            .disabled(!canDetectSpots)
                            .help(isLabelMask
                                  ? "Spot detection requires a fluorescence image"
                                  : "Open Spotiflow AI spot detection runner (MPS/GPU)")

                            Button {
                                model.presentLoadSpotiflowCSVPanel()
                            } label: {
                                Label("Import CSV…", systemImage: "square.and.arrow.down")
                                    .frame(maxWidth: 210)
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true))
                            .disabled(!canDetectSpots)
                            .help(isLabelMask
                                  ? "Spot detection and CSV import require a fluorescence image"
                                  : "Import Fiji RS-FISH, TrackMate, Big-FISH, or Spotiflow CSV detections as a new spot layer")
                        }
                    }
                    .padding(.vertical, 20)
                    .frame(maxWidth: .infinity)
                }
                .frame(maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(runs) { run in
                            layerCard(run, totalRunCount: runs.count)
                        }
                    }
                    .padding(8)
                }
                .frame(minHeight: 80, maxHeight: .infinity)
            }

            Divider().overlay(Darkroom.hairline)
            Text("Double-click layer to rename · Double-click spot for PSF")
                .font(.system(size: 10))
                .foregroundStyle(Darkroom.tertiary)
                .lineLimit(1)
                .truncationMode(.tail)
                .padding(.horizontal, 10).padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Darkroom.sidebar.opacity(0.5))
        }
        .background(Darkroom.sidebar.opacity(0.35))
    }

    @ViewBuilder
    private func detectEngineParametersRow(
        canDetectSpots: Bool,
        isLabelMask: Bool,
        scopeNeedsROI: Bool
    ) -> some View {
        switch selectedDetectEngine {
        case .dogRS:
            HStack(spacing: 8) {
                HStack(spacing: 5) {
                    Text("DoG σ")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(Darkroom.tertiary)
                        .fixedSize()
                    SpotLocaleSafeDoubleField(
                        placeholder: "1.5",
                        value: $instantSigma,
                        range: 0.8...5.0,
                        fractionDigits: 1,
                        fontSize: 11,
                        width: 54
                    )
                }
                HStack(spacing: 5) {
                    Text("SNR")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(Darkroom.tertiary)
                        .fixedSize()
                    SpotLocaleSafeDoubleField(
                        placeholder: "5.0",
                        value: $instantSNR,
                        range: 1.5...20.0,
                        fractionDigits: 1,
                        fontSize: 11,
                        width: 54
                    )
                }
                Spacer(minLength: 0)
            }
        case .rsFish:
            let rsModeSummary: String = {
                if !rsInstalled {
                    return "Plugin not detected in Fiji.app"
                }
                if rsInteractiveMode {
                    return "Interactive · σ \(String(format: "%.1f", instantSigma))"
                }
                var parts: [String] = []
                if rsCustomThresholdEnabled {
                    parts.append(String(format: "thr %.4f", rsCustomThreshold))
                } else {
                    parts.append("Auto calibrated")
                }
                if rsCustomSpotMinEnabled {
                    parts.append(String(format: "min %.0f", rsCustomSpotMin))
                }
                parts.append("σ \(String(format: "%.1f", instantSigma))")
                return parts.joined(separator: " · ")
            }()
            HStack(spacing: 6) {
                Text(verbatim: rsModeSummary)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(rsInstalled ? Darkroom.secondary : Darkroom.amber)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                    .help(rsModeSummary)

                Button {
                    NSApp.keyWindow?.makeFirstResponder(nil)
                    if showRSFishSettings {
                        showRSFishSettings = false
                    } else {
                        showRSFishSettings = true
                        refreshRSFishBaselineAsync(applyToCustomFields: true)
                    }
                } label: {
                    HStack(spacing: 3.5) {
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 10, weight: .semibold))
                        Text("Settings")
                            .font(.system(size: 10.5, weight: .medium))
                    }
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: showRSFishSettings || rsInteractiveMode || rsCustomThresholdEnabled || rsCustomSpotMinEnabled))
                .fixedSize()
                .disabled(!canDetectSpots)
                .help(isLabelMask
                      ? "Spot detection requires a fluorescence image"
                      : "Configure Fiji RS-FISH channels, mode (Auto calibrated vs Interactive preview), and RANSAC thresholds")
                .popover(isPresented: $showRSFishSettings, arrowEdge: .trailing) {
                    fijiRSFishSettingsPopover(scopeNeedsROI: scopeNeedsROI)
                }
            }
        case .spotiflow:
            let spotiflowModelName: String = {
                let enabledModels = model.runner.spotiflowRuns
                    .filter(\.enabled)
                    .map { $0.modelNameOrPath.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                if enabledModels.count == 1, let sole = enabledModels.first {
                    return URL(fileURLWithPath: sole).lastPathComponent
                } else if enabledModels.count > 1 {
                    return "\(enabledModels.count) presets"
                }
                return "general"
            }()
            HStack(spacing: 5) {
                Image(systemName: "cpu")
                    .font(.system(size: 10))
                    .foregroundStyle(Darkroom.tertiary)
                Text(verbatim: "Model: \(spotiflowModelName) · \(spotRunScope.rawValue) · MPS/GPU")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(Darkroom.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 24)
            .help("Opens Spotiflow AI spot detection (MPS/GPU) pre-filled with the selected channel(s) and \(spotRunScope.rawValue) scope")
        }
    }

    @ViewBuilder
    private func detectPrimaryCTAButton(
        canDetectSpots: Bool,
        isLabelMask: Bool,
        selectedChIndices: Set<Int>,
        scopeNeedsROI: Bool
    ) -> some View {
        switch selectedDetectEngine {
        case .dogRS:
            Button {
                runInstantDetect(scope: spotRunScope)
            } label: {
                HStack(spacing: 5) {
                    if model.isRunningInstantSpots {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: "bolt.fill")
                    }
                    Text("Find Spots")
                }
            }
            .buttonStyle(DarkroomButtonStyle(compact: false, prominent: true, fill: true))
            .disabled(model.isRunningInstantSpots || !canDetectSpots || selectedChIndices.isEmpty || scopeNeedsROI)
            .help(isLabelMask
                  ? "Spot detection requires a fluorescence image"
                  : (selectedChIndices.isEmpty
                     ? "Select at least one channel above"
                     : (scopeNeedsROI
                        ? "Draw a crop box (X) or add an ROI first, or switch scope to Full Image"
                        : "Find subpixel spots with native 2D DoG + Radial Symmetry on selected channel(s)")))
        case .rsFish:
            let rawRSLabel = fijiRSFishButtonLabel(selectedChIndices: selectedChIndices)
            let ctaLabel = rsInstalled ? "Run \(rawRSLabel)" : rawRSLabel
            Button {
                launchFijiRSFish()
            } label: {
                HStack(spacing: 5) {
                    if model.isFijiRSFISHBatchRunning {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: "arrow.up.forward.app")
                    }
                    Text(verbatim: ctaLabel)
                        .lineLimit(1)
                }
            }
            .buttonStyle(DarkroomButtonStyle(compact: false, prominent: true, fill: true))
            .disabled(!canDetectSpots || selectedChIndices.isEmpty || scopeNeedsROI || model.isFijiRSFISHBatchRunning)
            .help(isLabelMask
                  ? "Spot detection requires a fluorescence image"
                  : (selectedChIndices.isEmpty
                     ? "Select at least one channel above"
                     : (scopeNeedsROI
                        ? "Draw a crop box (X) or add an ROI first, or switch scope to Full Image"
                        : (rsInstalled
                           ? (selectedChIndices.count > 1
                              ? "Run Fiji RS-FISH sequentially across all \(selectedChIndices.count) selected channels (\(spotRunScope.rawValue)) and auto-import each channel as a spot layer"
                              : (rsInteractiveMode
                                 ? "Open Fiji RS-FISH in Interactive slider preview mode on \(resolvedFijiRSFishTargetChannel().map(shortChannelTag(for:)) ?? "selected channel") (\(spotRunScope.rawValue)); click OK in Fiji to auto-import"
                                 : "Run Fiji RS-FISH on \(resolvedFijiRSFishTargetChannel().map(shortChannelTag(for:)) ?? "selected channel") (\(spotRunScope.rawValue)) with exact ROI cropping and calibrated DoG/intensity thresholds"))
                           : "Launch Fiji RS-FISH plugin (not detected in Fiji.app — enable Radial Symmetry update site in Fiji)"))))
        case .spotiflow:
            let ctaLabel = "Run \(spotiflowButtonLabel(selectedChIndices: selectedChIndices))"
            Button {
                openSpotiflowWithSelectedChannels()
            } label: {
                Label(ctaLabel, systemImage: "play.rectangle")
                    .lineLimit(1)
            }
            .buttonStyle(DarkroomButtonStyle(compact: false, prominent: true, fill: true))
            .disabled(!canDetectSpots || selectedChIndices.isEmpty || scopeNeedsROI)
            .help(isLabelMask
                  ? "Spot detection requires a fluorescence image"
                  : (selectedChIndices.isEmpty
                     ? "Select at least one channel above"
                     : (scopeNeedsROI
                        ? "Draw a crop box (X) or add an ROI first, or switch scope to Full Image"
                        : "Open Spotiflow AI spot detection (MPS/GPU) pre-filled with the selected channel(s) and \(spotRunScope.rawValue) scope")))
        }
    }

    private func spotDisplayPopoverContent(hasRuns: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Spot Display")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(Darkroom.text)

            VStack(alignment: .leading, spacing: 5) {
                Text("Style")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Darkroom.secondary)
                DarkroomSegmentedSwitch(
                    options: [(value: 0, title: "Rings"), (value: 1, title: "Dots"), (value: 2, title: "Cross")],
                    selection: model.spotMarkerStyle,
                    compact: true,
                    fill: true
                ) { code in
                    model.spotMarkerStyle = code
                    if !model.showSpotiflowOverlay && hasRuns { model.toggleSpots() }
                    model.requestRedraw()
                }
            }

            VStack(alignment: .leading, spacing: 5) {
                Text("Color")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Darkroom.secondary)
                DarkroomSegmentedSwitch(
                    options: SpotColorMode.allCases.map { (value: $0, title: $0.rawValue) },
                    selection: model.spotColorMode,
                    compact: true,
                    fill: true
                ) { mode in
                    model.spotColorMode = mode
                    model.requestRedraw()
                }
            }
        }
        .padding(12)
        .frame(width: 268)
        .background(Darkroom.card)
        .preferredColorScheme(.dark)
    }

    private func compactSpotLayerTitle(for run: SpotiflowRun) -> String {
        let raw = model.spotLayerDisplayName(run)
        if let custom = model.spotLayerCustomNames[run.id]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !custom.isEmpty {
            return custom
        }
        let wavelengths = run.dataset.channels.compactMap(\.wavelengthNm)
        if run.dataset.channels.count >= 3, wavelengths.count == run.dataset.channels.count {
            let shorthand = wavelengths.map(String.init).joined(separator: "/")
            var condensed = raw
            if let range = condensed.range(of: #"\b\d{3}\s*nm(?:\s*[+,/]\s*\d{3}\s*nm){2,}\b"#, options: .regularExpression) {
                condensed.replaceSubrange(range, with: shorthand)
                return condensed
            }
            if let range = condensed.range(of: #"\b\d+\s*ch\b"#, options: .regularExpression) {
                condensed.replaceSubrange(range, with: shorthand)
                return condensed
            }
        }
        var condensed = raw.replacingOccurrences(
            of: #"\s*nm\s*[+]\s*(?=\d{3})"#,
            with: "/",
            options: .regularExpression
        )
        if condensed != raw {
            condensed = condensed.replacingOccurrences(
                of: #"(\d{3}/\d{3}(?:/\d{3})*)\s*nm\b"#,
                with: "$1",
                options: .regularExpression
            )
        }
        return condensed
    }

    private func layerCard(_ run: SpotiflowRun, totalRunCount: Int) -> some View {
        let isActive = model.activeSpotiflowRun?.id == run.id
        let isCompareB = model.compareSpotiflowRunID == run.id
        let isVisible = model.isSpotLayerVisible(run.id)
        let argb = model.spotLayerColorARGB(run)
        let col = colorFromARGB(argb)
        let displayName = model.spotLayerDisplayName(run)
        let compactTitle = compactSpotLayerTitle(for: run)
        let channelSummaryText: String = {
            if run.dataset.channels.count == 1, let sole = run.dataset.channels.first {
                return sole.label
            }
            return "\(run.dataset.channels.count) ch"
        }()

        return HStack(spacing: 5) {
            Button {
                colorPickerRunID = (colorPickerRunID == run.id) ? nil : run.id
            } label: {
                Circle()
                    .fill(col)
                    .frame(width: 11, height: 11)
                    .overlay(Circle().strokeBorder(Color.white.opacity(0.4), lineWidth: 0.8))
                    .frame(width: 16, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Change spot layer color")
            .popover(isPresented: Binding(
                get: { colorPickerRunID == run.id },
                set: { if !$0 { colorPickerRunID = nil } }
            ), arrowEdge: .trailing) {
                HStack(spacing: 6) {
                    ForEach(AppModel.roiPaletteNamed, id: \.argb) { sw in
                        let c = colorFromARGB(sw.argb)
                        Button {
                            model.setSpotLayerColor(run.id, argb: sw.argb)
                            colorPickerRunID = nil
                        } label: {
                            Circle().fill(c).frame(width: 16, height: 16)
                                .overlay(Circle().strokeBorder(argb == sw.argb ? Color.white : Color.white.opacity(0.2), lineWidth: argb == sw.argb ? 2 : 0.8))
                                .frame(width: 20, height: 20)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(sw.name)
                    }
                }
                .padding(8)
                .background(Darkroom.card)
            }

            VStack(alignment: .leading, spacing: 2) {
                if editingRunID == run.id {
                    TextField("Layer name", text: $renameDraft)
                        .textFieldStyle(.plain)
                        .font(.system(size: 11.5, weight: .semibold))
                        .focused($focusedRenameRunID, equals: run.id)
                        .onAppear {
                            renameDidCancel = false
                            focusedRenameRunID = run.id
                        }
                        .onSubmit {
                            renameDidCancel = false
                            model.renameSpotLayer(run.id, to: renameDraft)
                            editingRunID = nil
                            focusedRenameRunID = nil
                        }
                        .onExitCommand {
                            renameDidCancel = true
                            editingRunID = nil
                            focusedRenameRunID = nil
                        }
                } else {
                    Text(verbatim: compactTitle)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(isVisible ? Darkroom.text : Darkroom.tertiary)
                        .lineLimit(1)
                        .allowsTightening(true)
                        .minimumScaleFactor(0.88)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .help(displayName)
                        .onTapGesture(count: 2) {
                            beginRename(for: run, displayName: displayName)
                        }
                }
                let rawModel = (run.modelName?.isEmpty == false ? run.modelName! : "Spots")
                let shortModel = rawModel == "RadialSymmetry" ? "DoG + RS" : rawModel
                let tightModel = shortModel.replacingOccurrences(of: " + ", with: "+")
                let countStr = Fmt.grouped(run.dataset.totalCount)
                let metaFull = run.dataset.channels.count > 1
                    ? "\(countStr) spots · \(shortModel) · \(channelSummaryText)"
                    : "\(countStr) spots · \(shortModel)"
                let metaCompact = run.dataset.channels.count > 1
                    ? "\(countStr) spots · \(tightModel) · \(run.dataset.channels.count)ch"
                    : "\(countStr) spots · \(tightModel)"
                let metaTight = run.dataset.channels.count > 1
                    ? "\(countStr) · \(tightModel) · \(run.dataset.channels.count)ch"
                    : "\(countStr) · \(tightModel)"
                HStack(spacing: 4) {
                    ViewThatFits(in: .horizontal) {
                        Text(verbatim: metaFull).fixedSize()
                        Text(verbatim: metaCompact).fixedSize()
                        Text(verbatim: metaTight)
                            .lineLimit(1)
                            .allowsTightening(true)
                            .minimumScaleFactor(0.88)
                            .truncationMode(.tail)
                    }
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(Darkroom.secondary)
                    if isCompareB {
                        Text("B Compare")
                            .font(.system(size: 10, weight: .semibold, design: .rounded))
                            .foregroundStyle(WorkbenchPalette.amber)
                            .padding(.horizontal, 5).padding(.vertical, 0.5)
                            .background(Capsule().fill(WorkbenchPalette.amber.opacity(0.18)))
                            .fixedSize()
                    }
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .help(Text(verbatim: "\(displayName) · \(Fmt.grouped(run.dataset.totalCount)) spots · \(run.modelName?.isEmpty == false ? run.modelName! : "Spots") · \(channelSummaryText)"))

            if totalRunCount >= 2 && !isActive {
                Button {
                    model.toggleSpotiflowCompare(with: run.id)
                } label: {
                    Text("vs")
                        .font(.system(size: 10, weight: .heavy, design: .monospaced))
                        .frame(width: 24, height: 20)
                        .foregroundStyle(isCompareB ? Color.black.opacity(0.88) : Darkroom.secondary)
                        .background(RoundedRectangle(cornerRadius: 4).fill(isCompareB ? WorkbenchPalette.amber : Color.white.opacity(0.08)))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(isCompareB ? "Stop A↔B comparison with \(displayName)" : "Compare active layer A against \(displayName) (B)")
            }

            let runSpotsOverride: [SpotiflowSpot]? = isActive ? sortedFilteredSpotsCache : nil
            let runHasSpots = isActive ? !sortedFilteredSpotsCache.isEmpty : (run.dataset.totalCount > 0)
            Button {
                exportFilteredRSFishCSV(for: run, spotsOverride: runSpotsOverride)
            } label: {
                Image(systemName: "square.and.arrow.down")
                    .font(.system(size: 10))
                    .foregroundStyle(!runHasSpots ? Darkroom.tertiary.opacity(0.5) : Darkroom.secondary)
                    .frame(width: 20, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!runHasSpots)
            .help(!runHasSpots
                  ? "0 spots pass current filter — adjust filter/channels to export \(displayName)"
                  : "Save filtered \(displayName) spots as Fiji RS-FISH CSV")

            DarkroomEyeToggle(
                isVisible: isVisible && model.showSpotiflowOverlay,
                bordered: false,
                helpText: (isVisible && model.showSpotiflowOverlay)
                    ? "Hide \(displayName) on canvas"
                    : "Show \(displayName) on canvas"
            ) {
                model.toggleSpotLayerVisibility(run.id)
            }

            Button {
                model.removeSpotLayer(run.id)
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 10))
                    .foregroundStyle(Darkroom.tertiary)
                    .frame(width: 20, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Remove \(displayName) from session (files on disk are untouched)")
        }
        .padding(.horizontal, 8).padding(.vertical, 7)
        .background(isActive ? Color.white.opacity(0.10) : Darkroom.card)
        .overlay(alignment: .leading) {
            if isActive {
                Rectangle()
                    .fill(col)
                    .frame(width: 2)
            } else if isCompareB {
                Rectangle()
                    .fill(WorkbenchPalette.amber)
                    .frame(width: 2)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard))
        .contentShape(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard))
        .onTapGesture {
            model.selectSpotiflowRun(run.id)
        }
    }

    // MARK: - Right Pane: Comprehensive Search, Quick Chips, Compartment Strip, Evaluate PSF, Summary & Unified Table

    /// Compacts overlap channel combo signatures (`"561+637"`, `"488+561+637"`) by stripping redundant
    /// `" nm"` suffixes and spaces around `+` so partner channels never truncate inside the Overlap column.
    private nonisolated static func compactOverlapSignature(_ cluster: SpotOverlapCluster) -> String {
        let parts: [String] = cluster.channelsPresent.map { raw in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if let nm = SpotiflowSpot.parseWavelengthNm(in: trimmed) {
                return "\(nm)"
            }
            var s = SpotOverlapClusterEngine.shortChannelName(trimmed)
            s = s.replacingOccurrences(of: #"(?i)\s*nm\b"#, with: "", options: .regularExpression)
            return s.trimmingCharacters(in: .whitespacesAndNewlines)
        }.filter { !$0.isEmpty }
        if !parts.isEmpty {
            return parts.joined(separator: "+")
        }
        return cluster.shortSignature
            .replacingOccurrences(of: #"(?i)\s*nm\b"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s*\+\s*"#, with: "+", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isActiveSpotRunNativeScore: Bool {
        let name = (model.activeSpotiflowRun?.modelName ?? model.effectiveSpotiflow?.modelName ?? "").lowercased()
        return name.contains("radialsymmetry") || name.contains("dog")
    }

    private func spotTableColumns(
        hasMultiChannel: Bool,
        hasCalibration: Bool,
        compAnalysis: CompartmentAnalysisResult?
    ) -> [ScientificTableColumn] {
        let isNativeScore = isActiveSpotRunNativeScore
        var cols: [ScientificTableColumn] = [
            ScientificTableColumn(id: "id", title: "#ID", width: .fixed(52), alignment: .leading),
            ScientificTableColumn(id: "channel", title: "Channel", width: .flexible(min: 72, ideal: 84, max: 112), alignment: .leading),
            ScientificTableColumn(id: "x", title: "X", width: .fixed(56), alignment: .trailing),
            ScientificTableColumn(id: "y", title: "Y", width: .fixed(56), alignment: .trailing),
            ScientificTableColumn(
                id: "prob",
                title: isNativeScore ? "Score" : "Prob",
                width: .fixed(54),
                alignment: .trailing,
                help: isNativeScore ? "SNR-derived detection score (0–1 sigmoid)" : "Spot detection probability"
            ),
            ScientificTableColumn(id: "peak", title: "Peak", width: .fixed(58), alignment: .trailing),
            ScientificTableColumn(id: "cell", title: "Cell", width: .fixed(72), alignment: .trailing),
        ]
        if let comp = compAnalysis {
            let maskA = comp.primaryMaskName ?? "Mask A"
            let compHelp = comp.secondaryMaskName.map { maskB in
                "Spatial mask compartment — A: \(maskA) · B: \(maskB). A−B = inside Mask A outside Mask B; A∩B = inside both."
            } ?? "Spatial mask compartment — A: \(maskA)."
            cols.append(ScientificTableColumn(
                id: "compartment",
                title: "Compartment",
                width: .fixed(84),
                alignment: .leading,
                help: compHelp
            ))
        }
        if hasMultiChannel {
            cols.append(ScientificTableColumn(
                id: "overlap",
                title: "Overlap",
                width: .fixed(148),
                alignment: .leading,
                help: String(format: "Multi-color overlap cluster within %.1f px (SpotOverlapClusterEngine)", model.spotOverlapRadiusPx)
            ))
        }
        if evaluatePSFEnabled {
            cols.append(ScientificTableColumn(
                id: "fwhm",
                title: hasCalibration ? "FWHM (nm)" : "FWHM (px)",
                width: .fixed(78),
                alignment: .trailing,
                help: "2D Gaussian isotropic FWHM"
            ))
            cols.append(ScientificTableColumn(id: "snr", title: "SNR", width: .fixed(52), alignment: .trailing))
            cols.append(ScientificTableColumn(id: "flux", title: "Flux", width: .fixed(72), alignment: .trailing))
            cols.append(ScientificTableColumn(id: "ellip", title: "Ellip.", width: .fixed(52), alignment: .trailing))
            cols.append(ScientificTableColumn(id: "r2", title: "R²", width: .fixed(48), alignment: .trailing))
        }
        return cols
    }

    private func spotFiltersPopoverContent(
        ds: SpotiflowDataset?,
        compAnalysis: CompartmentAnalysisResult?
    ) -> some View {
        let activeRun = model.activeSpotiflowRun
        let hiddenLabels = ds.map { model.effectiveHiddenSpotChannelLabels(for: $0) } ?? []
        let hasPerChannelOverrides = !model.spotChannelThresholds.isEmpty
        let activeRule = model.activeCompartmentFilter ?? .all
        let isCompHighlighted = compartmentHighlightEnabled
            || (!model.spotCompartmentHighlightIDs.isEmpty
                && (model.spotCompartmentHighlightRunID == nil || model.spotCompartmentHighlightRunID == activeRun?.id))
        let hasSecondary = (compAnalysis?.secondaryMaskName != nil)
        let activeRunMatchingSpots: [CompartmentalizedSpotRecord] = {
            guard let comp = compAnalysis else { return [] }
            guard let runID = activeRun?.id else { return comp.matchingSpots }
            let exact = comp.matchingSpots.filter { $0.spotLayerID == runID }
            if !exact.isEmpty { return exact }
            let hasOtherLayers = comp.matchingSpots.contains { $0.spotLayerID != runID }
            if hasOtherLayers { return [] }
            let runSpotIDs = Set(activeRun?.dataset.spots.map(\.id) ?? [])
            return comp.matchingSpots.filter { runSpotIDs.contains($0.spot.id) }
        }()
        let compChips: [(rule: CompartmentRule, label: String, disabled: Bool)] = [
            (.all, "All", false),
            (.insidePrimary, "Inside A", false),
            (.cytoplasm, "Cytoplasm A−B", !hasSecondary),
            (.both, "Overlap A∩B", !hasSecondary),
            (.primaryRim, "Rim", false),
            (.primaryInterior, "Interior", false),
            (.outsidePrimary, "Outside", false),
        ]
        let hasNonDefault = !hiddenLabels.isEmpty
            || hasPerChannelOverrides
            || activeRule != .all
            || isCompHighlighted
            || model.spotColocOnlyOverlay

        return VStack(alignment: .leading, spacing: 12) {
            if let ds {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Text("Channels")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(Darkroom.secondary)
                        Spacer()
                        if ds.channels.count > 1 {
                            Button("All") { model.showAllSpotChannels() }
                                .buttonStyle(DarkroomButtonStyle(compact: true, active: !model.spotSyncWithImageChannels && model.hiddenSpotChannels.isEmpty))
                        }
                    }

                    DarkroomSwitchToggle(
                        "Sync with Image Channels",
                        isOn: Binding(
                            get: { model.spotSyncWithImageChannels },
                            set: { next in
                                if next != model.spotSyncWithImageChannels {
                                    model.toggleSpotSyncWithImageChannels()
                                }
                            }
                        ),
                        helpText: "Sync visible spot channels with the image's visible/soloed channels",
                        fill: true
                    )

                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), spacing: 5)], alignment: .leading, spacing: 5) {
                        ForEach(ds.channels) { ch in
                            let hidden = hiddenLabels.contains(ch.label)
                            let tint = model.spotChannelColor(wavelengthNm: ch.wavelengthNm, label: ch.label)
                            Button {
                                model.toggleSpotChannel(ch.id)
                            } label: {
                                HStack(spacing: 5) {
                                    Circle().fill(tint).frame(width: 6, height: 6).opacity(hidden ? 0.25 : 1)
                                    Text(verbatim: ch.label)
                                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                    Spacer(minLength: 2)
                                    Text(verbatim: Fmt.grouped(ch.totalSpots))
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(Darkroom.tertiary)
                                }
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: !hidden, fill: true))
                        }
                    }
                }
            }

            if compAnalysis != nil {
                Divider().overlay(Darkroom.hairline)
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Compartment")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(Darkroom.secondary)
                        Spacer()
                        DarkroomEyeToggle(
                            isVisible: isCompHighlighted,
                            label: "Highlight",
                            bordered: true,
                            helpText: isCompHighlighted
                                ? "Compartment highlight visible on canvas — click to hide"
                                : "Highlight matching compartment spots on canvas"
                        ) {
                            if isCompHighlighted {
                                compartmentHighlightEnabled = false
                                model.clearSpotCompartmentHighlight()
                            } else {
                                let matchingIDs: Set<Int>
                                if activeRule == .all {
                                    matchingIDs = Set(activeRunMatchingSpots.map(\.spot.id))
                                } else {
                                    matchingIDs = Set(sortedFilteredSpotsCache.map(\.id))
                                }
                                guard !matchingIDs.isEmpty else {
                                    model.flashStatus("0 spots match the selected compartment")
                                    return
                                }
                                compartmentHighlightEnabled = true
                                model.setSpotCompartmentHighlight(runID: activeRun?.id, spotIDs: matchingIDs)
                                model.showSpotiflowOverlay = true
                                model.requestRedraw()
                            }
                        }
                        .disabled(!isCompHighlighted && totalFilteredCount == 0 && activeRunMatchingSpots.isEmpty)
                    }

                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 5), GridItem(.flexible(), spacing: 5)], spacing: 5) {
                        ForEach(compChips, id: \.rule) { item in
                            Button(item.label) {
                                let nextFilter: CompartmentRule? = (item.rule == .all) ? nil : item.rule
                                model.activeCompartmentFilter = nextFilter
                                if isCompHighlighted && nextFilter == nil {
                                    compartmentHighlightEnabled = false
                                    model.clearSpotCompartmentHighlight()
                                }
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: activeRule == item.rule, fill: true))
                            .disabled(item.disabled)
                        }
                    }
                }
            }

            Divider().overlay(Darkroom.hairline)
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text("Table Columns")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Darkroom.secondary)
                    if isEvaluatingPSF {
                        ProgressView().controlSize(.mini)
                    }
                    Spacer()
                }
                DarkroomSwitchToggle(
                    "PSF Columns",
                    isOn: $evaluatePSFEnabled,
                    helpText: "Fit 2D elliptical Gaussian PSFs asynchronously on the top 500 prioritized filtered spots to reveal sortable FWHM, SNR, Flux, Ellipticity, and R² columns",
                    fill: true
                )
                .disabled(activeRun == nil || totalFilteredCount == 0)
            }

            if hasNonDefault || evaluatePSFEnabled || !spotFilterText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || quickChip != .all || model.spotCellFilter != .all {
                Divider().overlay(Darkroom.hairline)
                HStack {
                    Spacer()
                    Button("Reset All Filters") {
                        resetAllSpotFilters(for: ds, resetPSFColumns: true)
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                }
            }
        }
        .padding(12)
        .frame(width: 316)
        .background(Darkroom.card)
        .preferredColorScheme(.dark)
    }

    private func resetAllSpotFilters(for ds: SpotiflowDataset?, resetPSFColumns: Bool) {
        let hiddenLabels = ds.map { model.effectiveHiddenSpotChannelLabels(for: $0) } ?? []
        if model.spotSyncWithImageChannels && !hiddenLabels.isEmpty {
            model.toggleSpotSyncWithImageChannels()
        }
        spotFilterText = ""
        quickChip = .all
        model.spotCellFilter = .all
        model.showAllSpotChannels()
        model.resetSpotChannelThresholds()
        model.activeCompartmentFilter = nil
        compartmentHighlightEnabled = false
        model.clearSpotCompartmentHighlight()
        model.clearSpotColocHighlight()
        if resetPSFColumns {
            evaluatePSFEnabled = false
        }
        if let ds, model.filteredSpots(in: ds, ignoringImageSync: false).isEmpty {
            model.setSpotProbThreshold(0.0)
        }
        model.invalidateSpotCaches()
        model.requestRedraw()
    }

    private func spotActiveFilterToken(_ label: String, onClear: @escaping () -> Void) -> some View {
        Button(action: onClear) {
            HStack(spacing: 3.5) {
                Text(verbatim: label)
                    .font(.system(size: 10, weight: .medium))
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
            }
            .foregroundStyle(Darkroom.text)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Color.white.opacity(0.11), in: Capsule())
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.24), lineWidth: 0.7))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help("Clear \(label) filter")
    }

    private var spotExplorerPane: some View {
        let activeRun = model.activeSpotiflowRun
        let activeDS = activeRun?.dataset
        let totalCount = activeDS?.totalCount ?? 0
        let excludedCount = activeRun.map { model.excludedSpotCount(inRun: $0.id) } ?? 0
        let viewingExcluded = model.showExcludedSpotsInTable && excludedCount > 0
        let hasMultiChannel = (activeDS?.channels.count ?? 0) >= 2
        let hasCalibration = (model.bundle?.physicalSizeXUm ?? 0) > 0
        let compAnalysis = model.cachedCompartmentAnalysis
        let hasCompartment = (compAnalysis != nil)
        let spotSummary = cachedSpotSummary ?? SummaryTableResult(
            title: "Spot Detections Summary",
            subtitle: "0 spots",
            columns: [],
            rows: []
        )

        let hiddenLabels = activeDS.map { model.effectiveHiddenSpotChannelLabels(for: $0) } ?? []
        let hasPerChannelOverrides = !model.spotChannelThresholds.isEmpty
        let activeCompRule = model.activeCompartmentFilter
        let hasActiveCompRule = (compAnalysis != nil && activeCompRule != nil && activeCompRule != .all)
        let isCompHighlighted = compartmentHighlightEnabled
            || (!model.spotCompartmentHighlightIDs.isEmpty
                && (model.spotCompartmentHighlightRunID == nil || model.spotCompartmentHighlightRunID == activeRun?.id))
        let activePopoverFilterCount: Int =
            (!hiddenLabels.isEmpty ? 1 : 0)
            + (hasPerChannelOverrides ? 1 : 0)
            + (hasActiveCompRule ? 1 : 0)
            + (isCompHighlighted ? 1 : 0)
            + (model.spotColocOnlyOverlay ? 1 : 0)
            + (evaluatePSFEnabled ? 1 : 0)

        let filtersPopoverButton = Button {
            showFiltersPopover.toggle()
        } label: {
            HStack(spacing: 4) {
                if isEvaluatingPSF {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: "line.3.horizontal.decrease")
                        .font(.system(size: 10, weight: .semibold))
                }
                Text(activePopoverFilterCount > 0 ? "Filters (\(activePopoverFilterCount))" : "Filters")
            }
        }
        .buttonStyle(DarkroomButtonStyle(compact: true, active: showFiltersPopover || activePopoverFilterCount > 0))
        .fixedSize()
        .disabled(activeDS == nil && compAnalysis == nil)
        .help("Filter spot channels, image sync, spatial compartments, and PSF columns")
        .popover(isPresented: $showFiltersPopover, arrowEdge: .bottom) {
            spotFiltersPopoverContent(ds: activeDS, compAnalysis: compAnalysis)
        }

        let showingSummary = showSummaryTable && totalFilteredCount > 0
        let safeLayerSlug = FilenameSlugifier.slug(
            from: activeRun.map { model.spotLayerDisplayName($0) } ?? "spots",
            fallback: "spots"
        )
        let summaryFilename = "\(safeLayerSlug)_summary.csv"
        let detailFilename = "\(safeLayerSlug)_spots.csv"

        let row1Title = Text(verbatim: activeRun.map { compactSpotLayerTitle(for: $0) } ?? "No Active Layer")
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(Darkroom.text)
            .lineLimit(1)
            .allowsTightening(true)
            .minimumScaleFactor(0.90)
            .truncationMode(.tail)
            .help(activeRun.map { model.spotLayerDisplayName($0) } ?? "")

        let isShowingCenterTableSpinner = activeRun != nil && (isComputingTable || !hasCompletedInitialTableLoad) && displayRows.isEmpty
        let row1Count = HStack(spacing: 6) {
            if isComputingTable && !isShowingCenterTableSpinner {
                ProgressView().controlSize(.mini)
            }
            if activeRun != nil && !isShowingCenterTableSpinner {
                Text(verbatim: viewingExcluded
                     ? "\(Fmt.grouped(totalFilteredCount)) rejected"
                     : "\(Fmt.grouped(totalFilteredCount))/\(Fmt.grouped(totalCount))")
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(((!isComputingTable && totalFilteredCount == 0) || viewingExcluded) ? WorkbenchPalette.amber : Darkroom.secondary)
                    .fixedSize()
            }
        }

        let row1Actions = HStack(spacing: 6) {
            Button {
                addManualPeakSpotFromActiveAnchor()
            } label: {
                Label("Add Peak Spot", systemImage: "plus.circle")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .fixedSize()
            .disabled(model.bundle == nil || model.bundle?.isLabelMask == true)
            .help(model.bundle?.isLabelMask == true
                  ? "Spot detection requires a fluorescence image"
                  : "Snap a manual spot to the brightest local peak near the active ROI or Ruler")

            if excludedCount > 0 {
                DarkroomTogglePill(
                    "Rejected (\(excludedCount))",
                    isOn: model.showExcludedSpotsInTable,
                    activeTint: Darkroom.amber,
                    helpText: model.showExcludedSpotsInTable
                        ? "Showing rejected spots — click to return to active spots"
                        : "Review and restore \(excludedCount) rejected spot(s)"
                ) {
                    model.showExcludedSpotsInTable.toggle()
                }
                .fixedSize()

                if model.showExcludedSpotsInTable, let activeRun {
                    Button("Restore All") {
                        model.restoreAllExcludedSpots(inRun: activeRun.id)
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .fixedSize()
                    .help("Restore all \(excludedCount) rejected spots in this layer")
                }
            }

            TableExportToolbarButtons(
                showSummary: showingSummary,
                isDisabled: showingSummary ? spotSummary.rows.isEmpty : (activeRun == nil || sortedFilteredSpotsCache.isEmpty),
                copyHelp: showingSummary
                    ? "Copy the displayed spot summary table as TSV"
                    : (sortedFilteredSpotsCache.isEmpty
                       ? "0 spots match current filters — adjust filters or channels to copy"
                       : "Copy visible spot table columns (including active Compartment, Overlap & PSF) as TSV"),
                csvHelp: showingSummary
                    ? "Export the displayed spot summary table as CSV"
                    : "Export visible spot table columns (including active Compartment, Overlap & PSF) as CSV",
                onCopyTSV: {
                    let layerTitle = activeRun.map { model.spotLayerDisplayName($0) } ?? "spots"
                    ClipboardAndSaveHelper.exportSummaryOrDetailTSV(
                        showSummary: showingSummary,
                        summary: spotSummary,
                        summarySortSpec: summarySortSpec,
                        detailTSV: {
                            formatVisibleSpotsTable(
                                spots: sortedFilteredSpotsCache,
                                runID: activeRun?.id,
                                hasMultiChannel: hasMultiChannel,
                                hasCompartment: hasCompartment,
                                delimiter: "\t"
                            )
                        },
                        summaryStatus: "Copied spot summary TSV (\(spotSummary.rows.count) rows)",
                        detailStatus: "Copied \(Fmt.grouped(sortedFilteredSpotsCache.count)) spots (TSV) from “\(layerTitle)”",
                        model: model
                    )
                },
                onExportCSV: {
                    ClipboardAndSaveHelper.exportSummaryOrDetailCSV(
                        showSummary: showingSummary,
                        summary: spotSummary,
                        summarySortSpec: summarySortSpec,
                        detailCSV: {
                            formatVisibleSpotsTable(
                                spots: sortedFilteredSpotsCache,
                                runID: activeRun?.id,
                                hasMultiChannel: hasMultiChannel,
                                hasCompartment: hasCompartment,
                                delimiter: ","
                            )
                        },
                        summaryFilename: summaryFilename,
                        detailFilename: detailFilename,
                        summaryTitle: "Export Spot Summary (CSV)",
                        detailTitle: "Export Spot Table (CSV)",
                        summarySuccessStatus: { url, count in
                            "Exported spot summary (\(count) rows) to \(url.lastPathComponent)"
                        },
                        detailSuccessStatus: { url in
                            "Exported \(Fmt.grouped(sortedFilteredSpotsCache.count)) spots to \(url.lastPathComponent)"
                        },
                        model: model
                    )
                }
            )
        }

        return VStack(spacing: 0) {
            // Row 1: Adaptive Layer Title + Tabular Count + Actions + Export (never overflows at 760–880 pt)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    row1Title
                        .frame(minWidth: 120, idealWidth: 160, maxWidth: .infinity, alignment: .leading)
                        .layoutPriority(1)
                    row1Count
                    row1Actions
                }
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        row1Title
                            .frame(minWidth: 0, idealWidth: 120, maxWidth: .infinity, alignment: .leading)
                        row1Count
                    }
                    HStack(spacing: 6) {
                        Spacer(minLength: 0)
                        row1Actions
                    }
                }
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        row1Title
                            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                        row1Count
                    }
                    ScrollView(.horizontal, showsIndicators: false) {
                        row1Actions
                    }
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(Darkroom.sidebar.opacity(0.6))

            // Row 2: Unified Filter Row (prob slider + scope pills + Filters popover + Search)
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 6) {
                    probSliderControl
                        .frame(height: 24)
                    quickChipsControl(hasMultiChannel: hasMultiChannel)
                    filtersPopoverButton
                        .frame(height: 24)
                    Spacer(minLength: 2)
                    searchFilterField.frame(minWidth: 112, maxWidth: 210)
                }

                VStack(spacing: 5) {
                    HStack(spacing: 6) {
                        probSliderControl
                        filtersPopoverButton
                        searchFilterField.frame(minWidth: 0, maxWidth: .infinity)
                    }
                    HStack(spacing: 4) {
                        quickChipsControl(hasMultiChannel: hasMultiChannel)
                        Spacer(minLength: 0)
                    }
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(Darkroom.sidebar.opacity(0.35))

            // Removable active-filter token strip — shown ONLY when a popover filter is non-default!
            if activePopoverFilterCount > 0 {
                HStack(spacing: 5) {
                    if let ds = activeDS, !hiddenLabels.isEmpty {
                        let visibleCount = max(0, ds.channels.count - hiddenLabels.count)
                        spotActiveFilterToken("\(visibleCount)/\(ds.channels.count) ch") {
                            if model.spotSyncWithImageChannels {
                                model.toggleSpotSyncWithImageChannels()
                            }
                            model.showAllSpotChannels()
                        }
                    }
                    if hasPerChannelOverrides {
                        spotActiveFilterToken(isActiveSpotRunNativeScore ? "Per-ch score" : "Per-ch prob") {
                            model.resetSpotChannelThresholds()
                        }
                    }
                    if hasActiveCompRule, let rule = activeCompRule {
                        spotActiveFilterToken(rule.shortLabel) {
                            model.activeCompartmentFilter = nil
                            if isCompHighlighted {
                                compartmentHighlightEnabled = false
                                model.clearSpotCompartmentHighlight()
                            }
                        }
                    }
                    if isCompHighlighted {
                        spotActiveFilterToken("Canvas Highlight") {
                            compartmentHighlightEnabled = false
                            model.clearSpotCompartmentHighlight()
                        }
                    }
                    if model.spotColocOnlyOverlay {
                        spotActiveFilterToken("Overlap Only") {
                            model.clearSpotColocHighlight()
                            model.invalidateSpotCaches()
                            model.requestRedraw()
                        }
                    }
                    if evaluatePSFEnabled {
                        spotActiveFilterToken("PSF Columns") {
                            evaluatePSFEnabled = false
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12).padding(.vertical, 4)
                .background(Darkroom.sidebar.opacity(0.26))
            }

            if let cmp = model.activeSpotiflowComparison() {
                let runADisplayName = model.activeSpotiflowRun.map { model.spotLayerDisplayName($0) } ?? cmp.runAName
                let runBDisplayName = model.compareSpotiflowRun.map { model.spotLayerDisplayName($0) } ?? cmp.runBName
                HStack(spacing: 8) {
                    Text(verbatim: "A↔B: \(runADisplayName) vs \(runBDisplayName)")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(WorkbenchPalette.amber)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(minWidth: 0, alignment: .leading)
                    Text(verbatim: String(format: "F1 %.2f · J %.2f · ✓%d  A+%d  B+%d",
                                          cmp.f1Score, cmp.jaccard, cmp.sharedCount, cmp.onlyInA.count, cmp.onlyInB.count))
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Darkroom.text)
                        .lineLimit(1)
                        .fixedSize()
                    Spacer(minLength: 4)
                    Button("Stop A↔B") {
                        model.toggleSpotiflowCompare(with: nil)
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .fixedSize()
                }
                .padding(.horizontal, 12).padding(.vertical, 5)
                .background(WorkbenchPalette.amber.opacity(0.10))
            }

            // Row 3: Calm ScientificSummaryBar
            if activeDS != nil {
                Divider().overlay(Darkroom.hairline)
                let summarySlug = FilenameSlugifier.slug(
                    from: activeRun.map { model.spotLayerDisplayName($0) } ?? "spots",
                    fallback: "spots"
                )
                ScientificSummaryBar(
                    summary: spotSummary,
                    config: Binding(
                        get: { model.sharedSummaryConfig },
                        set: { model.sharedSummaryConfig = $0 }
                    ),
                    availableGroupings: [.byChannel, .overall, .byCellMembership],
                    availableChannels: activeDS?.channels.map(\.label) ?? [],
                    effectiveGrouping: spotSummary.effectiveGrouping,
                    showCategoryToggles: false,
                    showSummaryTable: $showSummaryTable,
                    summarySortSpec: summarySortSpec,
                    hideDuplicateTSVCSV: showSummaryTable,
                    suggestedCSVFilename: "\(summarySlug)_summary.csv",
                    exportDirectoryURL: model.bundle?.sourceDirectory,
                    onFeedback: { model.flashStatus($0) }
                )
            }

            if let comp = compAnalysis, !showSummaryTable {
                Divider().overlay(Darkroom.hairline)
                let maskA = comp.primaryMaskName ?? "Mask A"
                let legendText = comp.secondaryMaskName.map { "A: \(maskA) · B: \($0)" } ?? "A: \(maskA)"
                let legendHelp = comp.secondaryMaskName.map { maskB in
                    "Compartments — Mask A: \(maskA) · Mask B: \(maskB). A−B means inside Mask A and outside Mask B; A∩B means inside both."
                } ?? "Compartments — Mask A: \(maskA)."
                HStack(spacing: 6) {
                    Image(systemName: "circle.lefthalf.filled.righthalf.striped.horizontal")
                        .font(.system(size: 10))
                        .foregroundStyle(Darkroom.tertiary)
                    Text(verbatim: legendText)
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(Darkroom.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 4)
                    if comp.secondaryMaskName != nil {
                        Text("A−B = in A, out B")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(Darkroom.tertiary)
                            .fixedSize()
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                .background(Darkroom.sidebar.opacity(0.32))
                .help(legendHelp)
            }

            if evaluatePSFEnabled && !showSummaryTable && totalFilteredCount > 500 {
                Divider().overlay(Darkroom.hairline)
                HStack(spacing: 5) {
                    Image(systemName: "waveform.path.ecg")
                        .font(.system(size: 10))
                        .foregroundStyle(Darkroom.tertiary)
                    Text(verbatim: "PSF fitted on top 500 of \(Fmt.grouped(totalFilteredCount))")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(Darkroom.tertiary)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                .background(Darkroom.sidebar.opacity(0.35))
            }

            Divider().overlay(Darkroom.hairline)

            if activeRun == nil {
                VStack(spacing: 8) {
                    Text("Select channels on the left and click Find Spots, or import a CSV.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Darkroom.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 28)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if (isComputingTable || !hasCompletedInitialTableLoad) && displayRows.isEmpty {
                VStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Updating spot table…")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Darkroom.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if totalFilteredCount == 0 && displayRows.isEmpty, let ds = activeDS {
                emptyFilteredDiagnosisView(ds: ds)
            } else if showSummaryTable {
                ScientificSummaryTableView(result: spotSummary, sortSpec: $summarySortSpec)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                let cols = spotTableColumns(hasMultiChannel: hasMultiChannel, hasCalibration: hasCalibration, compAnalysis: compAnalysis)
                let spotsByID = displaySpotsByID
                let activeRunID = activeRun?.id
                let selectedRowID: String? = {
                    guard let sid = model.selectedSpotID,
                          model.selectedSpotRunID == nil || model.selectedSpotRunID == activeRunID else { return nil }
                    return "\(sid)"
                }()
                let multiSelectedRowIDs = Set(selectedSpotIDs.map { "\($0)" })

                ScientificDataTable(
                    columns: cols,
                    rows: displayRows,
                    sortSpec: $tableSortSpec,
                    selectedRowID: selectedRowID,
                    selectedRowIDs: multiSelectedRowIDs,
                    onSelectRow: { row in
                        guard let spot = spotsByID[row.id] else { return }
                        let flags = NSEvent.modifierFlags.intersection([.command, .shift])
                        if flags.contains(.command) {
                            if selectedSpotIDs.contains(spot.id) {
                                selectedSpotIDs.remove(spot.id)
                            } else {
                                if selectedSpotIDs.isEmpty, let cur = model.selectedSpotID,
                                   model.selectedSpotRunID == nil || model.selectedSpotRunID == activeRunID {
                                    selectedSpotIDs.insert(cur)
                                }
                                selectedSpotIDs.insert(spot.id)
                            }
                            lastSelectedSpotID = spot.id
                        } else if flags.contains(.shift),
                                  let anchor = lastSelectedSpotID ?? model.selectedSpotID,
                                  let i0 = displayRows.firstIndex(where: { $0.id == "\(anchor)" }),
                                  let i1 = displayRows.firstIndex(where: { $0.id == row.id }) {
                            let lo = min(i0, i1)
                            let hi = max(i0, i1)
                            var rangeSet = Set<Int>()
                            for r in displayRows[lo...hi] {
                                if let sp = spotsByID[r.id] { rangeSet.insert(sp.id) }
                            }
                            selectedSpotIDs = rangeSet
                        } else {
                            selectedSpotIDs = [spot.id]
                            lastSelectedSpotID = spot.id
                        }
                        model.selectedSpotID = spot.id
                        model.selectedSpotRunID = activeRunID
                        if !viewingExcluded {
                            if case .spotNeighborhood(let prevID, _, _, let rad) = model.spotInvestigationScope, prevID != spot.id {
                                model.spotInvestigationScope = .spotNeighborhood(
                                    spotID: spot.id,
                                    centerX: spot.xPx,
                                    centerY: spot.yPx,
                                    radiusPx: rad
                                )
                            }
                            model.zoomToSpot(spot, runID: activeRunID)
                        }
                    },
                    onDoubleClickRow: { row in
                        guard !viewingExcluded, let spot = spotsByID[row.id] else { return }
                        model.selectedSpotID = spot.id
                        model.selectedSpotRunID = activeRunID
                        model.openSpotiflowInvestigator(
                            scope: .spotNeighborhood(spotID: spot.id, centerX: spot.xPx, centerY: spot.yPx, radiusPx: 64)
                        )
                    },
                    emptyTitle: viewingExcluded ? "No rejected spots" : "No spots to display",
                    maxRenderedRows: Self.maxDisplayedRows,
                    rowHeight: 25,
                    preSorted: true,
                    totalRowCount: totalFilteredCount
                ) { row in
                    if let spot = spotsByID[row.id], let activeRunID {
                        let batchIDs: Set<Int> = selectedSpotIDs.contains(spot.id) ? selectedSpotIDs : [spot.id]
                        if viewingExcluded {
                            Button("Restore Spot #\(spot.id)") {
                                selectedSpotIDs.remove(spot.id)
                                model.restoreSpots([spot.id], inRun: activeRunID)
                            }
                            if batchIDs.count > 1 {
                                Button("Restore Selected (\(batchIDs.count))") {
                                    selectedSpotIDs = []
                                    model.restoreSpots(batchIDs, inRun: activeRunID)
                                }
                            }
                            Divider()
                            Button("Restore All (\(excludedCount))") {
                                selectedSpotIDs = []
                                model.restoreAllExcludedSpots(inRun: activeRunID)
                            }
                        } else {
                            Button("Zoom to Spot #\(spot.id)") {
                                model.selectedSpotID = spot.id
                                model.selectedSpotRunID = activeRunID
                                model.zoomToSpot(spot, runID: activeRunID)
                            }
                            Button("Inspect PSF & Overlap…") {
                                model.selectedSpotID = spot.id
                                model.selectedSpotRunID = activeRunID
                                model.openSpotiflowInvestigator(
                                    scope: .spotNeighborhood(spotID: spot.id, centerX: spot.xPx, centerY: spot.yPx, radiusPx: 64)
                                )
                            }
                            if model.canOpenZOrtho {
                                Button("3D Z-View around Spot #\(spot.id)") {
                                    model.selectedSpotID = spot.id
                                    model.selectedSpotRunID = activeRunID
                                    model.openZOrthoForScope(
                                        .spotNeighborhood(spotID: spot.id, centerX: spot.xPx, centerY: spot.yPx, radiusPx: 72)
                                    )
                                }
                            }
                            Button("Create ROI Around Spot #\(spot.id)") {
                                model.createROIAroundSpot(spot)
                            }
                            Divider()
                            Button("Reject Spot #\(spot.id)") {
                                selectedSpotIDs.remove(spot.id)
                                model.rejectSpots([spot.id], inRun: activeRunID)
                            }
                            if batchIDs.count > 1 {
                                Button("Reject Selected (\(batchIDs.count))") {
                                    selectedSpotIDs = []
                                    model.rejectSpots(batchIDs, inRun: activeRunID)
                                }
                            }
                        }
                    }
                }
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

    @ViewBuilder
    private func emptyFilteredDiagnosisView(ds: SpotiflowDataset) -> some View {
        let syncDiag = syncedHiddenImageChannelDiagnosis(for: ds)
        let manualHiddenNames = ds.channels.filter { model.hiddenSpotChannels.contains($0.id) }.map(\.label)

        VStack(spacing: 10) {
            Image(systemName: "eye.slash")
                .font(.system(size: 22, weight: .light))
                .foregroundStyle(WorkbenchPalette.amber)

            if let syncDiag {
                Text(verbatim: "\(Fmt.grouped(syncDiag.hiddenSpotCount)) spots on \(syncDiag.channelLabels.joined(separator: ", ")) hidden because image channel(s) are off")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Darkroom.text)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                HStack(spacing: 8) {
                    Button("Show Channel(s)") {
                        model.unhideChannelsSilently(syncDiag.imageChannelIndices)
                        model.invalidateSpotCaches()
                        model.requestRedraw()
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: true))

                    Button("Unsync") {
                        model.toggleSpotSyncWithImageChannels()
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                }
            } else if model.spotColocOnlyOverlay {
                Text("Overlap Only filter active — no spots match the highlighted overlap set.")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Darkroom.text)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                Button("Clear Overlap Filter") {
                    model.clearSpotColocHighlight()
                    model.invalidateSpotCaches()
                    model.requestRedraw()
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: true))
            } else if !manualHiddenNames.isEmpty {
                Text(verbatim: "Spot channel hidden (\(manualHiddenNames.joined(separator: ", ")))")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Darkroom.text)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                Button("Show All Spot Channels") {
                    model.showAllSpotChannels()
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: true))
            } else {
                let activeReasons: [String] = {
                    var parts: [String] = []
                    if !spotFilterText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        parts.append("search “\(spotFilterText.trimmingCharacters(in: .whitespacesAndNewlines))”")
                    }
                    if let compRule = model.activeCompartmentFilter, compRule != .all {
                        parts.append("\(compRule.shortLabel) compartment")
                    }
                    if !model.spotCompartmentHighlightIDs.isEmpty || compartmentHighlightEnabled {
                        parts.append("compartment highlight")
                    }
                    if quickChip != .all {
                        parts.append("\(quickChip.rawValue) chip")
                    } else if model.spotCellFilter != .all {
                        parts.append("\(model.spotCellFilter.rawValue) cell filter")
                    }
                    if model.spotProbThreshold > 0.001 || model.hasCustomPerChannelSpotThresholds {
                        let isNativeScore = isActiveSpotRunNativeScore
                        parts.append(model.hasCustomPerChannelSpotThresholds
                            ? (isNativeScore ? "per-channel SNR score threshold" : "per-channel prob threshold")
                            : String(format: isNativeScore ? "SNR score ≥ %.2f" : "prob ≥ %.2f", model.spotProbThreshold))
                    }
                    return parts
                }()
                let reasonText = activeReasons.isEmpty
                    ? "0 spots in this layer."
                    : "0 of \(Fmt.grouped(ds.totalCount)) spots match \(activeReasons.joined(separator: " · "))."
                Text(verbatim: reasonText)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Darkroom.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 28)

                if !activeReasons.isEmpty {
                    Button("Reset All Filters") {
                        resetAllSpotFilters(for: ds, resetPSFColumns: false)
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: true))
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var probSliderControl: some View {
        let hasOverrides = !model.spotChannelThresholds.isEmpty
        let isNativeScore = isActiveSpotRunNativeScore
        return HStack(spacing: 5) {
            Text(verbatim: hasOverrides
                 ? (isNativeScore ? "score*" : "prob*")
                 : String(format: isNativeScore ? "SNR score ≥ %.2f" : "prob ≥ %.2f", model.spotProbThreshold))
                .font(.system(size: 10, weight: hasOverrides ? .bold : .semibold, design: .monospaced))
                .foregroundStyle(hasOverrides ? Darkroom.amber : Darkroom.secondary)
                .monospacedDigit()
                .fixedSize()
                .help(hasOverrides
                      ? (isNativeScore
                         ? "Per-channel SNR-derived score overrides are active — drag slider to apply a uniform threshold"
                         : "Per-channel probability overrides are active — drag slider to apply a uniform threshold or clear the Per-ch prob token")
                      : (isNativeScore
                         ? "Global SNR-derived detection score threshold (0–1 sigmoid)"
                         : "Global spot probability threshold"))
            Slider(
                value: Binding(
                    get: { model.spotProbThreshold },
                    set: { model.setSpotProbThreshold($0) }
                ),
                in: 0.0...0.99
            )
            .controlSize(.mini)
            .frame(minWidth: 96, idealWidth: 98, maxWidth: 104)
        }
        .fixedSize()
    }

    private var activeMaskCaptionForInCells: String {
        if let name = model.activeMaskLayer?.name.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            return "Mask: \(name)"
        }
        if model.bundle?.hasMaskOverlay == true {
            return "Mask: Active mask"
        }
        return "No mask"
    }

    private func quickChipsControl(hasMultiChannel: Bool) -> some View {
        let activeDS = model.activeSpotiflowRun?.dataset
        let hasCellMembership = (model.bundle?.hasMaskOverlay == true)
            || (activeDS?.channels.contains(where: { $0.spotsInCells > 0 }) == true)
        var disabledChips = Set<SpotQuickFilterChip>()
        if !hasCellMembership {
            disabledChips.insert(.inCells)
            disabledChips.insert(.outside)
        }
        if !hasMultiChannel {
            disabledChips.insert(.multiColor)
        }
        let maskCaption = activeMaskCaptionForInCells
        return VStack(alignment: .leading, spacing: 2) {
            DarkroomSegmentedSwitch(
                options: SpotQuickFilterChip.allCases.map { (value: $0, title: $0.rawValue) },
                selection: quickChip,
                compact: true,
                disabledValues: disabledChips
            ) { chip in
                quickChip = chip
                switch chip {
                case .inCells:
                    model.spotCellFilter = .inCell
                case .outside:
                    model.spotCellFilter = .outsideCell
                case .all, .confident, .multiColor:
                    if model.spotCellFilter != .all {
                        model.spotCellFilter = .all
                    }
                }
                model.invalidateSpotCaches()
            }
            .fixedSize()

            Text(verbatim: maskCaption)
                .font(.system(size: 10))
                .foregroundStyle(Darkroom.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: 260, alignment: .leading)
                .padding(.leading, 4)
                .help("Active segmentation mask used for In Cells / Outside filtering: \(maskCaption)")
        }
    }

    private var searchFilterField: some View {
        HStack(spacing: 5) {
            Image(systemName: "magnifyingglass").font(.system(size: 10)).foregroundStyle(Darkroom.tertiary)
            TextField("#ID, cell:50, 637, ROI, 3-color…", text: $spotFilterText)
                .textFieldStyle(.plain)
                .font(.system(size: 11))
                .foregroundStyle(Darkroom.text)
                .focused($isSpotSearchFocused)
                .onSubmit {
                    isSpotSearchFocused = false
                    NSApp.keyWindow?.makeFirstResponder(nil)
                }
                .onExitCommand {
                    isSpotSearchFocused = false
                    NSApp.keyWindow?.makeFirstResponder(nil)
                }
            if !spotFilterText.isEmpty {
                Button { spotFilterText = "" } label: {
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
    }

    private func fijiRSFishSettingsPopover(scopeNeedsROI: Bool) -> some View {
        let channels = model.bundle?.channels ?? []
        let selectedIndices = Set(model.resolvedSpotDetectionChannelIndices())
        let targetCh = resolvedFijiRSFishTargetChannel()
        let previewParams = targetCh.map { buildFijiRSFishPreviewParams(for: $0) }
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Fiji RS-FISH Settings")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Darkroom.text)
                Spacer()
                if selectedIndices.count > 1 {
                    Text(verbatim: "\(selectedIndices.count) channels")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(WorkbenchPalette.emerald)
                } else if let ch = targetCh {
                    Text(verbatim: shortChannelTag(for: ch))
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(ch.display.tint.color)
                }
            }
            Rectangle().fill(Darkroom.hairline).frame(height: 1)

            if !channels.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Text("Channels")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Darkroom.secondary)
                        Spacer()
                        Button("All Visible Non-Nuclear") {
                            selectVisibleNonNuclearSpotChannels()
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
                        .help("Select all visible fluorescence channels excluding DAPI/Hoechst/nuclear channels")
                    }
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 84), spacing: 4)], alignment: .leading, spacing: 4) {
                        ForEach(channels) { ch in
                            let isOn = selectedIndices.contains(ch.index)
                            DarkroomTogglePill(
                                shortChannelTag(for: ch),
                                isOn: isOn,
                                activeTint: ch.display.tint.color,
                                helpText: "Include \(ch.label) in Fiji RS-FISH queue"
                            ) {
                                model.toggleSpotDetectionChannel(ch.index)
                            }
                        }
                    }
                }
                Rectangle().fill(Darkroom.hairline).frame(height: 1)
            }

            DarkroomSegmentedSwitch(
                options: [(value: false, title: "Auto (Calibrated)"), (value: true, title: "Interactive Sliders")],
                selection: $rsInteractiveMode,
                compact: true,
                fill: true
            )

            if rsInteractiveMode {
                Text("Opens Fiji's live RS-FISH DoG & RANSAC preview with exact 16-bit image min/max. Click OK in Fiji to auto-import detections.")
                    .font(.system(size: 10))
                    .foregroundStyle(Darkroom.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        DarkroomSwitchToggle("DoG thr", isOn: $rsCustomThresholdEnabled, compact: true, fill: true)
                            .frame(width: 102, alignment: .leading)
                        if rsCustomThresholdEnabled {
                            SpotLocaleSafeDoubleField(
                                placeholder: "0.007",
                                value: $rsCustomThreshold,
                                range: 0.0001...0.95,
                                fractionDigits: 4,
                                fontSize: 10.5,
                                width: 82
                            )
                        } else if let p = previewParams {
                            Text(verbatim: String(format: "%.4f (auto)", p.dogThreshold))
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(WorkbenchPalette.emerald)
                        }
                        Spacer(minLength: 0)
                    }

                    HStack(spacing: 6) {
                        DarkroomSwitchToggle("Spot min", isOn: $rsCustomSpotMinEnabled, compact: true, fill: true)
                            .frame(width: 102, alignment: .leading)
                        if rsCustomSpotMinEnabled {
                            SpotLocaleSafeDoubleField(
                                placeholder: "0",
                                value: $rsCustomSpotMin,
                                range: 0.0...Double.greatestFiniteMagnitude,
                                fractionDigits: 0,
                                fontSize: 10.5,
                                width: 82
                            )
                        } else if let p = previewParams {
                            Text(verbatim: String(format: "%.0f ADU (auto)", p.spotIntensityThreshold))
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(WorkbenchPalette.emerald)
                        }
                        Spacer(minLength: 0)
                    }

                    HStack(spacing: 8) {
                        HStack(spacing: 3) {
                            Text("Support").font(.system(size: 10)).foregroundStyle(Darkroom.tertiary)
                            SpotLocaleSafeIntField(
                                placeholder: "3",
                                value: $rsSupportRadius,
                                range: 1...10,
                                fontSize: 10.5,
                                width: 40
                            )
                        }
                        HStack(spacing: 3) {
                            Text("MaxErr").font(.system(size: 10)).foregroundStyle(Darkroom.tertiary)
                            SpotLocaleSafeDoubleField(
                                placeholder: "1.5",
                                value: $rsMaxError,
                                range: 0.1...10.0,
                                fractionDigits: 2,
                                fontSize: 10.5,
                                width: 48
                            )
                        }
                        HStack(spacing: 3) {
                            Text("Inlier").font(.system(size: 10)).foregroundStyle(Darkroom.tertiary)
                            SpotLocaleSafeDoubleField(
                                placeholder: "0.10",
                                value: $rsMinInlierRatio,
                                range: 0.01...0.99,
                                fractionDigits: 2,
                                fontSize: 10.5,
                                width: 48
                            )
                        }
                    }

                    HStack(spacing: 6) {
                        Text("Background").font(.system(size: 10.5)).foregroundStyle(Darkroom.tertiary).frame(width: 72, alignment: .leading)
                        DarkroomPopUp(
                            options: FijiRSFishParams.BackgroundMethod.allCases.map { (value: $0, title: $0.shortLabel) },
                            selection: $rsBackgroundMethod,
                            compact: true,
                            fill: true
                        )
                    }
                }
            }

            HStack(spacing: 6) {
                Text("Intensity").font(.system(size: 10.5)).foregroundStyle(Darkroom.tertiary).frame(width: 72, alignment: .leading)
                DarkroomPopUp(
                    options: FijiRSFishParams.IntensityMethod.allCases.map { (value: $0, title: $0.shortLabel) },
                    selection: $rsIntensityMethod,
                    compact: true,
                    fill: true
                )
            }

            Rectangle().fill(Darkroom.hairline).frame(height: 1)

            HStack(spacing: 6) {
                Button("Reset Auto") {
                    rsInteractiveMode = false
                    rsCustomThresholdEnabled = false
                    rsCustomSpotMinEnabled = false
                    rsSupportRadius = 3
                    rsMaxError = 1.5
                    rsMinInlierRatio = 0.10
                    rsBackgroundMethod = .none
                    rsIntensityMethod = .linear
                    refreshRSFishBaselineAsync(applyToCustomFields: true)
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                Spacer()
                Button(selectedIndices.count > 1 ? "Run RS-FISH (\(selectedIndices.count) ch)" : "Run RS-FISH") {
                    NSApp.keyWindow?.makeFirstResponder(nil)
                    let targetList = selectedIndices.sorted()
                    Task { @MainActor in
                        showRSFishSettings = false
                        launchFijiRSFish(channelIndicesOverride: targetList)
                    }
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: true))
                .disabled(model.bundle == nil || model.bundle?.isLabelMask == true || scopeNeedsROI || selectedIndices.isEmpty || model.isFijiRSFISHBatchRunning)
            }
        }
        .padding(11)
        .frame(width: 316)
        .background(Darkroom.card)
    }
}

/// Locale-safe floating-point numeric field backed by `LocaleSafeNumberParser.parseDouble`
/// so both dot (`"0.40"`, `"1.5"`) and German/European comma decimals (`"0,40"`, `"1,5"`) parse identically.
private struct SpotLocaleSafeDoubleField: View {
    let placeholder: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let fractionDigits: Int
    let fontSize: CGFloat
    let width: CGFloat

    @ViewState private var draftText: String = ""
    @ViewState private var snapshotValue: Double = 0
    @ViewState private var isCancelling = false
    @FocusState private var isFocused: Bool

    private func formatValue(_ v: Double) -> String {
        String(format: "%.\(fractionDigits)f", v)
    }

    var body: some View {
        TextField(placeholder, text: Binding(
            get: { draftText },
            set: { newText in
                guard !isCancelling else { return }
                draftText = newText
                if let parsed = LocaleSafeNumberParser.parseDouble(newText), parsed.isFinite {
                    value = min(max(parsed, range.lowerBound), range.upperBound)
                }
            }
        ))
        .font(.system(size: fontSize, design: .monospaced))
        .monospacedDigit()
        .darkroomField(height: 24)
        .frame(width: width)
        .focused($isFocused)
        .onAppear {
            snapshotValue = value
            draftText = formatValue(value)
        }
        .onChange(of: value) { _, newVal in
            if !isFocused {
                snapshotValue = newVal
                draftText = formatValue(newVal)
            }
        }
        .onChange(of: isFocused) { _, focused in
            if focused {
                isCancelling = false
                snapshotValue = value
                draftText = formatValue(value)
            } else if isCancelling {
                draftText = formatValue(snapshotValue)
            } else {
                commitDraft()
            }
        }
        .onSubmit {
            commitDraft()
            isFocused = false
            NSApp.keyWindow?.makeFirstResponder(nil)
        }
        .onExitCommand {
            isCancelling = true
            let saved = snapshotValue
            value = saved
            draftText = formatValue(saved)
            isFocused = false
            NSApp.keyWindow?.makeFirstResponder(nil)
            Task { @MainActor in
                value = saved
                draftText = formatValue(saved)
                isCancelling = false
            }
        }
    }

    private func commitDraft() {
        guard let parsed = LocaleSafeNumberParser.parseDouble(draftText), parsed.isFinite else {
            value = snapshotValue
            draftText = formatValue(snapshotValue)
            return
        }
        let clamped = min(max(parsed, range.lowerBound), range.upperBound)
        value = clamped
        snapshotValue = clamped
        draftText = formatValue(clamped)
    }
}

/// Locale-safe integer numeric field backed by `LocaleSafeNumberParser.parseDouble`.
private struct SpotLocaleSafeIntField: View {
    let placeholder: String
    @Binding var value: Int
    let range: ClosedRange<Int>
    let fontSize: CGFloat
    let width: CGFloat

    @ViewState private var draftText: String = ""
    @ViewState private var snapshotValue: Int = 0
    @ViewState private var isCancelling = false
    @FocusState private var isFocused: Bool

    var body: some View {
        TextField(placeholder, text: Binding(
            get: { draftText },
            set: { newText in
                guard !isCancelling else { return }
                draftText = newText
                if let parsed = LocaleSafeNumberParser.parseDouble(newText), parsed.isFinite {
                    let rounded = Int(parsed.rounded())
                    value = min(max(rounded, range.lowerBound), range.upperBound)
                }
            }
        ))
        .font(.system(size: fontSize, design: .monospaced))
        .monospacedDigit()
        .darkroomField(height: 24)
        .frame(width: width)
        .focused($isFocused)
        .onAppear {
            snapshotValue = value
            draftText = "\(value)"
        }
        .onChange(of: value) { _, newVal in
            if !isFocused {
                snapshotValue = newVal
                draftText = "\(newVal)"
            }
        }
        .onChange(of: isFocused) { _, focused in
            if focused {
                isCancelling = false
                snapshotValue = value
                draftText = "\(value)"
            } else if isCancelling {
                draftText = "\(snapshotValue)"
            } else {
                commitDraft()
            }
        }
        .onSubmit {
            commitDraft()
            isFocused = false
            NSApp.keyWindow?.makeFirstResponder(nil)
        }
        .onExitCommand {
            isCancelling = true
            let saved = snapshotValue
            value = saved
            draftText = "\(saved)"
            isFocused = false
            NSApp.keyWindow?.makeFirstResponder(nil)
            Task { @MainActor in
                value = saved
                draftText = "\(saved)"
                isCancelling = false
            }
        }
    }

    private func commitDraft() {
        guard let parsed = LocaleSafeNumberParser.parseDouble(draftText), parsed.isFinite else {
            value = snapshotValue
            draftText = "\(snapshotValue)"
            return
        }
        let clamped = min(max(Int(parsed.rounded()), range.lowerBound), range.upperBound)
        value = clamped
        snapshotValue = clamped
        draftText = "\(clamped)"
    }
}
