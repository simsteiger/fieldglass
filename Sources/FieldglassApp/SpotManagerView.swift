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

private struct SyncedHiddenChannelDiagnosis {
    let hiddenSpotCount: Int
    let channelLabels: [String]
    let imageChannelIndices: [Int]
}

struct SpotManagerView: View {
    let model: AppModel
    @ViewState private var editingRunID: String?
    @ViewState private var renameDraft = ""
    @FocusState private var renameFieldFocused: Bool
    @ViewState private var colorPickerRunID: String?
    @ViewState private var showExportPopover = false
    @ViewState private var spotFilterText = ""
    @ViewState private var quickChip: SpotQuickFilterChip = .all
    @ViewState private var tableSortSpec: ScientificSortSpec? = ScientificSortSpec(columnID: "prob", direction: .descending)
    @ViewState private var spotRunScope: ROIRunScope = .fullImage
    @ViewState private var instantSigma: Double = 1.5
    @ViewState private var instantSNR: Double = 5.0
    @ViewState private var detectFeedback: String?
    @ViewState private var rsInstalled: Bool = FijiRSFishLauncher.isRSFishInstalled()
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
            ? "\(model.displayRevision):\(model.bundle?.channels.map { $0.display.isVisible ? "1" : "0" }.joined() ?? "")"
            : "indep"
        let selKey = "\(model.selectedSpotID ?? -1)|\(model.selectedSpotRunID ?? "")"
        return "\(model.textureGeneration)|\(runID)|\(total)|\(model.allSpotiflowRuns.count)|\(String(format: "%.3f", model.spotProbThreshold))|\(perChKey)|\(hiddenKey)|\(model.spotSyncWithImageChannels)|\(visMask)|\(model.spotCellFilter.rawValue)|\(quickChip.rawValue)|\(spotFilterText)|\(sortKey)|\(String(format: "%.2f", model.spotOverlapRadiusPx))|\(compKey)|\(compFilterKey)|\(sumKey)|\(colocKey)|\(evaluatePSFEnabled)|\(evaluatedPSFBySpotID.count)|\(psfEvalToken)|\(selKey)"
    }

    var body: some View {
        attachSecondaryObservers(attachPrimaryObservers(rootContent))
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
                        .frame(width: 318)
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
            rsInstalled = FijiRSFishLauncher.isRSFishInstalled()
            model.ensureSpotDetectionChannelsInitialized()
            syncQuickChipFromCellFilter()
            scheduleTablePipeline(immediate: true, forceOverlap: true)
        }
        .onDisappear {
            tableComputeTask?.cancel()
            tableComputeTask = nil
        }
    }

    private func attachPrimaryObservers<V: View>(_ content: V) -> some View {
        content
            .onChange(of: model.textureGeneration) { _, _ in
                model.ensureSpotDetectionChannelsInitialized()
                if evaluatePSFEnabled { refreshEvaluatedPSFIfNeeded(force: true) }
            }
            .onChange(of: model.imagePixelGeneration) { _, _ in
                if evaluatePSFEnabled { refreshEvaluatedPSFIfNeeded(force: true) }
            }
            .onChange(of: model.showRaw) { _, _ in
                if evaluatePSFEnabled { refreshEvaluatedPSFIfNeeded(force: true) }
            }
            .onChange(of: model.allSpotiflowRuns.count) { oldCount, newCount in
                if newCount > oldCount && rsStatus != nil {
                    rsStatus = nil
                }
            }
            .onChange(of: model.spotCellFilter) { _, _ in
                syncQuickChipFromCellFilter()
            }
    }

    private func attachSecondaryObservers<V: View>(_ content: V) -> some View {
        content
            .onChange(of: tablePipelineTrigger) { _, _ in
                let shouldDebounce = !spotFilterText.isEmpty || model.spotProbThreshold > 0
                scheduleTablePipeline(immediate: !shouldDebounce, forceOverlap: false)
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
        if selectedChIndices.count == 1, let ch = resolvedFijiRSFishTargetChannel() {
            return "Fiji RS-FISH (\(shortChannelTag(for: ch)))"
        }
        if selectedChIndices.count > 1 {
            return "Fiji RS-FISH (\(selectedChIndices.count) ch)"
        }
        return "Fiji RS-FISH"
    }

    private func buildFijiRSFishParams(for plane: TIFFPlane, interactiveOverride: Bool? = nil) -> FijiRSFishParams {
        var params = FijiRSFishParams.calibrated(
            for: plane,
            sigma: min(max(instantSigma, 0.8), 5.0),
            snr: min(max(instantSNR, 1.5), 20.0),
            interactive: interactiveOverride ?? rsInteractiveMode,
            backgroundMethod: rsBackgroundMethod,
            intensityMethod: rsIntensityMethod
        )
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

    private func launchFijiRSFish(interactiveOverride: Bool? = nil) {
        guard let b = model.bundle,
              let targetCh = resolvedFijiRSFishTargetChannel(),
              let firstURL = b.sourceURLs.first ?? b.channels.first?.plane.url else { return }

        let resolvedScope = model.resolveROIsForScope(spotRunScope)
        let scopeROIs = resolvedScope.rois
        if spotRunScope != .fullImage && scopeROIs.isEmpty {
            let msg = "Draw a crop box (X) or select an ROI first, or switch scope to Full Image."
            rsError = msg
            model.flashStatus(msg)
            return
        }

        rsError = nil
        detectFeedback = nil
        rsInstalled = FijiRSFishLauncher.isRSFishInstalled()

        let stem = DIPSInspector.tiffStem(of: firstURL)
        let shortCh = shortChannelTag(for: targetCh)
        let channelToken = targetCh.wavelengthNm.map { "\($0)nm" } ?? "c\(targetCh.index + 1)"
        let safeCh = targetCh.label.replacingOccurrences(of: "[^A-Za-z0-9._-]", with: "_", options: .regularExpression)
        let activePlane = displayedPlane(for: targetCh)

        let handoffDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/Fieldglass/FijiHandoff", isDirectory: true)
        try? FileManager.default.createDirectory(at: handoffDir, withIntermediateDirectories: true)

        var singleBundle = b
        let singleChannel = LoadedChannel(
            id: targetCh.id,
            index: 0,
            label: targetCh.label,
            wavelengthNm: targetCh.wavelengthNm,
            plane: activePlane,
            stats: targetCh.stats,
            rawSiblingURL: nil,
            rawPlane: nil,
            display: ChannelDisplaySettings(
                blackPoint: targetCh.display.blackPoint,
                whitePoint: targetCh.display.whitePoint,
                gamma: targetCh.display.gamma,
                tint: targetCh.display.tint,
                lut: targetCh.display.lut,
                isVisible: true,
                customLUTName: targetCh.display.customLUTName,
                customLUTPath: targetCh.display.customLUTPath
            )
        )
        singleBundle.channels = [singleChannel]

        let launchURL: URL
        let cropOffset: CGPoint
        let calibrationPlane: TIFFPlane
        let preferredName: String
        let outCSV: URL

        if spotRunScope != .fullImage, !scopeROIs.isEmpty {
            var unionRect = scopeROIs[0].bounds
            for roi in scopeROIs.dropFirst() {
                unionRect = unionRect.union(roi.bounds)
            }
            let x0 = max(0, min(b.width - 1, Int(floor(unionRect.minX))))
            let y0 = max(0, min(b.height - 1, Int(floor(unionRect.minY))))
            let x1 = max(x0 + 1, min(b.width, Int(ceil(unionRect.maxX))))
            let y1 = max(y0 + 1, min(b.height, Int(ceil(unionRect.maxY))))
            let cropRect = ExportCropRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
                .clamped(toWidth: b.width, height: b.height)

            let croppedBundle = HeadlessExporter.cropBundle(singleBundle, to: cropRect, recomputeStats: true)
            let stagedURL = handoffDir.appendingPathComponent("\(stem)_\(safeCh)_x\(cropRect.x)_y\(cropRect.y)_\(cropRect.width)x\(cropRect.height)_rsfish_input.tif")
            do {
                try HeadlessExporter.writeRaw16BitTIFF(
                    bundle: croppedBundle,
                    to: stagedURL,
                    showRaw: false,
                    preserveAllChannels: true
                )
            } catch {
                let msg = "Could not stage cropped TIFF for Fiji RS-FISH: \(error.localizedDescription)"
                rsError = msg
                model.errorMessage = msg
                return
            }
            launchURL = stagedURL
            cropOffset = CGPoint(x: cropRect.x, y: cropRect.y)
            calibrationPlane = croppedBundle.channels.first?.plane ?? activePlane
            preferredName = "RS-FISH · \(shortCh) · \(resolvedScope.label)"
            outCSV = b.sourceDirectory.appendingPathComponent("\(stem)_\(channelToken)_roi_rsfish_spots.csv")
        } else {
            let targetFilePath = activePlane.url.standardizedFileURL.path
            let sharesFileWithOtherChannels = b.channels.filter { $0.plane.url.standardizedFileURL.path == targetFilePath }.count > 1
            let ext = activePlane.url.pathExtension.lowercased()
            let needsStaging = sharesFileWithOtherChannels
                || model.showRaw
                || model.isMIP
                || (b.stackDimensions?.hasZ == true)
                || (ext != "tif" && ext != "tiff")
                || !FileManager.default.fileExists(atPath: targetFilePath)

            if needsStaging {
                let rawTag = model.showRaw ? "_raw" : ""
                let stagedURL = handoffDir.appendingPathComponent("\(stem)_\(safeCh)\(rawTag)_rsfish_input.tif")
                do {
                    try HeadlessExporter.writeRaw16BitTIFF(
                        bundle: singleBundle,
                        to: stagedURL,
                        showRaw: false,
                        preserveAllChannels: true
                    )
                    launchURL = stagedURL
                } catch {
                    let msg = "Could not stage single-channel TIFF for Fiji RS-FISH: \(error.localizedDescription)"
                    rsError = msg
                    model.errorMessage = msg
                    return
                }
            } else {
                launchURL = activePlane.url
            }
            cropOffset = .zero
            calibrationPlane = activePlane
            preferredName = "RS-FISH · \(shortCh)"
            outCSV = b.sourceDirectory.appendingPathComponent("\(stem)_\(channelToken)_rsfish_spots.csv")
        }

        let params = buildFijiRSFishParams(for: calibrationPlane, interactiveOverride: interactiveOverride)
        FijiRSFishLauncher.launch(
            imageURL: launchURL,
            outputCSVURL: outCSV,
            params: params
        ) { msg, isErr in
            if isErr {
                rsError = msg
                rsStatus = nil
                model.errorMessage = msg
            } else {
                rsStatus = params.interactive
                    ? "Interactive in Fiji — click OK to import…"
                    : "Watching \(outCSV.lastPathComponent)…"
                model.watchFijiRSFishOutputCSV(
                    outCSV,
                    cropOffset: cropOffset,
                    scopeROIs: spotRunScope == .fullImage ? [] : scopeROIs,
                    preferredName: preferredName,
                    onStateChange: { status in
                        rsStatus = status
                    }
                )
                model.flashStatus(msg)
            }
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

    nonisolated private static func compartmentDisplayBadge(_ compartment: String) -> (text: String, color: Color) {
        switch compartment {
        case "Overlap (A∩B)":
            return ("A∩B", WorkbenchPalette.gold)
        case "Cytoplasm (A−B)":
            return ("A−B", Color(red: 0.14, green: 0.92, blue: 1.0))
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
        return "\(baseKey)|\(ds.channels.count)|r=\(String(format: "%.2f", radiusPx))"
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
            return
        }

        let ds = activeRun.dataset
        let activeRunID = activeRun.id
        let allSpots = ds.spots
        let hiddenLabels = model.effectiveHiddenSpotChannelLabels(for: ds, ignoringImageSync: false)
        let isCompartmentHighlight = model.spotColocOnlyOverlay && (model.spotColocPairLabels?.0.hasPrefix("Comp:") == true)
        let colocOnly = model.spotColocOnlyOverlay && !isCompartmentHighlight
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
        let areaPx2: Double? = b.map { Double($0.width * $0.height) }
        let chOrder = b?.channels.map(\.label) ?? ds.channels.map(\.label)
        let umX = b?.physicalSizeXUm
        let umY = b?.physicalSizeYUm
        let areaUm2: Double? = {
            guard let b, let ux = b.physicalSizeXUm, ux > 0 else { return nil }
            let uy = (b.physicalSizeYUm ?? ux) > 0 ? (b.physicalSizeYUm ?? ux) : ux
            return Double(b.width) * ux * Double(b.height) * uy
        }()
        let hasCalibration = (umX ?? 0) > 0
        let hasMask = (b?.hasMaskOverlay == true) || !model.maskLayers.isEmpty
        let summaryConfig = model.sharedSummaryConfig
        let evalPSF = evaluatePSFEnabled
        let fitsSnapshot = evaluatedPSFBySpotID
        let selectedSpotID: Int? = (model.selectedSpotRunID == nil || model.selectedSpotRunID == activeRunID)
            ? model.selectedSpotID
            : nil

        // Precompute immutable Sendable channel color map on MainActor (O(channels))
        let channelColors: [String: Color] = Dictionary(
            ds.channels.map { ($0.label, model.spotChannelColor(wavelengthNm: $0.wavelengthNm, label: $0.label)) },
            uniquingKeysWith: { first, _ in first }
        )
        let defaultSpotColor = WorkbenchPalette.emerald

        let compAnalysis = model.cachedCompartmentAnalysis
        let activeCompRule = model.activeCompartmentFilter
        let hasCompartmentCol = (compAnalysis != nil)

        tableComputeToken &+= 1
        let token = tableComputeToken
        isComputingTable = true

        tableComputeTask = Task {
            if !immediate {
                try? await Task.sleep(for: .milliseconds(65))
            }
            guard !Task.isCancelled else { return }

            let output = await Task.detached(priority: .userInitiated) { () -> SpotTablePipelineOutput in
                // 1. Base channel/prob/cell/coloc filter
                var baseSpots: [SpotiflowSpot] = []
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

                // 2. Multi-color overlap analysis (cached when base filter + radius unchanged!)
                let resolvedOverlap: SpotOverlapAnalysisResult? = {
                    if let reusableOverlap { return reusableOverlap }
                    guard hasMultiChannel else { return nil }
                    return SpotOverlapClusterEngine.analyze(
                        spots: baseSpots,
                        maxDistancePx: overlapRadiusPx,
                        physicalSizeXUm: umX,
                        scopeAreaPx2: areaPx2,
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
                chipFiltered.reserveCapacity(baseSpots.count)
                var compMatchedIDs = Set<Int>()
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

                // 5. Text search filter
                let rawQ = rawFilterText.trimmingCharacters(in: .whitespacesAndNewlines)
                let filtered: [SpotiflowSpot]
                if rawQ.isEmpty {
                    filtered = chipFiltered
                } else {
                    let q = rawQ.lowercased()
                    if q.hasPrefix("cell:") {
                        let target = String(q.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                        filtered = target.isEmpty ? chipFiltered : chipFiltered.filter { sp in
                            guard let cid = sp.cellID else { return false }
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
                            if let cid = sp.cellID,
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
                            return a.probability != b.probability ? (asc ? a.probability < b.probability : a.probability > b.probability) : (a.id < b.id)
                        case "peak":
                            return cmpOpt(a.peakIntensity.map(Double.init), b.peakIntensity.map(Double.init)) { a.probability > b.probability }
                        case "cell":
                            return cmpOpt(a.cellID.map(Double.init), b.cellID.map(Double.init)) { a.probability > b.probability }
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
                    let isSel = (selectedSpotID == spot.id)
                    let chCol = channelColors[spot.channelLabel] ?? defaultSpotColor
                    let probCol: Color = spot.probability >= 0.85
                        ? WorkbenchPalette.emerald
                        : (spot.probability >= 0.60 ? WorkbenchPalette.amber : WorkbenchPalette.red)

                    let cellContent: ScientificCellContent = {
                        if let cid = spot.cellID {
                            return ScientificCellContent(
                                "#\(cid)",
                                badge: ScientificCellBadge("In", color: WorkbenchPalette.emerald),
                                textColor: WorkbenchPalette.gold,
                                isMonospaced: true,
                                sortNumber: Double(cid)
                            )
                        }
                        if hasMask {
                            return ScientificCellContent(
                                "—",
                                badge: ScientificCellBadge("Out", color: Darkroom.tertiary),
                                textColor: Darkroom.tertiary,
                                isMonospaced: true,
                                sortNumber: nil
                            )
                        }
                        return ScientificCellContent("—", textColor: Darkroom.tertiary, isMonospaced: true)
                    }()

                    var cells: [String: ScientificCellContent] = [
                        "id": ScientificCellContent(
                            "#\(spot.id)",
                            textColor: isSel ? WorkbenchPalette.gold : Darkroom.text,
                            isMonospaced: true,
                            isBold: isSel,
                            sortNumber: Double(spot.id)
                        ),
                        "channel": ScientificCellContent(
                            spot.channelLabel,
                            dotColor: chCol,
                            textColor: Darkroom.text,
                            isMonospaced: true,
                            sortText: spot.channelLabel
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
                        if let rec = compBySpotID[spot.id] {
                            let badge = Self.compartmentDisplayBadge(rec.compartment)
                            cells["compartment"] = ScientificCellContent(
                                "",
                                badge: ScientificCellBadge(badge.text, color: badge.color),
                                isMonospaced: true,
                                sortText: rec.compartment,
                                help: rec.compartment
                            )
                        } else {
                            cells["compartment"] = ScientificCellContent(
                                "—",
                                textColor: Darkroom.tertiary,
                                isMonospaced: true,
                                sortText: "Outside"
                            )
                        }
                    }

                    if hasMultiChannel {
                        if let cluster = clustersBySpot[spot.id] {
                            let badgeCol: Color = cluster.colorCount >= 3 ? WorkbenchPalette.gold : WorkbenchPalette.emerald
                            let compactCombo = cluster.shortSignature.replacingOccurrences(of: " + ", with: "+")
                            cells["overlap"] = ScientificCellContent(
                                compactCombo,
                                badge: ScientificCellBadge("\(cluster.colorCount)-color", color: badgeCol),
                                textColor: Darkroom.text,
                                isMonospaced: true,
                                sortNumber: Double(cluster.colorCount),
                                sortText: cluster.shortSignature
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
                        } else {
                            cells["fwhm"] = .dash
                            cells["snr"] = .dash
                            cells["flux"] = .dash
                            cells["ellip"] = .dash
                            cells["r2"] = .dash
                        }
                    }

                    rows.append(ScientificTableRow(id: rowID, cells: cells))
                }

                // 8. Prioritize top-500 spots by probability/peak for PSF cache fingerprint
                let prioritized = Self.prioritizeTopPSFCandidates(from: sorted, limit: 500)

                // 9. Off-main-thread SummaryTableEngine summarization
                let psfs: [SpotPSFResult]? = evalPSF && !fitsSnapshot.isEmpty
                    ? Array(fitsSnapshot.values)
                    : nil
                let summary = SummaryTableEngine.summarizeSpots(
                    sorted,
                    physicalSizeXUm: umX,
                    physicalSizeYUm: umY,
                    areaUm2: areaUm2,
                    psfResults: psfs,
                    config: summaryConfig
                )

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

                // If compartment canvas highlight is active, keep highlighted IDs synced with active compartment filter
                if isCompartmentHighlight, let rule = model.activeCompartmentFilter, rule != .all {
                    let ids = Set(output.sortedSpots.map(\.id))
                    if model.spotColocHighlightIDs != ids {
                        model.spotColocHighlightIDs = ids
                        model.spotColocPairLabels = ("Comp:\(rule.shortLabel)", "\(ids.count) spots")
                        model.invalidateSpotCaches()
                        model.requestRedraw()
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
            return
        }
        let subset = topPSFCandidatesCache
        let fingerprint = topPSFFingerprintCache
        let sortKey = tableSortSpec.map { "\($0.columnID):\($0.direction.rawValue)" } ?? "none"
        let key = "\(run.id)|\(model.imagePixelGeneration)|\(model.showRaw)|\(totalFilteredCount)|\(sortKey)|\(fingerprint)"
        if !force && key == evaluatedPSFCacheKey && !evaluatedPSFBySpotID.isEmpty { return }

        evaluatedPSFCacheKey = key
        guard !subset.isEmpty else {
            evaluatedPSFBySpotID = [:]
            model.cachedInlineSpotPSFResults = []
            isEvaluatingPSF = false
            return
        }

        let useRaw = model.showRaw
        let effectiveChannels: [LoadedChannel] = b.channels.map { ch in
            let p = (useRaw ? ch.rawPlane : nil) ?? ch.plane
            return LoadedChannel(
                id: ch.id, index: ch.index, label: ch.label, wavelengthNm: ch.wavelengthNm,
                plane: p, stats: ch.stats, rawSiblingURL: ch.rawSiblingURL, rawPlane: ch.rawPlane, display: ch.display
            )
        }
        let um = b.physicalSizeXUm
        psfEvalToken &+= 1
        let token = psfEvalToken
        isEvaluatingPSF = true

        Task.detached(priority: .userInitiated) {
            var fits: [Int: SpotPSFFit] = [:]
            fits.reserveCapacity(subset.count)
            for sp in subset {
                guard let ch = effectiveChannels.first(where: { SpotiflowReader.spotMatchesChannel(sp, channel: $0) }) ?? effectiveChannels.first else {
                    continue
                }
                if let fit = SpotPSFAnalyzer.fitSpot(plane: ch.plane, spot: sp, physicalSizeXUm: um, halfRadiusPx: 7) {
                    fits[sp.id] = fit
                }
            }
            let orderedResults = subset.compactMap { fits[$0.id] }
            await MainActor.run {
                guard token == psfEvalToken else { return }
                evaluatedPSFBySpotID = fits
                model.cachedInlineSpotPSFResults = orderedResults
                isEvaluatingPSF = false
                scheduleTablePipeline(immediate: true, forceOverlap: false)
            }
        }
    }

    private func filteredCount(for run: SpotiflowRun) -> Int {
        model.filteredSpots(in: run.dataset, ignoringImageSync: false, applyColocFilter: false).count
    }

    private func scopedSpotsForActiveInspector() -> [SpotiflowSpot] {
        guard let active = model.activeSpotiflowRun else { return [] }
        let scope = model.spotInvestigationScope
        return model.filteredSpots(in: active.dataset, ignoringImageSync: false).filter { scope.contains($0) }
    }

    private func exportFilteredRSFishCSV(for run: SpotiflowRun, spotsOverride: [SpotiflowSpot]? = nil) {
        let count = spotsOverride?.count ?? filteredCount(for: run)
        guard count > 0 else {
            if spotsOverride != nil {
                model.flashStatus("0 spots match the current filter in “\(model.spotLayerDisplayName(run))”")
            } else {
                model.flashStatus(String(format: "0 spots pass p ≥ %.2f in “%@” — lower threshold to export", model.spotProbThreshold, model.spotLayerDisplayName(run)))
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
        let isPinned = model.isSubwindowFloating(.spotManager)
        return ViewThatFits(in: .horizontal) {
            headerBarRow(compact: false, isPinned: isPinned)
            headerBarRow(compact: true, isPinned: isPinned)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Darkroom.sidebar)
    }

    private func headerBarRow(compact: Bool, isPinned: Bool) -> some View {
        HStack(spacing: compact ? 5 : 8) {
            Image(systemName: "sparkles")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(WorkbenchPalette.emerald)
            Text("Spots")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Darkroom.text)
                .lineLimit(1)
                .fixedSize()

            // Unified 2-mode switcher (matches Analysis Studio & Export)
            HStack(spacing: 2) {
                ForEach(SpotsWorkspaceTab.allCases) { tab in
                    Button(tab.rawValue) {
                        model.activeSpotsTab = tab
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: model.activeSpotsTab == tab))
                    .fixedSize()
                }
            }
            .padding(2)
            .background(RoundedRectangle(cornerRadius: 7).fill(Color.black.opacity(0.28)))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Darkroom.hairline))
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

            Button {
                model.openRunner(.spots)
            } label: {
                Label(compact ? "Spotiflow" : "Spotiflow…", systemImage: "play.rectangle")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .fixedSize()
            .disabled(model.bundle == nil)
            .help("Open Spotiflow Batch Runner (MPS/GPU)")

            Button {
                model.presentLoadSpotiflowCSVPanel()
            } label: {
                Label(compact ? "Import" : "Import CSV…", systemImage: "square.and.arrow.down")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .fixedSize()
            .disabled(model.bundle == nil)
            .help("Import Fiji RS-FISH, TrackMate, Big-FISH, or Spotiflow CSV detections as a new spot layer")

            Button {
                showExportPopover.toggle()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "square.and.arrow.up")
                    Text("Export")
                    Image(systemName: "chevron.down").font(.system(size: 7.5, weight: .bold))
                }
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, active: showExportPopover))
            .fixedSize()
            .disabled(model.bundle == nil)
            .help("Copy TSV, export RS-FISH CSV, or export measurements folder")
            .popover(isPresented: $showExportPopover, arrowEdge: .bottom) {
                exportPopoverContent
            }

            Button {
                model.toggleSubwindowFloating(.spotManager)
            } label: {
                Image(systemName: isPinned ? "pin.fill" : "pin")
                    .font(.system(size: 10.5))
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, active: isPinned))
            .fixedSize()
            .help(isPinned ? "Pinned above canvas" : "Pin Spots above canvas")

            Button("Done") { model.closeSubwindow(.spotManager) }
                .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                .fixedSize()
                .keyboardShortcut(.cancelAction)
                .help("Close Spots (Esc)")
        }
    }

    private var exportPopoverContent: some View {
        let isInspectorTab = model.activeSpotsTab == .inspector
        return VStack(alignment: .leading, spacing: 5) {
            if let active = model.activeSpotiflowRun {
                let activeSpots: [SpotiflowSpot] = isInspectorTab
                    ? scopedSpotsForActiveInspector()
                    : sortedFilteredSpotsCache
                let countBadge = Fmt.grouped(activeSpots.count)

                Button {
                    showExportPopover = false
                    model.copySpotLayerTSV(active.id, spotsOverride: activeSpots)
                } label: {
                    Label(
                        isInspectorTab ? "Copy Scoped TSV (\(countBadge))" : "Copy Filtered TSV (\(countBadge))",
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
                        isInspectorTab ? "Export Scoped RS-FISH CSV…" : "Export Filtered RS-FISH CSV…",
                        systemImage: "tablecells"
                    )
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .disabled(activeSpots.isEmpty)

                if !isInspectorTab, let summary = cachedSpotSummary {
                    Button {
                        showExportPopover = false
                        ScientificDataTableExporter.copyToPasteboard(summary.formatTSV())
                        model.flashStatus("Copied spot summary TSV (\(summary.rows.count) rows)")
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
        let channels = model.bundle?.channels ?? []
        let selectedChIndices = Set(model.resolvedSpotDetectionChannelIndices())
        let scopeROIs = model.resolveROIGeometries(for: spotRunScope)
        let scopeNeedsROI = (spotRunScope != .fullImage && scopeROIs.isEmpty)
        let rsLabel = fijiRSFishButtonLabel(selectedChIndices: selectedChIndices)

        return VStack(spacing: 0) {
            // Top Visualizer Controls
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 5) {
                    Text(verbatim: "LAYERS (\(runs.count))")
                        .font(.system(size: 10, weight: .bold, design: .rounded))
                        .tracking(0.6)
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
                    Button(model.showSpotiflowOverlay ? "Overlay On" : "Overlay Off") {
                        model.toggleSpots()
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showSpotiflowOverlay))
                    .fixedSize()
                    .disabled(runs.isEmpty)
                }

                HStack(spacing: 4) {
                    Text("Style")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Darkroom.tertiary)
                        .frame(width: 34, alignment: .leading)
                    ForEach([(0, "Rings"), (1, "Dots"), (2, "Cross")], id: \.0) { code, label in
                        Button(label) {
                            model.spotMarkerStyle = code
                            if !model.showSpotiflowOverlay && !runs.isEmpty { model.toggleSpots() }
                            model.requestRedraw()
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: model.spotMarkerStyle == code))
                        .fixedSize()
                    }
                    Spacer(minLength: 0)
                }

                HStack(spacing: 4) {
                    Text("Color")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Darkroom.tertiary)
                        .frame(width: 34, alignment: .leading)
                    ForEach(SpotColorMode.allCases, id: \.self) { mode in
                        Button(mode.rawValue) {
                            model.spotColorMode = mode
                            model.requestRedraw()
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: model.spotColorMode == mode))
                        .fixedSize()
                    }
                    Spacer(minLength: 0)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Darkroom.sidebar.opacity(0.6))

            Divider().overlay(Darkroom.hairline)

            // Find Spots (DoG + Radial Symmetry) with explicit channel selection & scope guard
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: "bolt.circle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(WorkbenchPalette.amber)
                    Text("FIND SPOTS (DoG + RS)")
                        .font(.system(size: 9, weight: .bold, design: .rounded))
                        .tracking(0.5)
                        .foregroundStyle(Darkroom.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Picker("", selection: $spotRunScope) {
                        ForEach(ROIRunScope.allCases) { sc in
                            Text(verbatim: sc.rawValue).tag(sc)
                        }
                    }
                    .labelsHidden()
                    .controlSize(.mini)
                    .frame(width: 118)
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
                                        HStack(spacing: 3.5) {
                                            Circle()
                                                .fill(ch.display.tint.color)
                                                .frame(width: 6, height: 6)
                                                .opacity(on ? 1 : 0.3)
                                            Text(verbatim: chipLabel)
                                                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                                .lineLimit(1)
                                        }
                                    }
                                    .buttonStyle(DarkroomButtonStyle(compact: true, active: on))
                                    .fixedSize()
                                    .help(ch.label)
                                }
                            }
                            .padding(.trailing, 10)
                        }
                        .clipped()
                        .overlay(alignment: .trailing) {
                            LinearGradient(
                                colors: [.clear, Darkroom.card.opacity(0.92)],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                            .frame(width: 14)
                            .allowsHitTesting(false)
                        }
                        .frame(minWidth: 0, maxWidth: .infinity)

                        if channels.count > 1 {
                            Button("Vis") {
                                model.selectSpotDetectionChannelsVisibleOnly()
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true))
                            .fixedSize()
                            .layoutPriority(1)
                            .help("Match currently visible / soloed channels on the canvas")
                        }
                    }
                }

                HStack(spacing: 6) {
                    HStack(spacing: 3) {
                        Text("σ").font(.system(size: 9.5, design: .monospaced)).foregroundStyle(Darkroom.tertiary)
                        TextField("1.5", value: $instantSigma, format: .number.precision(.fractionLength(1)))
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 10, design: .monospaced))
                            .frame(width: 40)
                    }
                    HStack(spacing: 3) {
                        Text("SNR").font(.system(size: 9.5, design: .monospaced)).foregroundStyle(Darkroom.tertiary)
                        TextField("5.0", value: $instantSNR, format: .number.precision(.fractionLength(1)))
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 10, design: .monospaced))
                            .frame(width: 40)
                    }
                    Spacer(minLength: 4)
                    Button {
                        runInstantDetect(scope: spotRunScope)
                    } label: {
                        HStack(spacing: 4) {
                            if model.isRunningInstantSpots {
                                ProgressView().controlSize(.mini)
                            } else {
                                Image(systemName: "bolt.fill")
                            }
                            Text("Find Spots")
                        }
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                    .fixedSize()
                    .disabled(model.isRunningInstantSpots || model.bundle == nil || selectedChIndices.isEmpty || scopeNeedsROI)
                    .help(selectedChIndices.isEmpty
                          ? "Select at least one channel above"
                          : (scopeNeedsROI
                             ? "Draw a crop box (X) or add an ROI first, or switch scope to Full Image"
                             : "Find subpixel spots with native 2D DoG + Radial Symmetry on selected channel(s)"))
                }

                HStack(spacing: 5) {
                    Button {
                        launchFijiRSFish()
                    } label: {
                        Label(rsLabel, systemImage: "arrow.up.forward.app")
                            .lineLimit(1)
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .fixedSize()
                    .disabled(model.bundle == nil || selectedChIndices.isEmpty || scopeNeedsROI)
                    .help(scopeNeedsROI
                          ? "Draw a crop box (X) or add an ROI first, or switch scope to Full Image"
                          : (rsInstalled
                             ? (rsInteractiveMode
                                ? "Open Fiji RS-FISH in Interactive slider preview mode on \(resolvedFijiRSFishTargetChannel().map(shortChannelTag(for:)) ?? "selected channel") (\(spotRunScope.rawValue)); click OK in Fiji to auto-import"
                                : "Run Fiji RS-FISH on \(resolvedFijiRSFishTargetChannel().map(shortChannelTag(for:)) ?? "selected channel") (\(spotRunScope.rawValue)) with exact ROI cropping and calibrated DoG/intensity thresholds")
                             : "Launch Fiji RS-FISH plugin (not detected in Fiji.app — enable Radial Symmetry update site in Fiji)"))

                    Button {
                        if let ch = resolvedFijiRSFishTargetChannel() {
                            let autoParams = FijiRSFishParams.calibrated(
                                for: displayedPlane(for: ch),
                                sigma: min(max(instantSigma, 0.8), 5.0),
                                snr: min(max(instantSNR, 1.5), 20.0)
                            )
                            if !rsCustomThresholdEnabled { rsCustomThreshold = autoParams.dogThreshold }
                            if !rsCustomSpotMinEnabled { rsCustomSpotMin = autoParams.spotIntensityThreshold }
                        }
                        showRSFishSettings.toggle()
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: showRSFishSettings || rsInteractiveMode || rsCustomThresholdEnabled || rsCustomSpotMinEnabled))
                    .fixedSize()
                    .disabled(model.bundle == nil || selectedChIndices.isEmpty)
                    .help("Configure Fiji RS-FISH mode (Auto calibrated vs Interactive preview) and RANSAC thresholds")
                    .popover(isPresented: $showRSFishSettings, arrowEdge: .trailing) {
                        fijiRSFishSettingsPopover(scopeNeedsROI: scopeNeedsROI)
                    }

                    if let rsStatus {
                        Text(verbatim: rsStatus)
                            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(WorkbenchPalette.emerald)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                            .help(rsStatus)
                    } else {
                        Spacer(minLength: 0)
                    }
                }

                if selectedChIndices.isEmpty && !channels.isEmpty {
                    Text("Select at least one channel above.")
                        .font(.system(size: 9.5))
                        .foregroundStyle(Darkroom.amber)
                } else if scopeNeedsROI {
                    Text("Draw a crop box (X) or add an ROI, or switch scope to Full Image.")
                        .font(.system(size: 9.5))
                        .foregroundStyle(Darkroom.amber)
                        .fixedSize(horizontal: false, vertical: true)
                } else if let feedback = detectFeedback {
                    Text(verbatim: feedback)
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(feedback.hasPrefix("0 ") ? Darkroom.amber : WorkbenchPalette.emerald)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let rsError {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 10.5))
                            .foregroundStyle(WorkbenchPalette.amber)
                            .padding(.top, 1)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: rsError)
                                .font(.system(size: 9.5))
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
                                        .font(.system(size: 9.5))
                                        .foregroundStyle(Darkroom.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                        Spacer(minLength: 2)
                        Button { self.rsError = nil } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 8.5, weight: .bold))
                                .foregroundStyle(Darkroom.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Dismiss RS-FISH notice")
                    }
                    .padding(6)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color(hex: 0x2A1B14)))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(WorkbenchPalette.amber.opacity(0.45)))
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Darkroom.card.opacity(0.45))

            Divider().overlay(Darkroom.hairline)

            if runs.isEmpty {
                ScrollView {
                    VStack(spacing: 10) {
                        Image(systemName: "sparkles")
                            .font(.system(size: 26, weight: .light))
                            .foregroundStyle(Darkroom.tertiary)
                        Text("No spot layers loaded")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Darkroom.secondary)
                        Text("Pick channels above and click Find Spots, run Spotiflow, or import a CSV (RS-FISH, TrackMate, Big-FISH).")
                            .font(.system(size: 10.5))
                            .foregroundStyle(Darkroom.tertiary)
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
                            .disabled(model.bundle == nil)

                            Button {
                                model.presentLoadSpotiflowCSVPanel()
                            } label: {
                                Label("Import CSV…", systemImage: "square.and.arrow.down")
                                    .frame(maxWidth: 210)
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true))
                            .disabled(model.bundle == nil)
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

                // Compact Active Layer Footer (switches directly to PSF & Overlap tab in this window!)
                if let active = model.activeSpotiflowRun {
                    Divider().overlay(Darkroom.hairline)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(verbatim: "ACTIVE: \(model.spotLayerDisplayName(active))")
                            .font(.system(size: 9.5, weight: .bold, design: .rounded))
                            .tracking(0.3)
                            .foregroundStyle(Darkroom.tertiary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .help(model.spotLayerDisplayName(active))
                        Button {
                            model.openSpotiflowInvestigator()
                        } label: {
                            Label("PSF & Overlap", systemImage: "scope")
                                .font(.system(size: 11.5, weight: .medium))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: false, prominent: true))
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .background(Darkroom.card.opacity(0.65))
                }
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

    private func layerCard(_ run: SpotiflowRun, totalRunCount: Int) -> some View {
        let isActive = model.activeSpotiflowRun?.id == run.id
        let isCompareB = model.compareSpotiflowRunID == run.id
        let isVisible = model.isSpotLayerVisible(run.id)
        let argb = model.spotLayerColorARGB(run)
        let col = colorFromARGB(argb)
        let displayName = model.spotLayerDisplayName(run)
        let channelSummaryText: String = {
            if run.dataset.channels.count == 1, let sole = run.dataset.channels.first {
                return sole.label
            }
            return "\(run.dataset.channels.count) ch"
        }()

        return HStack(spacing: 7) {
            Button {
                colorPickerRunID = (colorPickerRunID == run.id) ? nil : run.id
            } label: {
                Circle()
                    .fill(col)
                    .frame(width: 11, height: 11)
                    .overlay(Circle().strokeBorder(Color.white.opacity(0.4), lineWidth: 0.8))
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
                        .focused($renameFieldFocused)
                        .onAppear { renameFieldFocused = true }
                        .onChange(of: renameFieldFocused) { _, focused in
                            if !focused { editingRunID = nil }
                        }
                        .onSubmit {
                            model.renameSpotLayer(run.id, to: renameDraft)
                            editingRunID = nil
                            renameFieldFocused = false
                        }
                        .onExitCommand {
                            editingRunID = nil
                            renameFieldFocused = false
                        }
                } else {
                    HStack(spacing: 5) {
                        Text(verbatim: displayName)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(isVisible ? Darkroom.text : Darkroom.tertiary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Text(verbatim: run.modelName ?? "Spots")
                            .font(.system(size: 8, weight: .bold, design: .rounded))
                            .padding(.horizontal, 4.5).padding(.vertical, 1)
                            .foregroundStyle(col)
                            .background(Capsule().fill(col.opacity(0.15)))
                            .lineLimit(1)
                            .fixedSize()
                    }
                    .help(displayName)
                    .onTapGesture(count: 2) {
                        renameDraft = displayName
                        editingRunID = run.id
                        renameFieldFocused = true
                    }
                }
                HStack(spacing: 5) {
                    Text(verbatim: "\(Fmt.grouped(run.dataset.totalCount)) spots · \(channelSummaryText)")
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(WorkbenchPalette.emerald)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if isCompareB {
                        Text("B Compare")
                            .font(.system(size: 8.5, weight: .bold, design: .rounded))
                            .foregroundStyle(WorkbenchPalette.amber)
                            .padding(.horizontal, 4).padding(.vertical, 0.5)
                            .background(Capsule().fill(WorkbenchPalette.amber.opacity(0.18)))
                            .fixedSize()
                    }
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .help(displayName)

            if totalRunCount >= 2 && !isActive {
                Button {
                    model.toggleSpotiflowCompare(with: run.id)
                } label: {
                    Text("B")
                        .font(.system(size: 9, weight: .heavy, design: .monospaced))
                        .frame(width: 17, height: 17)
                        .foregroundStyle(isCompareB ? Color.black.opacity(0.88) : Darkroom.secondary)
                        .background(RoundedRectangle(cornerRadius: 4).fill(isCompareB ? WorkbenchPalette.amber : Color.white.opacity(0.08)))
                }
                .buttonStyle(.plain)
                .help(isCompareB ? "Stop A↔B comparison with \(displayName)" : "Compare active layer A against \(displayName) (B)")
            }

            let runSpotsOverride: [SpotiflowSpot]? = isActive ? sortedFilteredSpotsCache : nil
            let runHasSpots = isActive ? !sortedFilteredSpotsCache.isEmpty : (run.dataset.totalCount > 0)
            Button {
                exportFilteredRSFishCSV(for: run, spotsOverride: runSpotsOverride)
            } label: {
                Image(systemName: "square.and.arrow.down").font(.system(size: 10))
            }
            .buttonStyle(.plain)
            .foregroundStyle(!runHasSpots ? Darkroom.tertiary.opacity(0.5) : Darkroom.secondary)
            .disabled(!runHasSpots)
            .help(!runHasSpots
                  ? "0 spots pass current filter — adjust filter/channels to export \(displayName)"
                  : "Save filtered \(displayName) spots as Fiji RS-FISH CSV")

            Button {
                model.toggleSpotLayerVisibility(run.id)
            } label: {
                Image(systemName: isVisible ? "eye" : "eye.slash")
                    .font(.system(size: 10.5))
            }
            .buttonStyle(.plain)
            .foregroundStyle(isVisible ? Darkroom.secondary : Darkroom.tertiary)
            .help(isVisible ? "Hide \(displayName) on canvas" : "Show \(displayName) on canvas")

            Button {
                model.removeSpotLayer(run.id)
            } label: {
                Image(systemName: "trash").font(.system(size: 10))
            }
            .buttonStyle(.plain)
            .foregroundStyle(Darkroom.tertiary)
            .help("Remove \(displayName) from session (files on disk are untouched)")
        }
        .padding(.horizontal, 8).padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 7).fill(isActive ? Color.white.opacity(0.11) : Darkroom.card))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(isActive ? col.opacity(0.75) : (isCompareB ? WorkbenchPalette.amber.opacity(0.55) : Darkroom.hairline)))
        .contentShape(RoundedRectangle(cornerRadius: 7))
        .onTapGesture {
            model.selectSpotiflowRun(run.id)
        }
    }

    // MARK: - Right Pane: Comprehensive Search, Quick Chips, Compartment Strip, Evaluate PSF, Summary & Unified Table

    private func spotTableColumns(hasMultiChannel: Bool, hasCalibration: Bool, hasCompartment: Bool) -> [ScientificTableColumn] {
        var cols: [ScientificTableColumn] = [
            ScientificTableColumn(id: "id", title: "#ID", width: .fixed(60), alignment: .leading),
            ScientificTableColumn(id: "channel", title: "Channel", width: .flexible(min: 108, ideal: 136, max: 180), alignment: .leading),
            ScientificTableColumn(id: "x", title: "X", width: .fixed(64), alignment: .trailing),
            ScientificTableColumn(id: "y", title: "Y", width: .fixed(64), alignment: .trailing),
            ScientificTableColumn(id: "prob", title: "Prob", width: .fixed(56), alignment: .trailing),
            ScientificTableColumn(id: "peak", title: "Peak", width: .fixed(66), alignment: .trailing),
            ScientificTableColumn(id: "cell", title: "Cell", width: .fixed(78), alignment: .trailing),
        ]
        if hasCompartment {
            cols.append(ScientificTableColumn(
                id: "compartment",
                title: "Compartment",
                width: .fixed(94),
                alignment: .leading,
                help: "Spatial mask compartment classification"
            ))
        }
        if hasMultiChannel {
            cols.append(ScientificTableColumn(
                id: "overlap",
                title: "Overlap",
                width: .fixed(116),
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

    private func compartmentFilterStrip(_ comp: CompartmentAnalysisResult) -> some View {
        let hasSecondary = (comp.secondaryMaskName != nil)
        let activeRule = model.activeCompartmentFilter ?? .all
        let isCompHighlighted = model.spotColocOnlyOverlay && (model.spotColocPairLabels?.0.hasPrefix("Comp:") == true)
        let chips: [(rule: CompartmentRule, label: String, disabled: Bool)] = [
            (.all, "All", false),
            (.insidePrimary, "Inside A", false),
            (.cytoplasm, "Cytoplasm A−B", !hasSecondary),
            (.both, "Overlap A∩B", !hasSecondary),
            (.primaryRim, "Rim", false),
            (.outsidePrimary, "Outside", false),
        ]

        return HStack(spacing: 5) {
            Text("COMPARTMENT")
                .font(.system(size: 8.5, weight: .bold, design: .rounded))
                .tracking(0.6)
                .foregroundStyle(Darkroom.tertiary)
                .fixedSize()

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 3.5) {
                    ForEach(chips, id: \.rule) { item in
                        Button(item.label) {
                            let nextFilter: CompartmentRule? = (item.rule == .all) ? nil : item.rule
                            model.activeCompartmentFilter = nextFilter
                            if isCompHighlighted && nextFilter == nil {
                                model.clearSpotColocHighlight()
                                model.invalidateSpotCaches()
                                model.requestRedraw()
                            }
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: activeRule == item.rule))
                        .disabled(item.disabled)
                        .fixedSize()
                    }
                }
                .padding(.trailing, 8)
            }
            .clipped()
            .frame(minWidth: 0, maxWidth: .infinity)

            Button {
                if isCompHighlighted {
                    model.clearSpotColocHighlight()
                    model.invalidateSpotCaches()
                    model.requestRedraw()
                } else {
                    let matchingIDs: Set<Int>
                    if activeRule == .all {
                        matchingIDs = Set(comp.matchingSpots.map(\.spot.id))
                    } else {
                        matchingIDs = Set(sortedFilteredSpotsCache.map(\.id))
                    }
                    guard !matchingIDs.isEmpty else {
                        model.flashStatus("0 spots match the selected compartment")
                        return
                    }
                    model.spotColocHighlightIDs = matchingIDs
                    model.spotColocPairLabels = ("Comp:\(activeRule.shortLabel)", "\(matchingIDs.count) spots")
                    model.spotColocOnlyOverlay = true
                    model.showSpotiflowOverlay = true
                    model.invalidateSpotCaches()
                    model.requestRedraw()
                }
            } label: {
                Label(isCompHighlighted ? "Highlight On" : "Highlight on Canvas", systemImage: "sparkles")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, active: isCompHighlighted))
            .fixedSize()
            .layoutPriority(1)
            .disabled(!isCompHighlighted && totalFilteredCount == 0 && comp.matchingSpots.isEmpty)
            .help(isCompHighlighted
                  ? "Showing only spots in this compartment on canvas — click to show all spots"
                  : "Highlight only spots matching this spatial compartment on the canvas")
        }
        .padding(.horizontal, 12).padding(.vertical, 5)
        .background(Darkroom.sidebar.opacity(0.28))
    }

    private var spotExplorerPane: some View {
        let activeRun = model.activeSpotiflowRun
        let activeDS = activeRun?.dataset
        let totalCount = activeDS?.totalCount ?? 0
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

        return VStack(spacing: 0) {
            // Row 1: Layer Title + Count Badge + Evaluate PSF + Copy TSV
            HStack(spacing: 6) {
                Text(verbatim: activeRun.map { model.spotLayerDisplayName($0) } ?? "No Active Layer")
                    .font(.system(size: 11, weight: .bold, design: .rounded))
                    .foregroundStyle(Darkroom.text)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                    .help(activeRun.map { model.spotLayerDisplayName($0) } ?? "")

                if isComputingTable {
                    ProgressView().controlSize(.mini)
                }

                if activeRun != nil {
                    Text(verbatim: "\(Fmt.grouped(totalFilteredCount))/\(Fmt.grouped(totalCount))")
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .foregroundStyle(totalFilteredCount == 0 ? WorkbenchPalette.amber : WorkbenchPalette.emerald)
                        .background(Capsule().fill((totalFilteredCount == 0 ? WorkbenchPalette.amber : WorkbenchPalette.emerald).opacity(0.14)))
                        .fixedSize()
                }

                Button {
                    evaluatePSFEnabled.toggle()
                } label: {
                    HStack(spacing: 4) {
                        if isEvaluatingPSF {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "waveform.path.ecg")
                        }
                        Text("Evaluate PSF")
                    }
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: evaluatePSFEnabled))
                .fixedSize()
                .disabled(activeRun == nil || totalFilteredCount == 0)
                .help("Fit 2D elliptical Gaussian PSFs asynchronously on the top 500 prioritized filtered spots to reveal sortable FWHM, SNR, Flux, Ellipticity, and R² columns")

                Button {
                    if let id = activeRun?.id { model.copySpotLayerTSV(id, spotsOverride: sortedFilteredSpotsCache) }
                } label: {
                    Label("Copy TSV", systemImage: "doc.on.doc")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                .fixedSize()
                .disabled(activeRun == nil || sortedFilteredSpotsCache.isEmpty)
                .help(sortedFilteredSpotsCache.isEmpty
                      ? "0 spots match current filters — adjust filters or channels to copy"
                      : "Copy filtered & sorted spots as TSV (Excel / Prism / R)")
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(Darkroom.sidebar.opacity(0.6))

            // Row 2: Adaptive Filter Bar (Prob slider + Quick Chips + Comprehensive Search)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    probSliderControl
                    quickChipsControl(hasMultiChannel: hasMultiChannel)
                    Spacer(minLength: 2)
                    searchFilterField.frame(minWidth: 140, maxWidth: 230)
                }

                VStack(spacing: 5) {
                    HStack(spacing: 6) {
                        probSliderControl
                        Spacer(minLength: 4)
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

            if let cmp = model.activeSpotiflowComparison() {
                HStack(spacing: 8) {
                    Text(verbatim: "A↔B: \(cmp.runAName) vs \(cmp.runBName)")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(WorkbenchPalette.amber)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(minWidth: 0, alignment: .leading)
                    Text(verbatim: String(format: "F1 %.2f · J %.2f · ✓%d  A+%d  B+%d",
                                          cmp.f1Score, cmp.jaccard, cmp.sharedCount, cmp.onlyInA.count, cmp.onlyInB.count))
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Darkroom.text)
                        .lineLimit(1)
                        .fixedSize()
                    Spacer(minLength: 4)
                    Button("Stop A↔B") {
                        model.compareSpotiflowRunID = nil
                        model.spotCompareFilter = .all
                        model.invalidateSpotCaches()
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .fixedSize()
                }
                .padding(.horizontal, 12).padding(.vertical, 5)
                .background(WorkbenchPalette.amber.opacity(0.10))
            }

            // Channel visibility & Sync bar — ALWAYS shown when a spot layer is loaded (even 1-channel layers!)
            if let ds = activeDS {
                let hiddenLabels = model.effectiveHiddenSpotChannelLabels(for: ds)
                HStack(spacing: 5) {
                    Text(ds.channels.count > 1 ? "CHANNELS" : "CHANNEL")
                        .font(.system(size: 8.5, weight: .bold, design: .rounded))
                        .tracking(0.6)
                        .foregroundStyle(Darkroom.tertiary)
                        .fixedSize()
                    if ds.channels.count > 1 {
                        Button("All") { model.showAllSpotChannels() }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: !model.spotSyncWithImageChannels && model.hiddenSpotChannels.isEmpty))
                            .fixedSize()
                    }
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 4) {
                            ForEach(ds.channels) { ch in
                                let hidden = hiddenLabels.contains(ch.label)
                                let tint = model.spotChannelColor(wavelengthNm: ch.wavelengthNm, label: ch.label)
                                Button {
                                    model.toggleSpotChannel(ch.id)
                                } label: {
                                    HStack(spacing: 4) {
                                        Circle().fill(tint).frame(width: 6, height: 6).opacity(hidden ? 0.25 : 1)
                                        Text(verbatim: "\(ch.label) (\(Fmt.grouped(ch.totalSpots)))")
                                            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                    }
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true, active: !hidden))
                                .fixedSize()
                            }
                        }
                    }
                    .frame(minWidth: 0, maxWidth: .infinity)
                    Button {
                        model.toggleSpotSyncWithImageChannels()
                    } label: {
                        Label("Sync", systemImage: "link")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: model.spotSyncWithImageChannels))
                    .fixedSize()
                    .help("Sync visible spot channels with the image's visible/soloed channels")
                }
                .padding(.horizontal, 12).padding(.vertical, 5)
                .background(Darkroom.sidebar.opacity(0.22))
            }

            if activeDS != nil, let compAnalysis {
                Divider().overlay(Darkroom.hairline)
                compartmentFilterStrip(compAnalysis)
            }

            if activeDS != nil {
                Divider().overlay(Darkroom.hairline)
                ScientificSummaryBar(
                    summary: spotSummary,
                    config: Binding(
                        get: { model.sharedSummaryConfig },
                        set: { model.sharedSummaryConfig = $0 }
                    ),
                    availableGroupings: [.byChannel, .overall, .byCellMembership],
                    availableChannels: activeDS?.channels.map(\.label) ?? [],
                    showCategoryToggles: false,
                    showSummaryTable: $showSummaryTable,
                    suggestedCSVFilename: "\(activeRun.map { model.spotLayerDisplayName($0) } ?? "spots")_summary.csv",
                    exportDirectoryURL: model.bundle?.sourceDirectory,
                    onFeedback: { model.flashStatus($0) }
                )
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
            } else if showSummaryTable {
                ScientificSummaryTableView(result: spotSummary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if isComputingTable && displayRows.isEmpty {
                VStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Updating spot table…")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Darkroom.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if totalFilteredCount == 0, let ds = activeDS {
                emptyFilteredDiagnosisView(ds: ds)
            } else {
                let cols = spotTableColumns(hasMultiChannel: hasMultiChannel, hasCalibration: hasCalibration, hasCompartment: hasCompartment)
                let spotsByID = displaySpotsByID
                let activeRunID = activeRun?.id
                let selectedRowID: String? = {
                    guard let sid = model.selectedSpotID,
                          model.selectedSpotRunID == nil || model.selectedSpotRunID == activeRunID else { return nil }
                    return "\(sid)"
                }()

                ScientificDataTable(
                    columns: cols,
                    rows: displayRows,
                    sortSpec: $tableSortSpec,
                    selectedRowID: selectedRowID,
                    onSelectRow: { row in
                        guard let spot = spotsByID[row.id] else { return }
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
                    },
                    onDoubleClickRow: { row in
                        guard let spot = spotsByID[row.id] else { return }
                        model.selectedSpotID = spot.id
                        model.selectedSpotRunID = activeRunID
                        model.openSpotiflowInvestigator(
                            scope: .spotNeighborhood(spotID: spot.id, centerX: spot.xPx, centerY: spot.yPx, radiusPx: 64)
                        )
                    },
                    emptyTitle: "No spots to display",
                    maxRenderedRows: Self.maxDisplayedRows,
                    rowHeight: 25,
                    preSorted: true,
                    totalRowCount: totalFilteredCount
                ) { row in
                    if let spot = spotsByID[row.id] {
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
                    }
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
                    .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))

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
                .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
            } else if !manualHiddenNames.isEmpty {
                Text(verbatim: "Spot channel hidden (\(manualHiddenNames.joined(separator: ", ")))")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Darkroom.text)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                Button("Show All Spot Channels") {
                    model.showAllSpotChannels()
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
            } else {
                let activeReasons: [String] = {
                    var parts: [String] = []
                    if !spotFilterText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        parts.append("search “\(spotFilterText.trimmingCharacters(in: .whitespacesAndNewlines))”")
                    }
                    if let compRule = model.activeCompartmentFilter, compRule != .all {
                        parts.append("\(compRule.shortLabel) compartment")
                    }
                    if quickChip != .all {
                        parts.append("\(quickChip.rawValue) chip")
                    } else if model.spotCellFilter != .all {
                        parts.append("\(model.spotCellFilter.rawValue) cell filter")
                    }
                    if model.spotProbThreshold > 0.001 || model.hasCustomPerChannelSpotThresholds {
                        parts.append(model.hasCustomPerChannelSpotThresholds ? "per-channel p threshold" : String(format: "p ≥ %.2f", model.spotProbThreshold))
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
                    Button("Reset Filters") {
                        spotFilterText = ""
                        quickChip = .all
                        model.activeCompartmentFilter = nil
                        model.spotCellFilter = .all
                        if model.filteredSpots(in: ds, ignoringImageSync: false).isEmpty {
                            model.setSpotProbThreshold(0.0)
                        }
                        model.invalidateSpotCaches()
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var probSliderControl: some View {
        HStack(spacing: 4) {
            Text(verbatim: String(format: "p≥%.2f", model.spotProbThreshold))
                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(WorkbenchPalette.emerald)
                .fixedSize()
            Slider(
                value: Binding(
                    get: { model.spotProbThreshold },
                    set: { model.setSpotProbThreshold($0) }
                ),
                in: 0.0...0.99
            )
            .controlSize(.mini)
            .frame(width: 68)
        }
        .fixedSize()
    }

    private func quickChipsControl(hasMultiChannel: Bool) -> some View {
        HStack(spacing: 2) {
            ForEach(SpotQuickFilterChip.allCases) { chip in
                let disabled: Bool = {
                    switch chip {
                    case .inCells, .outside:
                        return model.bundle?.hasMaskOverlay != true
                    case .multiColor:
                        return !hasMultiChannel
                    case .all, .confident:
                        return false
                    }
                }()
                Button(chip.rawValue) {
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
                .buttonStyle(DarkroomButtonStyle(compact: true, active: quickChip == chip))
                .disabled(disabled)
                .fixedSize()
            }
        }
        .fixedSize()
    }

    private var searchFilterField: some View {
        HStack(spacing: 4) {
            Image(systemName: "magnifyingglass").font(.system(size: 9.5)).foregroundStyle(Darkroom.tertiary)
            TextField("#ID, cell:50, 637, ROI, 3-color…", text: $spotFilterText)
                .textFieldStyle(.plain)
                .font(.system(size: 10.5))
                .foregroundStyle(Darkroom.text)
            if !spotFilterText.isEmpty {
                Button { spotFilterText = "" } label: {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 9.5)).foregroundStyle(Darkroom.tertiary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 7).padding(.vertical, 3.5)
        .background(RoundedRectangle(cornerRadius: 5).fill(Color.black.opacity(0.28)))
        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Darkroom.hairline))
    }

    private func fijiRSFishSettingsPopover(scopeNeedsROI: Bool) -> some View {
        let targetCh = resolvedFijiRSFishTargetChannel()
        let previewParams = targetCh.map { buildFijiRSFishParams(for: displayedPlane(for: $0)) }
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Fiji RS-FISH Settings")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Darkroom.text)
                Spacer()
                if let ch = targetCh {
                    Text(verbatim: shortChannelTag(for: ch))
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(ch.display.tint.color)
                }
            }
            Rectangle().fill(Darkroom.hairline).frame(height: 1)

            HStack(spacing: 4) {
                Button("Auto (Calibrated)") { rsInteractiveMode = false }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: !rsInteractiveMode))
                Button("Interactive Sliders") { rsInteractiveMode = true }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: rsInteractiveMode))
            }

            if rsInteractiveMode {
                Text("Opens Fiji's live RS-FISH DoG & RANSAC preview with exact 16-bit image min/max. Click OK in Fiji to auto-import detections.")
                    .font(.system(size: 10))
                    .foregroundStyle(Darkroom.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Toggle("DoG thr", isOn: $rsCustomThresholdEnabled)
                            .toggleStyle(.checkbox)
                            .font(.system(size: 10.5))
                            .frame(width: 82, alignment: .leading)
                        if rsCustomThresholdEnabled {
                            TextField("0.007", value: $rsCustomThreshold, format: .number.precision(.fractionLength(4)))
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 10.5, design: .monospaced))
                                .frame(width: 78)
                        } else if let p = previewParams {
                            Text(verbatim: String(format: "%.4f (auto)", p.dogThreshold))
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(WorkbenchPalette.emerald)
                        }
                        Spacer(minLength: 0)
                    }

                    HStack(spacing: 6) {
                        Toggle("Spot min", isOn: $rsCustomSpotMinEnabled)
                            .toggleStyle(.checkbox)
                            .font(.system(size: 10.5))
                            .frame(width: 82, alignment: .leading)
                        if rsCustomSpotMinEnabled {
                            TextField("0", value: $rsCustomSpotMin, format: .number.precision(.fractionLength(0)))
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 10.5, design: .monospaced))
                                .frame(width: 78)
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
                            TextField("3", value: $rsSupportRadius, format: .number)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 10, design: .monospaced))
                                .frame(width: 34)
                        }
                        HStack(spacing: 3) {
                            Text("MaxErr").font(.system(size: 10)).foregroundStyle(Darkroom.tertiary)
                            TextField("1.5", value: $rsMaxError, format: .number.precision(.fractionLength(2)))
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 10, design: .monospaced))
                                .frame(width: 44)
                        }
                        HStack(spacing: 3) {
                            Text("Inlier").font(.system(size: 10)).foregroundStyle(Darkroom.tertiary)
                            TextField("0.10", value: $rsMinInlierRatio, format: .number.precision(.fractionLength(2)))
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 10, design: .monospaced))
                                .frame(width: 44)
                        }
                    }

                    HStack(spacing: 6) {
                        Text("Background").font(.system(size: 10)).foregroundStyle(Darkroom.tertiary).frame(width: 72, alignment: .leading)
                        Picker("", selection: $rsBackgroundMethod) {
                            ForEach(FijiRSFishParams.BackgroundMethod.allCases) { m in
                                Text(m.shortLabel).tag(m)
                            }
                        }
                        .labelsHidden()
                        .controlSize(.small)
                    }
                }
            }

            HStack(spacing: 6) {
                Text("Intensity").font(.system(size: 10)).foregroundStyle(Darkroom.tertiary).frame(width: 72, alignment: .leading)
                Picker("", selection: $rsIntensityMethod) {
                    ForEach(FijiRSFishParams.IntensityMethod.allCases) { m in
                        Text(m.shortLabel).tag(m)
                    }
                }
                .labelsHidden()
                .controlSize(.small)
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
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                Spacer()
                Button("Launch RS-FISH") {
                    showRSFishSettings = false
                    launchFijiRSFish()
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                .disabled(scopeNeedsROI)
            }
        }
        .padding(11)
        .frame(width: 300)
        .background(Darkroom.card)
    }
}
