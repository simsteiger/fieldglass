import AppKit
import Foundation
import SwiftUI
import FieldglassCore

// DIPS workbench logic on AppModel: stage compare (wipe / residual), cell inspector, seam QC, runner entry points.

/// Equatable channel metadata projection for spot overlays so B/W/gamma display drags never invalidate spot canvases.
struct SpotOverlayChannelInfo: Equatable, Sendable {
    let index: Int
    let label: String
    let wavelengthNm: Int?
    let tintR: Double
    let tintG: Double
    let tintB: Double
    let isVisible: Bool

    /// Mirrors `SpotiflowReader.spotMatchesChannel(_:channel:)` verbatim without observing `AppModel.bundle`.
    func matches(_ spot: SpotiflowSpot) -> Bool {
        if let cNm = wavelengthNm {
            if let sNm = spot.wavelengthNm { return sNm == cNm }
            if let parsed = ChannelLoader.parseWavelengthNm(from: spot.channelLabel) {
                return parsed == cNm
            }
            return false
        }
        return spot.channelLabel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            == label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// Mirrors `SpotiflowReader.summaryMatchesChannel(_:channel:)` verbatim without observing `AppModel.bundle`.
    func matches(_ summary: SpotiflowChannelSummary) -> Bool {
        if let cNm = wavelengthNm {
            if let sNm = summary.wavelengthNm { return sNm == cNm }
            if let parsed = ChannelLoader.parseWavelengthNm(from: summary.label) {
                return parsed == cNm
            }
            return false
        }
        return summary.label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            == label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}

enum StageCompareMode: String, CaseIterable {
    case off
    case wipe
    case difference
    case anaglyph
    case partnerOverlay
}

enum CompareSource: Equatable {
    /// Another DIPS stage of the same FOV (decoded into `compareBundle`).
    case stage
    /// The same-shape raw sibling planes already attached to the bundle.
    case rawSibling
    /// Any arbitrary second image loaded via `File › Compare Partner Image… (⌘D)` or `.fgspatial` `partner_image`.
    case externalPartner
}

extension AppModel {
    // MARK: Reset

    func resetWorkbenchState(preserveReactiveManagers: Bool = false) {
        flushPendingAutoSaveSidecarIfNeeded()
        enhanceTask?.cancel()
        enhanceTask = nil
        enhanceRequestToken &+= 1
        isComputingEnhancePreview = false
        enhanceConfig = .off
        enhanceBeforeAfterHold = false
        if !enhancedPlanesByChannel.isEmpty {
            enhancedPlanesByChannel = [:]
        }
        enhanceTextureGeneration &+= 1
        compareToken += 1
        compareTask?.cancel()
        compareTask = nil
        compareMode = .off
        compareBundle = nil
        compareSource = nil
        isCompareLoading = false
        compareGeneration += 1
        setSelectedCell(id32: nil)
        activeSignalProfileFilter = nil
        if gatedCellHighlightIDs != nil {
            setGatedCellHighlightIDs(nil)
        }
        showPopulationPopover = false
        showProvenancePopover = false
        showStitchSeams = false
        closeDataBoundSubwindows(keepRunningRunner: true, preserveReactiveManagers: preserveReactiveManagers)
        inspectedSeamID = nil
        cachedProcessContext = nil
        processTileCache = [:]
        discoveredStitchableIMSTiles = []
        imsTileGridURLs = []
        withImplicitUndoSuppressed {
            customSpotiflowRuns = []
            activeSpotiflowRunID = nil
            compareSpotiflowRunID = nil
            spotLayerColors = [:]
            spotLayerCustomNames = [:]
            hiddenSpotLayerIDs = []
            removedSpotLayerIDs = []
        }
        excludedSpotIDsByRunID = [:]
        manualAddedSpotsByRunID = [:]
        showExcludedSpotsInTable = false
        curatedSpotRunsCache = nil
        spotCurationVersion &+= 1
        spotDetectionChannelIndices = []
        spotDetectionChannelsInitialized = false
        isRunningInstantSpots = false
        fijiRSFISHBatchToken &+= 1
        fijiRSFISHBatchTask?.cancel()
        fijiRSFISHBatchTask = nil
        fijiRSFISHQueueProgress = nil
        fijiRSFishWatchCleanup?()
        fijiRSFishWatchCleanup = nil
        fijiRSFishWatchTask?.cancel()
        fijiRSFishWatchTask = nil
        spotCompareFilter = .all
        userModifiedSpotThreshold = false
        spotChannelThresholds = [:]
        showSpotiflowOverlay = false
        hiddenSpotChannels = []
        spotSyncWithImageChannels = true
        spotROIMode = false
        spotROIOpensInvestigatorOnRelease = false
        spotROIRect = nil
        spotROIDragStart = nil
        spotInvestigationScope = .fullImage
        selectedSpotID = nil
        selectedSpotRunID = nil
        hoveredSpotID = nil
        hoveredSpotCache = nil
        spotColocOnlyOverlay = false
        spotColocHighlightIDs = []
        spotColocPairLabels = nil
        spotCompartmentHighlightIDs = []
        spotCompartmentHighlightRunID = nil
        spotCellFilter = .all
        spotFilterCache = nil
        spotGridFilterCache = nil
        spotCompareCache = nil
        spotSpatialIndexCache = nil
        perLayerSpotSpatialIndices.removeAll()
        perLayerSpotFilterCache.removeAll()
        compartmentHighlightSpotsCache = nil
        spotMaskRebindTask?.cancel()
        spotMaskRebindTask = nil
        spotMaskRebindToken &+= 1
        spotProjectRebindTask?.cancel()
        spotProjectRebindTask = nil
        spotProjectRebindToken &+= 1
        roiMeasureTask?.cancel()
        roiMeasureTask = nil
        roiMeasureToken &+= 1
        roiMeasureDebounceTask?.cancel()
        roiMeasureDebounceTask = nil
        spotCellCountsCache = nil
        // Multi-ROI, Threshold, Colocalization, Pixel Matrix & Fiji Round-Trip state MUST reset on image switch
        // so ROIs and analyses from one image can NEVER leak or reappear on another image.
        managedROIs = []
        selectedROIID = nil
        selectedROIIDs = []
        hoveredROIID = nil
        roiDrawTool = .none
        activeROIDragStart = nil
        activeROIDragCurrent = nil
        activePolygonPoints = []
        activeMultiPoints = []
        draggingROIID = nil
        draggingROILastImagePt = nil
        resizingROICorner = nil
        resetROIInteractionState()
        roiInteraction.lockedDragTileIndex = nil
        roiInteraction.lastHitTestedTileIndex = nil
        canvas?.resetAllDragStates()
        roiMeasurements = []
        maskLayers = []
        activeMaskLayerID = nil
        bundleMaskSourceLayerID = nil
        dirtyMaskLayerIDs = []
        maskLayerEditGenerations = [:]
        pendingAutoSaveAfterCurrentWrite = false
        roiSidecarLoadFailed = false
        isRestoringSavedROIs = false
        loadedOrWrittenFGMaskPaths = []
        removedMaskLayerPaths = []
        maskPlanes32ByID = [:]
        effectiveMask32Cache = [:]
        effectiveMask16Cache = [:]
        lastMaskStats = nil
        isExtractingMaskStats = false
        maskStatsScope = .fullImage
        compartmentAnalysisTask?.cancel()
        compartmentAnalysisTask = nil
        isComputingCompartmentAnalysis = false
        cachedCompartmentAnalysis = nil
        activeCompartmentFilter = nil
        cachedInlineSpotPSFResults = []
        detectCompanionQC = nil
        spotReactiveSyncTask?.cancel()
        spotReactiveSyncTask = nil
        timeSeriesProfile = nil
        isComputingTimeSeries = false
        clearUndoHistory()
        analysisScope = .fullImage
        thresholdEnabled = false
        thresholdChannelIndex = 0
        thresholdOverlayMode = 0
        thresholdLower = 500
        thresholdUpper = 65535
        activeAutoThresholdMethod = nil
        thresholdPrefixCache = nil
        lastParticleSummary = nil
        lastParticlePopulationMeanIntensity = nil
        lastColocalization = nil
        showPixelMatrix = false
        pinnedPixelMatrixCoord = nil
        fijiRoundTripNotice = nil
        fijiWatcher?.stop()
        fijiWatcher = nil
        resetSpatialState()
        runner.resetForNewDataset()
    }

    // MARK: Stage & Partner compare (W wipe · D residual · Anaglyph C/M)

    /// True when any comparison partner exists (regardless of whether Split Grid is currently active).
    var hasPartnerAvailable: Bool {
        guard let b = bundle, !b.isLabelMask else { return false }
        if compareSource == .externalPartner && compareBundle != nil { return true }
        guard !b.isStandardRGB else { return false }
        return hasValidStageCache() || b.dipsStages.count > 1 || b.hasAnyRawSibling
    }

    /// A partner exists for single-viewport compare: external partner (⌘D / .fgspatial, ANY dimensions), cached stage, another stage on disk, or raw sibling planes.
    var canCompare: Bool {
        guard !splitGrid else { return false }
        return hasPartnerAvailable
    }

    private var partnerReady: Bool {
        switch compareSource {
        case .stage?: return compareBundle != nil
        case .rawSibling?: return bundle?.hasAnyRawSibling == true
        case .externalPartner?: return compareBundle != nil
        case nil: return false
        }
    }

    /// The compare mode the shader actually renders (off until the partner is decoded; always off in split grid).
    var activeCompare: StageCompareMode {
        compareMode != .off && partnerReady && !splitGrid && bundle?.isLabelMask != true ? compareMode : .off
    }

    /// 0 off, 1 wipe, 2 difference, 3 cyan/magenta anaglyph, 4 multi-channel partner overlay, 5 Spacebar partner blink — what the Metal uniform carries.
    var gpuCompareCode: Int {
        if showPartnerBlink && compareSource == .externalPartner && compareBundle != nil && !splitGrid && bundle?.isLabelMask != true {
            return 5
        }
        switch activeCompare {
        case .off: return 0
        case .wipe: return 1
        case .difference: return 2
        case .anaglyph: return 3
        case .partnerOverlay: return 4
        }
    }

    func toggleCompare(_ mode: StageCompareMode) {
        setCompare(compareMode == mode ? .off : mode)
    }

    func setCompare(_ mode: StageCompareMode) {
        showPartnerBlink = false
        if mode == .off {
            compareToken += 1
            compareTask?.cancel()
            compareTask = nil
            compareMode = .off
            isCompareLoading = false
            // Keep an explicitly loaded external partner (.fgspatial / ⌘D) ready for instant re-toggling.
            if compareSource != .externalPartner {
                compareBundle = nil
                compareSource = nil
            }
            compareGeneration += 1
            requestRedraw()
            return
        }
        if splitGrid {
            flashStatus("Compare mode is unavailable in Split Grid — press G to leave the grid")
            return
        }
        guard canCompare else {
            flashStatus("Compare needs a partner image (⌃⌘D), a second DIPS stage, or a raw sibling")
            return
        }
        if mode == .wipe {
            exitAllInteractiveModes()
        }
        stopCine()
        compareMode = mode
        if compareSource == .externalPartner && compareBundle != nil {
            compareGeneration += 1
            requestRedraw()
            return
        }
        resolveCompare()
        requestRedraw()
    }

    /// Picks the partner: loaded external partner → cached stage (0 ms) → async-load the natural neighbour stage → raw sibling planes.
    func resolveCompare() {
        guard let b = bundle, compareMode != .off else { return }
        if compareSource == .externalPartner, compareBundle != nil {
            compareGeneration += 1
            return
        }
        compareToken += 1
        compareTask?.cancel()
        compareTask = nil
        if hasValidStageCache(), let cached = stageCache?.bundle,
           cached.width == b.width, cached.height == b.height {
            compareBundle = cached
            compareSource = .stage
            isCompareLoading = false
            compareGeneration += 1
            return
        }
        if b.dipsStages.count > 1 {
            loadPartnerStage(for: b)
        } else if b.hasAnyRawSibling {
            compareBundle = nil
            compareSource = .rawSibling
            isCompareLoading = false
            compareGeneration += 1
        }
    }

    /// Natural neighbour: Denoised ↔ Corrected, Corrected ↔ Uncorrected, Uncorrected ↔ Corrected.
    private func loadPartnerStage(for b: ChannelBundle) {
        let stages = b.dipsStages
        let idx = stages.firstIndex(where: \.isCurrent) ?? 0
        let partner = idx > 0 ? stages[idx - 1] : stages[min(idx + 1, stages.count - 1)]
        guard !partner.isCurrent, !partner.urls.isEmpty else {
            compareMode = .off
            return
        }
        compareBundle = nil
        compareSource = .stage
        isCompareLoading = true
        compareGeneration += 1
        let token = compareToken
        let urls = partner.urls
        let z = b.stackDimensions?.hasZ == true ? displayZ : nil
        let t = displayT
        let mip = isMIP
        let projKind = zProjectionMode
        let projRange = zProjectionRange
        compareTask?.cancel()
        compareTask = Task { [weak self] in
            let workTask = Task.detached(priority: .userInitiated) { () -> Result<ChannelBundle, any Error> in
                if Task.isCancelled { return .failure(CancellationError()) }
                return Result {
                    try AppModel.loadStageBundle(
                        urls: urls,
                        zIndex: z,
                        tIndex: t,
                        mip: mip,
                        projectionKind: projKind,
                        zRange: projRange
                    ).bundle
                }
            }
            let result = await withTaskCancellationHandler {
                await workTask.value
            } onCancel: {
                workTask.cancel()
            }
            guard !Task.isCancelled, let self, token == self.compareToken else { return }
            self.compareTask = nil
            self.isCompareLoading = false
            switch result {
            case .success(let loaded):
                guard let cur = self.bundle, loaded.width == cur.width, loaded.height == cur.height else {
                    self.compareMode = .off
                    self.compareSource = nil
                    self.flashStatus("\(partner.displayName) has a different shape — cannot compare")
                    self.requestRedraw()
                    return
                }
                self.compareBundle = loaded
                self.compareGeneration += 1
                self.requestRedraw()
            case .failure(let error):
                if error is CancellationError { return }
                self.compareMode = .off
                self.compareSource = nil
                self.errorMessage = error.localizedDescription
                self.requestRedraw()
            }
        }
    }

    /// Called after any same-FOV bundle install (slice, stage swap, blink): the partner must be re-resolved.
    /// External partner bundles (`⌘D` / `.fgspatial`) are preserved untouched across Z/T/MIP/Stage changes
    /// without bumping `compareGeneration` or forcing redundant GPU texture re-uploads.
    func refreshCompareAfterInstall() {
        if compareSource == .externalPartner, compareBundle != nil {
            return
        }
        guard compareMode != .off else { return }
        compareBundle = nil
        compareGeneration += 1
        resolveCompare()
    }

    /// Partner planes aligned to the primary channels (matched by wavelength, else index).
    func partnerPlanes() -> [TIFFPlane?] {
        guard let b = bundle else { return [] }
        let channels = Array(b.channels.prefix(Self.maxChannels))
        switch compareSource {
        case .stage?:
            guard let cb = compareBundle, cb.width == b.width, cb.height == b.height else { return [] }
            return channels.enumerated().map { i, ch in
                let match = cb.channels.first { ch.wavelengthNm != nil && $0.wavelengthNm == ch.wavelengthNm }
                    ?? (cb.channels.indices.contains(i) ? cb.channels[i] : nil)
                guard let match else { return nil }
                return showRaw ? (match.rawPlane ?? match.plane) : match.plane
            }
        case .externalPartner?:
            guard let cb = compareBundle else { return [] }
            // Load ALL channels of multi-channel partner images (any dimensions: Metal samples against independent partnerWidth × partnerHeight!)
            // rather than truncating to primary's channel count or rejecting mismatched FOV sizes.
            return Array(cb.channels.prefix(Self.maxChannels)).map { $0.plane }
        case .rawSibling?:
            return channels.map { ch in
                let plane = showRaw ? ch.plane : ch.rawPlane
                guard let plane, plane.width == b.width, plane.height == b.height else { return nil }
                return plane
            }
        case nil:
            return []
        }
    }

    /// (left of the curtain, right of the curtain) stage pills.
    var compareLabels: (partner: String, current: String) {
        guard let b = bundle else { return ("PARTNER", "CURRENT") }
        let current: String
        if let label = spatialBundle?.manifest.primaryLabel, !label.isEmpty {
            current = label.uppercased()
        } else if let stage = b.dipsStages.first(where: \.isCurrent) {
            current = stage.displayName.uppercased()
        } else {
            current = showRaw ? "RAW" : "CORRECTED"
        }
        switch compareSource {
        case .stage?:
            if let cb = compareBundle { return (Self.stageLabel(cb), current) }
            return ("LOADING…", current)
        case .externalPartner?:
            let pLabel = arbitraryPartnerLabel ?? spatialBundle?.manifest.partnerLabel ?? compareBundle?.title ?? "PARTNER"
            return (pLabel.uppercased(), current)
        case .rawSibling?:
            return (showRaw ? "CORRECTED" : "RAW", current)
        case nil:
            return ("PARTNER", current)
        }
    }

    func setWipe(fraction: Double) {
        let clamped = min(max(fraction, 0.05), 0.95)
        guard clamped != wipePosition else { return }
        wipePosition = clamped
        requestRedraw()
    }

    func setDiffGain(_ gain: Float) {
        diffGain = min(max(gain.rounded(), 1), 10)
        requestRedraw()
    }

    // MARK: Cell inspector

    var canSelectCells: Bool {
        guard let b = bundle, !rulerMode, !splitGrid else { return false }
        let maskVisible = showMasks || b.isLabelMask || showDualMaskOverlay
        guard maskVisible else { return false }
        if !b.isLabelMask && !showDualMaskOverlay && !maskLayers.isEmpty {
            guard activeMaskLayer?.isVisible == true else { return false }
        }
        return b.hasMaskOverlay || b.isLabelMask || spatialMaskA != nil || spatialMaskB != nil
    }

    /// Lossless 32-bit label under an image pixel, independent of the mask-overlay visibility toggle.
    func cellLabel32(atPixel p: PixelCoord) -> UInt32? {
        guard let b = bundle else { return nil }
        if b.isLabelMask {
            if let m32 = activeMask32Plane(for: b) ?? b.maskPlane32 {
                let raw = m32.maskLabel32(atX: p.x, y: p.y)
                return raw > 0 ? raw : nil
            }
            let raw = b.channels.first?.plane.maskLabel32(atX: p.x, y: p.y) ?? 0
            return raw > 0 ? raw : nil
        }
        if let m32 = activeMask32Plane(for: b) {
            let raw = m32.maskLabel32(atX: p.x, y: p.y)
            return raw > 0 ? raw : nil
        }
        let raw = b.maskLabel32(atX: p.x, y: p.y)
        return raw > 0 ? raw : nil
    }

    /// Label under an image pixel, independent of the mask-overlay visibility toggle.
    func cellLabel(atPixel p: PixelCoord) -> UInt16? {
        guard let raw = cellLabel32(atPixel: p), raw <= UInt32(UInt16.max) else { return nil }
        return UInt16(raw)
    }

    /// Returns true when the device point lies on a labelled cell (used to guard double-click Fit).
    func hasCellAt(device p: CGPoint) -> Bool {
        guard canSelectCells, let b = bundle, localize(p).tile != nil else { return false }
        let ip = imagePoint(fromDevice: p)
        let x = Int(ip.x.rounded(.down))
        let y = Int(ip.y.rounded(.down))
        guard x >= 0, y >= 0, x < b.width, y < b.height else { return false }
        if showDualMaskOverlay {
            if let mA = spatialMaskA, (mA.label(x: x, y: y) ?? 0) > 0 { return true }
            if let mB = spatialMaskB, (mB.label(x: x, y: y) ?? 0) > 0 { return true }
        } else if let m32 = activeMask32Plane(for: b) {
            if (m32.label(x: x, y: y) ?? 0) > 0 { return true }
            return false
        }
        return cellLabel32(atPixel: PixelCoord(x: x, y: y)) != nil
    }

    /// Canvas click: labelled cell → select (supports 32-bit spatial cell IDs > 65,535); background → clear.
    func selectCell(atDevice p: CGPoint) {
        guard canSelectCells, let b = bundle, localize(p).tile != nil else { return }
        let ip = imagePoint(fromDevice: p)
        let x = Int(ip.x.rounded(.down))
        let y = Int(ip.y.rounded(.down))
        guard x >= 0, y >= 0, x < b.width, y < b.height else { return selectCell32(id: nil) }
        if showDualMaskOverlay, spatialBundle != nil && (spatialMaskA != nil || spatialMaskB != nil) {
            inspectSpatialCell(at: PixelCoord(x: x, y: y))
            return
        }
        if let m32 = activeMask32Plane(for: b) {
            if spatialBundle != nil, m32.url.standardizedFileURL == spatialMaskA?.url.standardizedFileURL {
                inspectSpatialCell(at: PixelCoord(x: x, y: y))
                return
            }
            let lid = m32.label(x: x, y: y) ?? 0
            selectCell32(id: lid > 0 ? lid : nil)
            return
        }
        selectCell32(id: cellLabel32(atPixel: PixelCoord(x: x, y: y)))
    }

    func selectCell(id: UInt16?) {
        setSelectedCell(id32: id.map(UInt32.init))
    }

    func selectCell32(id: UInt32?) {
        setSelectedCell(id32: id)
    }

    var selectedCellStats: DIPSCellStats? {
        if let id32 = selectedCellID32, let hit = bundle?.cellTable?.cellsByID32[id32] {
            return hit
        }
        guard let id = selectedCellID else { return nil }
        return bundle?.cellTable?.cellsByID[id]
    }

    /// Selects a cell from the population list and centers the canvas on its centroid at 200 %.
    func selectAndCenter(cell id: UInt16) {
        if splitGrid { toggleSplitGrid() }
        if let b = bundle, !b.isLabelMask && !showDualMaskOverlay {
            if !showMasks && (b.hasMaskOverlay || !maskLayers.isEmpty) {
                showMasks = true
            }
            if !maskLayers.isEmpty,
               let activeID = activeMaskLayer?.id,
               let idx = maskLayers.firstIndex(where: { $0.id == activeID }),
               !maskLayers[idx].isVisible {
                maskLayers[idx].isVisible = true
                bumpMaskLayerVersion()
            }
        }
        selectCell(id: id)
        if let b = bundle, let s = b.cellTable?.cellsByID[id], let cx = s.centroidX, let cy = s.centroidY {
            var targetX = cx
            var targetY = cy
            if b.overviewDownsampleFactor > 1, b.width > 0, b.height > 0 {
                let sx = b.originalWidth.map { Double($0) / Double(b.width) } ?? Double(b.overviewDownsampleFactor)
                let sy = b.originalHeight.map { Double($0) / Double(b.height) } ?? Double(b.overviewDownsampleFactor)
                if sx > 0 { targetX /= sx }
                if sy > 0 { targetY /= sy }
            }
            focus(onImage: CGPoint(x: targetX, y: targetY), atScale: 2.0)
            return
        }
        if let mask = activeMaskLayer?.effectivePlane() ?? bundle?.maskPlane,
           let rect = ZOrthoExtractor.cellBoundingRect(in: mask, cellID: id, padPx: 0) {
            focus(onImage: CGPoint(x: rect.midX, y: rect.midY), atScale: 2.0)
        }
    }

    func setSignalProfileFilter(_ profile: String?) {
        activeSignalProfileFilter = (activeSignalProfileFilter == profile) ? nil : profile
        requestRedraw()
    }

    func matchingCellIDs() -> [UInt16] {
        guard let filter = activeSignalProfileFilter, let table = bundle?.cellTable else { return [] }
        return table.orderedCellIDs.filter { table.cellsByID[$0]?.signalProfile == filter }
    }

    /// Cell IDs shown in the population quick-jump list (filtered by the active signal profile).
    var populationCellIDs: [UInt16] {
        guard let table = bundle?.cellTable else { return [] }
        guard let filter = activeSignalProfileFilter else { return table.orderedCellIDs }
        return table.orderedCellIDs.filter { table.cellsByID[$0]?.signalProfile == filter }
    }

    // MARK: Stitching seams (S)

    var canShowSeams: Bool { bundle?.stitchOverlay?.seams.isEmpty == false }

    func toggleSeams() {
        guard canShowSeams else {
            flashStatus("No stitching seam data for this image")
            return
        }
        showStitchSeams.toggle()
        flashStatus(showStitchSeams ? "Stitching seams on" : "Stitching seams off")
    }

    func seamImagePoints(_ s: DIPSStitchSeam) -> (CGPoint, CGPoint)? {
        guard let b = bundle else { return nil }
        let w = Double(b.width)
        let h = Double(b.height)
        return (CGPoint(x: s.x1 * w, y: s.y1 * h), CGPoint(x: s.x2 * w, y: s.y2 * h))
    }

    func seamOverlapImageRect(_ s: DIPSStitchSeam) -> CGRect? {
        guard let b = bundle, s.hasOverlapRect else { return nil }
        let w = Double(b.width)
        let h = Double(b.height)
        return CGRect(x: s.overlapX * w, y: s.overlapY * h, width: s.overlapW * w, height: s.overlapH * h)
    }

    func tileImageRect(_ t: DIPSStitchTile) -> CGRect? {
        guard let b = bundle, t.normW > 0, t.normH > 0 else { return nil }
        let w = Double(b.width)
        let h = Double(b.height)
        return CGRect(x: t.normX * w, y: t.normY * h, width: t.normW * w, height: t.normH * h)
    }

    private func computedVisibleSeamPillLayout(in overlay: DIPSStitchOverlay) -> (tileIndex: Int, tileRectPt: CGRect, pills: [(seam: DIPSStitchSeam, mid: CGPoint, segLen: CGFloat, isFlagged: Bool)]) {
        let s = max(backingScale, 0.5)
        let tiles = renderTiles
        let targetTileIndex = gridLayout != nil ? max(0, tiles.count - 1) : 0
        let tileRectPx = tiles.indices.contains(targetTileIndex) ? tiles[targetTileIndex].rect : CGRect(origin: .zero, size: viewportPixelSize)
        let tileRectPt = CGRect(x: tileRectPx.minX / s, y: tileRectPx.minY / s, width: tileRectPx.width / s, height: tileRectPx.height / s)
        let pillInsetX = min(76, tileRectPt.width * 0.2)
        let pillInsetY = min(52, tileRectPt.height * 0.2)
        let pillBounds = tileRectPt.insetBy(dx: pillInsetX, dy: pillInsetY)
        let largeStitch = overlay.seams.count > 16
        let worstID = overlay.worstSeam?.id

        var visiblePills: [(seam: DIPSStitchSeam, mid: CGPoint, segLen: CGFloat, isFlagged: Bool)] = []
        for seam in overlay.seams {
            guard let (ia, ib) = seamImagePoints(seam) else { continue }
            let a = viewPoint(fromImage: ia, tile: targetTileIndex)
            let b = viewPoint(fromImage: ib, tile: targetTileIndex)
            guard let (ca, cb) = StitchSeamOverlay.clipSegment(a, b, to: pillBounds) else { continue }
            let segLen = hypot(cb.x - ca.x, cb.y - ca.y)
            guard segLen >= 68 else { continue }
            let mid = CGPoint(x: (ca.x + cb.x) * 0.5, y: (ca.y + cb.y) * 0.5)
            let isFlagged = seam.confidence < 0.85 || (largeStitch && seam.id == worstID)
            if largeStitch && segLen < 150 && !isFlagged { continue }
            visiblePills.append((seam, mid, segLen, isFlagged))
        }
        if visiblePills.count > 24 {
            visiblePills.sort {
                if $0.isFlagged != $1.isFlagged { return $0.isFlagged }
                return $0.seam.confidence < $1.seam.confidence
            }
            visiblePills = Array(visiblePills.prefix(24))
        }
        return (targetTileIndex, tileRectPt, visiblePills)
    }

    /// Single source of truth for which seam pills are visible & clickable (shared by `StitchSeamOverlay` and `handleSeamPillClick`).
    func visibleSeamPills(in overlay: DIPSStitchOverlay) -> [DIPSStitchSeam] {
        computedVisibleSeamPillLayout(in: overlay).pills.map(\.seam)
    }

    func hitTestSeamPill(atDevice devicePoint: CGPoint) -> DIPSStitchSeam? {
        guard showStitchSeams, let overlay = bundle?.stitchOverlay, !overlay.seams.isEmpty else { return nil }
        let s = max(backingScale, 0.5)
        let click = CGPoint(x: devicePoint.x / s, y: devicePoint.y / s)
        let layout = computedVisibleSeamPillLayout(in: overlay)
        guard layout.tileRectPt.contains(click) else { return nil }
        for item in layout.pills {
            if abs(click.x - item.mid.x) <= 64 && abs(click.y - item.mid.y) <= 13 {
                return item.seam
            }
        }
        return nil
    }

    /// Hit-tests visible seam confidence pills from `CompositorMTKView.mouseUp` so clicking a seam
    /// opens the Pre-Stitch Inspector while keeping the entire seam overlay `.allowsHitTesting(false)`
    /// (zero stolen scroll/pinch zoom events and 120 FPS even on huge 10×10+ stitches!).
    func handleSeamPillClick(atDevice devicePoint: CGPoint) -> Bool {
        guard let seam = hitTestSeamPill(atDevice: devicePoint) else { return false }
        openStitchInspector(seam: seam)
        return true
    }

    func openStitchInspector(seam: DIPSStitchSeam? = nil) {
        guard let overlay = bundle?.stitchOverlay, !overlay.seams.isEmpty else {
            flashStatus("No stitching graph data for this image")
            return
        }
        let target = seam ?? overlay.worstResidualSeam ?? overlay.worstSeam ?? overlay.seams.first
        inspectedSeamID = target?.id
        showStitchInspector = true
    }

    func jumpToSeam(_ seam: DIPSStitchSeam) {
        guard let (a, c) = seamImagePoints(seam) else { return }
        showStitchSeams = true
        showStitchInspector = false
        focus(onImage: CGPoint(x: (a.x + c.x) / 2, y: (a.y + c.y) / 2), atScale: 2.0)
        flashStatus(String(format: "Seam F%d↔F%d · conf %.2f · Δ%.1fpx", seam.tileA, seam.tileB, seam.confidence, seam.residualPx))
    }

    func jumpToWorstSeam() {
        guard let seam = bundle?.stitchOverlay?.worstSeam else { return }
        jumpToSeam(seam)
    }

    // MARK: Pipeline stepper & runner

    func openRunner(_ kind: DIPSCommandKind? = nil) {
        if let kind { runnerKind = kind }
        // Wire Cellpose auto-attach permanently on the model so closing the runner window mid-job still attaches the new mask layer!
        runner.onCellposeSucceeded = { [weak self] maskURL, mode, layerName, scopeLabel, modelLabel, capturedToken in
            guard let self else { return }
            if let capturedToken, capturedToken != self.loadToken { return }
            self.attachMaskOverlay(
                from: maskURL,
                mode: mode,
                layerName: layerName,
                source: .cellposeSAM,
                roiScopeLabel: scopeLabel,
                modelLabel: modelLabel,
                expectedLoadToken: capturedToken,
                onResult: { [weak self] attached in
                    if attached {
                        self?.runner.lastCellposeDidAutoAttach = true
                    }
                }
            )
        }
        runner.onSpotiflowSucceeded = { [weak self] outURL, capturedToken in
            guard let self else { return }
            if capturedToken >= 0 && capturedToken != self.loadToken { return }
            self.loadSpotiflowFromDirectory(outURL, onResult: { [weak self] attached in
                if attached {
                    self?.runner.lastSpotiflowDidAutoAttach = true
                }
            })
        }
        runner.prepare(kind: runnerKind, bundle: bundle)
        showRunnerSheet = true
    }

    static func commandKind(for step: DIPSStepID) -> DIPSCommandKind {
        switch step {
        case .rawIMS, .process: return .process
        case .denoise: return .denoise
        case .stitch: return .stitch
        case .segment: return .segment
        case .stats: return .stats
        }
    }

    /// First missing runnable pipeline step (nil when all steps are already green).
    func nextMissingStep(in overview: DIPSDatasetOverview) -> DIPSPipelineStep? {
        overview.steps.first { !$0.isPresent && $0.step != .rawIMS }
    }

    func revealInFinder(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    /// Stepper click: GREEN steps ALWAYS inspect/navigate (never nag to re-run); GRAY missing steps open the runner.
    func activate(step: DIPSPipelineStep) {
        if step.step == .rawIMS, step.openURLs.count >= 2 {
            openIMSTileGrid(urls: step.openURLs)
            return
        }
        if step.isPresent {
            switch step.step {
            case .stats:
                if bundle?.cellTable != nil {
                    showPopulationPopover.toggle()
                } else if let csv = step.detailPath {
                    revealInFinder(csv)
                    flashStatus("Revealed \(csv.lastPathComponent) in Finder")
                } else {
                    flashStatus("Stats already completed")
                }
                return
            case .segment:
                if bundle?.hasMaskOverlay == true {
                    toggleMasks()
                    return
                }
                if !step.openURLs.isEmpty {
                    reload(urls: step.openURLs)
                    return
                }
            case .stitch:
                if step.isCurrent, canShowSeams {
                    toggleSeams()
                    return
                }
                if !step.openURLs.isEmpty {
                    reload(urls: step.openURLs)
                    return
                }
            default:
                if !step.openURLs.isEmpty {
                    reload(urls: step.openURLs)
                    return
                }
            }
            if let path = step.detailPath ?? step.openURLs.first {
                revealInFinder(path)
                flashStatus("Revealed \(step.step.label) output in Finder")
            }
            return
        }
        // Step is NOT present yet: offer to run it (except rawIMS which comes from the microscope).
        if step.step == .rawIMS {
            flashStatus("No .ims source found next to this experiment")
        } else {
            openRunner(Self.commandKind(for: step.step))
        }
    }

    // MARK: Pre-Stitch Raw .ims Tile Grid

    /// Pure O(1) memory accessor — populated off-main-thread during Phase-2 enrichment (NEVER touches disk in View.body!).
    var stitchableIMSTileURLs: [URL] {
        if let rawStep = bundle?.dipsOverview?.steps.first(where: { $0.step == .rawIMS }),
           rawStep.openURLs.count >= 2 {
            return rawStep.openURLs
        }
        return discoveredStitchableIMSTiles
    }

    var canOpenIMSTileGrid: Bool { stitchableIMSTileURLs.count >= 2 }

    func openIMSTileGrid(urls: [URL]? = nil) {
        let targets = urls ?? stitchableIMSTileURLs
        guard targets.count >= 2 else {
            flashStatus("Need at least 2 raw .ims tiles in the experiment folder to preview a stage grid")
            return
        }
        imsTileGridURLs = targets
        showIMSTileGrid = true
    }

    // MARK: Spot Overlay Channel Projection (Zero B/W-Drag Observation Churn)

    private static func spotRunsBufferIdentical(_ lhs: [SpotiflowRun], _ rhs: [SpotiflowRun]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        for i in lhs.indices {
            let a = lhs[i], b = rhs[i]
            guard a.id == b.id,
                  a.name == b.name,
                  a.dataset.spots.count == b.dataset.spots.count,
                  a.dataset.channels.count == b.dataset.channels.count else {
                return false
            }
            let ptrA = a.dataset.spots.withUnsafeBufferPointer { $0.baseAddress }
            let ptrB = b.dataset.spots.withUnsafeBufferPointer { $0.baseAddress }
            if ptrA != ptrB { return false }
        }
        return true
    }

    func syncSpotOverlayChannelMeta() {
        let next: [SpotOverlayChannelInfo] = bundle?.channels.map { ch in
            SpotOverlayChannelInfo(
                index: ch.index,
                label: ch.label,
                wavelengthNm: ch.wavelengthNm,
                tintR: Double(ch.display.tint.r),
                tintG: Double(ch.display.tint.g),
                tintB: Double(ch.display.tint.b),
                isVisible: ch.display.isVisible
            )
        } ?? []
        if next != spotOverlayChannelMeta {
            spotOverlayChannelMeta = next
        }
        let nextSize = bundle.map { CGSize(width: $0.width, height: $0.height) } ?? .zero
        if nextSize != spotOverlayImageSize {
            spotOverlayImageSize = nextSize
        }
        let nextIsLabel = bundle?.isLabelMask ?? false
        if nextIsLabel != syncedBundleIsLabelMask {
            syncedBundleIsLabelMask = nextIsLabel
        }
        let nextRuns = bundle?.spotiflowRuns ?? []
        if !Self.spotRunsBufferIdentical(nextRuns, syncedBundleSpotiflowRuns) {
            syncedBundleSpotiflowRuns = nextRuns
        }
    }

    // MARK: Spotiflow Subpixel Spot Investigator & Multi-Run Comparison (O / ⌥⌘O)

    /// Uncurated spot runs (raw detected layers before applying non-destructive exclusions and manual additions).
    var rawSpotiflowRuns: [SpotiflowRun] {
        var seen = Set<String>()
        var combined: [SpotiflowRun] = []
        // Prefer custom/restored spot runs over auto-discovered bundle runs on ID collision.
        let customIDs = Set(customSpotiflowRuns.map(\.id))
        for run in syncedBundleSpotiflowRuns where !customIDs.contains(run.id) {
            if seen.insert(run.id).inserted { combined.append(run) }
        }
        for run in customSpotiflowRuns {
            if seen.insert(run.id).inserted { combined.append(run) }
        }
        if removedSpotLayerIDs.isEmpty { return combined }
        return combined.filter { !removedSpotLayerIDs.contains($0.id) }
    }

    var allSpotiflowRuns: [SpotiflowRun] {
        let raw = rawSpotiflowRuns
        let hasAnyCuration = !excludedSpotIDsByRunID.isEmpty || !manualAddedSpotsByRunID.isEmpty
        if !hasAnyCuration {
            return raw
        }
        let key = "\(spotCurationVersion)|\(raw.map { "\($0.id):\($0.dataset.totalCount)" }.joined(separator: ","))"
        if let cached = curatedSpotRunsCache, cached.key == key {
            return cached.runs
        }
        let curated = raw.map { Self.applySpotCuration(to: $0, excluded: excludedSpotIDsByRunID[$0.id] ?? [], manual: manualAddedSpotsByRunID[$0.id] ?? []) }
        curatedSpotRunsCache = (key, curated)
        return curated
    }

    nonisolated static func applySpotCuration(
        to run: SpotiflowRun,
        excluded: Set<Int>,
        manual: [SpotiflowSpot]
    ) -> SpotiflowRun {
        guard !excluded.isEmpty || !manual.isEmpty else { return run }
        let ds = run.dataset
        var curatedSpots: [SpotiflowSpot] = []
        curatedSpots.reserveCapacity(max(0, ds.spots.count - excluded.count) + manual.count)
        for sp in ds.spots where !excluded.contains(sp.id) {
            curatedSpots.append(sp)
        }
        for sp in manual where !excluded.contains(sp.id) {
            curatedSpots.append(sp)
        }

        var spotsPerCell: [UInt32: [Int: Int]] = [:]
        var totalSpotsPerCell: [UInt32: Int] = [:]
        var probsByLabel: [String: [Double]] = [:]
        var inCellByLabel: [String: Int] = [:]
        var outCellByLabel: [String: Int] = [:]
        var wavelengthByLabel: [String: Int] = [:]
        var channelOrder: [String] = ds.channels.map(\.label)
        var seenLabels = Set(channelOrder)

        for sp in curatedSpots {
            if seenLabels.insert(sp.channelLabel).inserted {
                channelOrder.append(sp.channelLabel)
            }
            if let wl = sp.wavelengthNm, wavelengthByLabel[sp.channelLabel] == nil {
                wavelengthByLabel[sp.channelLabel] = wl
            }
            probsByLabel[sp.channelLabel, default: []].append(sp.probability)
            if let cid = sp.cellID, cid > 0 {
                totalSpotsPerCell[cid, default: 0] += 1
                spotsPerCell[cid, default: [:]][sp.wavelengthNm ?? 0, default: 0] += 1
                inCellByLabel[sp.channelLabel, default: 0] += 1
            } else {
                outCellByLabel[sp.channelLabel, default: 0] += 1
            }
        }

        let origByLabel = Dictionary(ds.channels.map { ($0.label, $0) }, uniquingKeysWith: { first, _ in first })
        let updatedChannels: [SpotiflowChannelSummary] = channelOrder.compactMap { label in
            var probs = probsByLabel[label] ?? []
            let orig = origByLabel[label]
            if probs.isEmpty && orig == nil { return nil }
            probs.sort()
            let medP = probs.isEmpty ? 0 : probs[probs.count / 2]
            let meanP = probs.isEmpty ? 0 : probs.reduce(0, +) / Double(probs.count)
            let wl = orig?.wavelengthNm ?? wavelengthByLabel[label]
            return SpotiflowChannelSummary(
                id: orig?.id ?? (wl.map { "nm-\($0)" } ?? "lbl-\(label)"),
                wavelengthNm: wl,
                label: label,
                csvURL: orig?.csvURL ?? ds.sourceDirectory,
                heatmapURL: orig?.heatmapURL,
                totalSpots: probs.count,
                medianProbability: medP,
                meanProbability: meanP,
                spotsInCells: inCellByLabel[label] ?? 0,
                spotsOutsideCells: outCellByLabel[label] ?? 0
            )
        }

        let curatedDS = SpotiflowDataset(
            sourceDirectory: ds.sourceDirectory,
            channels: updatedChannels,
            spots: curatedSpots,
            defaultThreshold: ds.defaultThreshold,
            spotsPerCell: spotsPerCell,
            totalSpotsPerCell: totalSpotsPerCell,
            denseCluster: ds.denseCluster,
            modelName: ds.modelName
        )
        return SpotiflowRun(
            id: run.id,
            name: run.name,
            modelName: run.modelName,
            directory: run.directory,
            dataset: curatedDS
        )
    }

    var activeSpotiflowRun: SpotiflowRun? {
        let runs = allSpotiflowRuns
        if let id = activeSpotiflowRunID, let match = runs.first(where: { $0.id == id }) {
            return match
        }
        return runs.first
    }

    var compareSpotiflowRun: SpotiflowRun? {
        guard let cid = compareSpotiflowRunID,
              let active = activeSpotiflowRun,
              cid != active.id else { return nil }
        return allSpotiflowRuns.first { $0.id == cid }
    }

    var effectiveSpotiflow: SpotiflowDataset? {
        activeSpotiflowRun?.dataset
    }
    var canShowSpots: Bool { effectiveSpotiflow != nil }

    func selectSpotiflowRun(_ runID: String) {
        activeSpotiflowRunID = runID
        if compareSpotiflowRunID == runID { compareSpotiflowRunID = nil }
        spotCompareFilter = .all
        hiddenSpotChannels = []
        spotChannelThresholds = [:]
        selectedSpotID = nil
        selectedSpotRunID = nil
        hoveredSpotID = nil
        clearSpotColocHighlight()
        spotCompartmentHighlightIDs = []
        spotCompartmentHighlightRunID = nil
        spotSpatialIndexCache = nil
        invalidateSpotCaches()
        scheduleReactiveSpotStatsSync()
        if let name = activeSpotiflowRun?.name {
            flashStatus("Spotiflow run: \(name)")
        }
    }

    func clearSpotColocHighlight() {
        spotColocOnlyOverlay = false
        spotColocHighlightIDs = []
        spotColocPairLabels = nil
    }

    func setSpotCompartmentHighlight(runID: String?, spotIDs: Set<Int>) {
        spotCompartmentHighlightIDs = spotIDs
        spotCompartmentHighlightRunID = spotIDs.isEmpty ? nil : runID
        compartmentHighlightSpotsCache = nil
        bumpDisplayRevision()
        requestRedraw()
    }

    func clearSpotCompartmentHighlight() {
        spotCompartmentHighlightIDs = []
        spotCompartmentHighlightRunID = nil
        compartmentHighlightSpotsCache = nil
        bumpDisplayRevision()
        requestRedraw()
    }

    func toggleSpotiflowCompare(with runID: String?) {
        guard let runID, runID != activeSpotiflowRun?.id else {
            compareSpotiflowRunID = nil
            spotCompareFilter = .all
            clearSpotColocHighlight()
            invalidateSpotCaches(clearSpatialIndices: false)
            scheduleReactiveSpotStatsSync()
            requestRedraw()
            return
        }
        if compareSpotiflowRunID == runID {
            compareSpotiflowRunID = nil
            spotCompareFilter = .all
        } else {
            compareSpotiflowRunID = runID
            spotCompareFilter = .all
            showSpotiflowOverlay = true
        }
        clearSpotColocHighlight()
        invalidateSpotCaches(clearSpatialIndices: false)
        scheduleReactiveSpotStatsSync()
        requestRedraw()
    }

    func toggleSpots() {
        guard let ds = effectiveSpotiflow else {
            flashStatus("No Spotiflow detections loaded — click Run Spots… or DIPS › Load Spotiflow Spots CSV…")
            return
        }
        showSpotiflowOverlay.toggle()
        flashStatus(showSpotiflowOverlay
                    ? "Spotiflow overlay on (\(Fmt.grouped(filteredSpotiflowSpots().count)) / \(Fmt.grouped(ds.totalCount)) spots)"
                    : "Spotiflow overlay off")
    }

    func openSpotiflowInvestigator(scope explicitScope: SpotInvestigationScope? = nil) {
        if let explicitScope {
            spotInvestigationScope = explicitScope
        } else if let sid = selectedSpotID,
                  let targetDS = allSpotiflowRuns.first(where: { $0.id == selectedSpotRunID })?.dataset ?? effectiveSpotiflow,
                  let sp = targetDS.spots.first(where: { $0.id == sid }) {
            spotInvestigationScope = .spotNeighborhood(spotID: sp.id, centerX: sp.xPx, centerY: sp.yPx, radiusPx: 64)
        } else if let ctx = activeRegionContext, ctx.rect.width >= 4, ctx.rect.height >= 4 {
            let r = ctx.rect
            spotInvestigationScope = .region(minX: r.minX, minY: r.minY, maxX: r.maxX, maxY: r.maxY)
        } else if let cid = selectedCellID32 ?? selectedCellID.map(UInt32.init),
                  let ds = effectiveSpotiflow, (ds.totalSpotsPerCell[cid] ?? 0) > 0 {
            spotInvestigationScope = .cell(cid)
        } else if !isFitMode, let vp = currentViewportImageRect(), let b = bundle,
                  vp.width < Double(b.width) * 0.85 || vp.height < Double(b.height) * 0.85 {
            spotInvestigationScope = .viewport(minX: vp.minX, minY: vp.minY, maxX: vp.maxX, maxY: vp.maxY)
        } else {
            spotInvestigationScope = .fullImage
        }
        activeSpotsTab = .inspector
        presentSheet(.spotManager)
    }

    /// Image-pixel rectangle currently visible on the main canvas (tile 0).
    func currentViewportImageRect() -> CGRect? {
        guard let b = bundle, scale > 0, viewportPixelSize.width > 0, viewportPixelSize.height > 0 else { return nil }
        let o = viewOrigin
        let c = contentPixelSize
        let x0 = max(0, (-o.x) / scale)
        let y0 = max(0, (-o.y) / scale)
        let x1 = min(Double(b.width), (c.width - o.x) / scale)
        let y1 = min(Double(b.height), (c.height - o.y) / scale)
        guard x1 > x0, y1 > y0 else { return nil }
        return CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
    }

    // MARK: Per-Channel Spot Controls (Channel-Viewer style: Sync / All / per-channel Eye & Solo)

    /// Returns the EXACT display color used by the live image channel matching `(wavelengthNm, label)`
    /// so every Spotiflow UI surface (overlay, grid, sidebar, investigator, cell card, 3D Z) matches 1:1.
    func spotChannelColor(wavelengthNm: Int?, label: String) -> Color {
        if !spotOverlayChannelMeta.isEmpty {
            if let nm = wavelengthNm, let ch = spotOverlayChannelMeta.first(where: { $0.wavelengthNm == nm }) {
                return Color(red: ch.tintR, green: ch.tintG, blue: ch.tintB)
            }
            let lower = label.lowercased()
            if let ch = spotOverlayChannelMeta.first(where: { $0.label.lowercased() == lower }) {
                return Color(red: ch.tintR, green: ch.tintG, blue: ch.tintB)
            }
        }
        if let nm = wavelengthNm {
            return ChannelLoader.defaultTint(forWavelengthNm: nm, fallbackIndex: 0).color
        }
        return WorkbenchPalette.emerald
    }

    func effectiveHiddenSpotChannelLabels(for dataset: SpotiflowDataset, ignoringImageSync: Bool = false) -> Set<String> {
        var hidden = Set(dataset.channels.filter { hiddenSpotChannels.contains($0.id) }.map(\.label))
        if spotSyncWithImageChannels && !ignoringImageSync && !spotOverlayChannelMeta.isEmpty {
            let channels = spotOverlayChannelMeta
            for ch in dataset.channels {
                let matchesVisible = channels.contains { $0.isVisible && $0.matches(ch) }
                let matchesAnyImageCh = channels.contains { $0.matches(ch) }
                // Hide a spot channel when its corresponding image channel is toggled off!
                if matchesAnyImageCh && !matchesVisible {
                    hidden.insert(ch.label)
                }
            }
        }
        return hidden
    }

    func toggleSpotChannel(_ channelID: String) {
        recordUndo("Toggle Spot Channel")
        if spotSyncWithImageChannels, let ds = effectiveSpotiflow {
            // Seed explicit hidden set from current synced visibility before switching to independent mode
            let syncedHiddenLabels = effectiveHiddenSpotChannelLabels(for: ds)
            hiddenSpotChannels = Set(ds.channels.filter { syncedHiddenLabels.contains($0.label) }.map(\.id))
            spotSyncWithImageChannels = false
        }
        if hiddenSpotChannels.contains(channelID) {
            hiddenSpotChannels.remove(channelID)
        } else {
            hiddenSpotChannels.insert(channelID)
        }
        invalidateSpotCaches(clearSpatialIndices: false)
        scheduleReactiveSpotStatsSync()
    }

    func isSpotChannelSoloed(_ channelID: String) -> Bool {
        guard let ds = effectiveSpotiflow, ds.channels.count > 1 else { return false }
        let hidden = effectiveHiddenSpotChannelLabels(for: ds)
        return ds.channels.allSatisfy { $0.id == channelID ? !hidden.contains($0.label) : hidden.contains($0.label) }
    }

    func soloSpotChannel(_ channelID: String) {
        guard let ds = effectiveSpotiflow, ds.channels.count > 1 else { return }
        recordUndo("Solo Spot Channel")
        let alreadySolo = isSpotChannelSoloed(channelID)
        spotSyncWithImageChannels = false
        if alreadySolo {
            hiddenSpotChannels.removeAll()
        } else {
            hiddenSpotChannels = Set(ds.channels.map(\.id).filter { $0 != channelID })
        }
        invalidateSpotCaches(clearSpatialIndices: false)
        scheduleReactiveSpotStatsSync()
    }

    func showAllSpotChannels() {
        recordUndo("Show All Spot Channels")
        spotSyncWithImageChannels = false
        hiddenSpotChannels.removeAll()
        invalidateSpotCaches(clearSpatialIndices: false)
        scheduleReactiveSpotStatsSync()
    }

    func toggleSpotSyncWithImageChannels() {
        recordUndo("Toggle Spot Channel Sync")
        spotSyncWithImageChannels.toggle()
        if spotSyncWithImageChannels { hiddenSpotChannels.removeAll() }
        invalidateSpotCaches(clearSpatialIndices: false)
        scheduleReactiveSpotStatsSync()
        flashStatus(spotSyncWithImageChannels ? "Spot channels synced with image channels" : "Independent spot channel controls")
    }

    func invalidateSpotCaches(
        clearSpatialIndices: Bool = true,
        invalidateCompartmentAnalysis: Bool = false
    ) {
        spotRevisionToken &+= 1
        spotFilterCache = nil
        spotGridFilterCache = nil
        spotCompareCache = nil
        spotCellCountsCache = nil
        perLayerSpotFilterCache.removeAll()
        compartmentHighlightSpotsCache = nil
        hoveredSpotCache = nil
        if clearSpatialIndices {
            spotSpatialIndexCache = nil
            perLayerSpotSpatialIndices.removeAll()
        }
        if invalidateCompartmentAnalysis, cachedCompartmentAnalysis != nil {
            invalidateOrRefreshCompartmentAnalysis(debounced: true)
        }
    }

    /// Lightweight debounced sync keeping ROI spot counts, Mask object spot counts, and Compartment Analysis
    /// fresh whenever spot thresholds, channel filters, image-sync toggle, or spot layers change.
    func scheduleReactiveSpotStatsSync(delayMs: Int = 140) {
        guard bundle != nil else { return }
        lastMaskStats = nil
        spotReactiveSyncTask?.cancel()
        let token = loadToken
        spotReactiveSyncTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(delayMs))
            guard !Task.isCancelled, let self, self.loadToken == token else { return }
            if !self.managedROIs.isEmpty || self.spotROIRect != nil {
                self.measureManagedROIs()
            }
            if self.showMaskManager && self.activeMaskLayer != nil {
                self.extractActiveMaskStats()
            }
            if self.cachedCompartmentAnalysis != nil || self.openWorkbenchWindows.contains(.exportStudio) {
                self.refreshCompartmentAnalysis()
            }
            self.spotReactiveSyncTask = nil
        }
    }

    // MARK: Unified Canvas Crop / ROI Box (X) & Effortless O(1) Direct Spot Clicking

    func toggleSpotROIMode(autoOpenInvestigator: Bool = false) {
        guard bundle != nil else { return }
        if splitGrid {
            toggleSplitGrid()
        }
        // Always allow toggling OFF cleanly if already in ROI mode!
        if spotROIMode {
            spotROIMode = false
            spotROIOpensInvestigatorOnRelease = false
            flashStatus("Crop / ROI mode off")
            return
        }
        if !autoOpenInvestigator, spotROIRect != nil {
            clearSpotROI(recordUndoHistory: true)
            flashStatus("Cleared Crop / ROI box")
            return
        }
        exitAllInteractiveModes(keeping: "crop")
        spotROIMode = true
        spotROIOpensInvestigatorOnRelease = autoOpenInvestigator
        if compareMode != .off { setCompare(.off) }
        if autoOpenInvestigator { showSpotiflowOverlay = true }
        flashStatus("Drag a Crop / ROI box on the image — use it for 3D Z-View, Export & Crop, or Spots (Esc cancels)")
    }

    func setSpotROIRect(_ rect: CGRect?) {
        guard rect != spotROIRect else { return }
        recordUndo(rect == nil ? "Clear Crop Box" : "Set Crop Box")
        spotROIRect = rect
        requestRedraw()
    }

    func spotROIBegin(device p: CGPoint) {
        guard spotROIMode, let b = bundle else { return }
        recordUndo("Draw Crop Box")
        let tile = localize(p).tile ?? 0
        roiInteraction.lockedDragTileIndex = tile
        let ip = imagePoint(fromDevice: p, lockedTile: tile)
        let clamped = CGPoint(x: min(max(ip.x, 0), Double(b.width)), y: min(max(ip.y, 0), Double(b.height)))
        spotROIDragStart = clamped
        spotROIRect = CGRect(origin: clamped, size: .zero)
    }

    func spotROIDrag(device p: CGPoint) {
        guard spotROIMode, let start = spotROIDragStart, let b = bundle else { return }
        let ip = imagePoint(fromDevice: p, lockedTile: roiInteraction.lockedDragTileIndex)
        let cx = min(max(ip.x, 0), Double(b.width))
        let cy = min(max(ip.y, 0), Double(b.height))
        spotROIRect = CGRect(x: min(start.x, cx), y: min(start.y, cy), width: abs(cx - start.x), height: abs(cy - start.y))
    }

    func spotROIEnd(device p: CGPoint) {
        guard spotROIMode else { return }
        spotROIDrag(device: p)
        spotROIDragStart = nil
        roiInteraction.lockedDragTileIndex = nil
        spotROIMode = false
        let autoSpot = spotROIOpensInvestigatorOnRelease
        spotROIOpensInvestigatorOnRelease = false
        guard let r = spotROIRect, r.width >= Self.minROISizePx, r.height >= Self.minROISizePx else {
            spotROIRect = nil
            if undoStack.last?.spotROIRect == nil {
                popLastUndoIfMatching("Draw Crop Box")
            }
            if autoSpot {
                if handleSpotClick(atDevice: p),
                   let sid = selectedSpotID,
                   let targetDS = allSpotiflowRuns.first(where: { $0.id == selectedSpotRunID })?.dataset ?? effectiveSpotiflow,
                   let sp = targetDS.spots.first(where: { $0.id == sid }) {
                    openSpotiflowInvestigator(scope: .spotNeighborhood(spotID: sp.id, centerX: sp.xPx, centerY: sp.yPx, radiusPx: 64))
                } else {
                    selectCell(atDevice: p)
                    if let cid = selectedCellID32 ?? selectedCellID.map(UInt32.init) {
                        openSpotiflowInvestigator(scope: .cell(cid))
                    }
                }
            }
            return
        }
        if autoSpot {
            openSpotiflowInvestigator(scope: .region(minX: r.minX, minY: r.minY, maxX: r.maxX, maxY: r.maxY))
        } else {
            let umInfo: String = {
                guard let um = bundle?.physicalSizeXUm, um > 0 else { return "" }
                return String(format: " (%.1f × %.1f µm)", r.width * um, r.height * um)
            }()
            flashStatus("ROI \(Int(r.width)) × \(Int(r.height)) px\(umInfo) — choose 3D Z-View, Crop & Export, or Spots")
        }
    }

    func clearSpotROI(recordUndoHistory: Bool = false) {
        if recordUndoHistory, spotROIRect != nil {
            recordUndo("Clear Crop Box")
        }
        spotROIRect = nil
        spotROIMode = false
        spotROIOpensInvestigatorOnRelease = false
        spotROIDragStart = nil
        resetROIInteractionState()
        roiInteraction.lockedDragTileIndex = nil
        roiInteraction.lastHitTestedTileIndex = nil
        canvas?.resetAllDragStates()
        if analysisScope == .quickCrop {
            setAnalysisScope(.fullImage)
        }
    }

    func clearSpotROIRect() {
        clearSpotROI(recordUndoHistory: true)
    }

    /// Cached O(1) spatial hash index for any spot run (shared across canvas rendering and multi-layer hit-testing).
    func spotSpatialIndex(for run: SpotiflowRun) -> SpotiflowSpatialIndex {
        let key = "\(textureGeneration)|\(spotCurationVersion)|\(run.id)|\(run.dataset.totalCount)"
        if let cached = perLayerSpotSpatialIndices[run.id], cached.key == key {
            return cached.index
        }
        let idx = SpotiflowSpatialIndex(spots: run.dataset.spots, cellSize: 32.0)
        perLayerSpotSpatialIndices[run.id] = (key, idx)
        return idx
    }

    /// Cached filtered spots for any spot run (delegates active run to `filteredSpotiflowSpots`, caches extra layers).
    func cachedFilteredSpots(for run: SpotiflowRun, ignoringImageSync: Bool = false) -> [SpotiflowSpot] {
        if run.id == activeSpotiflowRun?.id {
            return filteredSpotiflowSpots(ignoringImageSync: ignoringImageSync)
        }
        let cacheKey = "\(run.id)|\(ignoringImageSync ? 1 : 0)"
        let filterKey = spotFilterKey(for: run.dataset, runID: run.id, ignoringImageSync: ignoringImageSync, applyColocFilter: false)
        if let cached = perLayerSpotFilterCache[cacheKey], cached.key == filterKey {
            return cached.spots
        }
        let result = filteredSpots(in: run.dataset, ignoringImageSync: ignoringImageSync, applyColocFilter: false)
        perLayerSpotFilterCache[cacheKey] = (filterKey, result)
        return result
    }

    /// Cached deduplicated list of spots matching `spotCompartmentHighlightIDs` so `SpotCompartmentHighlightOverlay`
    /// never allocates `Set<String>` keys or rescans 118k spots per frame.
    func resolvedCompartmentHighlightSpots() -> [SpotiflowSpot] {
        let highlightIDs = spotCompartmentHighlightIDs
        guard !highlightIDs.isEmpty else { return [] }
        let targetRunID = spotCompartmentHighlightRunID
        let key = "\(textureGeneration)|\(spotRevisionToken)|\(targetRunID ?? "*")|\(activeSpotiflowRun?.id ?? "")|\(highlightIDs.count)"
        if let cached = compartmentHighlightSpotsCache, cached.key == key {
            return cached.spots
        }
        let runs: [SpotiflowRun] = {
            if let targetRunID {
                return allSpotiflowRuns.filter { $0.id == targetRunID }
            }
            let visible = visibleSpotLayers
            return visible.isEmpty ? allSpotiflowRuns : visible
        }()
        var result: [SpotiflowSpot] = []
        result.reserveCapacity(min(highlightIDs.count, 4096))
        if runs.count <= 1 {
            if let run = runs.first {
                for spot in run.dataset.spots where highlightIDs.contains(spot.id) {
                    result.append(spot)
                }
            }
        } else {
            for run in runs {
                var seenInRun = Set<Int>()
                for spot in run.dataset.spots where highlightIDs.contains(spot.id) {
                    if seenInRun.insert(spot.id).inserted {
                        result.append(spot)
                    }
                }
            }
        }
        compartmentHighlightSpotsCache = (key, result)
        return result
    }

    /// Cached O(1) spatial hash index over the active Spotiflow run for instant click & hover hit-testing.
    func activeSpotSpatialIndex() -> SpotiflowSpatialIndex? {
        guard let run = activeSpotiflowRun else { return nil }
        return spotSpatialIndex(for: run)
    }

    /// Shared O(1) spot hit-test returning both the matched spot and its owning run ID (prevents cross-layer ID collisions!).
    func hitTestSpotWithRun(atDevice devicePoint: CGPoint) -> (spot: SpotiflowSpot, runID: String?)? {
        guard showSpotiflowOverlay else { return nil }
        let loc = localize(devicePoint)
        guard let tileIdx = loc.tile else { return nil }
        let tiles = renderTiles
        guard tiles.indices.contains(tileIdx) else { return nil }
        let tile = tiles[tileIdx]
        // Partner tiles NEVER render primary Spotiflow spots!
        guard tile.source == .primary || tile.source == .mergedComposite else { return nil }

        let ip = imagePoint(fromDevice: devicePoint)
        let queryX = Double(ip.x) - 0.5
        let queryY = Double(ip.y) - 0.5
        let s = max(backingScale, 0.5)
        let maxRadiusImg = max(4.5, 18.0 * s / max(scale, 0.05))
        let maxR2 = maxRadiusImg * maxRadiusImg
        let tileChannel: LoadedChannel? = {
            guard tile.source == .primary, tile.channelIndex >= 0,
                  let chs = bundle?.channels, chs.indices.contains(tile.channelIndex) else { return nil }
            return chs[tile.channelIndex]
        }()

        var bestSpot: SpotiflowSpot? = nil
        var bestRunID: String? = nil
        var bestD2 = maxR2

        let activeID = activeSpotiflowRun?.id
        let cmp = compareSpotiflowRun != nil ? activeSpotiflowComparison() : nil

        // 1. Primary active run via cached O(1) spatial index (if its layer is visible and not hidden by A↔B filter)
        let allowRunA = (cmp == nil) || (spotCompareFilter != .onlyB)
        if allowRunA,
           let ds = effectiveSpotiflow,
           (cmp != nil || activeID == nil || isSpotLayerVisible(activeID!)),
           let index = activeSpotSpatialIndex() {
            let hidden = effectiveHiddenSpotChannelLabels(for: ds, ignoringImageSync: tileChannel != nil)
            let colocOnly = (cmp == nil) && spotColocOnlyOverlay
            let colocIDs = spotColocHighlightIDs
            let showConsensus = spotCompareFilter == .all || spotCompareFilter == .consensus
            let showOnlyA = spotCompareFilter == .all || spotCompareFilter == .onlyA
            if let hit = index.nearestSpot(toX: queryX, y: queryY, maxRadiusPx: maxRadiusImg, matching: { spot in
                guard spot.probability >= effectiveSpotThreshold(for: spot.channelLabel) else { return false }
                if colocOnly && !colocIDs.contains(spot.id) { return false }
                if hidden.contains(spot.channelLabel) { return false }
                if let tileChannel, !SpotiflowReader.spotMatchesChannel(spot, channel: tileChannel) { return false }
                if let cmp {
                    let isShared = cmp.sharedIDsA.contains(spot.id)
                    if isShared && !showConsensus { return false }
                    if !isShared && !showOnlyA { return false }
                }
                switch spotCellFilter {
                case .all: return true
                case .inCell: return spot.isInsideCell
                case .outsideCell: return !spot.isInsideCell
                }
            }) {
                let dx = hit.xPx - queryX
                let dy = hit.yPx - queryY
                let d2 = dx * dx + dy * dy
                if d2 <= bestD2 {
                    bestD2 = d2
                    bestSpot = hit
                    bestRunID = activeID
                }
            }
        }

        // 2. Additional visible Spot Layers (Layer 2..N, only when not in A↔B compare mode) via O(1) spatial hash index
        if cmp == nil {
            let extraLayers = visibleSpotLayers.filter { $0.id != activeID }
            for layer in extraLayers {
                let hidden = effectiveHiddenSpotChannelLabels(for: layer.dataset, ignoringImageSync: tileChannel != nil)
                let layerIndex = spotSpatialIndex(for: layer)
                if let hit = layerIndex.nearestSpot(toX: queryX, y: queryY, maxRadiusPx: maxRadiusImg, matching: { spot in
                    guard spot.probability >= effectiveSpotThreshold(for: spot.channelLabel) else { return false }
                    if hidden.contains(spot.channelLabel) { return false }
                    if let tileChannel, !SpotiflowReader.spotMatchesChannel(spot, channel: tileChannel) { return false }
                    switch spotCellFilter {
                    case .all: return true
                    case .inCell: return spot.isInsideCell
                    case .outsideCell: return !spot.isInsideCell
                    }
                }) {
                    let dx = hit.xPx - queryX
                    let dy = hit.yPx - queryY
                    let d2 = dx * dx + dy * dy
                    if d2 < bestD2 {
                        bestD2 = d2
                        bestSpot = hit
                        bestRunID = layer.id
                    }
                }
            }
        }

        // 3. A↔B comparison `onlyInB` spots when comparing two runs (O(1) spatial hash index)
        if let runB = compareSpotiflowRun,
           let cmp,
           (spotCompareFilter == .all || spotCompareFilter == .onlyB) {
            let hiddenBForCmp = effectiveHiddenSpotChannelLabels(for: runB.dataset, ignoringImageSync: splitGrid)
            let hiddenBComposite = tileChannel == nil
                ? effectiveHiddenSpotChannelLabels(for: runB.dataset, ignoringImageSync: false)
                : []
            let indexB = spotSpatialIndex(for: runB)
            if let hit = indexB.nearestSpot(toX: queryX, y: queryY, maxRadiusPx: maxRadiusImg, matching: { spot in
                guard !cmp.sharedIDsB.contains(spot.id) else { return false }
                guard spot.probability >= effectiveSpotThreshold(for: spot.channelLabel) else { return false }
                if hiddenBForCmp.contains(spot.channelLabel) { return false }
                if tileChannel == nil && hiddenBComposite.contains(spot.channelLabel) { return false }
                if let tileChannel, !SpotiflowReader.spotMatchesChannel(spot, channel: tileChannel) { return false }
                switch spotCellFilter {
                case .all: return true
                case .inCell: return spot.isInsideCell
                case .outsideCell: return !spot.isInsideCell
                }
            }) {
                let dx = hit.xPx - queryX
                let dy = hit.yPx - queryY
                let d2 = dx * dx + dy * dy
                if d2 < bestD2 {
                    bestD2 = d2
                    bestSpot = hit
                    bestRunID = runB.id
                }
            }
        }

        guard let bestSpot else { return nil }
        return (bestSpot, bestRunID)
    }

    /// Shared O(1) spot hit-test (used by BOTH hover ring AND click selection, generous 18 pt radius!)
    /// across all visible spot layers + A↔B `onlyInB` comparison spots, strictly on Primary / Merged tiles.
    func hitTestSpot(atDevice devicePoint: CGPoint) -> SpotiflowSpot? {
        hitTestSpotWithRun(atDevice: devicePoint)?.spot
    }

    /// Single-click spot hit-test on canvas when Spotiflow overlay is visible.
    func handleSpotClick(atDevice devicePoint: CGPoint) -> Bool {
        guard let hit = hitTestSpotWithRun(atDevice: devicePoint) else { return false }
        selectedSpotID = hit.spot.id
        selectedSpotRunID = hit.runID
        flashStatus(String(format: "Spot #%d (%@) · p=%.3f · peak %@ — click Spot #%d pill to inspect",
                           hit.spot.id, hit.spot.channelLabel, hit.spot.probability,
                           hit.spot.peakIntensity.map { Fmt.grouped(Int($0)) } ?? "—", hit.spot.id))
        return true
    }

    /// Steps the selected spot backward or forward through the active filtered spot list
    /// (used by ← / → inside the Spots & PSF Investigator window).
    @discardableResult
    func stepSelectedSpot(by delta: Int) -> Bool {
        guard delta != 0 else { return false }
        let spots = filteredSpotiflowSpots()
        guard !spots.isEmpty else { return false }
        let nextIndex: Int
        if let curID = selectedSpotID, let idx = spots.firstIndex(where: { $0.id == curID }) {
            nextIndex = (idx + delta + spots.count) % spots.count
        } else {
            nextIndex = delta > 0 ? 0 : (spots.count - 1)
        }
        let spot = spots[nextIndex]
        let runID = activeSpotiflowRun?.id
        selectedSpotID = spot.id
        selectedSpotRunID = runID
        if case .spotNeighborhood(_, _, _, let rad) = spotInvestigationScope {
            spotInvestigationScope = .spotNeighborhood(spotID: spot.id, centerX: spot.xPx, centerY: spot.yPx, radiusPx: rad)
        }
        zoomToSpot(spot, runID: runID)
        flashStatus(String(format: "Spot #%d (%@ · %d / %d) · p=%.3f",
                           spot.id, spot.channelLabel, nextIndex + 1, spots.count, spot.probability))
        return true
    }

    var hoveredSpot: SpotiflowSpot? {
        guard let id = hoveredSpotID else { return nil }
        if let cached = hoveredSpotCache, cached.id == id { return cached }
        if let hit = effectiveSpotiflow?.spots.first(where: { $0.id == id }) {
            hoveredSpotCache = hit
            return hit
        }
        for run in allSpotiflowRuns {
            if let hit = run.dataset.spots.first(where: { $0.id == id }) {
                hoveredSpotCache = hit
                return hit
            }
        }
        return nil
    }

    /// Filtered per-cell spot counts (matching active probability threshold & channel filters) for `CellInspectorCard`.
    func filteredSpotCounts(forCell id: UInt32) -> (total: Int, perWavelength: [Int: Int]) {
        guard let ds = effectiveSpotiflow else { return (0, [:]) }
        let key = spotFilterKey(for: ds)
        if let cached = spotCellCountsCache, cached.key == key {
            return (cached.totals[id] ?? 0, cached.counts[id] ?? [:])
        }
        let filtered = filteredSpotiflowSpots()
        var byCell: [UInt32: [Int: Int]] = [:]
        var totals: [UInt32: Int] = [:]
        for sp in filtered {
            guard let cid = sp.cellID, cid > 0 else { continue }
            byCell[cid, default: [:]][sp.wavelengthNm ?? 0, default: 0] += 1
            totals[cid, default: 0] += 1
        }
        spotCellCountsCache = (key, byCell, totals)
        return (totals[id] ?? 0, byCell[id] ?? [:])
    }

    func filteredSpotCounts(forCell id: UInt16) -> (total: Int, perWavelength: [Int: Int]) {
        filteredSpotCounts(forCell: UInt32(id))
    }

    // MARK: 3D Orthogonal Z-View & Oblique Line-Z (Original .ims / _TIF_Stack / Stitched Tile .ims)

    var canOpenZOrtho: Bool {
        guard let b = bundle, !b.isLabelMask, !b.isStandardRGB else { return false }
        return hasZOrthoSource
    }

    /// Explicit dynamic label so the microscopist ALWAYS sees which ROI/cell/line 3D Z-View will inspect!
    /// Priority: Drawn ROI Box > Selected Cell > Ruler Line > View Center.
    var zOrthoTargetLabel: String {
        if let ctx = activeRegionContext { return "3D Z · \(ctx.title)" }
        if let cid = selectedCellID32 ?? selectedCellID.map(UInt32.init) { return "3D Z · Cell #\(cid)" }
        if let r = ruler, hypot(r.end.x - r.start.x, r.end.y - r.start.y) >= 2 { return "3D Z · Line" }
        return "3D Z-View"
    }

    func openZOrtho(_ request: ZOrthoRequest) {
        pendingZOrthoRequest = request
        bumpZOrthoRequestToken()
        presentSheet(.zOrtho(request))
    }

    func openZOrthoForCropRect(_ crop: ExportCropRect, title: String? = nil) {
        let rect = CGRect(x: crop.x, y: crop.y, width: crop.width, height: crop.height)
        let label = title ?? "Cropped ROI (\(crop.width)×\(crop.height) px)"
        openZOrtho(.cell(cellID: nil, rect: rect, title: label))
    }

    func openZOrthoForSelectedCell(cellID explicitID: UInt16) {
        openZOrthoForSelectedCell(cellID: UInt32(explicitID))
    }

    func openZOrthoForSelectedCell(cellID explicitID: UInt32? = nil) {
        guard let b = bundle else { return }
        func paddedSquareRect(from raw: CGRect, width w: Int, height h: Int, padPx: Int = 40) -> CGRect {
            let minX = Int(raw.minX.rounded(.down))
            let minY = Int(raw.minY.rounded(.down))
            let maxX = max(minX, Int(raw.maxX.rounded(.up)) - 1)
            let maxY = max(minY, Int(raw.maxY.rounded(.up)) - 1)
            let cellW = maxX - minX + 1
            let cellH = maxY - minY + 1
            let dynamicPad = max(padPx, Int((Double(max(cellW, cellH)) * 0.45).rounded()))
            let side = min(max(cellW, cellH) + dynamicPad * 2, max(w, h))
            let cx = Double(minX + maxX + 1) * 0.5
            let cy = Double(minY + maxY + 1) * 0.5
            let half = Double(side) * 0.5
            var x0 = Int(floor(cx - half))
            var y0 = Int(floor(cy - half))
            var x1 = x0 + side
            var y1 = y0 + side
            if x0 < 0 { x1 = min(w, x1 - x0); x0 = 0 }
            if y0 < 0 { y1 = min(h, y1 - y0); y0 = 0 }
            if x1 > w { x0 = max(0, x0 - (x1 - w)); x1 = w }
            if y1 > h { y0 = max(0, y0 - (y1 - h)); y1 = h }
            x0 = min(x0, minX); y0 = min(y0, minY)
            x1 = max(x1, min(w, maxX + 1)); y1 = max(y1, min(h, maxY + 1))
            return CGRect(x: x0, y: y0, width: max(1, x1 - x0), height: max(1, y1 - y0))
        }
        func openCell(_ cid: UInt32) {
            let cid16: UInt16? = cid <= UInt32(UInt16.max) ? UInt16(cid) : nil
            if let m32 = activeMask32Plane(for: b) ?? b.maskPlane32, let raw = m32.boundingRect(of: cid, padPx: 0) {
                let rect = paddedSquareRect(from: raw, width: m32.width, height: m32.height, padPx: 40)
                focus(onImage: CGPoint(x: rect.midX, y: rect.midY), atScale: max(scale, 1.0))
                openZOrtho(.cell(cellID: cid16, rect: rect, title: "Cell #\(cid)"))
                return
            }
            if let cid16 {
                let layerPlane = activeMaskLayer?.effectivePlane()
                if let mask = layerPlane ?? b.maskPlane, let rect = ZOrthoExtractor.cellBoundingRect(in: mask, cellID: cid16, padPx: 40) {
                    // Smoothly center the main canvas on this cell so both the main view & 3D Z view stay locked on it!
                    focus(onImage: CGPoint(x: rect.midX, y: rect.midY), atScale: max(scale, 1.0))
                    openZOrtho(.cell(cellID: cid16, rect: rect, title: "Cell #\(cid)"))
                    return
                }
                if layerPlane != nil,
                   let bundleMask = b.maskPlane,
                   let rect = ZOrthoExtractor.cellBoundingRect(in: bundleMask, cellID: cid16, padPx: 40) {
                    focus(onImage: CGPoint(x: rect.midX, y: rect.midY), atScale: max(scale, 1.0))
                    openZOrtho(.cell(cellID: cid16, rect: rect, title: "Cell #\(cid)"))
                    return
                }
                if let stats = b.cellTable?.cellsByID32[cid] ?? b.cellTable?.cellsByID[cid16], let cx = stats.centroidX, let cy = stats.centroidY {
                    let half = 110.0
                    let rect = CGRect(x: max(0, cx - half), y: max(0, cy - half), width: half * 2, height: half * 2)
                    focus(onImage: CGPoint(x: cx, y: cy), atScale: max(scale, 1.0))
                    openZOrtho(.cell(cellID: cid16, rect: rect, title: "Cell #\(cid)"))
                    return
                }
            } else if let stats = b.cellTable?.cellsByID32[cid], let cx = stats.centroidX, let cy = stats.centroidY {
                let half = 110.0
                let rect = CGRect(x: max(0, cx - half), y: max(0, cy - half), width: half * 2, height: half * 2)
                focus(onImage: CGPoint(x: cx, y: cy), atScale: max(scale, 1.0))
                openZOrtho(.cell(cellID: nil, rect: rect, title: "Cell #\(cid)"))
                return
            }
            flashStatus("No mask bounds found for cell #\(cid)")
        }
        if let explicitID {
            openCell(explicitID)
            return
        }
        // Active Region (Crop Box OR Selected Managed ROI) takes priority cleanly (matches zOrthoTargetLabel!)
        if let ctx = activeRegionContext {
            openZOrtho(.cell(cellID: nil, rect: ctx.rect, title: "\(ctx.title) (\(Int(ctx.rect.width))×\(Int(ctx.rect.height)) px)"))
            return
        }
        if let cid = selectedCellID32 ?? selectedCellID.map(UInt32.init) {
            openCell(cid)
            return
        }
        if let r = ruler, hypot(r.end.x - r.start.x, r.end.y - r.start.y) >= 2 {
            openZOrtho(.line(start: r.start, end: r.end, widthPx: rulerLineWidthPx))
            return
        }
        // Fallback: 220×220 px crop around the current canvas center
        let half = 110.0
        let cx = min(max(Double(center.x), half), max(half, Double(b.width) - half))
        let cy = min(max(Double(center.y), half), max(half, Double(b.height) - half))
        let rect = CGRect(x: max(0, cx - half), y: max(0, cy - half),
                          width: min(Double(b.width), half * 2), height: min(Double(b.height), half * 2))
        openZOrtho(.cell(cellID: nil, rect: rect, title: "View Center (\(Int(cx)), \(Int(cy)))"))
    }

    func openZOrthoForRuler() {
        guard let r = ruler, hypot(r.end.x - r.start.x, r.end.y - r.start.y) >= 2 else {
            flashStatus("Draw a ruler line (R) first to extract a 3D Line-Z cross-section")
            return
        }
        openZOrtho(.line(start: r.start, end: r.end, widthPx: rulerLineWidthPx))
    }

    func openZOrthoForScope(_ scope: SpotInvestigationScope) {
        guard let b = bundle else { return }
        switch scope {
        case .cell(let cid):
            openZOrthoForSelectedCell(cellID: cid)
        case .region(let x0, let y0, let x1, let y1), .viewport(let x0, let y0, let x1, let y1):
            let w = min(384.0, max(64.0, x1 - x0))
            let h = min(384.0, max(64.0, y1 - y0))
            let cx = (x0 + x1) * 0.5
            let cy = (y0 + y1) * 0.5
            let rect = CGRect(x: max(0, cx - w * 0.5), y: max(0, cy - h * 0.5), width: w, height: h)
            openZOrtho(.cell(cellID: nil, rect: rect, title: scope.shortLabel))
        case .spotNeighborhood(let sid, let cx, let cy, _):
            let rect = CGRect(x: max(0, cx - 72), y: max(0, cy - 72), width: 144, height: 144)
            openZOrtho(.cell(cellID: nil, rect: rect, title: "Spot #\(sid)"))
        case .fullImage:
            let half = 128.0
            let cx = Double(b.width) * 0.5
            let cy = Double(b.height) * 0.5
            let rect = CGRect(x: max(0, cx - half), y: max(0, cy - half),
                              width: min(Double(b.width), half * 2), height: min(Double(b.height), half * 2))
            openZOrtho(.cell(cellID: nil, rect: rect, title: "Center Region"))
        }
    }

    /// Pure O(1) memory accessor — populated off-main-thread during Phase-2 enrichment (NEVER touches disk in View.body!).
    var canInspectProcessCorrection: Bool {
        guard let b = bundle, !b.isLabelMask, !b.isStandardRGB else { return false }
        if cachedProcessContext != nil { return true }
        if let ov = b.dipsOverview {
            let hasProc = ov.steps.contains { $0.step == .process && $0.isPresent }
            let hasRaw = ov.steps.contains { $0.step == .rawIMS && $0.isPresent }
            if hasProc && hasRaw { return true }
        }
        return false
    }

    func openProcessInspector() {
        guard let b = bundle, !b.isLabelMask, !b.isStandardRGB else { return }
        // ProcessInspectorView reuses `cachedProcessContext` instantly or discovers off-main-thread if needed.
        showProcessInspector = true
    }

    /// Effective Spotiflow probability threshold for `channelLabel` (per-channel override if set, else global `spotProbThreshold`).
    func effectiveSpotThreshold(for channelLabel: String) -> Double {
        spotChannelThresholds[channelLabel] ?? spotProbThreshold
    }

    var hasCustomPerChannelSpotThresholds: Bool {
        !spotChannelThresholds.isEmpty
    }

    /// Sets the global probability threshold across all channels (clears per-channel overrides so the global slider stays predictable).
    func setSpotProbThreshold(_ value: Double) {
        let clamped = min(max((value * 100).rounded() / 100, 0.0), 0.99)
        userModifiedSpotThreshold = true
        if clamped != spotProbThreshold || !spotChannelThresholds.isEmpty {
            recordCoalescedUndo("Adjust Spot Threshold", window: 0.6)
            spotProbThreshold = clamped
            spotChannelThresholds.removeAll()
            invalidateSpotCaches(clearSpatialIndices: false)
            scheduleReactiveSpotStatsSync()
        }
    }

    /// Sets an independent probability threshold strictly for `channelLabel` (e.g., 488 nm vs 637 nm).
    func setSpotChannelThreshold(_ value: Double, for channelLabel: String) {
        let clamped = min(max((value * 100).rounded() / 100, 0.0), 0.99)
        userModifiedSpotThreshold = true
        if spotChannelThresholds[channelLabel] != clamped {
            recordCoalescedUndo("Adjust Spot Channel Threshold", window: 0.6)
            spotChannelThresholds[channelLabel] = clamped
            invalidateSpotCaches(clearSpatialIndices: false)
            scheduleReactiveSpotStatsSync()
        }
    }

    func resetSpotChannelThresholds() {
        guard !spotChannelThresholds.isEmpty else { return }
        recordUndo("Reset Spot Channel Thresholds")
        spotChannelThresholds.removeAll()
        invalidateSpotCaches(clearSpatialIndices: false)
        scheduleReactiveSpotStatsSync()
        flashStatus(String(format: "All spot channels synced to p ≥ %.2f", spotProbThreshold))
    }

    func filteredSpots(in dataset: SpotiflowDataset, ignoringImageSync: Bool = false, applyColocFilter: Bool = true) -> [SpotiflowSpot] {
        let hiddenLabels = effectiveHiddenSpotChannelLabels(for: dataset, ignoringImageSync: ignoringImageSync)
        let colocOnly = applyColocFilter && spotColocOnlyOverlay
        let colocIDs = spotColocHighlightIDs
        let overrides = spotChannelThresholds
        let globalP = spotProbThreshold
        return dataset.spots.filter { spot in
            let thresh = overrides[spot.channelLabel] ?? globalP
            guard spot.probability >= thresh else { return false }
            if colocOnly && !colocIDs.contains(spot.id) { return false }
            if hiddenLabels.contains(spot.channelLabel) { return false }
            switch spotCellFilter {
            case .all: return true
            case .inCell: return spot.isInsideCell
            case .outsideCell: return !spot.isInsideCell
            }
        }
    }

    private func spotFilterKey(
        for ds: SpotiflowDataset,
        runID: String,
        ignoringImageSync: Bool,
        applyColocFilter: Bool
    ) -> String {
        let hiddenKey = effectiveHiddenSpotChannelLabels(for: ds, ignoringImageSync: ignoringImageSync).sorted().joined(separator: ",")
        let visMask = (spotSyncWithImageChannels && !ignoringImageSync)
            ? spotOverlayChannelMeta.map { $0.isVisible ? "1" : "0" }.joined()
            : "indep"
        let colocKey: String
        if applyColocFilter && spotColocOnlyOverlay {
            let colocXor = spotColocHighlightIDs.reduce(0, ^)
            let colocPairTag = spotColocPairLabels.map { "\($0.0)|\($0.1)" } ?? ""
            colocKey = "coloc:\(colocPairTag):\(spotColocHighlightIDs.count):\(colocXor)"
        } else {
            colocKey = "all"
        }
        let perChKey = spotChannelThresholds.isEmpty
            ? "u"
            : spotChannelThresholds.keys.sorted().map { "\($0)=\(String(format: "%.2f", spotChannelThresholds[$0] ?? spotProbThreshold))" }.joined(separator: ";")
        return "\(textureGeneration)|\(spotCurationVersion)|\(runID)|\(ds.totalCount)|\(String(format: "%.4f", spotProbThreshold))|\(perChKey)|\(spotCellFilter.rawValue)|\(hiddenKey)|\(visMask)|\(colocKey)"
    }

    func spotFilterKey(for ds: SpotiflowDataset, ignoringImageSync: Bool = false) -> String {
        spotFilterKey(
            for: ds,
            runID: activeSpotiflowRun?.id ?? "direct",
            ignoringImageSync: ignoringImageSync,
            applyColocFilter: true
        )
    }

    func filteredSpotiflowSpots(ignoringImageSync: Bool = false) -> [SpotiflowSpot] {
        guard let ds = effectiveSpotiflow else { return [] }
        let key = spotFilterKey(for: ds, ignoringImageSync: ignoringImageSync)
        if ignoringImageSync {
            if let cached = spotGridFilterCache, cached.key == key { return cached.spots }
            let result = filteredSpots(in: ds, ignoringImageSync: true)
            spotGridFilterCache = (key, result)
            return result
        }
        if let cached = spotFilterCache, cached.key == key {
            return cached.spots
        }
        let result = filteredSpots(in: ds, ignoringImageSync: false)
        spotFilterCache = (key, result)
        return result
    }

    func activeSpotiflowComparison() -> SpotiflowComparison? {
        guard let runA = activeSpotiflowRun, let runB = compareSpotiflowRun else { return nil }
        let ignoreSync = splitGrid
        let hiddenKeyA = effectiveHiddenSpotChannelLabels(for: runA.dataset, ignoringImageSync: ignoreSync).sorted().joined(separator: ",")
        let hiddenKeyB = effectiveHiddenSpotChannelLabels(for: runB.dataset, ignoringImageSync: ignoreSync).sorted().joined(separator: ",")
        let visMask = (spotSyncWithImageChannels && !ignoreSync)
            ? spotOverlayChannelMeta.map { $0.isVisible ? "1" : "0" }.joined()
            : "indep"
        let perChKey = spotChannelThresholds.isEmpty
            ? "u"
            : spotChannelThresholds.keys.sorted().map { "\($0)=\(String(format: "%.2f", spotChannelThresholds[$0] ?? spotProbThreshold))" }.joined(separator: ";")
        let key = "\(textureGeneration)|\(runA.id)|\(runB.id)|\(ignoreSync)|\(String(format: "%.4f", spotProbThreshold))|\(perChKey)|\(spotCellFilter.rawValue)|\(hiddenKeyA)|\(hiddenKeyB)|\(visMask)|\(String(format: "%.2f", spotMatchRadiusPx))"
        if let cached = spotCompareCache, cached.key == key {
            return cached.comparison
        }
        // NEVER apply Run A's colocalization IDs to Run B!
        let cmp = SpotiflowReader.compare(
            runAName: runA.name,
            spotsA: filteredSpots(in: runA.dataset, ignoringImageSync: ignoreSync, applyColocFilter: false),
            runBName: runB.name,
            spotsB: filteredSpots(in: runB.dataset, ignoringImageSync: ignoreSync, applyColocFilter: false),
            matchRadiusPx: spotMatchRadiusPx
        )
        spotCompareCache = (key, cmp)
        return cmp
    }

    func presentLoadSpotiflowCSVPanel() {
        guard let b = bundle else { return }
        let panel = NSOpenPanel()
        panel.title = "Load Spot Detections CSV (Spotiflow / RS-FISH / TrackMate / Big-FISH)"
        panel.message = "Select one or more spot CSV files (_spots.csv, RS-FISH, TrackMate, or Big-FISH output)"
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.directoryURL = b.sourceDirectory
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        loadSpotiflowCSV(from: panel.urls)
    }

    // MARK: Contrast Lock (⌘K) & Reproducible Display Recipes (.fieldglass.json)

    var isContrastLocked: Bool { lockedRecipe != nil }

    func currentDisplayRecipe() -> DisplayRecipe? {
        guard let b = bundle, !b.isLabelMask else { return nil }
        return DisplayRecipe.capture(
            from: b,
            showScaleBar: showScaleBar,
            showMasks: showMasks,
            showClipOverlay: showClipOverlay
        )
    }

    func toggleContrastLock() {
        if lockedRecipe != nil {
            lockedRecipe = nil
            flashStatus("Contrast lock off — new FOVs auto-window 1–99%")
            return
        }
        guard let b = bundle, !b.isLabelMask, !b.isStandardRGB, let recipe = currentDisplayRecipe() else { return }
        lockedRecipe = recipe
        flashStatus("Contrast locked across FOVs (⌘K)")
    }

    func applyDisplayRecipe(_ recipe: DisplayRecipe, lock: Bool = false) {
        guard let b = bundle, !b.isLabelMask else { return }
        recordUndo("Apply Display Recipe")
        let savedLocked = lockedRecipe
        let wasApplyingUndo = isApplyingUndoRedo
        lockedRecipe = nil
        isApplyingUndoRedo = true
        for i in b.channels.indices {
            applyPreset(.p1to99, channel: i)
        }
        isApplyingUndoRedo = wasApplyingUndo
        lockedRecipe = savedLocked
        guard let baseline = bundle else { return }
        let updated = recipe.applied(to: baseline)
        mutateAllChannelDisplays { i, display in
            display = updated.channels[i].display
        }
        applyRecipeOverlays(
            showScaleBar: recipe.showScaleBar,
            showMasks: recipe.showMasks,
            showClipOverlay: recipe.showClipOverlay
        )
        invalidateSpotCaches(invalidateCompartmentAnalysis: spotSyncWithImageChannels)
        if lock || isContrastLocked {
            lockedRecipe = currentDisplayRecipe()
        }
        bumpDisplayRevision()
        requestRedraw()
    }

    func presentSaveRecipePanel() {
        guard let b = bundle, let recipe = currentDisplayRecipe() else { return }
        let panel = NSSavePanel()
        panel.title = "Save Display Recipe"
        panel.allowedContentTypes = [.json]
        panel.canCreateDirectories = true
        panel.directoryURL = b.sourceDirectory
        let stem = DIPSInspector.tiffStem(of: b.sourceURLs.first ?? b.sourceDirectory)
        panel.nameFieldStringValue = "\(stem).fieldglass.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try recipe.save(to: url)
            flashStatus("Saved recipe \(url.lastPathComponent)")
        } catch {
            errorMessage = "Could not save recipe: \(error.localizedDescription)"
        }
    }

    func presentApplyRecipePanel() {
        guard let b = bundle, !b.isLabelMask else { return }
        let panel = NSOpenPanel()
        panel.title = "Apply Display Recipe"
        panel.message = "Choose a .fieldglass.json display recipe"
        panel.allowedContentTypes = [.json]
        panel.directoryURL = b.sourceDirectory
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let recipe = try DisplayRecipe.load(from: url)
            applyDisplayRecipe(recipe)
            flashStatus("Applied recipe \(url.lastPathComponent)")
        } catch {
            errorMessage = "Could not read recipe: \(error.localizedDescription)"
        }
    }

    func copyRecipeToPasteboard() {
        guard let recipe = currentDisplayRecipe() else { return }
        do {
            let data = try recipe.encodeJSON()
            guard let text = String(data: data, encoding: .utf8) else { return }
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(text, forType: .string)
            flashStatus("Copied .fieldglass.json recipe to clipboard")
        } catch {
            errorMessage = "Could not encode recipe: \(error.localizedDescription)"
        }
    }

    // MARK: Non-Destructive Display Enhance Preview (Accelerate vImage)

    /// Updates the non-destructive display enhance configuration, clears any before/after hold,
    /// and schedules a latest-wins background recompute (or clears enhanced planes immediately if turned off).
    func updateEnhanceConfig(debounceMs: UInt64 = 0, _ mutate: (inout ImageEnhanceConfig) -> Void) {
        var next = enhanceConfig
        mutate(&next)
        enhanceConfig = next
        enhanceBeforeAfterHold = false
        if !enhanceConfig.isActive {
            enhanceTask?.cancel()
            enhanceTask = nil
            enhanceRequestToken &+= 1
            isComputingEnhancePreview = false
            if !enhancedPlanesByChannel.isEmpty {
                enhancedPlanesByChannel = [:]
                enhanceTextureGeneration &+= 1
            }
            requestRedraw()
            return
        }
        scheduleEnhancePreviewRecompute(debounceMs: debounceMs)
    }

    /// Cancels any in-flight enhance computation and restores unmodified GPU display textures immediately.
    func resetEnhancePreview() {
        guard enhanceConfig.isActive || !enhancedPlanesByChannel.isEmpty || enhanceBeforeAfterHold else { return }
        enhanceTask?.cancel()
        enhanceTask = nil
        enhanceRequestToken &+= 1
        isComputingEnhancePreview = false
        enhanceConfig = .off
        enhanceBeforeAfterHold = false
        enhancedPlanesByChannel = [:]
        enhanceTextureGeneration &+= 1
        requestRedraw()
        flashStatus("Enhance preview off")
    }

    /// Toggles instant 60 fps before/after comparison against unmodified pixels without recomputing.
    func setEnhanceBeforeAfterHold(_ hold: Bool) {
        guard enhanceBeforeAfterHold != hold else { return }
        enhanceBeforeAfterHold = hold
        requestRedraw()
    }

    /// Cancellable, latest-wins Accelerate `vImage` recompute for active non-destructive display enhancements.
    func scheduleEnhancePreviewRecompute(debounceMs: UInt64 = 0) {
        enhanceTask?.cancel()
        enhanceTask = nil
        enhanceRequestToken &+= 1

        guard enhanceConfig.isActive, !showRaw, let b = bundle, !b.isLabelMask, !b.isStandardRGB else {
            isComputingEnhancePreview = false
            if !enhancedPlanesByChannel.isEmpty {
                enhancedPlanesByChannel = [:]
                enhanceTextureGeneration &+= 1
                requestRedraw()
            }
            return
        }

        let cfg = enhanceConfig
        let reqToken = enhanceRequestToken
        let capturedLoadToken = loadToken
        let capturedPixelGen = imagePixelGeneration
        let maxCount = min(b.channels.count, Self.maxChannels)
        let targetIndices: [Int]
        if cfg.applyToAllChannels {
            targetIndices = Array(0..<maxCount)
        } else {
            let selIdx = resolvedEnhanceTargetChannelIndex(in: b)
            targetIndices = selIdx < maxCount ? [selIdx] : (maxCount > 0 ? [0] : [])
        }

        let sourcePairs: [(Int, TIFFPlane)] = targetIndices.map { idx in
            (idx, b.channels[idx].plane)
        }

        isComputingEnhancePreview = true
        enhanceTask = Task { [weak self] in
            if debounceMs > 0 {
                try? await Task.sleep(nanoseconds: debounceMs * 1_000_000)
                if Task.isCancelled { return }
            }
            let workTask = Task.detached(priority: .userInitiated) { () -> [Int: TIFFPlane] in
                var computed: [Int: TIFFPlane] = [:]
                computed.reserveCapacity(sourcePairs.count)
                for (idx, plane) in sourcePairs {
                    if Task.isCancelled { return [:] }
                    computed[idx] = ImageEnhanceEngine.apply(cfg, to: plane)
                }
                return computed
            }
            let result = await withTaskCancellationHandler {
                await workTask.value
            } onCancel: {
                workTask.cancel()
            }
            await MainActor.run {
                guard let self,
                      !Task.isCancelled,
                      self.enhanceRequestToken == reqToken,
                      self.loadToken == capturedLoadToken,
                      self.imagePixelGeneration == capturedPixelGen else { return }
                self.enhancedPlanesByChannel = result
                self.isComputingEnhancePreview = false
                self.enhanceTask = nil
                self.enhanceTextureGeneration &+= 1
                self.requestRedraw()
            }
        }
    }
}
