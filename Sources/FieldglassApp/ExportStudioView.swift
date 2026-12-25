import AppKit
import SwiftUI
import UniformTypeIdentifiers
import FieldglassCore

// MARK: - Shared AppModel -> DataStatsExporter Bridge

enum ExportDataBridge {
    @MainActor
    static func buildInput(from model: AppModel) -> DataExportInput? {
        guard let bundle = model.bundle else { return nil }
        let lineProfile: DataExportLineProfile? = model.lineProfile.map { lp in
            DataExportLineProfile(
                widthPx: lp.widthPx,
                channelLabels: bundle.channels.map(\.label),
                pointsX: lp.points.map(\.x),
                pointsY: lp.points.map(\.y),
                values: lp.values,
                physicalSizeXUm: bundle.hasValidCalibration ? bundle.physicalSizeXUm : nil
            )
        }
        // [P1 4.5]: Exclude hidden ROIs from export inputs and measurements
        let visibleROIs = model.effectiveExportROIs().filter(\.isVisible)
        let visibleROIIDs = Set(visibleROIs.map(\.id))
        let visibleROIMeasurements = model.roiMeasurements.filter { visibleROIIDs.contains($0.roiID) }

        // [P1 4.5]: Only reuse cached mask stats when scope is Full Image (avoid leaking stale ROI-scoped cache)
        let validCachedMaskStats: MaskStatsSummary? = {
            guard model.maskStatsScope == .fullImage,
                  let stats = model.lastMaskStats,
                  stats.scopeLabel == "Full Image" else { return nil }
            return stats
        }()

        let activeRunID = model.activeSpotiflowRun?.id
        let spots: [SpotiflowSpot] = model.effectiveSpotiflow != nil
            ? model.filteredSpotiflowSpots(ignoringImageSync: false)
            : []
        let spotRuns: [SpotiflowRun] = model.allSpotiflowRuns.map { run in
            let passed = model.filteredSpots(
                in: run.dataset,
                ignoringImageSync: false,
                applyColocFilter: run.id == activeRunID
            )
            let ds = SpotiflowDataset(
                sourceDirectory: run.dataset.sourceDirectory,
                channels: run.dataset.channels,
                spots: passed,
                defaultThreshold: run.dataset.defaultThreshold,
                spotsPerCell: run.dataset.spotsPerCell,
                totalSpotsPerCell: run.dataset.totalSpotsPerCell,
                denseCluster: run.dataset.denseCluster,
                modelName: run.dataset.modelName
            )
            return SpotiflowRun(
                id: run.id,
                name: model.spotLayerDisplayName(run),
                modelName: run.modelName,
                directory: run.directory,
                dataset: ds
            )
        }
        let cachedMaskStatsFingerprint: String? = {
            guard validCachedMaskStats != nil,
                  let layer = model.activeMaskLayer else { return nil }
            let cachedSpotSource: [SpotiflowSpot] = model.effectiveSpotiflow != nil
                ? model.filteredSpotiflowSpots(ignoringImageSync: true)
                : []
            return DataStatsExporter.maskStatsFingerprint(
                for: layer,
                bundle: bundle,
                showRaw: model.showRaw,
                spots: cachedSpotSource
            )
        }()
        let thresholdLabel: String? = bundle.channels.indices.contains(model.thresholdChannelIndex)
            ? bundle.channels[model.thresholdChannelIndex].label
            : nil
        return DataExportInput(
            bundle: bundle,
            partner: model.compareBundle,
            showRaw: model.showRaw,
            managedROIs: visibleROIs,
            roiMeasurements: visibleROIMeasurements,
            maskLayers: model.maskLayers,
            cachedMaskStats: validCachedMaskStats,
            spots: spots,
            spotModelName: model.effectiveSpotiflow?.modelName,
            colocalization: model.lastColocalization,
            lineProfile: lineProfile,
            timeSeries: model.timeSeriesProfile,
            thresholdParticles: model.lastParticleSummary,
            thresholdChannelLabel: thresholdLabel,
            showScaleBar: model.showScaleBar,
            showMasks: model.showMasks,
            showClipOverlay: model.showClipOverlay,
            spotRuns: spotRuns,
            spotOverlapRadiusPx: model.spotOverlapRadiusPx,
            precomputedCompartmentAnalysis: model.cachedCompartmentAnalysis,
            psfResults: model.cachedInlineSpotPSFResults.isEmpty ? nil : model.cachedInlineSpotPSFResults,
            cachedMaskStatsFingerprint: cachedMaskStatsFingerprint
        )
    }

    @MainActor
    static func presentDataBundleFolderExport(
        model: AppModel,
        selection explicitSelection: DataExportSelection? = nil,
        onComplete: ((String) -> Void)? = nil,
        onError: ((String) -> Void)? = nil
    ) {
        guard let input = buildInput(from: model) else { return }
        let panel = NSOpenPanel()
        panel.title = "Export Measurements"
        panel.prompt = "Export Here"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = input.bundle.sourceDirectory
        guard panel.runModal() == .OK, let parentDir = panel.url else { return }

        let safeTitle = input.bundle.title
            .replacingOccurrences(of: "[^A-Za-z0-9._-]", with: "_", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        let bundleFolder = parentDir.appendingPathComponent("\(safeTitle.isEmpty ? "Fieldglass" : safeTitle)_data_bundle", isDirectory: true)
        let defaultCompCfg: CompartmentSelectionConfig? = model.maskLayers.isEmpty ? nil : model.compartmentConfig
        let selection = explicitSelection ?? DataExportSelection(
            includedKinds: Set(DataStatsExporter.availability(for: input).filter(\.isAvailable).map(\.kind)),
            includeTidyLongFormROI: false,
            includeManifest: true,
            selectedMaskLayerIDs: model.compartmentConfig.selectedMaskLayerIDs,
            summaryConfig: model.sharedSummaryConfig,
            selectedSpotLayerIDs: model.compartmentConfig.selectedSpotLayerIDs,
            selectedROIIDs: model.compartmentConfig.selectedROIIDs,
            compartmentConfig: defaultCompCfg
        )

        Task {
            do {
                let written = try await Task.detached(priority: .userInitiated) {
                    try DataStatsExporter.exportBundle(input: input, selection: selection, to: bundleFolder)
                }.value
                await MainActor.run {
                    let msg = "Exported \(written.count) file\(written.count == 1 ? "" : "s") -> \(bundleFolder.lastPathComponent)/"
                    model.flashStatus(msg)
                    onComplete?(msg)
                }
            } catch {
                await MainActor.run {
                    model.errorMessage = "Data bundle export failed: \(error.localizedDescription)"
                    onError?(error.localizedDescription)
                }
            }
        }
    }
}

// MARK: - Export

enum ExportStudioMode: String, CaseIterable, Identifiable {
    case imageFigure = "Image"
    case dataStats = "Measurements"
    var id: String { rawValue }
}

enum ExportCropScope: String, CaseIterable, Identifiable {
    case full = "Full"
    case viewport = "Current View"
    case cell = "Selected Cell"
    case custom = "Custom"
    var id: String { rawValue }
}

enum ExportAspectPreset: String, CaseIterable, Identifiable {
    case free = "Free"
    case square = "1:1"
    case fourThree = "4:3"
    case sixteenNine = "16:9"
    var id: String { rawValue }

    var ratio: Double? {
        switch self {
        case .free: return nil
        case .square: return 1.0
        case .fourThree: return 4.0 / 3.0
        case .sixteenNine: return 16.0 / 9.0
        }
    }
}

enum ExportStageTab: String, CaseIterable, Identifiable {
    case crop = "Crop Box"
    case preview = "Output Preview"
    var id: String { rawValue }
}

struct ExportStudioView: View {
    let model: AppModel
    var initialScope: ExportCropScope = .full
    var initialMode: ExportStudioMode = .imageFigure

    @ViewState private var studioMode: ExportStudioMode = .imageFigure
    @ViewState private var stageTab: ExportStageTab = .crop
    @ViewState private var scope: ExportCropScope = .full
    @ViewState private var aspectPreset: ExportAspectPreset = .free
    @ViewState private var cropX: Int = 0
    @ViewState private var cropY: Int = 0
    @ViewState private var cropW: Int = 100
    @ViewState private var cropH: Int = 100

    @ViewState private var layout: ExportLayout = .composite
    @ViewState private var format: ExportFormat = .png
    @ViewState private var labelSize: ExportLabelSize = .standard
    @ViewState private var showScaleBar = true
    @ViewState private var scaleBarCorner: ExportScaleBarCorner = .bottomRight
    @ViewState private var showScaleBarLabel = true
    @ViewState private var showChannelLegend = true
    @ViewState private var channelLegendCorner: ExportScaleBarCorner = .topLeft
    @ViewState private var customChannelNames: [Int: String] = [:]
    @ViewState private var showChannelLabels = true
    @ViewState private var splitGridVisibleOnly = true
    @ViewState private var splitGridIncludePartner = true
    @ViewState private var raw16PreserveAllChannels = false
    @ViewState private var showMasks = false
    @ViewState private var selectedMaskLayerID: UUID? = nil // nil = All Visible Layers
    @ViewState private var maskRenderStyle: Int = UserDefaults.standard.integer(forKey: "FGExportMaskStyle")
    @ViewState private var showManagedROIs = false
    @ViewState private var showROILabels = true
    @ViewState private var showThreshold = false
    @ViewState private var showRuler = false
    @ViewState private var showSpotiflow = false
    @ViewState private var showStitchSeams = false
    @ViewState private var showClipOverlay = false
    @ViewState private var outputScale: Int = 1
    @ViewState private var maxOutputEdge: Int? = nil
    @ViewState private var dpi: Int = 300
    @ViewState private var saveRecipeSidecar = false

    // Data & Stats Bundle Mode state
    @ViewState private var selectedDataKinds: Set<DataStatsDatasetKind> = Set(DataStatsDatasetKind.allCases)
    @ViewState private var previouslyAvailableKinds: Set<DataStatsDatasetKind> = []
    @ViewState private var previewDataKind: DataStatsDatasetKind = .roiMeasurements
    @ViewState private var includeTidyLongFormROI = false
    @ViewState private var includeManifestJSON = true
    @ViewState private var dataPreviewText: String = ""
    @ViewState private var dataPreviewSortSpec: ScientificSortSpec? = nil
    @ViewState private var lastPreviewDataKind: DataStatsDatasetKind = .roiMeasurements
    @ViewState private var isBuildingDataPreview = false
    @ViewState private var showROISnapPopover = false

    // Shared Summary & Spatial Compartment UI state (backed directly by AppModel!)
    @ViewState private var showExportSummaryTable = false
    @ViewState private var cachedAvailability: [DataDatasetAvailability] = []
    @ViewState private var cachedCustomSummary: SummaryTableResult? = nil
    @ViewState private var lastComputedCompSignature: String = ""

    @ViewState private var basePreviewImage: CGImage?
    @ViewState private var outputPreviewImage: CGImage?
    @ViewState private var isRenderingPreview = false
    @ViewState private var isExporting = false
    @ViewState private var isTrimmingBorders = false
    @ViewState private var statusBanner: String?
    @ViewState private var errorBanner: String?
    @ViewState private var previewToken = 0
    @ViewState private var basePreviewToken = 0
    @ViewState private var dataPreviewToken = 0
    @ViewState private var displayRefreshToken = 0

    // Interactive drag state for the crop box on the stage
    private enum DragMode {
        case move
        case topLeft, topRight, bottomLeft, bottomRight
        case drawNew(anchorX: Double, anchorY: Double)
    }
    @ViewState private var activeDrag: DragMode?
    @ViewState private var dragStartCrop: ExportCropRect?

    private var previewOptionsTrigger: String {
        "\(stageTab.rawValue)|\(layout.rawValue)|\(format.rawValue)|\(labelSize.rawValue)|\(showScaleBar)|\(scaleBarCorner.rawValue)|\(showScaleBarLabel)|\(showChannelLegend)|\(channelLegendCorner.rawValue)|\(customChannelNames)|\(showChannelLabels)|\(splitGridVisibleOnly)|\(splitGridIncludePartner)|\(showMasks)|\(selectedMaskLayerID?.uuidString ?? "all")|\(maskRenderStyle)|\(showManagedROIs)|\(showROILabels)|\(showThreshold)|\(showRuler)|\(showSpotiflow)|\(showStitchSeams)|\(showClipOverlay)|\(outputScale)|\(maxOutputEdge ?? -1)"
    }

    private var liveOverlayModelTrigger: String {
        let rStr = model.ruler.map {
            String(format: "%.1f,%.1f-%.1f,%.1f,%d", Double($0.start.x), Double($0.start.y), Double($0.end.x), Double($0.end.y), model.rulerLineWidthPx)
        } ?? "none"
        let colocStr = model.lastColocalization.map { String(format: "%.4f", $0.pearsonR) } ?? "none"
        let tsStr = model.timeSeriesProfile.map { "\($0.frameCount)" } ?? "none"
        return "\(model.thresholdEnabled)|\(model.thresholdChannelIndex)|\(model.thresholdLower)|\(model.thresholdUpper)|\(rStr)|\(String(format: "%.3f", model.spotProbThreshold))|\(model.compareMode.rawValue)|\(model.compareGeneration)|\(colocStr)|\(tsStr)"
    }

    private var compartmentInputSignature: String {
        let cfg = model.compartmentConfig
        let spotSel = cfg.selectedSpotLayerIDs.map { $0.sorted().joined(separator: ",") } ?? "all"
        let maskSel = cfg.selectedMaskLayerIDs.map { $0.map(\.uuidString).sorted().joined(separator: ",") } ?? "all"
        let roiSel = cfg.selectedROIIDs.map { $0.map(\.uuidString).sorted().joined(separator: ",") } ?? "all"
        let compKey = "\(cfg.primaryMaskLayerID?.uuidString ?? "auto")|\(cfg.secondaryMaskLayerID?.uuidString ?? "none")|\(cfg.rule.rawValue)|\(cfg.clampedRimWidthPx)|\(cfg.restrictToROIs)"
        let maskSig = model.maskLayers.map {
            "\($0.id.uuidString):\($0.name):\($0.activeObjectCount):\($0.excludedCellIDs.count):\($0.flaggedCellIDs.count)"
        }.joined(separator: ",")
        let spotPerCh = model.spotChannelThresholds.keys.sorted().map {
            "\($0)=\(String(format: "%.2f", model.spotChannelThresholds[$0] ?? model.spotProbThreshold))"
        }.joined(separator: ";")
        let hiddenSpots = model.hiddenSpotChannels.sorted().joined(separator: ",")
        let visROIs = model.managedROIs.map { "\($0.id.uuidString):\($0.isVisible ? 1 : 0)" }.joined(separator: ",")
        let imgVis = model.spotSyncWithImageChannels
            ? (model.bundle?.channels.map { $0.display.isVisible ? "1" : "0" }.joined() ?? "")
            : "indep"
        return "\(model.textureGeneration)|\(model.maskLayerVersionToken)|\(model.roiGeometryRevision)|\(model.showRaw ? 1 : 0)|\(compKey)|\(spotSel)|\(maskSel)|\(roiSel)|\(maskSig)|\(model.allSpotiflowRuns.count)|\(model.effectiveSpotiflow?.totalCount ?? -1)|\(String(format: "%.3f", model.spotProbThreshold))|\(spotPerCh)|\(hiddenSpots)|\(model.spotCellFilter.rawValue)|\(model.spotSyncWithImageChannels)|\(imgVis)|\(visROIs)"
    }

    private var dataPreviewTrigger: String {
        let sumCfg = model.sharedSummaryConfig
        let sumMetrics = sumCfg.effectiveMetrics.map(\.rawValue).joined(separator: ",")
        let sumCh = sumCfg.selectedChannelLabels.map { $0.sorted().joined(separator: ",") } ?? "all"
        let sumKey = "\(sumCfg.grouping.rawValue)|\(sumMetrics)|\(sumCfg.includeGeometry)|\(sumCfg.includeIntensity)|\(sumCfg.includeSpots)|\(sumCh)"
        let activeFlaggedCount = model.activeMaskLayer?.flaggedCellIDs.count ?? 0
        let activeExcludedCount = model.activeMaskLayer?.excludedCellIDs.count ?? 0
        return "\(previewDataKind.rawValue)|\(includeTidyLongFormROI)|\(model.roiMeasurements.count)|\(model.lastMaskStats?.objectCount ?? -1)|\(model.maskStatsScope.rawValue)|\(activeFlaggedCount)|\(activeExcludedCount)|\(String(format: "%.2f", model.spotOverlapRadiusPx))|\(model.cachedInlineSpotPSFResults.count)|\(model.lastColocalization?.pearsonR ?? -999)|\(model.lastParticleSummary?.particleCount ?? -1)|\(model.timeSeriesProfile?.frameCount ?? -1)|\(sumKey)|\(compartmentInputSignature)"
    }

    var body: some View {
        attachSecondaryObservers(attachPrimaryObservers(rootContent))
    }

    private var rootContent: some View {
        VStack(spacing: 0) {
            headerBar
            Rectangle().fill(Darkroom.hairline).frame(height: 1)
            if let bundle = model.bundle {
                if studioMode == .imageFigure {
                    HStack(spacing: 0) {
                        leftStage(bundle: bundle)
                            .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
                            .clipped()
                        Rectangle().fill(Darkroom.hairline).frame(width: 1)
                        rightControls(bundle: bundle)
                            .frame(width: 356)
                            .clipped()
                    }
                } else {
                    dataBundleWorkspace(bundle: bundle)
                        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
                        .clipped()
                }
            } else {
                Text("Open an image to export.")
                    .font(.system(size: 13))
                    .foregroundStyle(Darkroom.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Darkroom.sidebar)
        .preferredColorScheme(.dark)
        .onAppear { bootstrap() }
    }

    private func attachPrimaryObservers<V: View>(_ content: V) -> some View {
        content
            .onChange(of: model.exportRequestToken) { _, _ in
                applyPendingExportRequest()
            }
            .onChange(of: model.displayRevision) { _, _ in
                handleDisplayRevisionChange()
            }
            .onChange(of: studioMode) {
                if studioMode == .dataStats {
                    syncNewlyAvailableDataKinds()
                    refreshDataPreview()
                } else if stageTab == .preview {
                    scheduleOutputPreview()
                }
            }
            .onChange(of: model.textureGeneration) {
                guard let b = model.bundle else { return }
                refreshBasePreviewImage(bundle: b, triggerOutputPreviewWhenDone: true)
                syncNewlyAvailableDataKinds()
                if studioMode == .dataStats { refreshDataPreview() }
            }
            .onChange(of: model.managedROIs.count) {
                if model.managedROIs.isEmpty { showManagedROIs = false }
                syncNewlyAvailableDataKinds()
                if studioMode == .imageFigure { scheduleOutputPreview() } else { refreshDataPreview() }
            }
            .onChange(of: model.roiGeometryRevision) { _, _ in
                syncNewlyAvailableDataKinds()
                if studioMode == .imageFigure {
                    if showManagedROIs { scheduleOutputPreview() }
                } else {
                    refreshDataPreview()
                }
            }
    }

    private func attachSecondaryObservers<V: View>(_ content: V) -> some View {
        content
            .onChange(of: model.maskLayers.count) {
                handleMaskLayerChange()
            }
            .onChange(of: model.maskLayerVersionToken) { _, _ in
                handleMaskLayerChange()
            }
            .onChange(of: liveOverlayModelTrigger) { _, _ in
                if !model.thresholdEnabled { showThreshold = false }
                if model.ruler == nil { showRuler = false }
                syncNewlyAvailableDataKinds()
                if studioMode == .imageFigure {
                    if let b = model.bundle {
                        refreshBasePreviewImage(bundle: b, triggerOutputPreviewWhenDone: true)
                    }
                } else {
                    refreshDataPreview()
                }
            }
            .onChange(of: selectedMaskLayerID) { _, _ in
                guard let b = model.bundle, showMasks else { return }
                refreshBasePreviewImage(bundle: b, triggerOutputPreviewWhenDone: true)
            }
            .onChange(of: previewOptionsTrigger) {
                UserDefaults.standard.set(maskRenderStyle, forKey: "FGExportMaskStyle")
                if stageTab == .preview { scheduleOutputPreview() }
            }
            .onChange(of: dataPreviewTrigger) {
                reconcileDataSelections()
                if previewDataKind != lastPreviewDataKind {
                    dataPreviewSortSpec = nil
                    lastPreviewDataKind = previewDataKind
                }
                if studioMode == .dataStats {
                    refreshDataPreview()
                } else {
                    syncNewlyAvailableDataKinds()
                }
            }
    }

    private func handleDisplayRevisionChange() {
        guard model.bundle != nil else { return }
        displayRefreshToken += 1
        let tok = displayRefreshToken
        Task {
            try? await Task.sleep(for: .milliseconds(80))
            await MainActor.run {
                guard displayRefreshToken == tok, let cur = model.bundle else { return }
                refreshBasePreviewImage(bundle: cur, triggerOutputPreviewWhenDone: true)
                if studioMode == .dataStats { refreshDataPreview() }
            }
        }
    }

    private func handleMaskLayerChange() {
        reconcileSelectedMaskLayerID()
        guard let b = model.bundle else { return }
        refreshBasePreviewImage(bundle: b, triggerOutputPreviewWhenDone: true)
        syncNewlyAvailableDataKinds()
        if studioMode == .dataStats { refreshDataPreview() }
    }

    // MARK: - Header with Mode Switcher

    private var availableTabularDatasetCount: Int {
        if !cachedAvailability.isEmpty {
            return cachedAvailability.filter { $0.isAvailable && $0.kind.isTabular }.count
        }
        guard let b = model.bundle else { return 0 }
        var count = 0
        let hasROIs = !model.effectiveExportROIs().filter(\.isVisible).isEmpty || !model.roiMeasurements.isEmpty
        let hasMasks = !model.maskLayers.isEmpty || b.hasMaskOverlay || b.isLabelMask
        let hasSpots = !(model.effectiveSpotiflow?.spots.isEmpty ?? true) || !model.allSpotiflowRuns.isEmpty
        if hasROIs { count += 1 }
        if hasMasks { count += 1 }
        if hasSpots { count += 1 }
        if hasROIs || hasMasks || hasSpots || (model.lastParticleSummary?.particleCount ?? 0) > 0 { count += 1 } // custom summary
        if model.lastColocalization != nil { count += 1 }
        if (model.lineProfile?.points.count ?? 0) > 0 { count += 1 }
        if (model.timeSeriesProfile?.frameCount ?? 0) >= 2 { count += 1 }
        if (model.lastParticleSummary?.particleCount ?? 0) > 0 { count += 1 }
        return count
    }

    private var headerBar: some View {
        HStack(spacing: 10) {
            Image(systemName: studioMode == .imageFigure ? "crop.rotate" : "tablecells.badge.ellipsis")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(WorkbenchPalette.emerald)
            VStack(alignment: .leading, spacing: 1) {
                Text("Export")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(Darkroom.text)
                if let b = model.bundle {
                    Text(verbatim: "\(b.title) · \(b.width) × \(b.height) px\(b.hasValidCalibration ? String(format: " · %.3f µm/px", b.physicalSizeXUm ?? 0) : "")")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(Darkroom.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .frame(minWidth: 0, alignment: .leading)

            Divider().frame(height: 18).overlay(Darkroom.hairline)

            // Mode Switcher: Image | Measurements (N)
            HStack(spacing: 4) {
                Button {
                    studioMode = .imageFigure
                } label: {
                    Label("Image", systemImage: "photo")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: studioMode == .imageFigure))

                let nAvail = availableTabularDatasetCount
                Button {
                    studioMode = .dataStats
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "tablecells")
                        Text("Measurements")
                        Text(verbatim: "\(nAvail)")
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Capsule().fill(studioMode == .dataStats ? Color.black.opacity(0.22) : (nAvail > 0 ? WorkbenchPalette.emerald.opacity(0.20) : Color.white.opacity(0.08))))
                    }
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: studioMode == .dataStats))
            }

            Spacer()
            if let msg = statusBanner {
                Text(verbatim: msg)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(WorkbenchPalette.emerald)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(Capsule().fill(WorkbenchPalette.emerald.opacity(0.14)))
                    .lineLimit(1)
            }
            if let err = errorBanner {
                Text(verbatim: err)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(Darkroom.clipRed)
                    .lineLimit(1)
            }
            Button {
                model.toggleSubwindowFloating(.exportStudio)
            } label: {
                let isPinned = model.isSubwindowFloating(.exportStudio)
                Image(systemName: isPinned ? "pin.fill" : "pin")
                    .font(.system(size: 10.5))
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, active: model.isSubwindowFloating(.exportStudio)))
            .help(model.isSubwindowFloating(.exportStudio) ? "Unpin Export window" : "Pin Export above canvas")

            Button("Done") { model.closeSubwindow(.exportStudio) }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .keyboardShortcut(.cancelAction)
                .help("Close Export (Esc)")
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
    }

    // MARK: - Left Interactive Stage (Image Figure Mode)

    private func compactScopeLabel(_ s: ExportCropScope) -> String {
        switch s {
        case .full: return "Full"
        case .viewport: return "View"
        case .cell: return "Cell"
        case .custom: return "Custom"
        }
    }

    private func compactStageTabLabel(_ tab: ExportStageTab) -> String {
        switch tab {
        case .crop: return "Crop"
        case .preview: return "Preview"
        }
    }

    private func leftStage(bundle: ChannelBundle) -> some View {
        VStack(spacing: 0) {
            // Top stage toolbar: Crop Scope + Managed ROI snap popover + 3D Z shortcut + Stage Mode
            HStack(spacing: 6) {
                HStack(spacing: 3) {
                    ForEach(ExportCropScope.allCases) { s in
                        let enabled = isScopeEnabled(s, bundle: bundle)
                        Button(compactScopeLabel(s)) {
                            applyScope(s, bundle: bundle)
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: scope == s))
                        .disabled(!enabled)
                        .help("Crop scope: \(s.rawValue)")
                    }
                }

                if !model.managedROIs.isEmpty {
                    Button {
                        showROISnapPopover.toggle()
                    } label: {
                        HStack(spacing: 3) {
                            Text("ROI")
                            Image(systemName: "chevron.down").font(.system(size: 7.5, weight: .bold))
                        }
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: showROISnapPopover))
                    .help("Snap crop box directly to any Managed ROI's exact bounding box")
                    .popover(isPresented: $showROISnapPopover, arrowEdge: .bottom) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("SNAP TO MANAGED ROI")
                                .font(.system(size: 9, weight: .bold, design: .rounded))
                                .tracking(0.6)
                                .foregroundStyle(Darkroom.tertiary)
                                .padding(.bottom, 2)
                            ScrollView {
                                VStack(alignment: .leading, spacing: 3) {
                                    ForEach(model.managedROIs) { roi in
                                        Button {
                                            snapCrop(to: roi.bounds, bundle: bundle)
                                            showROISnapPopover = false
                                        } label: {
                                            HStack(spacing: 6) {
                                                Text(verbatim: roi.name)
                                                    .font(.system(size: 11, weight: .medium))
                                                    .foregroundStyle(Darkroom.text)
                                                    .lineLimit(1)
                                                Spacer(minLength: 8)
                                                Text(verbatim: "\(Int(roi.bounds.width.rounded()))×\(Int(roi.bounds.height.rounded())) px")
                                                    .font(.system(size: 9.5, design: .monospaced))
                                                    .foregroundStyle(Darkroom.tertiary)
                                            }
                                            .padding(.horizontal, 7).padding(.vertical, 4)
                                            .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }
                            .frame(maxHeight: 220)
                        }
                        .padding(10)
                        .frame(width: 236)
                        .background(Darkroom.card)
                    }
                }

                if !bundle.isLabelMask {
                    Button {
                        guard !isTrimmingBorders else { return }
                        isTrimmingBorders = true
                        let expectedWidth = bundle.width
                        let expectedHeight = bundle.height
                        model.computeBlackBorderCrop { analysis in
                            isTrimmingBorders = false
                            guard let analysis,
                                  let latest = model.bundle,
                                  latest.width == expectedWidth, latest.height == expectedHeight else { return }
                            if analysis.hasBlackBorders {
                                let r = analysis.cropRect
                                snapCrop(to: CGRect(x: r.x, y: r.y, width: r.width, height: r.height), bundle: latest)
                                let msg = "Trimmed black borders: \(analysis.summaryText)"
                                statusBanner = msg
                                model.flashStatus(msg)
                            } else {
                                let msg = "No black stitch borders detected"
                                statusBanner = msg
                                model.flashStatus(msg)
                            }
                        }
                    } label: {
                        if isTrimmingBorders {
                            ProgressView().controlSize(.mini)
                        } else {
                            Label("Trim", systemImage: "crop.rotate")
                        }
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .fixedSize()
                    .disabled(isTrimmingBorders)
                    .help("Detect and snap export crop to the largest interior rectangle with no black stitched border pixels")
                }

                if model.canOpenZOrtho {
                    Button {
                        if isCropped(bundle: bundle) {
                            let crop = currentCropRect(for: bundle)
                            model.openZOrthoForCropRect(crop, title: "Cropped ROI (\(crop.width)×\(crop.height))")
                        } else {
                            let side = min(320, min(bundle.width, bundle.height))
                            let cx = max(0, (bundle.width - side) / 2)
                            let cy = max(0, (bundle.height - side) / 2)
                            let centerCrop = ExportCropRect(x: cx, y: cy, width: side, height: side)
                            model.openZOrthoForCropRect(centerCrop, title: "Center \(side)×\(side) px")
                        }
                    } label: {
                        Label("3D Z", systemImage: "cube")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .help("Inspect this exact cropped region (or image center) in 3D orthogonal XY/XZ/YZ")
                }
                Spacer(minLength: 4)
                HStack(spacing: 3) {
                    ForEach(ExportStageTab.allCases) { tab in
                        Button(compactStageTabLabel(tab)) {
                            stageTab = tab
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: stageTab == tab))
                        .help(tab.rawValue)
                    }
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(Color.black.opacity(0.24))

            // Main Canvas
            ZStack {
                Darkroom.canvas
                if stageTab == .crop {
                    cropStageCanvas(bundle: bundle)
                } else {
                    outputPreviewCanvas(bundle: bundle)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Rectangle().fill(Darkroom.hairline).frame(height: 1)

            // Bottom quick crop bar (aspect ratio + physical dimensions readout)
            HStack(spacing: 10) {
                if stageTab == .crop {
                    Text("Aspect")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Darkroom.tertiary)
                    HStack(spacing: 3) {
                        ForEach(ExportAspectPreset.allCases) { preset in
                            Button(preset.rawValue) {
                                aspectPreset = preset
                                enforceAspect(preset, bundle: bundle)
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: aspectPreset == preset))
                        }
                    }
                    Button("Center") {
                        cropX = max(0, (bundle.width - cropW) / 2)
                        cropY = max(0, (bundle.height - cropH) / 2)
                        scope = currentCropRect(for: bundle).coversFullImage(width: bundle.width, height: bundle.height) ? .full : .custom
                        scheduleOutputPreview()
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .help("Center the current crop box on the image")
                } else {
                    Text(verbatim: outputSummaryLine(bundle: bundle))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(Darkroom.secondary)
                }
                Spacer()
                Text(verbatim: cropDimensionReadout(bundle: bundle))
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(isCropped(bundle: bundle) ? WorkbenchPalette.emerald : Darkroom.secondary)
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(Darkroom.sidebar)
        }
    }

    private func cropStageCanvas(bundle: ChannelBundle) -> some View {
        GeometryReader { geo in
            if let img = basePreviewImage {
                let aspect = CGFloat(bundle.width) / max(1, CGFloat(bundle.height))
                let availW = max(1, geo.size.width - 28)
                let availH = max(1, geo.size.height - 28)
                let drawW = (availW / availH > aspect) ? availH * aspect : availW
                let drawH = drawW / aspect
                let ox = (geo.size.width - drawW) / 2
                let oy = (geo.size.height - drawH) / 2
                let imgRect = CGRect(x: ox, y: oy, width: drawW, height: drawH)

                let crop = currentCropRect(for: bundle)
                let scaleX = drawW / CGFloat(max(1, bundle.width))
                let scaleY = drawH / CGFloat(max(1, bundle.height))
                let boxRect = CGRect(
                    x: ox + CGFloat(crop.x) * scaleX,
                    y: oy + CGFloat(crop.y) * scaleY,
                    width: CGFloat(crop.width) * scaleX,
                    height: CGFloat(crop.height) * scaleY
                )

                ZStack(alignment: .topLeading) {
                    Image(decorative: img, scale: 1.0)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: drawW, height: drawH)
                        .position(x: geo.size.width / 2, y: geo.size.height / 2)

                    Canvas { ctx, _ in
                        var maskPath = Path()
                        maskPath.addRect(imgRect)
                        maskPath.addRect(boxRect)
                        ctx.fill(maskPath, with: .color(Color.black.opacity(0.56)), style: FillStyle(eoFill: true))

                        if !crop.coversFullImage(width: bundle.width, height: bundle.height) {
                            var grid = Path()
                            for frac in [1.0 / 3.0, 2.0 / 3.0] {
                                let gx = boxRect.minX + boxRect.width * frac
                                let gy = boxRect.minY + boxRect.height * frac
                                grid.move(to: CGPoint(x: gx, y: boxRect.minY))
                                grid.addLine(to: CGPoint(x: gx, y: boxRect.maxY))
                                grid.move(to: CGPoint(x: boxRect.minX, y: gy))
                                grid.addLine(to: CGPoint(x: boxRect.maxX, y: gy))
                            }
                            ctx.stroke(grid, with: .color(Color.white.opacity(0.20)), lineWidth: 0.75)
                        }

                        ctx.stroke(Path(boxRect), with: .color(Color.black.opacity(0.8)), lineWidth: 3)
                        ctx.stroke(Path(boxRect), with: .color(WorkbenchPalette.emerald), lineWidth: 1.6)

                        let r: CGFloat = 5
                        let corners = [
                            CGPoint(x: boxRect.minX, y: boxRect.minY),
                            CGPoint(x: boxRect.maxX, y: boxRect.minY),
                            CGPoint(x: boxRect.minX, y: boxRect.maxY),
                            CGPoint(x: boxRect.maxX, y: boxRect.maxY)
                        ]
                        for c in corners {
                            let hr = CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)
                            ctx.fill(Path(roundedRect: hr, cornerRadius: 2), with: .color(WorkbenchPalette.emerald))
                            ctx.stroke(Path(roundedRect: hr, cornerRadius: 2), with: .color(Color.black.opacity(0.85)), lineWidth: 1)
                        }
                    }
                    .allowsHitTesting(false)

                    Text("Drag handles to resize · Drag inside to move · Drag outside to redraw")
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(Darkroom.text.opacity(0.85))
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(Capsule().fill(Color.black.opacity(0.68)))
                        .padding(.leading, 14).padding(.top, 10)
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 1)
                        .onChanged { g in
                            handleCropDrag(g, imgRect: imgRect, boxRect: boxRect, bundle: bundle)
                        }
                        .onEnded { _ in
                            activeDrag = nil
                            dragStartCrop = nil
                            if stageTab == .preview { scheduleOutputPreview() }
                        }
                )
            } else {
                VStack(spacing: 8) {
                    ProgressView().controlSize(.regular)
                    Text("Preparing preview…")
                        .font(.system(size: 11))
                        .foregroundStyle(Darkroom.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func outputPreviewCanvas(bundle: ChannelBundle) -> some View {
        ZStack {
            if let out = outputPreviewImage {
                GeometryReader { geo in
                    let aspect = CGFloat(out.width) / max(1, CGFloat(out.height))
                    let availW = max(1, geo.size.width - 28)
                    let availH = max(1, geo.size.height - 28)
                    let drawW = (availW / availH > aspect) ? availH * aspect : availW
                    let drawH = drawW / aspect
                    Image(decorative: out, scale: 1.0)
                        .resizable()
                        .interpolation(outputScale > 1 ? .none : .high)
                        .frame(width: drawW, height: drawH)
                        .overlay(Rectangle().strokeBorder(Color.white.opacity(0.16), lineWidth: 1))
                        .position(x: geo.size.width / 2, y: geo.size.height / 2)
                }
            }
            if isRenderingPreview {
                VStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Rendering preview…")
                        .font(.system(size: 11))
                        .foregroundStyle(Darkroom.secondary)
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.black.opacity(0.76)))
            }
        }
    }

    // MARK: - Right Controls Sidebar (Image Figure Mode)

    private func rightControls(bundle: ChannelBundle) -> some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 11) {
                    cropNumericCard(bundle: bundle)
                    layoutCard(bundle: bundle)
                    formatCard(bundle: bundle)
                    if format != .rawTIFF16 {
                        overlaysCard(bundle: bundle)
                    } else {
                        VStack(alignment: .leading, spacing: 6) {
                            Label("Raw 16-bit TIFF", systemImage: "lock.shield")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(Darkroom.amber)
                            Text("Exports raw uint16 intensities with ImageJ display metadata. Visual overlays are omitted.")
                                .font(.system(size: 9.5))
                                .foregroundStyle(Darkroom.tertiary)
                                .fixedSize(horizontal: false, vertical: true)
                            Toggle("Include Hidden Channels", isOn: $raw16PreserveAllChannels)
                                .toggleStyle(.checkbox)
                                .font(.system(size: 11))
                                .padding(.top, 2)
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Darkroom.card))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Darkroom.amber.opacity(0.28)))
                    }
                    sidecarCard
                }
                .padding(12)
            }
            .scrollIndicators(.never)

            Rectangle().fill(Darkroom.hairline).frame(height: 1)

            // Action Footer
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: outputSummaryLine(bundle: bundle))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Darkroom.secondary)
                    .lineLimit(2)

                HStack(spacing: 8) {
                    let copied = statusBanner?.hasPrefix("Copied") == true
                    let copyTitle = copied
                        ? (format == .rawTIFF16 ? "Copied 8-bit PNG" : "Copied PNG")
                        : (format == .rawTIFF16 ? "Copy 8-bit PNG" : "Copy PNG")
                    Button {
                        copyConfiguredToClipboard(bundle: bundle)
                    } label: {
                        Label(copyTitle, systemImage: copied ? "checkmark" : "doc.on.doc")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: false, active: copied))
                    .keyboardShortcut("c", modifiers: [.command, .shift])
                    .disabled(isExporting)
                    .help(format == .rawTIFF16
                          ? "Copy 8-bit rendered PNG to clipboard (⇧⌘C); use Export for raw 16-bit TIFF"
                          : "Copy rendered PNG to clipboard (⇧⌘C)")

                    Button {
                        runExportSavePanel(bundle: bundle)
                    } label: {
                        if isExporting {
                            HStack(spacing: 5) {
                                ProgressView().controlSize(.mini)
                                Text("Exporting…")
                            }
                            .frame(maxWidth: .infinity)
                        } else {
                            Label(exportButtonTitle(bundle: bundle), systemImage: "square.and.arrow.up")
                                .frame(maxWidth: .infinity)
                        }
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: false, prominent: true))
                    .disabled(isExporting)
                }
            }
            .padding(12)
            .background(Darkroom.card.opacity(0.6))
        }
    }

    private func cropNumericCard(bundle: ChannelBundle) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("Crop Coordinates (px)")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Darkroom.secondary)
                Spacer()
                if isCropped(bundle: bundle) {
                    Button("Reset Full") { applyScope(.full, bundle: bundle) }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
                }
            }
            HStack(spacing: 6) {
                numField("X", value: $cropX, range: 0...max(0, bundle.width - 1), bundle: bundle)
                numField("Y", value: $cropY, range: 0...max(0, bundle.height - 1), bundle: bundle)
            }
            HStack(spacing: 6) {
                numField("W", value: $cropW, range: 8...max(8, bundle.width), bundle: bundle)
                numField("H", value: $cropH, range: 8...max(8, bundle.height), bundle: bundle)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Darkroom.card))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Darkroom.hairline))
    }

    private func numField(_ label: String, value: Binding<Int>, range: ClosedRange<Int>, bundle: ChannelBundle) -> some View {
        HStack(spacing: 4) {
            Text(verbatim: label)
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundStyle(Darkroom.tertiary)
                .frame(width: 14, alignment: .leading)
            TextField("", value: Binding(
                get: { value.wrappedValue },
                set: { newVal in
                    value.wrappedValue = min(max(newVal, range.lowerBound), range.upperBound)
                    clampCrop(bundle: bundle)
                    let nowFull = currentCropRect(for: bundle).coversFullImage(width: bundle.width, height: bundle.height)
                    scope = nowFull ? .full : .custom
                    if nowFull && layout == .figureInset { layout = .composite }
                    scheduleOutputPreview()
                }
            ), format: .number)
            .textFieldStyle(.plain)
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(Darkroom.text)
            .padding(.horizontal, 6).padding(.vertical, 3)
            .background(RoundedRectangle(cornerRadius: 4).fill(Color.black.opacity(0.32)))
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Darkroom.hairline))
        }
    }

    private func layoutCard(bundle: ChannelBundle) -> some View {
        let canSplit = !bundle.isLabelMask && (bundle.channels.count >= 2 || model.compareBundle != nil)
        let canPerChannel = bundle.channels.count >= 2 && !bundle.isLabelMask
        let hasDiff = (model.compareBundle != nil || bundle.hasAnyRawSibling)
            && (model.activeCompare == .difference || model.compareBundle != nil)
        let croppedNow = isCropped(bundle: bundle)
        let layouts: [ExportLayout] = {
            var list: [ExportLayout] = [.composite]
            if canSplit { list.append(.splitGrid) }
            list.append(.figureInset)
            if canPerChannel { list.append(.individualChannels) }
            if hasDiff { list.append(.stageDifference) }
            return list
        }()

        return VStack(alignment: .leading, spacing: 7) {
            Text("Figure Layout")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Darkroom.secondary)

            LazyVGrid(columns: [GridItem(.flexible(), spacing: 5), GridItem(.flexible(), spacing: 5)], spacing: 5) {
                ForEach(layouts) { l in
                    let disabled = (l == .figureInset && !croppedNow)
                        || (format == .rawTIFF16 && (l == .splitGrid || l == .figureInset || l == .stageDifference))
                    Button(l.rawValue) {
                        layout = l
                        if stageTab == .crop && l != .composite { stageTab = .preview }
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: layout == l))
                    .frame(maxWidth: .infinity)
                    .disabled(disabled)
                    .help(l == .figureInset && !croppedNow ? "Draw a crop box or select a cell/view/ROI to enable Overview + Zoom Inset" : "")
                }
            }

            if (layout == .splitGrid || layout == .individualChannels) && format != .rawTIFF16 {
                Toggle("Visible Channels Only", isOn: $splitGridVisibleOnly)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 10.5))
                if layout == .splitGrid && model.compareBundle != nil {
                    Toggle("Include Partner Channels", isOn: $splitGridIncludePartner)
                        .toggleStyle(.checkbox)
                        .font(.system(size: 10.5))
                }
            }

            if layout == .individualChannels {
                let visChs = splitGridVisibleOnly ? bundle.channels.filter(\.display.isVisible) : bundle.channels
                let chosen = visChs.isEmpty ? bundle.channels : visChs
                let rawNote = format == .rawTIFF16
                    ? "Writes one lossless 16-bit TIFF per selected channel."
                    : "Writes one file per channel (\(chosen.map(\.label).joined(separator: ", "))) plus a merged composite."
                Text(verbatim: rawNote)
                    .font(.system(size: 9.5))
                    .foregroundStyle(Darkroom.tertiary)
            } else if layout == .figureInset && !croppedNow {
                Text("Select a crop region (or Current View / Selected Cell / ROI) to create a side-by-side Overview + Zoom Inset figure.")
                    .font(.system(size: 9.5))
                    .foregroundStyle(Darkroom.tertiary)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Darkroom.card))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Darkroom.hairline))
    }

    private func formatCard(bundle: ChannelBundle) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Format & Resolution")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Darkroom.secondary)

            LazyVGrid(columns: [GridItem(.flexible(), spacing: 5), GridItem(.flexible(), spacing: 5)], spacing: 5) {
                ForEach(ExportFormat.allCases) { f in
                    Button(f.rawValue) {
                        format = f
                        if f == .rawTIFF16 && (layout == .splitGrid || layout == .figureInset || layout == .stageDifference) {
                            layout = .composite
                        }
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: format == f))
                    .frame(maxWidth: .infinity)
                }
            }
            Text(verbatim: format.subtitle)
                .font(.system(size: 9.5))
                .foregroundStyle(Darkroom.tertiary)

            if format != .rawTIFF16 {
                if layout != .figureInset {
                    HStack(spacing: 8) {
                        Text("Scale")
                            .font(.system(size: 10))
                            .foregroundStyle(Darkroom.secondary)
                        Spacer()
                        ForEach([1, 2, 3], id: \.self) { s in
                            Button("\(s)×") {
                                outputScale = s
                                if s > 1 { maxOutputEdge = nil }
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: outputScale == s))
                        }
                    }
                }

                HStack(spacing: 8) {
                    Text("Max Edge")
                        .font(.system(size: 10))
                        .foregroundStyle(Darkroom.secondary)
                    Spacer()
                    ForEach([(nil as Int?, "Native"), (2048, "2048"), (1024, "1024")], id: \.1) { opt in
                        Button(opt.1) {
                            maxOutputEdge = opt.0
                            if opt.0 != nil { outputScale = 1 }
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: maxOutputEdge == opt.0))
                    }
                }

                HStack(spacing: 8) {
                    Text("Print DPI")
                        .font(.system(size: 10))
                        .foregroundStyle(Darkroom.secondary)
                    Spacer()
                    ForEach([72, 300, 600], id: \.self) { d in
                        Button("\(d)") { dpi = d }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: dpi == d))
                    }
                }
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Darkroom.card))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Darkroom.hairline))
    }

    private func overlaysCard(bundle: ChannelBundle) -> some View {
        let hasMaskData = (!model.maskLayers.isEmpty || bundle.hasMaskOverlay) && !bundle.isLabelMask
        return VStack(alignment: .leading, spacing: 7) {
            Text("Annotations & Overlays")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Darkroom.secondary)

            // Label & Scale Size selector (Compact | Standard | Large (Talk))
            HStack(spacing: 5) {
                Text("Label Size")
                    .font(.system(size: 10))
                    .foregroundStyle(Darkroom.secondary)
                Spacer()
                ForEach(ExportLabelSize.allCases) { sz in
                    let short = sz == .large ? "Large" : sz.rawValue
                    Button(short) {
                        labelSize = sz
                        overlayControlToggled(bundle: bundle)
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: labelSize == sz))
                    .help("Proportional scale for scale bar, channel legend, badges & ROI labels (\(sz.rawValue))")
                }
            }

            if bundle.hasValidCalibration {
                Toggle("Calibrated Scale Bar", isOn: Binding(
                    get: { showScaleBar },
                    set: { showScaleBar = $0; overlayControlToggled(bundle: bundle) }
                ))
                .toggleStyle(.checkbox)
                .font(.system(size: 11))
                if showScaleBar {
                    HStack(spacing: 4) {
                        ForEach(ExportScaleBarCorner.allCases) { c in
                            let short: String = switch c {
                            case .bottomRight: "BR"
                            case .bottomLeft: "BL"
                            case .topRight: "TR"
                            case .topLeft: "TL"
                            }
                            Button(short) {
                                scaleBarCorner = c
                                overlayControlToggled(bundle: bundle)
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: scaleBarCorner == c))
                        }
                        Spacer()
                        Toggle("Label", isOn: Binding(
                            get: { showScaleBarLabel },
                            set: { showScaleBarLabel = $0; overlayControlToggled(bundle: bundle) }
                        ))
                        .toggleStyle(.checkbox)
                        .font(.system(size: 10.5))
                    }
                    .padding(.leading, 18)
                }
            }

            if !bundle.isLabelMask && !bundle.isStandardRGB {
                Toggle("Channel Legend (Color + Name)", isOn: Binding(
                    get: { showChannelLegend },
                    set: { showChannelLegend = $0; overlayControlToggled(bundle: bundle) }
                ))
                .toggleStyle(.checkbox)
                .font(.system(size: 11))
                if showChannelLegend {
                    HStack(spacing: 4) {
                        ForEach(ExportScaleBarCorner.allCases) { c in
                            let short: String = switch c {
                            case .bottomRight: "BR"
                            case .bottomLeft: "BL"
                            case .topRight: "TR"
                            case .topLeft: "TL"
                            }
                            Button(short) {
                                channelLegendCorner = c
                                overlayControlToggled(bundle: bundle)
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: channelLegendCorner == c))
                        }
                        Spacer()
                        if !customChannelNames.isEmpty {
                            Button("Reset") {
                                customChannelNames = [:]
                                overlayControlToggled(bundle: bundle)
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true))
                        }
                    }
                    .padding(.leading, 18)

                    VStack(spacing: 4) {
                        ForEach(Array(bundle.channels.enumerated()), id: \.element.id) { idx, ch in
                            if ch.display.isVisible {
                                let rgb = ch.display.representativeRGB()
                                HStack(spacing: 6) {
                                    Circle()
                                        .fill(Color(red: Double(rgb.r), green: Double(rgb.g), blue: Double(rgb.b)))
                                        .frame(width: 7, height: 7)
                                    TextField(ch.label, text: Binding(
                                        get: { customChannelNames[idx] ?? "" },
                                        set: { val in
                                            if val.isEmpty { customChannelNames.removeValue(forKey: idx) }
                                            else { customChannelNames[idx] = val }
                                            overlayControlToggled(bundle: bundle, switchToPreview: false)
                                        }
                                    ))
                                    .textFieldStyle(.plain)
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(Darkroom.text)
                                    .padding(.horizontal, 6).padding(.vertical, 2.5)
                                    .background(RoundedRectangle(cornerRadius: 4).fill(Color.black.opacity(0.32)))
                                    .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Darkroom.hairline))
                                }
                            }
                        }
                    }
                    .padding(.leading, 18)
                }
            }

            if layout == .splitGrid || layout == .figureInset {
                Toggle("Panel / Channel Labels", isOn: Binding(
                    get: { showChannelLabels },
                    set: { showChannelLabels = $0; overlayControlToggled(bundle: bundle) }
                ))
                .toggleStyle(.checkbox)
                .font(.system(size: 11))
            }

            if hasMaskData {
                let maskCountLabel = !model.maskLayers.isEmpty
                    ? "\(model.maskLayers.count) layer\(model.maskLayers.count == 1 ? "" : "s")"
                    : "\(bundle.maskCellCount) cells"
                Toggle("Segmentation Masks (\(maskCountLabel))", isOn: Binding(
                    get: { showMasks },
                    set: { showMasks = $0; overlayControlToggled(bundle: bundle, refreshBase: true) }
                ))
                .toggleStyle(.checkbox)
                .font(.system(size: 11))

                if showMasks && !model.maskLayers.isEmpty {
                    VStack(alignment: .leading, spacing: 5) {
                        Picker("Mask Layer", selection: $selectedMaskLayerID) {
                            Text("All Visible Layers").tag(UUID?.none)
                            ForEach(model.maskLayers) { layer in
                                Text("\(layer.name) (\(layer.objectCount))").tag(Optional(layer.id))
                            }
                        }
                        .labelsHidden()
                        .controlSize(.small)

                        HStack(spacing: 4) {
                            ForEach([(0, "Outline+Fill"), (1, "Outlines"), (2, "Solid")], id: \.0) { code, lbl in
                                Button(lbl) {
                                    maskRenderStyle = code
                                    overlayControlToggled(bundle: bundle, refreshBase: true)
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true, active: maskRenderStyle == code))
                            }
                        }
                    }
                    .padding(.leading, 18)
                }
            }

            if !model.managedROIs.isEmpty {
                Toggle("Managed ROIs (\(model.managedROIs.count))", isOn: Binding(
                    get: { showManagedROIs },
                    set: { showManagedROIs = $0; overlayControlToggled(bundle: bundle) }
                ))
                .toggleStyle(.checkbox)
                .font(.system(size: 11))
                if showManagedROIs {
                    Toggle("ROI Labels", isOn: Binding(
                        get: { showROILabels },
                        set: { showROILabels = $0; overlayControlToggled(bundle: bundle) }
                    ))
                    .toggleStyle(.checkbox)
                    .font(.system(size: 10.5))
                    .padding(.leading, 18)
                }
            }

            if model.thresholdEnabled {
                Toggle("Live Threshold Overlay", isOn: Binding(
                    get: { showThreshold },
                    set: { showThreshold = $0; overlayControlToggled(bundle: bundle, refreshBase: true) }
                ))
                .toggleStyle(.checkbox)
                .font(.system(size: 11))
            }

            if model.ruler != nil {
                Toggle("Ruler Line & Length", isOn: Binding(
                    get: { showRuler },
                    set: { showRuler = $0; overlayControlToggled(bundle: bundle) }
                ))
                .toggleStyle(.checkbox)
                .font(.system(size: 11))
            }

            if let sf = model.effectiveSpotiflow, !sf.spots.isEmpty {
                let pText = model.hasCustomPerChannelSpotThresholds ? "per-ch p" : String(format: "p ≥ %.2f", model.spotProbThreshold)
                Toggle("Spotiflow Spots (\(pText))", isOn: Binding(
                    get: { showSpotiflow },
                    set: { showSpotiflow = $0; overlayControlToggled(bundle: bundle, refreshBase: true) }
                ))
                .toggleStyle(.checkbox)
                .font(.system(size: 11))
            }

            if bundle.stitchOverlay != nil && (!isCropped(bundle: bundle) || layout == .figureInset) {
                Toggle("Stitching Seams & QC", isOn: Binding(
                    get: { showStitchSeams },
                    set: { showStitchSeams = $0; overlayControlToggled(bundle: bundle, refreshBase: true) }
                ))
                .toggleStyle(.checkbox)
                .font(.system(size: 11))
            }

            if !bundle.isLabelMask {
                Toggle("HiLo Clipping Overlay", isOn: Binding(
                    get: { showClipOverlay },
                    set: { showClipOverlay = $0; overlayControlToggled(bundle: bundle, refreshBase: true) }
                ))
                .toggleStyle(.checkbox)
                .font(.system(size: 11))
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Darkroom.card))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Darkroom.hairline))
    }

    private var sidecarCard: some View {
        VStack(alignment: .leading, spacing: 5) {
            Toggle("Save Display Recipe (.fieldglass.json)", isOn: $saveRecipeSidecar)
                .toggleStyle(.checkbox)
                .font(.system(size: 11))
            Text("Saves B/W, γ, and LUT settings beside the exported image.")
                .font(.system(size: 9.5))
                .foregroundStyle(Darkroom.tertiary)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Darkroom.card))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Darkroom.hairline))
    }

    // MARK: - Data & Stats Bundle Mode Workspace

    private struct ParsedTSVPreview {
        let columns: [ScientificTableColumn]
        let rows: [ScientificTableRow]
        let headerNotes: [String]
        let footerNote: String?
        let plainMessage: String?
    }

    private static func parseTSVPreview(_ raw: String) -> ParsedTSVPreview {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return ParsedTSVPreview(columns: [], rows: [], headerNotes: [], footerNote: nil, plainMessage: nil)
        }
        let allLines = raw.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var headerNotes: [String] = []
        var footerNote: String? = nil
        var dataLines: [String] = []

        for line in allLines {
            let t = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if t.isEmpty { continue }
            if t.hasPrefix("#") {
                headerNotes.append(String(t.dropFirst()).trimmingCharacters(in: .whitespaces))
            } else if t.hasPrefix("…") {
                footerNote = t
            } else {
                dataLines.append(line)
            }
        }

        guard let headerLine = dataLines.first, headerLine.contains("\t") else {
            return ParsedTSVPreview(
                columns: [],
                rows: [],
                headerNotes: headerNotes,
                footerNote: footerNote,
                plainMessage: dataLines.joined(separator: "\n")
            )
        }

        let headers = headerLine.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
        let bodyRowsRaw: [[String]] = dataLines.dropFirst().map { line in
            line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
        }

        // Auto-detect numeric columns across first 50 rows for exact numeric sorting & right-alignment
        var isNumericCol = [Bool](repeating: false, count: headers.count)
        for c in 0..<headers.count {
            var sawNonEmpty = false
            var allNumeric = true
            for row in bodyRowsRaw.prefix(50) {
                guard c < row.count else { continue }
                let val = row[c].trimmingCharacters(in: .whitespaces)
                if val.isEmpty || val == "—" { continue }
                sawNonEmpty = true
                if Double(val) == nil {
                    allNumeric = false
                    break
                }
            }
            isNumericCol[c] = sawNonEmpty && allNumeric
        }

        let columns: [ScientificTableColumn] = headers.enumerated().map { idx, title in
            let numeric = isNumericCol[idx]
            let estimatedW: CGFloat = min(180, max(64, CGFloat(title.count) * 7.2 + 24))
            let width: ScientificColumnWidth = (idx == 0 && !numeric)
                ? .flexible(min: max(92, estimatedW), ideal: max(116, estimatedW), max: 220)
                : .fixed(estimatedW)
            return ScientificTableColumn(
                id: "col_\(idx)",
                title: title,
                width: width,
                alignment: numeric ? .trailing : .leading,
                isSortable: true
            )
        }

        let rows: [ScientificTableRow] = bodyRowsRaw.enumerated().map { rIdx, fields in
            var cells: [String: ScientificCellContent] = [:]
            cells.reserveCapacity(headers.count)
            for c in 0..<headers.count {
                let rawVal = c < fields.count ? fields[c] : ""
                let numeric = isNumericCol[c]
                if rawVal.isEmpty {
                    cells["col_\(c)"] = .dash
                } else {
                    cells["col_\(c)"] = ScientificCellContent(
                        rawVal,
                        textColor: (c == 0 || numeric) ? Darkroom.text : Darkroom.secondary,
                        isMonospaced: numeric,
                        isBold: c == 0,
                        sortNumber: numeric ? Double(rawVal) : nil
                    )
                }
            }
            return ScientificTableRow(id: "r_\(rIdx)", cells: cells)
        }

        return ParsedTSVPreview(
            columns: columns,
            rows: rows,
            headerNotes: headerNotes,
            footerNote: footerNote,
            plainMessage: nil
        )
    }

    private func effectiveMaskLayersForUI(bundle: ChannelBundle) -> [SegmentationMaskLayer] {
        if !model.maskLayers.isEmpty { return model.maskLayers }
        if let input = ExportDataBridge.buildInput(from: model) {
            return DataStatsExporter.effectiveMaskLayers(for: input)
        }
        return []
    }

    private func effectivePrimaryMaskID(from layers: [SegmentationMaskLayer]) -> UUID? {
        guard !layers.isEmpty else { return nil }
        let eligible: [SegmentationMaskLayer] = {
            if let sel = model.compartmentConfig.selectedMaskLayerIDs {
                let kept = layers.filter { sel.contains($0.id) }
                if !kept.isEmpty { return kept }
            }
            return layers
        }()
        if let pid = model.compartmentConfig.primaryMaskLayerID, eligible.contains(where: { $0.id == pid }) {
            return pid
        }
        return eligible.first?.id
    }

    private func effectiveSecondaryMaskID(from layers: [SegmentationMaskLayer], primaryID: UUID?) -> UUID? {
        guard let sid = model.compartmentConfig.secondaryMaskLayerID, sid != primaryID else { return nil }
        let eligible: [SegmentationMaskLayer] = {
            if let sel = model.compartmentConfig.selectedMaskLayerIDs {
                let kept = layers.filter { sel.contains($0.id) }
                if !kept.isEmpty { return kept }
            }
            return layers
        }()
        return eligible.contains(where: { $0.id == sid }) ? sid : nil
    }

    private func buildCompartmentConfig(effectiveMasks: [SegmentationMaskLayer]) -> CompartmentSelectionConfig? {
        guard !effectiveMasks.isEmpty else { return nil }
        let cfg = model.compartmentConfig
        let pID = effectivePrimaryMaskID(from: effectiveMasks)
        let sID = effectiveSecondaryMaskID(from: effectiveMasks, primaryID: pID)
        var effectiveRule = cfg.rule
        if effectiveRule.requiresSecondaryMask && sID == nil {
            effectiveRule = .insidePrimary
        }
        return CompartmentSelectionConfig(
            primaryMaskLayerID: pID,
            secondaryMaskLayerID: sID,
            rule: effectiveRule,
            rimWidthPx: cfg.clampedRimWidthPx,
            restrictToROIs: cfg.restrictToROIs,
            selectedROIIDs: cfg.selectedROIIDs,
            selectedSpotLayerIDs: cfg.selectedSpotLayerIDs,
            selectedMaskLayerIDs: cfg.selectedMaskLayerIDs
        )
    }

    private func reconcileDataSelections() {
        var cfg = model.compartmentConfig
        let original = cfg

        let spotIDs = Set(model.allSpotiflowRuns.map(\.id))
        if let sel = cfg.selectedSpotLayerIDs {
            let kept = sel.intersection(spotIDs)
            cfg.selectedSpotLayerIDs = (kept.isEmpty || kept.count == spotIDs.count) ? nil : kept
        }

        let maskIDs = Set(model.maskLayers.map(\.id))
        if let sel = cfg.selectedMaskLayerIDs {
            let kept = sel.intersection(maskIDs)
            cfg.selectedMaskLayerIDs = (kept.isEmpty || kept.count == maskIDs.count) ? nil : kept
        }

        let visibleROIIDs = Set(model.effectiveExportROIs().filter(\.isVisible).map(\.id))
        if let sel = cfg.selectedROIIDs {
            let kept = sel.intersection(visibleROIIDs)
            cfg.selectedROIIDs = (kept.isEmpty || kept.count == visibleROIIDs.count) ? nil : kept
        }
        if visibleROIIDs.isEmpty {
            cfg.restrictToROIs = false
        }

        if let pid = cfg.primaryMaskLayerID, !maskIDs.contains(pid) {
            cfg.primaryMaskLayerID = nil
        }
        if let sid = cfg.secondaryMaskLayerID, !maskIDs.contains(sid) || sid == cfg.primaryMaskLayerID {
            cfg.secondaryMaskLayerID = nil
        }
        if cfg.secondaryMaskLayerID == nil && cfg.rule.requiresSecondaryMask {
            cfg.rule = .insidePrimary
        }

        if cfg != original {
            model.compartmentConfig = cfg
        }
    }

    private func dataBundleWorkspace(bundle: ChannelBundle) -> some View {
        let effectiveMasks = effectiveMaskLayersForUI(bundle: bundle)
        let visibleROIs = model.effectiveExportROIs().filter(\.isVisible)
        let hiddenROICount = max(0, model.managedROIs.count - model.managedROIs.filter(\.isVisible).count)
        let checklistItems = cachedAvailability.filter { $0.kind != .manifest }
        let checkedTabularCount = checklistItems.filter { $0.isAvailable && $0.kind.isTabular && selectedDataKinds.contains($0.kind) }.count
        let checkedExportCount = checklistItems.filter { $0.isAvailable && selectedDataKinds.contains($0.kind) }.count + (includeManifestJSON ? 1 : 0)
        let hasAnyTabularDataset = checklistItems.isEmpty
            ? (availableTabularDatasetCount > 0)
            : checklistItems.contains { $0.isAvailable && $0.kind.isTabular }
        let useTabularPreview = previewDataKind.isTabular || previewDataKind == .roiSetZip || previewDataKind == .maskTIFFs
        let availableSummaryChannels = bundle.channels.map(\.label)

        return HStack(spacing: 0) {
            // Left Pane: Custom Summary Bar + Sortable ScientificDataTable / JSON Preview
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: showExportSummaryTable ? "function" : (previewDataKind.isTabular ? "tablecells" : "doc.text"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(WorkbenchPalette.emerald)
                    Text(verbatim: showExportSummaryTable
                         ? "Custom Summary Table · custom_summary.csv"
                         : "\(previewDataKind.rawValue) · \(previewDataKind.defaultFilename)")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Darkroom.text)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer()

                    if previewDataKind == .roiMeasurements && !visibleROIs.isEmpty && model.roiMeasurements.isEmpty {
                        Button("Measure ROIs") {
                            model.measureManagedROIs()
                            refreshDataPreview()
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                    }
                    Button {
                        refreshDataPreview()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .help("Refresh table preview")
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(Color.black.opacity(0.24))

                if model.isDepthColorProjectionActive {
                    Divider().overlay(Darkroom.hairline)
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(Darkroom.amber)
                        Text("Depth-Color Z-projection is visual-only — switch to Max Intensity (MIP) for quantitative fluorescence exports.")
                            .font(.system(size: 11))
                            .foregroundStyle(Darkroom.text)
                            .lineLimit(2)
                        Spacer(minLength: 4)
                        Button("Max Intensity (MIP)") {
                            model.setZProjectionMode(.max)
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                        .fixedSize()
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(Darkroom.amber.opacity(0.11))
                }

                // Custom Summarization bar (directly drives `custom_summary.csv` & `custom_summary.md`)
                if let customSummary = cachedCustomSummary {
                    Divider().overlay(Darkroom.hairline)
                    ScientificSummaryBar(
                        summary: customSummary,
                        config: Binding(
                            get: { model.sharedSummaryConfig },
                            set: { model.sharedSummaryConfig = $0 }
                        ),
                        availableGroupings: [.byChannel, .overall, .byROI, .byFlagStatus, .byMaskLayer],
                        availableChannels: availableSummaryChannels,
                        showCategoryToggles: true,
                        showSummaryTable: $showExportSummaryTable,
                        suggestedCSVFilename: "\(bundle.title)_custom_summary.csv",
                        exportDirectoryURL: bundle.sourceDirectory,
                        onFeedback: { msg in
                            statusBanner = msg
                            model.flashStatus(msg)
                        }
                    )
                }

                Divider().overlay(Darkroom.hairline)

                if !hasAnyTabularDataset && !isBuildingDataPreview {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 6) {
                            Image(systemName: "tray")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(Darkroom.amber)
                            Text("No tabular data yet")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(Darkroom.text)
                        }
                        Text("Add ROIs, segment masks, detect spots, or run Threshold / Colocalization.")
                            .font(.system(size: 10.5))
                            .foregroundStyle(Darkroom.secondary)
                        HStack(spacing: 6) {
                            if !visibleROIs.isEmpty {
                                Button("Measure ROIs") {
                                    model.measureManagedROIs()
                                    refreshDataPreview()
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                            } else {
                                Button("ROI Manager…") { model.openROIManager() }
                                    .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                            }
                            Button("Masks Manager…") { model.openMaskManager() }
                                .buttonStyle(DarkroomButtonStyle(compact: true))
                            Button("Spots & RS-FISH…") { model.openSpotManager() }
                                .buttonStyle(DarkroomButtonStyle(compact: true))
                            Button("Analysis Studio…") { model.openAnalysisStudio() }
                                .buttonStyle(DarkroomButtonStyle(compact: true))
                        }
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Darkroom.card.opacity(0.72))
                    Divider().overlay(Darkroom.hairline)
                }

                ZStack {
                    Darkroom.canvas
                    if isBuildingDataPreview && dataPreviewText.isEmpty && cachedCustomSummary == nil {
                        VStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Generating preview…")
                                .font(.system(size: 11))
                                .foregroundStyle(Darkroom.secondary)
                        }
                    } else if showExportSummaryTable, let customSummary = cachedCustomSummary {
                        ScientificSummaryTableView(result: customSummary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if useTabularPreview {
                        let parsed = Self.parseTSVPreview(dataPreviewText)
                        VStack(spacing: 0) {
                            if !parsed.headerNotes.isEmpty {
                                HStack(spacing: 6) {
                                    Image(systemName: "info.circle")
                                        .font(.system(size: 10))
                                        .foregroundStyle(Darkroom.secondary)
                                    Text(verbatim: parsed.headerNotes.joined(separator: " · "))
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(Darkroom.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                    Spacer(minLength: 0)
                                }
                                .padding(.horizontal, 12).padding(.vertical, 5)
                                .background(Darkroom.card.opacity(0.65))
                                Divider().overlay(Darkroom.hairline)
                            }

                            ScientificDataTable(
                                columns: parsed.columns,
                                rows: parsed.rows,
                                sortSpec: $dataPreviewSortSpec,
                                emptyTitle: parsed.plainMessage ?? "Select a dataset on the right to preview",
                                emptySubtitle: parsed.columns.isEmpty ? nil : "0 rows match the active selection."
                            )

                            if let footerNote = parsed.footerNote {
                                Divider().overlay(Darkroom.hairline)
                                HStack(spacing: 6) {
                                    Text(verbatim: footerNote)
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundStyle(Darkroom.tertiary)
                                    Spacer(minLength: 0)
                                }
                                .padding(.horizontal, 12).padding(.vertical, 5)
                                .background(Darkroom.sidebar.opacity(0.65))
                            }
                        }
                    } else {
                        ScrollView([.vertical, .horizontal]) {
                            Text(verbatim: dataPreviewText.isEmpty ? "Select a dataset on the right to preview." : dataPreviewText)
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(Darkroom.text.opacity(0.92))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .topLeading)
                                .padding(12)
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)

            Rectangle().fill(Darkroom.hairline).frame(width: 1)

            // Right Pane: Selection & Compartment Builder + Dataset Checklist + Sticky Export Footer
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        if !model.allSpotiflowRuns.isEmpty || !effectiveMasks.isEmpty || !visibleROIs.isEmpty {
                            selectionBuilderCard(
                                spotRuns: model.allSpotiflowRuns,
                                maskLayers: effectiveMasks,
                                visibleROIs: visibleROIs,
                                hiddenROICount: hiddenROICount
                            )
                        }

                        if !effectiveMasks.isEmpty {
                            spatialCompartmentCard(
                                maskLayers: effectiveMasks,
                                hasVisibleROIs: !visibleROIs.isEmpty
                            )
                        }

                        HStack {
                            Text("QUANTITATIVE DATASETS")
                                .font(.system(size: 10, weight: .bold, design: .rounded))
                                .tracking(0.6)
                                .foregroundStyle(Darkroom.secondary)
                            Spacer()
                            Button("Select All") {
                                selectedDataKinds = Set(checklistItems.filter(\.isAvailable).map(\.kind))
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true))
                        }

                        VStack(spacing: 5) {
                            ForEach(checklistItems) { item in
                                dataChecklistRow(item)
                            }
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            Text("Bundle Options")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(Darkroom.secondary)
                            Toggle("Tidy Long-Form ROI CSV (R / ggplot2 / seaborn)", isOn: $includeTidyLongFormROI)
                                .toggleStyle(.checkbox)
                                .font(.system(size: 10.5))
                            Toggle("Include metadata JSON", isOn: $includeManifestJSON)
                                .toggleStyle(.checkbox)
                                .font(.system(size: 10.5))
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Darkroom.card))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Darkroom.hairline))
                    }
                    .padding(12)
                }
                .scrollIndicators(.never)

                Rectangle().fill(Darkroom.hairline).frame(height: 1)

                VStack(alignment: .leading, spacing: 8) {
                    Text(verbatim: checkedTabularCount > 0
                         ? "\(checkedTabularCount) tabular · \(checkedExportCount) total item\(checkedExportCount == 1 ? "" : "s") ready"
                         : "0 tabular datasets selected (\(checkedExportCount) metadata item\(checkedExportCount == 1 ? "" : "s"))")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(checkedTabularCount > 0 ? Darkroom.secondary : Darkroom.amber)
                        .lineLimit(2)

                    HStack(spacing: 8) {
                        Button {
                            copyCombinedTSV()
                        } label: {
                            Label("Copy TSV", systemImage: "doc.on.doc")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
                        .keyboardShortcut("c", modifiers: [.command, .shift])
                        .disabled(checkedTabularCount == 0 || isExporting)
                        .help(checkedTabularCount == 0
                              ? "Select at least 1 tabular dataset (ROIs, Mask Stats, Spots, Compartments, Coloc, Particles) to copy TSV"
                              : "Copy all checked tabular datasets as combined TSV for Excel / Prism / R (⇧⌘C)")

                        Button {
                            exportDataBundleFolder()
                        } label: {
                            Label("Export Measurements…", systemImage: "folder.badge.plus")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                        .disabled(checkedExportCount == 0 || isExporting)
                        .help("Export all checked CSVs, Custom Summary, Compartments, RoiSet.zip, Mask TIFFs & manifest JSON")
                    }
                }
                .padding(12)
                .background(Darkroom.card.opacity(0.6))
            }
            .frame(width: 392)
        }
    }

    private func selectionBuilderCard(
        spotRuns: [SpotiflowRun],
        maskLayers: [SegmentationMaskLayer],
        visibleROIs: [ImageJROI],
        hiddenROICount: Int
    ) -> some View {
        let selectedSpotIDs = model.compartmentConfig.selectedSpotLayerIDs
        let selectedMaskIDs = model.compartmentConfig.selectedMaskLayerIDs
        let selectedROIIDs = model.compartmentConfig.selectedROIIDs
        let hasAnyFilter = selectedSpotIDs != nil
            || selectedMaskIDs != nil
            || selectedROIIDs != nil

        return VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("LAYER & ROI SELECTION")
                    .font(.system(size: 10, weight: .bold, design: .rounded))
                    .tracking(0.6)
                    .foregroundStyle(Darkroom.secondary)
                Spacer()
                if hasAnyFilter {
                    Button("Reset All") {
                        model.compartmentConfig.selectedSpotLayerIDs = nil
                        model.compartmentConfig.selectedMaskLayerIDs = nil
                        model.compartmentConfig.selectedROIIDs = nil
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                }
            }

            // Spot Layers multi-select chips
            if !spotRuns.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Spot Layers")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(Darkroom.text)
                        Spacer()
                        Button("All") { model.compartmentConfig.selectedSpotLayerIDs = nil }
                            .buttonStyle(.plain)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(selectedSpotIDs == nil ? Darkroom.tertiary : Color.accentColor)
                            .disabled(selectedSpotIDs == nil)
                    }
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 112), spacing: 5)], alignment: .leading, spacing: 5) {
                        ForEach(spotRuns) { run in
                            let on = selectedSpotIDs?.contains(run.id) ?? true
                            let argb = model.spotLayerColorARGB(run)
                            let col = Color(
                                red: Double((argb >> 16) & 0xFF) / 255.0,
                                green: Double((argb >> 8) & 0xFF) / 255.0,
                                blue: Double(argb & 0xFF) / 255.0
                            )
                            Button {
                                var next = selectedSpotIDs ?? Set(spotRuns.map(\.id))
                                if next.contains(run.id) {
                                    if next.count > 1 { next.remove(run.id) }
                                } else {
                                    next.insert(run.id)
                                }
                                model.compartmentConfig.selectedSpotLayerIDs = (next.count == spotRuns.count) ? nil : next
                            } label: {
                                HStack(spacing: 4) {
                                    Circle().fill(col).frame(width: 6, height: 6).opacity(on ? 1 : 0.3)
                                    Text(verbatim: model.spotLayerDisplayName(run))
                                        .font(.system(size: 10.5, weight: on ? .semibold : .regular))
                                        .foregroundStyle(on ? Darkroom.text : Darkroom.tertiary)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                    Spacer(minLength: 2)
                                }
                                .padding(.horizontal, 6).padding(.vertical, 3.5)
                                .background(RoundedRectangle(cornerRadius: 5).fill(on ? Color.white.opacity(0.10) : Color.black.opacity(0.20)))
                                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(on ? col.opacity(0.45) : Darkroom.hairline))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            // Mask Layers multi-select chips
            if !maskLayers.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Mask Layers")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(Darkroom.text)
                        Spacer()
                        Button("All") { model.compartmentConfig.selectedMaskLayerIDs = nil }
                            .buttonStyle(.plain)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(selectedMaskIDs == nil ? Darkroom.tertiary : Color.accentColor)
                            .disabled(selectedMaskIDs == nil)
                    }
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 112), spacing: 5)], alignment: .leading, spacing: 5) {
                        ForEach(maskLayers) { layer in
                            let on = selectedMaskIDs?.contains(layer.id) ?? true
                            let col = Color(
                                red: Double((layer.colorARGB >> 16) & 0xFF) / 255.0,
                                green: Double((layer.colorARGB >> 8) & 0xFF) / 255.0,
                                blue: Double(layer.colorARGB & 0xFF) / 255.0
                            )
                            Button {
                                var next = selectedMaskIDs ?? Set(maskLayers.map(\.id))
                                if next.contains(layer.id) {
                                    if next.count > 1 { next.remove(layer.id) }
                                } else {
                                    next.insert(layer.id)
                                }
                                model.compartmentConfig.selectedMaskLayerIDs = (next.count == maskLayers.count) ? nil : next
                            } label: {
                                HStack(spacing: 4) {
                                    Circle().fill(col).frame(width: 6, height: 6).opacity(on ? 1 : 0.3)
                                    Text(verbatim: layer.name)
                                        .font(.system(size: 10.5, weight: on ? .semibold : .regular))
                                        .foregroundStyle(on ? Darkroom.text : Darkroom.tertiary)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                    Spacer(minLength: 2)
                                    Text(verbatim: "\(layer.activeObjectCount)")
                                        .font(.system(size: 9.5, design: .monospaced))
                                        .foregroundStyle(Darkroom.tertiary)
                                }
                                .padding(.horizontal, 6).padding(.vertical, 3.5)
                                .background(RoundedRectangle(cornerRadius: 5).fill(on ? Color.white.opacity(0.10) : Color.black.opacity(0.20)))
                                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(on ? col.opacity(0.45) : Darkroom.hairline))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            // ROIs multi-select chips
            if !visibleROIs.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 5) {
                        Text("ROIs")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(Darkroom.text)
                        if hiddenROICount > 0 {
                            Text(verbatim: "(\(hiddenROICount) hidden excluded)")
                                .font(.system(size: 9.5))
                                .foregroundStyle(Darkroom.tertiary)
                        }
                        Spacer()
                        Button("All") { model.compartmentConfig.selectedROIIDs = nil }
                            .buttonStyle(.plain)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(selectedROIIDs == nil ? Darkroom.tertiary : Color.accentColor)
                            .disabled(selectedROIIDs == nil)
                    }
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: 5)], alignment: .leading, spacing: 5) {
                        ForEach(visibleROIs) { roi in
                            let on = selectedROIIDs?.contains(roi.id) ?? true
                            let col = Color(
                                red: Double((roi.strokeColorARGB >> 16) & 0xFF) / 255.0,
                                green: Double((roi.strokeColorARGB >> 8) & 0xFF) / 255.0,
                                blue: Double(roi.strokeColorARGB & 0xFF) / 255.0
                            )
                            Button {
                                var next = selectedROIIDs ?? Set(visibleROIs.map(\.id))
                                if next.contains(roi.id) {
                                    if next.count > 1 { next.remove(roi.id) }
                                } else {
                                    next.insert(roi.id)
                                }
                                model.compartmentConfig.selectedROIIDs = (next.count == visibleROIs.count) ? nil : next
                            } label: {
                                HStack(spacing: 4) {
                                    Circle().fill(col).frame(width: 6, height: 6).opacity(on ? 1 : 0.3)
                                    Text(verbatim: roi.name)
                                        .font(.system(size: 10.5, weight: on ? .semibold : .regular))
                                        .foregroundStyle(on ? Darkroom.text : Darkroom.tertiary)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                    Spacer(minLength: 2)
                                }
                                .padding(.horizontal, 6).padding(.vertical, 3.5)
                                .background(RoundedRectangle(cornerRadius: 5).fill(on ? Color.white.opacity(0.10) : Color.black.opacity(0.20)))
                                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(on ? col.opacity(0.45) : Darkroom.hairline))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Darkroom.card))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Darkroom.hairline))
    }

    private func compartmentRuleButton(_ rule: CompartmentRule, hasDistinctMaskB: Bool) -> some View {
        let blocked = rule.requiresSecondaryMask && !hasDistinctMaskB
        let active = (model.compartmentConfig.rule == rule) && !blocked
        return Button {
            guard !blocked else { return }
            model.compartmentConfig.rule = rule
        } label: {
            Text(verbatim: rule.shortLabel)
                .font(.system(size: 10.5, weight: active ? .semibold : .regular))
                .foregroundStyle(blocked ? Darkroom.tertiary.opacity(0.6) : (active ? Color.black : Darkroom.text))
                .lineLimit(1)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 5)
                        .fill(active ? Color.accentColor : Color.black.opacity(0.22))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 5)
                        .strokeBorder(active ? Color.accentColor : Darkroom.hairline)
                )
        }
        .buttonStyle(.plain)
        .disabled(blocked)
        .help(blocked ? "Select a distinct Mask B to enable \(rule.rawValue)" : rule.rawValue)
    }

    private func spatialCompartmentCard(
        maskLayers: [SegmentationMaskLayer],
        hasVisibleROIs: Bool
    ) -> some View {
        let eligibleMasks: [SegmentationMaskLayer] = {
            if let sel = model.compartmentConfig.selectedMaskLayerIDs {
                let kept = maskLayers.filter { sel.contains($0.id) }
                if !kept.isEmpty { return kept }
            }
            return maskLayers
        }()
        let resolvedPrimaryID = effectivePrimaryMaskID(from: eligibleMasks)
        let resolvedSecondaryID = effectiveSecondaryMaskID(from: eligibleMasks, primaryID: resolvedPrimaryID)
        let secondaryChoices = eligibleMasks.filter { $0.id != resolvedPrimaryID }
        let hasDistinctMaskB = (resolvedSecondaryID != nil)
        let specificRules: [CompartmentRule] = [.insidePrimary, .outsidePrimary, .cytoplasm, .both, .primaryRim, .primaryInterior]

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "circle.lefthalf.filled.righthalf.striped.horizontal")
                    .font(.system(size: 10.5))
                    .foregroundStyle(WorkbenchPalette.emerald)
                Text("SPATIAL COMPARTMENT SETUP")
                    .font(.system(size: 10, weight: .bold, design: .rounded))
                    .tracking(0.6)
                    .foregroundStyle(Darkroom.secondary)
                Spacer()
                if model.isComputingCompartmentAnalysis {
                    ProgressView().controlSize(.mini)
                }
            }

            // Primary Mask A picker
            HStack(spacing: 6) {
                Text("Mask A")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(Darkroom.secondary)
                    .frame(width: 48, alignment: .leading)
                Picker("", selection: Binding(
                    get: { resolvedPrimaryID },
                    set: { next in
                        model.compartmentConfig.primaryMaskLayerID = next
                        if model.compartmentConfig.secondaryMaskLayerID == next {
                            model.compartmentConfig.secondaryMaskLayerID = nil
                            if model.compartmentConfig.rule.requiresSecondaryMask {
                                model.compartmentConfig.rule = .insidePrimary
                            }
                        }
                    }
                )) {
                    ForEach(eligibleMasks) { layer in
                        Text(verbatim: "\(layer.name) (\(layer.activeObjectCount))").tag(Optional(layer.id))
                    }
                }
                .labelsHidden()
                .controlSize(.small)
                .frame(maxWidth: .infinity)
            }

            // Optional Secondary Mask B picker
            HStack(spacing: 6) {
                Text("Mask B")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(Darkroom.secondary)
                    .frame(width: 48, alignment: .leading)
                Picker("", selection: Binding(
                    get: { resolvedSecondaryID },
                    set: { next in
                        model.compartmentConfig.secondaryMaskLayerID = next
                        if next == nil && model.compartmentConfig.rule.requiresSecondaryMask {
                            model.compartmentConfig.rule = .insidePrimary
                        }
                    }
                )) {
                    Text("None").tag(UUID?.none)
                    ForEach(secondaryChoices) { layer in
                        Text(verbatim: "\(layer.name) (\(layer.activeObjectCount))").tag(Optional(layer.id))
                    }
                }
                .labelsHidden()
                .controlSize(.small)
                .frame(maxWidth: .infinity)
            }

            // Balanced Compartment Rule selector: full-width "All" pill on top + balanced 2×3 grid below
            VStack(alignment: .leading, spacing: 5) {
                Text("Rule")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(Darkroom.secondary)
                compartmentRuleButton(.all, hasDistinctMaskB: hasDistinctMaskB)
                LazyVGrid(
                    columns: Array(repeating: GridItem(.flexible(), spacing: 5), count: 3),
                    alignment: .leading,
                    spacing: 5
                ) {
                    ForEach(specificRules) { rule in
                        compartmentRuleButton(rule, hasDistinctMaskB: hasDistinctMaskB)
                    }
                }
            }

            if model.compartmentConfig.rule == .primaryRim || model.compartmentConfig.rule == .primaryInterior {
                HStack(spacing: 8) {
                    Text("Rim Width")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(Darkroom.secondary)
                    Spacer()
                    Stepper(
                        value: Binding(
                            get: { model.compartmentConfig.clampedRimWidthPx },
                            set: { model.compartmentConfig.rimWidthPx = min(32, max(1, $0)) }
                        ),
                        in: 1...32,
                        step: 1
                    ) {
                        Text(verbatim: "\(model.compartmentConfig.clampedRimWidthPx) px")
                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(Darkroom.text)
                            .frame(minWidth: 42, alignment: .trailing)
                    }
                    .controlSize(.small)
                }
            }

            if hasVisibleROIs {
                Toggle("Restrict to selected ROIs", isOn: Binding(
                    get: { model.compartmentConfig.restrictToROIs },
                    set: { model.compartmentConfig.restrictToROIs = $0 }
                ))
                .toggleStyle(.checkbox)
                .font(.system(size: 10.5))
                .foregroundStyle(Darkroom.text)
            }

            // Live compact compartment counts pill (shared from AppModel.cachedCompartmentAnalysis)
            if let comp = model.cachedCompartmentAnalysis {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 5) {
                        Text(verbatim: "\(Fmt.grouped(comp.cells.count)) cell\(comp.cells.count == 1 ? "" : "s")")
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundStyle(WorkbenchPalette.emerald)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Capsule().fill(WorkbenchPalette.emerald.opacity(0.14)))
                        Text(verbatim: "\(Fmt.grouped(comp.matchingSpots.count)) matching spot\(comp.matchingSpots.count == 1 ? "" : "s")")
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .foregroundStyle(Color(red: 0.14, green: 0.92, blue: 1.0))
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Capsule().fill(Color(red: 0.14, green: 0.92, blue: 1.0).opacity(0.14)))
                        Spacer(minLength: 0)
                    }
                    if !comp.countsByCompartment.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 5) {
                                ForEach(Array(comp.countsByCompartment.enumerated()), id: \.offset) { _, entry in
                                    Text(verbatim: "\(entry.compartment): \(Fmt.grouped(entry.count))")
                                        .font(.system(size: 9.5, design: .monospaced))
                                        .foregroundStyle(Darkroom.secondary)
                                        .padding(.horizontal, 6).padding(.vertical, 2)
                                        .background(Capsule().fill(Color.white.opacity(0.06)))
                                }
                            }
                        }
                    }
                }
                .padding(.top, 2)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Darkroom.card))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Darkroom.hairline))
    }

    private func dataChecklistRow(_ item: DataDatasetAvailability) -> some View {
        let isChecked = selectedDataKinds.contains(item.kind) && item.isAvailable
        let isPreviewing = !showExportSummaryTable && previewDataKind == item.kind
        return HStack(spacing: 7) {
            Button {
                guard item.isAvailable else { return }
                if selectedDataKinds.contains(item.kind) {
                    selectedDataKinds.remove(item.kind)
                } else {
                    selectedDataKinds.insert(item.kind)
                }
            } label: {
                Image(systemName: isChecked ? "checkmark.square.fill" : "square")
                    .font(.system(size: 12))
                    .foregroundStyle(isChecked ? WorkbenchPalette.emerald : Darkroom.tertiary)
            }
            .buttonStyle(.plain)
            .disabled(!item.isAvailable)

            VStack(alignment: .leading, spacing: 1.5) {
                HStack(spacing: 5) {
                    Text(verbatim: item.kind.rawValue)
                        .font(.system(size: 11, weight: isPreviewing ? .semibold : .medium))
                        .foregroundStyle(item.isAvailable ? Darkroom.text : Darkroom.tertiary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(verbatim: item.isAvailable ? "\(item.itemCount)" : "0")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 5.5).padding(.vertical, 1)
                        .foregroundStyle(item.isAvailable ? WorkbenchPalette.emerald : Darkroom.tertiary)
                        .background(Capsule().fill(item.isAvailable ? WorkbenchPalette.emerald.opacity(0.16) : Color.white.opacity(0.05)))
                }
                Text(verbatim: item.detail)
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(Darkroom.tertiary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 7).fill(isPreviewing ? Color.white.opacity(0.10) : Darkroom.card))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(isPreviewing ? WorkbenchPalette.emerald.opacity(0.55) : Darkroom.hairline))
        .opacity(item.isAvailable ? 1.0 : 0.62)
        .contentShape(RoundedRectangle(cornerRadius: 7))
        .onTapGesture {
            showExportSummaryTable = false
            previewDataKind = item.kind
        }
    }

    private func buildDataSelection() -> DataExportSelection {
        var kinds = selectedDataKinds
        if includeManifestJSON { kinds.insert(.manifest) } else { kinds.remove(.manifest) }
        let masks: [SegmentationMaskLayer] = model.bundle.map { effectiveMaskLayersForUI(bundle: $0) } ?? model.maskLayers
        let cfg = model.compartmentConfig
        return DataExportSelection(
            includedKinds: kinds,
            includeTidyLongFormROI: includeTidyLongFormROI,
            includeManifest: includeManifestJSON,
            selectedMaskLayerIDs: cfg.selectedMaskLayerIDs,
            customChannelNames: customChannelNames,
            summaryConfig: model.sharedSummaryConfig,
            selectedSpotLayerIDs: cfg.selectedSpotLayerIDs,
            selectedROIIDs: cfg.selectedROIIDs,
            compartmentConfig: buildCompartmentConfig(effectiveMasks: masks)
        )
    }

    private func refreshDataPreview() {
        guard let input = ExportDataBridge.buildInput(from: model) else {
            dataPreviewText = ""
            cachedAvailability = []
            cachedCustomSummary = nil
            return
        }
        reconcileDataSelections()
        dataPreviewToken += 1
        let token = dataPreviewToken
        let kind = previewDataKind
        let tidy = includeTidyLongFormROI
        let selection = buildDataSelection()
        let sumCfg = model.sharedSummaryConfig
        let selMasks = model.compartmentConfig.selectedMaskLayerIDs
        let selROIs = model.compartmentConfig.selectedROIIDs
        let selSpots = model.compartmentConfig.selectedSpotLayerIDs
        let compCfg = selection.compartmentConfig
        let compSignature = compartmentInputSignature
        let canReuseCachedComp = (
            model.cachedCompartmentAnalysis != nil
            && compSignature == lastComputedCompSignature
            && model.cachedCompartmentAnalysis?.config == compCfg
        )
        isBuildingDataPreview = true
        Task {
            let result = await Task.detached(priority: .userInitiated) { () -> (
                preview: String,
                availability: [DataDatasetAvailability],
                customSummary: SummaryTableResult,
                compartment: CompartmentAnalysisResult?
            ) in
                // Compute compartment BFS AT MOST ONCE (or 0× when signature & config match cached analysis!),
                // then feed precomputed result into both `availability` and `previewTable` -> ZERO triple-BFS!
                let comp: CompartmentAnalysisResult? = {
                    if canReuseCachedComp, let pre = input.precomputedCompartmentAnalysis {
                        return pre
                    }
                    let allMasks = DataStatsExporter.effectiveMaskLayers(for: input)
                    guard !allMasks.isEmpty else { return nil }
                    let sources = DataStatsExporter.effectiveSpotSources(for: input)
                    let cfg = compCfg ?? CompartmentSelectionConfig()
                    let hasSpots = sources.contains { !$0.spots.isEmpty }
                    let hasSecond = cfg.secondaryMaskLayerID != nil || (cfg.primaryMaskLayerID == nil && allMasks.count >= 2)
                    guard hasSpots || hasSecond else { return nil }
                    return CompartmentAnalysisEngine.analyze(
                        bundle: input.bundle,
                        spotSources: sources,
                        maskLayers: allMasks,
                        rois: input.managedROIs,
                        config: cfg
                    )
                }()

                let resolvedInput = DataExportInput(
                    bundle: input.bundle,
                    partner: input.partner,
                    showRaw: input.showRaw,
                    managedROIs: input.managedROIs,
                    roiMeasurements: input.roiMeasurements,
                    maskLayers: input.maskLayers,
                    cachedMaskStats: input.cachedMaskStats,
                    spots: input.spots,
                    spotModelName: input.spotModelName,
                    colocalization: input.colocalization,
                    lineProfile: input.lineProfile,
                    timeSeries: input.timeSeries,
                    thresholdParticles: input.thresholdParticles,
                    thresholdChannelLabel: input.thresholdChannelLabel,
                    showScaleBar: input.showScaleBar,
                    showMasks: input.showMasks,
                    showClipOverlay: input.showClipOverlay,
                    spotRuns: input.spotRuns,
                    spotOverlapRadiusPx: input.spotOverlapRadiusPx,
                    precomputedCompartmentAnalysis: comp,
                    psfResults: input.psfResults,
                    cachedMaskStatsFingerprint: input.cachedMaskStatsFingerprint,
                    maskPlanes32ByID: input.maskPlanes32ByID
                )

                let avail = DataStatsExporter.availability(for: resolvedInput, selection: selection)
                let preview = DataStatsExporter.previewTable(
                    for: kind,
                    input: resolvedInput,
                    maxRows: 180,
                    includeTidyLongFormROI: tidy,
                    summaryConfig: sumCfg,
                    selection: selection
                )
                let customSum = DataStatsExporter.buildCustomSummary(
                    for: resolvedInput,
                    config: sumCfg,
                    selectedMaskLayerIDs: selMasks,
                    selectedROIIDs: selROIs,
                    selectedSpotLayerIDs: selSpots
                )
                return (preview, avail, customSum, comp)
            }.value
            await MainActor.run {
                guard dataPreviewToken == token else { return }
                isBuildingDataPreview = false
                dataPreviewText = result.preview
                cachedAvailability = result.availability
                cachedCustomSummary = result.customSummary
                lastComputedCompSignature = compSignature
                if model.cachedCompartmentAnalysis != result.compartment {
                    model.cachedCompartmentAnalysis = result.compartment
                }

                let currentAvail = Set(result.availability.filter { $0.isAvailable && $0.kind != .manifest }.map(\.kind))
                let newlyAdded = currentAvail.subtracting(previouslyAvailableKinds)
                if !newlyAdded.isEmpty {
                    selectedDataKinds.formUnion(newlyAdded)
                }
                if previouslyAvailableKinds.isEmpty,
                   !currentAvail.contains(previewDataKind),
                   let first = result.availability.first(where: { $0.kind != .manifest && $0.isAvailable && $0.kind.isTabular && $0.kind != .customSummary })
                       ?? result.availability.first(where: { $0.kind != .manifest && $0.isAvailable && $0.kind.isTabular })
                       ?? result.availability.first(where: { $0.kind != .manifest && $0.isAvailable }) {
                    previewDataKind = first.kind
                    lastPreviewDataKind = first.kind
                }
                previouslyAvailableKinds = currentAvail
            }
        }
    }

    private func copyCombinedTSV() {
        guard let input = ExportDataBridge.buildInput(from: model) else { return }
        let selection = buildDataSelection()
        isExporting = true
        errorBanner = nil
        Task {
            let tsv = await Task.detached(priority: .userInitiated) {
                DataStatsExporter.buildCombinedSummaryTSV(input: input, selection: selection)
            }.value
            await MainActor.run {
                isExporting = false
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(tsv, forType: .string)
                let msg = "Copied combined TSV to clipboard"
                statusBanner = msg
                model.flashStatus(msg)
            }
        }
    }

    private func exportDataBundleFolder() {
        errorBanner = nil
        let selection = buildDataSelection()
        ExportDataBridge.presentDataBundleFolderExport(
            model: model,
            selection: selection,
            onComplete: { msg in statusBanner = msg },
            onError: { err in errorBanner = err }
        )
    }

    // MARK: - Logic & Helpers (Image Figure Mode)

    private func syncNewlyAvailableDataKinds() {
        guard let input = ExportDataBridge.buildInput(from: model) else { return }
        let selection = buildDataSelection()
        let avail = DataStatsExporter.availability(for: input, selection: selection)
        cachedAvailability = avail
        let currentAvail = Set(avail.filter { $0.isAvailable && $0.kind != .manifest }.map(\.kind))
        let newlyAdded = currentAvail.subtracting(previouslyAvailableKinds)
        if !newlyAdded.isEmpty {
            selectedDataKinds.formUnion(newlyAdded)
            if let firstTabular = newlyAdded.first(where: \.isTabular) {
                previewDataKind = firstTabular
            }
        }
        previouslyAvailableKinds = currentAvail
    }

    private func applyPendingExportRequest() {
        if let mode = model.pendingExportInitialMode {
            model.pendingExportInitialMode = nil
            studioMode = mode
        }
        guard let b = model.bundle else { return }
        if let pendingRect = model.pendingExportCropRect, pendingRect.width >= 4, pendingRect.height >= 4 {
            model.pendingExportCropRect = nil
            model.pendingExportInitialScope = nil
            snapCrop(to: pendingRect, bundle: b)
            return
        }
        if let requestedScope = model.pendingExportInitialScope {
            model.pendingExportInitialScope = nil
            applyScope(requestedScope, bundle: b)
        }
    }

    private func bootstrap() {
        let startMode = model.pendingExportInitialMode ?? initialMode
        model.pendingExportInitialMode = nil
        studioMode = startMode
        guard let b = model.bundle else { return }
        model.syncMaskLayersFromBundle()
        cropX = 0; cropY = 0; cropW = b.width; cropH = b.height
        showScaleBar = model.showScaleBar && b.hasValidCalibration
        showMasks = model.showMasks && (!model.maskLayers.isEmpty || b.hasMaskOverlay || b.isLabelMask)
        showManagedROIs = model.showManagedROIs && !model.managedROIs.isEmpty
        showROILabels = true
        showThreshold = model.thresholdEnabled
        showRuler = model.ruler != nil
        showSpotiflow = model.showSpotiflowOverlay && (model.effectiveSpotiflow?.spots.isEmpty == false)
        showStitchSeams = model.showStitchSeams
        showClipOverlay = model.showClipOverlay && !b.isLabelMask
        splitGridVisibleOnly = true
        splitGridIncludePartner = (model.compareBundle != nil)
        maskRenderStyle = model.maskRenderStyle
        reconcileSelectedMaskLayerID()

        if model.activeCompare == .difference && (model.compareBundle != nil || b.hasAnyRawSibling) {
            layout = .stageDifference
        } else if model.splitGrid && !b.isLabelMask && (b.channels.count >= 2 || model.compareBundle != nil) {
            layout = .splitGrid
        } else {
            layout = .composite
        }
        let startScope = model.pendingExportInitialScope ?? initialScope
        model.pendingExportInitialScope = nil
        applyScope(startScope, bundle: b)

        // Initialize shared compartment defaults (only if not yet configured) & pick first available dataset
        let initialMasks = effectiveMaskLayersForUI(bundle: b)
        if model.compartmentConfig.primaryMaskLayerID == nil, let firstMask = initialMasks.first {
            model.compartmentConfig.primaryMaskLayerID = firstMask.id
        }
        if model.compartmentConfig.secondaryMaskLayerID == nil,
           initialMasks.count >= 2,
           initialMasks[1].id != model.compartmentConfig.primaryMaskLayerID {
            model.compartmentConfig.secondaryMaskLayerID = initialMasks[1].id
        }
        if model.maskStatsScope != .fullImage {
            let visibleROIs = model.effectiveExportROIs().filter(\.isVisible)
            let visibleIDs = Set(visibleROIs.map(\.id))
            let resolved = model.resolveROIsForScope(model.maskStatsScope).rois.filter { visibleIDs.contains($0.id) }
            if !resolved.isEmpty {
                model.compartmentConfig.restrictToROIs = true
                if model.maskStatsScope == .selectedROIs || model.maskStatsScope == .activeRegion {
                    let selSet = Set(resolved.map(\.id))
                    model.compartmentConfig.selectedROIIDs = (selSet.count == visibleIDs.count) ? nil : selSet
                }
            }
        }

        if studioMode == .dataStats {
            refreshDataPreview()
        } else if let input = ExportDataBridge.buildInput(from: model) {
            let selection = buildDataSelection()
            let avail = DataStatsExporter.availability(for: input, selection: selection)
            cachedAvailability = avail
            let nonManifest = avail.filter { $0.kind != .manifest }
            let availSet = Set(nonManifest.filter(\.isAvailable).map(\.kind))
            previouslyAvailableKinds = availSet
            selectedDataKinds = availSet
            if let first = nonManifest.first(where: { $0.isAvailable && $0.kind.isTabular && $0.kind != .customSummary })
                ?? nonManifest.first(where: { $0.isAvailable && $0.kind.isTabular })
                ?? nonManifest.first(where: \.isAvailable) {
                previewDataKind = first.kind
                lastPreviewDataKind = first.kind
            }
        }
        refreshBasePreviewImage(bundle: b, triggerOutputPreviewWhenDone: true)
    }

    private func reconcileSelectedMaskLayerID() {
        if let selID = selectedMaskLayerID,
           !model.maskLayers.contains(where: { $0.id == selID }) {
            selectedMaskLayerID = nil
        }
    }

    private func overlayControlToggled(bundle: ChannelBundle, refreshBase: Bool = false, switchToPreview: Bool = true) {
        if refreshBase {
            refreshBasePreviewImage(bundle: bundle, triggerOutputPreviewWhenDone: false)
        }
        if switchToPreview && stageTab == .crop {
            stageTab = .preview
        } else if stageTab == .preview {
            scheduleOutputPreview()
        }
    }

    private func refreshBasePreviewImage(bundle b: ChannelBundle, triggerOutputPreviewWhenDone: Bool) {
        basePreviewToken += 1
        let token = basePreviewToken
        var cfg = buildConfig(bundle: b)
        cfg.layout = .composite
        cfg.format = .png
        cfg.cropRect = nil
        cfg.showScaleBar = false
        cfg.showChannelLegend = false
        cfg.showChannelLabels = false
        cfg.showManagedROIs = false
        cfg.showRuler = false
        cfg.outputScale = 1
        cfg.maxOutputEdge = 1200
        let immutableCfg = cfg
        let partner = model.compareBundle
        Task {
            let img = await Task.detached(priority: .userInitiated) {
                try? HeadlessExporter.renderConfiguredCGImage(bundle: b, partner: partner, config: immutableCfg)
            }.value
            await MainActor.run {
                guard basePreviewToken == token else { return }
                basePreviewImage = img
                if triggerOutputPreviewWhenDone && stageTab == .preview { scheduleOutputPreview() }
            }
        }
    }

    private func isScopeEnabled(_ s: ExportCropScope, bundle: ChannelBundle) -> Bool {
        switch s {
        case .full, .custom: return true
        case .viewport: return model.visibleImageRect() != nil
        case .cell: return model.selectedCellID != nil && (bundle.maskPlane != nil || bundle.isLabelMask || !model.maskLayers.isEmpty)
        }
    }

    private func snapCrop(to rect: CGRect, bundle: ChannelBundle) {
        cropX = Int(rect.minX.rounded(.down))
        cropY = Int(rect.minY.rounded(.down))
        cropW = max(16, Int(rect.width.rounded(.up)))
        cropH = max(16, Int(rect.height.rounded(.up)))
        clampCrop(bundle: bundle)
        scope = currentCropRect(for: bundle).coversFullImage(width: bundle.width, height: bundle.height) ? .full : .custom
        scheduleOutputPreview()
    }

    private func applyScope(_ s: ExportCropScope, bundle: ChannelBundle) {
        scope = s
        switch s {
        case .full:
            cropX = 0; cropY = 0; cropW = bundle.width; cropH = bundle.height
            outputScale = 1
            if layout == .figureInset { layout = .composite }
        case .viewport:
            if let vr = model.visibleImageRect() {
                cropX = vr.x; cropY = vr.y; cropW = vr.width; cropH = vr.height
                clampCrop(bundle: bundle)
            }
            outputScale = 1
        case .cell:
            let maskPlane = model.activeMaskLayer?.plane ?? (bundle.isLabelMask ? bundle.channels.first?.plane : bundle.maskPlane)
            if let cid = model.selectedCellID, let mask = maskPlane,
               let r = ZOrthoExtractor.cellBoundingRect(in: mask, cellID: cid, padPx: 28) {
                cropX = Int(r.minX.rounded(.down))
                cropY = Int(r.minY.rounded(.down))
                cropW = max(16, Int(r.width.rounded(.up)))
                cropH = max(16, Int(r.height.rounded(.up)))
                clampCrop(bundle: bundle)
                if outputScale == 1 && max(cropW, cropH) <= 320 { outputScale = 2 }
            }
        case .custom:
            if let pending = model.pendingExportCropRect, pending.width >= 4, pending.height >= 4 {
                model.pendingExportCropRect = nil
                snapCrop(to: pending, bundle: bundle)
                return
            } else if let roi = model.spotROIRect, roi.width >= AppModel.minROISizePx, roi.height >= AppModel.minROISizePx {
                snapCrop(to: roi, bundle: bundle)
                return
            } else if let ctx = model.activeRegionContext, ctx.rect.width >= 4, ctx.rect.height >= 4 {
                snapCrop(to: ctx.rect, bundle: bundle)
                return
            } else if !isCropped(bundle: bundle) {
                cropW = max(16, bundle.width / 2)
                cropH = max(16, bundle.height / 2)
                cropX = (bundle.width - cropW) / 2
                cropY = (bundle.height - cropH) / 2
            }
        }
        if !isCropped(bundle: bundle) && layout == .figureInset { layout = .composite }
        scheduleOutputPreview()
    }

    private func enforceAspect(_ preset: ExportAspectPreset, bundle: ChannelBundle) {
        guard let r = preset.ratio else { return }
        let cx = Double(cropX) + Double(cropW) * 0.5
        let cy = Double(cropY) + Double(cropH) * 0.5
        var newW = Double(cropW)
        var newH = newW / r
        if newH > Double(bundle.height) {
            newH = Double(bundle.height)
            newW = newH * r
        }
        if newW > Double(bundle.width) {
            newW = Double(bundle.width)
            newH = newW / r
        }
        cropW = max(16, Int(newW.rounded()))
        cropH = max(16, Int(newH.rounded()))
        cropX = Int((cx - Double(cropW) * 0.5).rounded())
        cropY = Int((cy - Double(cropH) * 0.5).rounded())
        clampCrop(bundle: bundle)
        scope = currentCropRect(for: bundle).coversFullImage(width: bundle.width, height: bundle.height) ? .full : .custom
        scheduleOutputPreview()
    }

    private func clampCrop(bundle: ChannelBundle) {
        let c = ExportCropRect(x: cropX, y: cropY, width: cropW, height: cropH)
            .clamped(toWidth: bundle.width, height: bundle.height)
        cropX = c.x; cropY = c.y; cropW = c.width; cropH = c.height
    }

    private func currentCropRect(for bundle: ChannelBundle) -> ExportCropRect {
        ExportCropRect(x: cropX, y: cropY, width: cropW, height: cropH)
            .clamped(toWidth: bundle.width, height: bundle.height)
    }

    private func isCropped(bundle: ChannelBundle) -> Bool {
        !currentCropRect(for: bundle).coversFullImage(width: bundle.width, height: bundle.height)
    }

    private func handleCropDrag(_ g: DragGesture.Value, imgRect: CGRect, boxRect: CGRect, bundle: ChannelBundle) {
        let scaleX = CGFloat(bundle.width) / max(1, imgRect.width)
        let scaleY = CGFloat(bundle.height) / max(1, imgRect.height)

        if activeDrag == nil {
            let p = g.startLocation
            let hitR: CGFloat = 14
            if hypot(p.x - boxRect.minX, p.y - boxRect.minY) <= hitR { activeDrag = .topLeft }
            else if hypot(p.x - boxRect.maxX, p.y - boxRect.minY) <= hitR { activeDrag = .topRight }
            else if hypot(p.x - boxRect.minX, p.y - boxRect.maxY) <= hitR { activeDrag = .bottomLeft }
            else if hypot(p.x - boxRect.maxX, p.y - boxRect.maxY) <= hitR { activeDrag = .bottomRight }
            else if boxRect.contains(p) && isCropped(bundle: bundle) { activeDrag = .move }
            else {
                let ax = Double((p.x - imgRect.minX) * scaleX)
                let ay = Double((p.y - imgRect.minY) * scaleY)
                activeDrag = .drawNew(anchorX: min(max(0, ax), Double(bundle.width)),
                                      anchorY: min(max(0, ay), Double(bundle.height)))
            }
            dragStartCrop = currentCropRect(for: bundle)
        }
        guard let mode = activeDrag, let start = dragStartCrop else { return }

        let dxImg = Int((g.translation.width * scaleX).rounded())
        let dyImg = Int((g.translation.height * scaleY).rounded())
        let minEdge = 16

        switch mode {
        case .move:
            cropX = min(max(0, start.x + dxImg), bundle.width - start.width)
            cropY = min(max(0, start.y + dyImg), bundle.height - start.height)
            cropW = start.width; cropH = start.height
        case .topLeft:
            let right = start.x + start.width
            let bottom = start.y + start.height
            let nx = min(max(0, start.x + dxImg), right - minEdge)
            let ny = min(max(0, start.y + dyImg), bottom - minEdge)
            cropX = nx; cropY = ny; cropW = right - nx; cropH = bottom - ny
        case .topRight:
            let bottom = start.y + start.height
            let nw = min(max(minEdge, start.width + dxImg), bundle.width - start.x)
            let ny = min(max(0, start.y + dyImg), bottom - minEdge)
            cropX = start.x; cropY = ny; cropW = nw; cropH = bottom - ny
        case .bottomLeft:
            let right = start.x + start.width
            let nx = min(max(0, start.x + dxImg), right - minEdge)
            let nh = min(max(minEdge, start.height + dyImg), bundle.height - start.y)
            cropX = nx; cropY = start.y; cropW = right - nx; cropH = nh
        case .bottomRight:
            cropX = start.x; cropY = start.y
            cropW = min(max(minEdge, start.width + dxImg), bundle.width - start.x)
            cropH = min(max(minEdge, start.height + dyImg), bundle.height - start.y)
        case .drawNew(let ax, let ay):
            let curX = min(max(0, Double((g.location.x - imgRect.minX) * scaleX)), Double(bundle.width))
            let curY = min(max(0, Double((g.location.y - imgRect.minY) * scaleY)), Double(bundle.height))
            let x0 = Int(min(ax, curX).rounded(.down))
            let y0 = Int(min(ay, curY).rounded(.down))
            let x1 = Int(max(ax, curX).rounded(.up))
            let y1 = Int(max(ay, curY).rounded(.up))
            cropX = x0; cropY = y0
            cropW = max(minEdge, x1 - x0)
            cropH = max(minEdge, y1 - y0)
            clampCrop(bundle: bundle)
        }
        if let ratio = aspectPreset.ratio {
            switch mode {
            case .move:
                break
            case .topLeft:
                let right = start.x + start.width
                let bottom = start.y + start.height
                var nw = min(cropW, right)
                var nh = max(minEdge, Int((Double(nw) / ratio).rounded()))
                if nh > bottom {
                    nh = bottom
                    nw = max(minEdge, min(right, Int((Double(nh) * ratio).rounded())))
                }
                cropX = max(0, right - nw); cropY = max(0, bottom - nh); cropW = nw; cropH = nh
            case .topRight:
                let bottom = start.y + start.height
                var nw = min(cropW, bundle.width - start.x)
                var nh = max(minEdge, Int((Double(nw) / ratio).rounded()))
                if nh > bottom { nh = bottom; nw = max(minEdge, Int((Double(nh) * ratio).rounded())) }
                cropX = start.x; cropY = max(0, bottom - nh); cropW = nw; cropH = nh
            case .bottomLeft:
                let right = start.x + start.width
                var nw = min(cropW, right)
                var nh = max(minEdge, Int((Double(nw) / ratio).rounded()))
                if start.y + nh > bundle.height { nh = bundle.height - start.y; nw = max(minEdge, Int((Double(nh) * ratio).rounded())) }
                cropX = max(0, right - nw); cropY = start.y; cropW = nw; cropH = nh
            case .bottomRight:
                var nw = min(cropW, bundle.width - cropX)
                var nh = max(minEdge, Int((Double(nw) / ratio).rounded()))
                if cropY + nh > bundle.height { nh = bundle.height - cropY; nw = max(minEdge, Int((Double(nh) * ratio).rounded())) }
                cropW = max(minEdge, nw); cropH = max(minEdge, nh)
            case .drawNew(let ax, let ay):
                let curX = min(max(0, Double((g.location.x - imgRect.minX) * scaleX)), Double(bundle.width))
                let curY = min(max(0, Double((g.location.y - imgRect.minY) * scaleY)), Double(bundle.height))
                let dx = curX - ax
                let dy = curY - ay
                let signX: Double = dx >= 0 ? 1.0 : -1.0
                let signY: Double = dy >= 0 ? 1.0 : -1.0
                let availW = signX > 0 ? (Double(bundle.width) - ax) : ax
                let availH = signY > 0 ? (Double(bundle.height) - ay) : ay
                var nw = max(Double(minEdge), min(abs(dx), availW))
                var nh = nw / ratio
                if nh > availH {
                    nh = max(Double(minEdge), availH)
                    nw = min(availW, nh * ratio)
                }
                let endX = ax + signX * nw
                let endY = ay + signY * nh
                cropX = max(0, Int(min(ax, endX).rounded(.down)))
                cropY = max(0, Int(min(ay, endY).rounded(.down)))
                cropW = max(minEdge, Int(abs(endX - ax).rounded()))
                cropH = max(minEdge, Int(abs(endY - ay).rounded()))
            }
            clampCrop(bundle: bundle)
        }
        let nowFull = currentCropRect(for: bundle).coversFullImage(width: bundle.width, height: bundle.height)
        scope = nowFull ? .full : .custom
        if nowFull && layout == .figureInset { layout = .composite }
    }

    private func buildMaskLayerSpecs() -> [ExportMaskLayerSpec] {
        guard showMasks, !model.maskLayers.isEmpty else { return [] }
        let chosen: [SegmentationMaskLayer]
        if let specificID = selectedMaskLayerID,
           let match = model.maskLayers.first(where: { $0.id == specificID }) {
            chosen = [match]
        } else {
            let visible = model.maskLayers.filter(\.isVisible)
            chosen = visible.isEmpty ? (model.activeMaskLayer.map { [$0] } ?? []) : visible
        }
        return chosen.map { layer in
            ExportMaskLayerSpec(
                plane: layer.effectivePlane(),
                colorARGB: layer.colorARGB,
                opacity: model.maskOpacity,
                style: maskRenderStyle
            )
        }
    }

    private func buildThresholdSpec(bundle: ChannelBundle) -> ExportThresholdSpec? {
        guard showThreshold && model.thresholdEnabled && !bundle.isLabelMask else { return nil }
        let roiCrop: ExportCropRect? = model.resolvedAnalysisROIRect.map { r in
            ExportCropRect(
                x: Int(r.minX.rounded(.down)),
                y: Int(r.minY.rounded(.down)),
                width: max(1, Int(r.width.rounded(.up))),
                height: max(1, Int(r.height.rounded(.up)))
            ).clamped(toWidth: bundle.width, height: bundle.height)
        }
        return ExportThresholdSpec(
            channelIndex: model.thresholdChannelIndex,
            lower: model.thresholdLower,
            upper: model.thresholdUpper,
            mode: model.thresholdOverlayMode,
            opacity: model.thresholdOpacity,
            roiBounds: roiCrop
        )
    }

    private func buildPartnerSpec(bundle: ChannelBundle) -> ExportPartnerSpec? {
        let partnerDisplays: [ChannelDisplaySettings] = model.partnerChannelStates.map { st in
            ChannelDisplaySettings(
                blackPoint: st.blackPoint,
                whitePoint: st.whitePoint,
                gamma: st.gamma,
                tint: st.tint,
                lut: st.lut,
                isVisible: st.isVisible,
                customLUTName: st.customLUTName,
                customLUTPath: st.customLUTPath
            )
        }
        let partnerOpacities = model.partnerChannelStates.map(\.opacity)
        let useRawSibling = (model.compareBundle == nil && bundle.hasAnyRawSibling && (model.compareSource == .rawSibling || layout == .stageDifference))

        let mode: ExportPartnerMode? = {
            if layout == .stageDifference {
                return .difference(gain: model.diffGain)
            }
            if model.showPartnerBlink && model.compareBundle != nil {
                return .blinkPartner
            }
            switch model.activeCompare {
            case .off:
                if layout == .splitGrid && splitGridIncludePartner && model.compareBundle != nil {
                    return .partnerOverlay(opacity: model.partnerOverlayOpacity)
                }
                return nil
            case .wipe:
                return .wipe(position: model.wipePosition)
            case .anaglyph:
                return .anaglyph
            case .partnerOverlay:
                return .partnerOverlay(opacity: model.partnerOverlayOpacity)
            case .difference:
                return .difference(gain: model.diffGain)
            }
        }()

        guard let mode else { return nil }
        return ExportPartnerSpec(
            mode: mode,
            partnerNudge: model.partnerNudge,
            partnerChannelDisplay: partnerDisplays,
            partnerChannelOpacities: partnerOpacities,
            useRawSiblingAsPartner: useRawSibling,
            fullImageWidth: bundle.width,
            fullImageHeight: bundle.height
        )
    }

    private func formatRulerBadge(_ m: (px: Double, um: Double?, angle: Double), widthPx: Int) -> String {
        var parts: [String] = []
        if let um = m.um {
            parts.append(um >= 100 ? String(format: "%.1f µm", um) : String(format: "%.2f µm", um))
        }
        parts.append(String(format: "%.1f px", m.px))
        if widthPx > 1 { parts.append("w=\(widthPx)") }
        parts.append(String(format: "%.1f°", m.angle))
        return parts.joined(separator: " · ")
    }

    private func buildConfig(bundle: ChannelBundle) -> ExportConfiguration {
        let crop = isCropped(bundle: bundle) ? currentCropRect(for: bundle) : nil
        let cellFilterMode: Int = switch model.spotCellFilter {
        case .all: 0
        case .inCell: 1
        case .outsideCell: 2
        }
        let colocAllowed: Set<Int>? = (model.spotColocOnlyOverlay && !model.spotColocHighlightIDs.isEmpty)
            ? model.spotColocHighlightIDs : nil
        let rulerLbl: String? = model.rulerMeasurement.map { formatRulerBadge($0, widthPx: model.rulerLineWidthPx) }

        return ExportConfiguration(
            layout: layout,
            format: format,
            cropRect: crop,
            showRaw: model.showRaw,
            showClipOverlay: showClipOverlay && !bundle.isLabelMask,
            showMasks: showMasks && (!model.maskLayers.isEmpty || bundle.hasMaskOverlay || bundle.isLabelMask),
            showScaleBar: showScaleBar && bundle.hasValidCalibration,
            scaleBarCorner: scaleBarCorner,
            showScaleBarLabel: showScaleBarLabel,
            showStitchSeams: showStitchSeams && (crop == nil || layout == .figureInset),
            showSpotiflow: showSpotiflow && (model.effectiveSpotiflow?.spots.isEmpty == false),
            spotProbThreshold: model.spotProbThreshold,
            spotChannelThresholds: model.spotChannelThresholds,
            hiddenSpotChannels: model.effectiveSpotiflow.map { model.effectiveHiddenSpotChannelLabels(for: $0) } ?? [],
            overrideSpotiflow: model.effectiveSpotiflow,
            spotCellFilterMode: cellFilterMode,
            spotColocAllowedIDs: colocAllowed,
            showChannelLabels: showChannelLabels,
            showChannelLegend: showChannelLegend && !bundle.isLabelMask && !bundle.isStandardRGB,
            channelLegendCorner: channelLegendCorner,
            customChannelNames: customChannelNames,
            outputScale: layout == .figureInset ? 1 : outputScale,
            maxOutputEdge: maxOutputEdge,
            dpi: dpi,
            saveRecipeSidecar: saveRecipeSidecar,
            diffGain: model.diffGain,
            labelSize: labelSize,
            splitGridVisibleOnly: splitGridVisibleOnly,
            splitGridIncludePartner: splitGridIncludePartner,
            raw16PreserveAllChannels: raw16PreserveAllChannels,
            maskLayers: buildMaskLayerSpecs(),
            showManagedROIs: showManagedROIs && !model.managedROIs.isEmpty,
            managedROIs: showManagedROIs ? model.managedROIs : [],
            showROILabels: showROILabels,
            thresholdOverlay: buildThresholdSpec(bundle: bundle),
            showRuler: showRuler && model.ruler != nil,
            rulerStart: showRuler ? model.ruler?.start : nil,
            rulerEnd: showRuler ? model.ruler?.end : nil,
            rulerWidthPx: model.rulerLineWidthPx,
            rulerLabel: rulerLbl,
            partnerSpec: buildPartnerSpec(bundle: bundle)
        )
    }

    private func scheduleOutputPreview() {
        guard studioMode == .imageFigure, stageTab == .preview, let bundle = model.bundle else { return }
        previewToken += 1
        let token = previewToken
        var cfg = buildConfig(bundle: bundle)
        if cfg.format == .rawTIFF16 {
            cfg.format = .png
            cfg.showScaleBar = false
            cfg.showChannelLegend = false
            cfg.showChannelLabels = false
            cfg.showMasks = false
            cfg.maskLayers = []
            cfg.showManagedROIs = false
            cfg.managedROIs = []
            cfg.showStitchSeams = false
            cfg.showSpotiflow = false
            cfg.showClipOverlay = false
            cfg.thresholdOverlay = nil
            cfg.showRuler = false
            cfg.rulerStart = nil
            cfg.rulerEnd = nil
            cfg.partnerSpec = nil
        }
        if cfg.layout == .individualChannels { cfg.layout = .composite }
        if cfg.maxOutputEdge == nil { cfg.maxOutputEdge = 1200 }
        let immutableCfg = cfg
        let partner = model.compareBundle
        isRenderingPreview = true
        Task {
            let img = await Task.detached(priority: .userInitiated) {
                try? HeadlessExporter.renderConfiguredCGImage(bundle: bundle, partner: partner, config: immutableCfg)
            }.value
            await MainActor.run {
                guard previewToken == token else { return }
                isRenderingPreview = false
                outputPreviewImage = img
            }
        }
    }

    private func cropDimensionReadout(bundle: ChannelBundle) -> String {
        let c = currentCropRect(for: bundle)
        if let um = bundle.physicalSizeXUm, um > 0 {
            return String(format: "%d × %d px (%.1f × %.1f µm)", c.width, c.height, Double(c.width) * um, Double(c.height) * um)
        }
        return "\(c.width) × \(c.height) px"
    }

    private func outputSummaryLine(bundle: ChannelBundle) -> String {
        let c = currentCropRect(for: bundle)
        let visibleCount = bundle.channels.filter(\.display.isVisible).count
        let effectiveVisibleCount = visibleCount > 0 ? visibleCount : bundle.channels.count
        if format == .rawTIFF16 {
            let chCount = raw16PreserveAllChannels ? bundle.channels.count : effectiveVisibleCount
            let files = layout == .individualChannels ? "\(chCount) files" : "1 multi-page file"
            return "Lossless 16-bit uint16 · \(c.width) × \(c.height) · \(chCount) ch · \(files)"
        }
        if layout == .figureInset {
            let dim = maxOutputEdge.map { "≤\($0) px" } ?? "Overview + \(c.width) × \(c.height) inset"
            return "\(layout.rawValue) · \(format.rawValue) · \(dim) · \(dpi) DPI"
        }
        let w = c.width * outputScale
        let h = c.height * outputScale
        let dim = maxOutputEdge.map { "≤\($0) px" } ?? "\(w) × \(h) px"
        let chCount = splitGridVisibleOnly ? effectiveVisibleCount : bundle.channels.count
        let multi = layout == .individualChannels ? " · \(chCount + 1) files" : ""
        return "\(layout.rawValue) · \(format.rawValue) · \(dim) · \(dpi) DPI\(multi)"
    }

    private func exportButtonTitle(bundle: ChannelBundle) -> String {
        if layout == .individualChannels {
            let visible = bundle.channels.filter(\.display.isVisible)
            let rawCh = raw16PreserveAllChannels ? bundle.channels.count : (visible.isEmpty ? bundle.channels.count : visible.count)
            let displayCh = splitGridVisibleOnly ? (visible.isEmpty ? bundle.channels.count : visible.count) : bundle.channels.count
            let n = format == .rawTIFF16 ? rawCh : (displayCh + 1)
            return "Export \(n) Files…"
        }
        return "Export \(format.rawValue)…"
    }

    private func copyConfiguredToClipboard(bundle: ChannelBundle) {
        var cfg = buildConfig(bundle: bundle)
        if cfg.format == .rawTIFF16 { cfg.format = .png }
        let finalCfg = cfg
        let partner = model.compareBundle
        isExporting = true
        errorBanner = nil
        Task {
            do {
                let (pngData, w, h) = try await Task.detached(priority: .userInitiated) { () throws -> (Data, Int, Int) in
                    let img = try HeadlessExporter.renderConfiguredCGImage(bundle: bundle, partner: partner, config: finalCfg)
                    let data = NSMutableData()
                    guard let dest = CGImageDestinationCreateWithData(data as CFMutableData, UTType.png.identifier as CFString, 1, nil) else {
                        throw FieldglassError.exportFailed("PNG encoding failed.")
                    }
                    CGImageDestinationAddImage(dest, img, nil)
                    guard CGImageDestinationFinalize(dest) else {
                        throw FieldglassError.exportFailed("PNG encoding failed.")
                    }
                    return (data as Data, img.width, img.height)
                }.value
                await MainActor.run {
                    isExporting = false
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setData(pngData, forType: .png)
                    statusBanner = "Copied \(w) × \(h) PNG"
                    model.flashStatus("Copied \(w) × \(h) PNG to clipboard")
                }
            } catch {
                await MainActor.run {
                    isExporting = false
                    errorBanner = error.localizedDescription
                }
            }
        }
    }

    private func runExportSavePanel(bundle: ChannelBundle) {
        let cfg = buildConfig(bundle: bundle)
        let panel = NSSavePanel()
        panel.title = layout == .individualChannels ? "Export Per-Channel Files (Choose Base Name)" : "Export \(layout.rawValue) (\(format.rawValue))"
        panel.allowedContentTypes = [format.utType]
        panel.canCreateDirectories = true
        panel.directoryURL = bundle.sourceDirectory

        var suffixParts: [String] = []
        switch layout {
        case .composite: suffixParts.append(format == .rawTIFF16 ? "16bit" : (model.showRaw ? "raw" : "composite"))
        case .splitGrid: suffixParts.append("split_grid")
        case .figureInset: suffixParts.append("inset")
        case .individualChannels: suffixParts.append("channels")
        case .stageDifference: suffixParts.append("residual")
        }
        if let crop = cfg.cropRect {
            suffixParts.append("crop_\(crop.width)x\(crop.height)")
        }
        let stem = "\(bundle.title)_\(suffixParts.joined(separator: "_"))"
        panel.nameFieldStringValue = "\(stem).\(format.fileExtension)"
        guard panel.runModal() == .OK, let outURL = panel.url else { return }

        let partner = model.compareBundle
        isExporting = true
        errorBanner = nil
        Task {
            do {
                let written = try await Task.detached(priority: .userInitiated) {
                    try HeadlessExporter.exportConfigured(bundle: bundle, partner: partner, config: cfg, to: outURL)
                }.value
                await MainActor.run {
                    isExporting = false
                    let msg = written.count == 1
                        ? "Exported \(written[0].lastPathComponent)"
                        : "Exported \(written.count) files to \(outURL.deletingLastPathComponent().lastPathComponent)/"
                    statusBanner = msg
                    model.flashStatus(msg)
                }
            } catch {
                await MainActor.run {
                    isExporting = false
                    errorBanner = error.localizedDescription
                }
            }
        }
    }
}
