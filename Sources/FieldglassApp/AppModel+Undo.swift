import Foundation
import FieldglassCore

// MARK: - Native Undo / Redo Stack (⌘Z / ⇧⌘Z) for ROIs, Masks, Spots, Alignment, Ruler, Channel Display & Landmarks

struct FieldglassUndoSnapshot: Sendable {
    let actionName: String
    let managedROIs: [ImageJROI]
    let counterClassNames: [Int: String]
    let cellCounterTarget: CellCounterTarget
    let selectedROIID: UUID?
    let selectedROIIDs: Set<UUID>
    let showManagedROIs: Bool
    let spotROIRect: CGRect?
    let ruler: RulerLine?
    let channelDisplays: [ChannelDisplaySettings]
    let partnerChannelStates: [PartnerChannelState]
    let partnerNudge: SpatialManualNudge
    let bigWarpLandmarks: [BigWarpLandmark]
    let maskLayers: [SegmentationMaskLayer]
    let maskPlanes32ByID: [UUID: MaskPlane]
    let activeMaskLayerID: UUID?
    let dirtyMaskLayerIDs: Set<UUID>
    let customColoredMaskLayerIDs: Set<UUID>
    let showMasks: Bool
    let maskOpacity: Float
    let maskRenderStyle: Int
    let spatialMaskA: MaskPlane?
    let spatialMaskAId: String?
    let showDualMaskOverlay: Bool
    let removedMaskLayerPaths: Set<String>
    let showSpotiflowOverlay: Bool
    let activeSpotiflowRunID: String?
    let hiddenSpotLayerIDs: Set<String>
    let removedSpotLayerIDs: Set<String>
    let customSpotiflowRuns: [SpotiflowRun]
    let spotLayerColors: [String: UInt32]
    let spotLayerCustomNames: [String: String]
    let spotProbThreshold: Double
    let spotChannelThresholds: [String: Double]
    let hiddenSpotChannels: Set<String>
    let spotSyncWithImageChannels: Bool
    let analysisScope: AnalysisScope
    let showClipOverlay: Bool
    let showRaw: Bool
    let thresholdEnabled: Bool
    let thresholdChannelIndex: Int
    let thresholdLower: UInt16
    let thresholdUpper: UInt16
    let thresholdMethod: AutoThresholdMethod?
    let physicalSizeXUm: Double?
    let physicalSizeYUm: Double?
    let physicalSizeZUm: Double?
    let manualCalibrationZUm: Double?
    let hasManualCalibrationOverride: Bool
    let excludedSpotIDsByRunID: [String: Set<Int>]
    let manualAddedSpotsByRunID: [String: [SpotiflowSpot]]
    var retrashMaskPaths: Set<String> = []
}

extension AppModel {
    static let maxUndoDepth = 50

    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }
    var undoActionName: String? { undoStack.last?.actionName }
    var redoActionName: String? { redoStack.last?.actionName }

    func captureUndoSnapshot(actionName: String) -> FieldglassUndoSnapshot {
        FieldglassUndoSnapshot(
            actionName: actionName,
            managedROIs: managedROIs,
            counterClassNames: counterClassNames,
            cellCounterTarget: cellCounterTarget,
            selectedROIID: selectedROIID,
            selectedROIIDs: selectedROIIDs,
            showManagedROIs: showManagedROIs,
            spotROIRect: spotROIRect,
            ruler: ruler,
            channelDisplays: bundle?.channels.map(\.display) ?? [],
            partnerChannelStates: partnerChannelStates,
            partnerNudge: partnerNudge,
            bigWarpLandmarks: bigWarpLandmarks,
            maskLayers: maskLayers,
            maskPlanes32ByID: maskPlanes32ByID,
            activeMaskLayerID: activeMaskLayerID,
            dirtyMaskLayerIDs: dirtyMaskLayerIDs,
            customColoredMaskLayerIDs: customColoredMaskLayerIDs,
            showMasks: showMasks,
            maskOpacity: maskOpacity,
            maskRenderStyle: maskRenderStyle,
            spatialMaskA: spatialMaskA,
            spatialMaskAId: spatialMaskAId,
            showDualMaskOverlay: showDualMaskOverlay,
            removedMaskLayerPaths: removedMaskLayerPaths,
            showSpotiflowOverlay: showSpotiflowOverlay,
            activeSpotiflowRunID: activeSpotiflowRunID,
            hiddenSpotLayerIDs: hiddenSpotLayerIDs,
            removedSpotLayerIDs: removedSpotLayerIDs,
            customSpotiflowRuns: customSpotiflowRuns,
            spotLayerColors: spotLayerColors,
            spotLayerCustomNames: spotLayerCustomNames,
            spotProbThreshold: spotProbThreshold,
            spotChannelThresholds: spotChannelThresholds,
            hiddenSpotChannels: hiddenSpotChannels,
            spotSyncWithImageChannels: spotSyncWithImageChannels,
            analysisScope: analysisScope,
            showClipOverlay: showClipOverlay,
            showRaw: showRaw,
            thresholdEnabled: thresholdEnabled,
            thresholdChannelIndex: thresholdChannelIndex,
            thresholdLower: thresholdLower,
            thresholdUpper: thresholdUpper,
            thresholdMethod: activeAutoThresholdMethod,
            physicalSizeXUm: bundle?.physicalSizeXUm,
            physicalSizeYUm: bundle?.physicalSizeYUm,
            physicalSizeZUm: bundle?.stackDimensions?.spacingZUm,
            manualCalibrationZUm: manualCalibrationZUm,
            hasManualCalibrationOverride: hasManualCalibrationOverride,
            excludedSpotIDsByRunID: excludedSpotIDsByRunID,
            manualAddedSpotsByRunID: manualAddedSpotsByRunID,
            retrashMaskPaths: []
        )
    }

    /// Saves the state *before* a user edit so `⌘Z` restores cleanly.
    func recordUndo(_ actionName: String) {
        guard !isApplyingUndoRedo else { return }
        let snap = captureUndoSnapshot(actionName: actionName)
        undoStack.append(snap)
        if undoStack.count > Self.maxUndoDepth {
            undoStack.removeFirst(undoStack.count - Self.maxUndoDepth)
        }
        redoStack.removeAll()
        lastCoalescedUndo = (actionName, Date())
    }

    /// Records a single atomic undo entry for a multi-step preset or batch operation,
    /// suppressing nested undo recordings while `body` runs.
    func recordAtomicUndo(_ actionName: String, _ body: () -> Void) {
        recordUndo(actionName)
        let prev = isApplyingUndoRedo
        isApplyingUndoRedo = true
        defer { isApplyingUndoRedo = prev }
        body()
    }

    /// Coalesces rapid repeated edits (such as Arrow-key ROI nudging, contrast drags, or alignment sliders)
    /// within `window` seconds into a single undo snapshot so the 50-deep history isn't flooded.
    func recordCoalescedUndo(_ actionName: String, window: TimeInterval = 0.5) {
        guard !isApplyingUndoRedo else { return }
        let now = Date()
        if let last = lastCoalescedUndo,
           last.actionName == actionName,
           now.timeIntervalSince(last.timestamp) < window,
           undoStack.last?.actionName == actionName {
            lastCoalescedUndo = (actionName, now)
            return
        }
        let snap = captureUndoSnapshot(actionName: actionName)
        undoStack.append(snap)
        if undoStack.count > Self.maxUndoDepth {
            undoStack.removeFirst(undoStack.count - Self.maxUndoDepth)
        }
        redoStack.removeAll()
        lastCoalescedUndo = (actionName, now)
    }

    /// Pops the latest speculative undo snapshot if it matches `actionName`
    /// (e.g., an aborted stray click in Crop Box or Ruler mode that made no change).
    func popLastUndoIfMatching(_ actionName: String) {
        guard undoStack.last?.actionName == actionName else { return }
        undoStack.removeLast()
        if lastCoalescedUndo?.actionName == actionName {
            lastCoalescedUndo = nil
        }
    }

    /// Debounces full-image ROI re-measurement during continuous Arrow-key nudging.
    func scheduleDebouncedROIMeasure(delayMs: Int = 120) {
        roiMeasureDebounceTask?.cancel()
        let token = loadToken
        roiMeasureDebounceTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(delayMs))
            guard !Task.isCancelled, let self, self.loadToken == token else { return }
            self.measureManagedROIs()
            self.scheduleAutoSaveSidecarIfEnabled()
        }
    }

    func clearUndoHistory() {
        undoStack.removeAll()
        redoStack.removeAll()
        lastCoalescedUndo = nil
    }

    func performUndo() {
        guard let prev = undoStack.popLast() else { return }
        lastCoalescedUndo = nil
        var current = captureUndoSnapshot(actionName: prev.actionName)
        let restoredFromTrash = applyUndoSnapshot(prev)
        current.retrashMaskPaths = restoredFromTrash
        redoStack.append(current)
        flashStatus("Undo: \(prev.actionName)")
    }

    func performRedo() {
        guard let next = redoStack.popLast() else { return }
        lastCoalescedUndo = nil
        var current = captureUndoSnapshot(actionName: next.actionName)
        let restoredFromTrash = applyUndoSnapshot(next)
        current.retrashMaskPaths = restoredFromTrash
        undoStack.append(current)
        flashStatus("Redo: \(next.actionName)")
    }

    private func applyUndoSnapshot(_ snap: FieldglassUndoSnapshot) -> Set<String> {
        isApplyingUndoRedo = true
        defer { isApplyingUndoRedo = false }

        roiMeasureDebounceTask?.cancel()
        roiMeasureDebounceTask = nil
        let hadMaskStatsBeforeUndo = (lastMaskStats != nil)

        // ROIs & Crop Box
        let prevROIs = managedROIs
        let roisChanged = (prevROIs != snap.managedROIs)
        let prevVisibleBG = prevROIs.filter { $0.isVisible && $0.isBackground }
        let nextVisibleBG = snap.managedROIs.filter { $0.isVisible && $0.isBackground }
        let backgroundROIsChanged = (prevVisibleBG != nextVisibleBG)
        managedROIs = snap.managedROIs
        counterClassNames = snap.counterClassNames
        let validROIIDs = Set(managedROIs.map(\.id))
        selectedROIID = snap.selectedROIID.flatMap { validROIIDs.contains($0) ? $0 : nil }
        var restoredSelIDs = snap.selectedROIIDs.intersection(validROIIDs)
        if let sel = selectedROIID { restoredSelIDs.insert(sel) }
        selectedROIIDs = restoredSelIDs
        showManagedROIs = snap.showManagedROIs
        spotROIRect = snap.spotROIRect
        analysisScope = snap.analysisScope

        // BigWarp Landmarks & Partner Channels / Alignment
        bigWarpLandmarks = snap.bigWarpLandmarks
        spatialBundle?.bigWarpLandmarks = bigWarpLandmarks
        recomputeLandmarkAffineFit()
        if !snap.partnerChannelStates.isEmpty, snap.partnerChannelStates.count == partnerChannelStates.count {
            partnerChannelStates = snap.partnerChannelStates
        }
        partnerNudge = snap.partnerNudge

        // Segmentation Masks (Copy-on-Write value arrays — re-attach GPU mask plane when mask layers or 32-bit planes changed)
        let prevMaskLayers = maskLayers
        let prevMaskPlanes32ByID = maskPlanes32ByID
        let prevActiveMaskID = activeMaskLayerID
        let maskPlanes32Changed: Bool = (prevMaskPlanes32ByID != snap.maskPlanes32ByID)
        let spatialMaskAChanged: Bool = {
            switch (spatialMaskA, snap.spatialMaskA) {
            case (nil, nil): return false
            case (nil, _?), (_?, nil): return true
            case let (a?, b?):
                return a.url != b.url
                    || a.width != b.width
                    || a.height != b.height
                    || a.uniqueCellCount != b.uniqueCellCount
                    || a.maxLabelID != b.maxLabelID
            }
        }()
        let spatialOverlayChanged = spatialMaskAChanged
            || spatialMaskAId != snap.spatialMaskAId
            || showDualMaskOverlay != snap.showDualMaskOverlay
        let maskLayersChanged = prevMaskLayers != snap.maskLayers
            || prevActiveMaskID != snap.activeMaskLayerID
            || maskPlanes32Changed
        let maskVisualChanged = maskLayersChanged
            || spatialOverlayChanged
            || dirtyMaskLayerIDs != snap.dirtyMaskLayerIDs
            || customColoredMaskLayerIDs != snap.customColoredMaskLayerIDs
            || removedMaskLayerPaths != snap.removedMaskLayerPaths
            || showMasks != snap.showMasks
            || maskOpacity != snap.maskOpacity
            || maskRenderStyle != snap.maskRenderStyle

        var dismissedNeedsPersist = (removedMaskLayerPaths != snap.removedMaskLayerPaths)
        var restoredFromTrashPaths = Set<String>()
        maskLayers = snap.maskLayers
        maskPlanes32ByID = snap.maskPlanes32ByID
        effectiveMask32Cache.removeAll()
        activeMaskLayerID = snap.activeMaskLayerID
        dirtyMaskLayerIDs = snap.dirtyMaskLayerIDs
        customColoredMaskLayerIDs = snap.customColoredMaskLayerIDs
        removedMaskLayerPaths = snap.removedMaskLayerPaths
        spatialMaskA = snap.spatialMaskA
        spatialMaskAId = snap.spatialMaskAId
        showDualMaskOverlay = snap.showDualMaskOverlay
        if spatialMaskAChanged {
            refreshSpatialMaskHarmonization()
        }
        if spatialOverlayChanged {
            spatialMaskGeneration += 1
        }
        showMasks = snap.showMasks
        maskOpacity = snap.maskOpacity
        maskRenderStyle = snap.maskRenderStyle

        if maskLayersChanged {
            let fm = FileManager.default
            let prevMaskLayersByID = Dictionary(
                prevMaskLayers.map { ($0.id, $0) },
                uniquingKeysWith: { _, latest in latest }
            )
            for i in maskLayers.indices {
                let layer = maskLayers[i]
                if let u = layer.url, !fm.fileExists(atPath: u.path) {
                    if restoreTrashedMaskFileIfRecorded(to: u) {
                        restoredFromTrashPaths.insert(u.standardizedFileURL.path)
                    } else {
                        maskLayers[i].url = nil
                        dirtyMaskLayerIDs.insert(layer.id)
                        maskLayerEditGenerations[layer.id, default: 0] &+= 1
                    }
                }
                if let prev = prevMaskLayersByID[layer.id] {
                    let pixelsChanged = (prev.plane.pixels != layer.plane.pixels)
                        || (prevMaskPlanes32ByID[layer.id] != maskPlanes32ByID[layer.id])
                    let curationChanged = (prev.excludedCellIDs != layer.excludedCellIDs)
                        || (prev.flaggedCellIDs != layer.flaggedCellIDs)
                        || (prev.cellClasses != layer.cellClasses)
                        || (prev.predictedCellIDs != layer.predictedCellIDs)
                        || (prev.predictedCellConfidences != layer.predictedCellConfidences)
                    if pixelsChanged || curationChanged {
                        dirtyMaskLayerIDs.insert(layer.id)
                        maskLayerEditGenerations[layer.id, default: 0] &+= 1
                    }
                } else {
                    maskLayerEditGenerations[layer.id, default: 0] &+= 1
                    if maskLayers[i].url == nil {
                        dirtyMaskLayerIDs.insert(layer.id)
                    } else {
                        recordKnownFGMaskURL(maskLayers[i].url)
                    }
                }
            }
            if gatedCellHighlightIDs != nil {
                setGatedCellHighlightIDs(nil)
            }
            if let active = activeMaskLayer {
                let eff32 = effectiveMask32Plane(for: active)
                let eff = eff32?.toUInt16TIFFPlane() ?? active.effectivePlane()
                attachMaskPlane(
                    eff,
                    url: active.url,
                    cellCount: active.activeObjectCount,
                    sourceLayerID: active.id,
                    forceShowMasks: snap.showMasks
                )
                showMasks = snap.showMasks
                if let sel32 = selectedCellID32 ?? selectedCellID.map(UInt32.init) {
                    let excluded = active.excludedCellIDs.contains(sel32)
                    let stillPresent: Bool = {
                        if excluded { return false }
                        if let eff32 {
                            return eff32.labels.contains(sel32)
                        }
                        guard sel32 <= UInt32(UInt16.max) else { return false }
                        return eff.pixels.contains(UInt16(sel32))
                    }()
                    if !stillPresent {
                        setSelectedCell(id32: nil)
                    }
                }
            } else if maskLayers.isEmpty, bundle?.isLabelMask != true {
                if !prevMaskLayers.isEmpty || bundleMaskSourceLayerID != nil {
                    clearMaskPlane()
                }
                if (selectedCellID != nil || selectedCellID32 != nil), bundle?.maskPlane == nil && spatialMaskA == nil {
                    setSelectedCell(id32: nil)
                }
            }
            rebindSpotCellIDsToActiveMask()
            lastMaskStats = nil
            lastMaskStatsFingerprint = nil
        }

        if snap.cellCounterTarget == .masks && maskLayers.isEmpty && bundle?.hasMaskOverlay != true {
            cellCounterTarget = .points
        } else {
            cellCounterTarget = snap.cellCounterTarget
        }

        if !snap.retrashMaskPaths.isEmpty {
            let fm = FileManager.default
            let activeSnapPaths = Set(maskLayers.compactMap { $0.url?.standardizedFileURL.path })
            for stdPath in snap.retrashMaskPaths.sorted() {
                guard !activeSnapPaths.contains(stdPath) else { continue }
                let fileURL = URL(fileURLWithPath: stdPath)
                guard fm.fileExists(atPath: fileURL.path) else { continue }
                do {
                    if try trashMaskFileWithCurationAndRecord(fileURL) {
                        if unDismissMaskURL(fileURL) {
                            dismissedNeedsPersist = true
                        }
                    }
                } catch {
                    if removedMaskLayerPaths.insert(stdPath).inserted {
                        dismissedNeedsPersist = true
                    }
                }
            }
        }
        if dismissedNeedsPersist {
            persistDismissedMaskPaths()
        }

        // Spot Layers, Curation, Thresholds & Channel Filters
        let curationChanged = excludedSpotIDsByRunID != snap.excludedSpotIDsByRunID
            || manualAddedSpotsByRunID != snap.manualAddedSpotsByRunID
        let spotsChanged = showSpotiflowOverlay != snap.showSpotiflowOverlay
            || activeSpotiflowRunID != snap.activeSpotiflowRunID
            || hiddenSpotLayerIDs != snap.hiddenSpotLayerIDs
            || removedSpotLayerIDs != snap.removedSpotLayerIDs
            || customSpotiflowRuns != snap.customSpotiflowRuns
            || curationChanged
            || spotProbThreshold != snap.spotProbThreshold
            || spotChannelThresholds != snap.spotChannelThresholds
            || hiddenSpotChannels != snap.hiddenSpotChannels
            || spotSyncWithImageChannels != snap.spotSyncWithImageChannels
        showSpotiflowOverlay = snap.showSpotiflowOverlay
        activeSpotiflowRunID = snap.activeSpotiflowRunID
        hiddenSpotLayerIDs = snap.hiddenSpotLayerIDs
        removedSpotLayerIDs = snap.removedSpotLayerIDs
        customSpotiflowRuns = snap.customSpotiflowRuns
        excludedSpotIDsByRunID = snap.excludedSpotIDsByRunID
        manualAddedSpotsByRunID = snap.manualAddedSpotsByRunID
        if curationChanged {
            curatedSpotRunsCache = nil
            spotCurationVersion &+= 1
        }
        spotLayerColors = snap.spotLayerColors
        spotLayerCustomNames = snap.spotLayerCustomNames
        spotProbThreshold = snap.spotProbThreshold
        spotChannelThresholds = snap.spotChannelThresholds
        hiddenSpotChannels = snap.hiddenSpotChannels
        spotSyncWithImageChannels = snap.spotSyncWithImageChannels
        if let cmpID = compareSpotiflowRunID, !allSpotiflowRuns.contains(where: { $0.id == cmpID }) {
            compareSpotiflowRunID = nil
            spotCompareFilter = .all
        }
        if spotsChanged {
            if (activeSpotiflowRun.map { excludedSpotCount(inRun: $0.id) } ?? 0) == 0 {
                showExcludedSpotsInTable = false
            }
            if let selSpotID = selectedSpotID {
                let spotStillExists = allSpotiflowRuns.contains { run in
                    if let selRunID = selectedSpotRunID, run.id != selRunID {
                        return false
                    }
                    return run.dataset.spots.contains { $0.id == selSpotID }
                }
                if !spotStillExists {
                    selectedSpotID = nil
                    selectedSpotRunID = nil
                }
            } else if let selRunID = selectedSpotRunID,
                      !allSpotiflowRuns.contains(where: { $0.id == selRunID }) {
                selectedSpotRunID = nil
            }
        }
        spotSpatialIndexCache = nil

        // Physical Calibration Override
        let calibrationChanged = bundle?.physicalSizeXUm != snap.physicalSizeXUm
            || bundle?.physicalSizeYUm != snap.physicalSizeYUm
            || bundle?.stackDimensions?.spacingZUm != snap.physicalSizeZUm
            || manualCalibrationZUm != snap.manualCalibrationZUm
            || hasManualCalibrationOverride != snap.hasManualCalibrationOverride
        if calibrationChanged {
            restoreCalibrationFromUndo(
                xUm: snap.physicalSizeXUm,
                yUm: snap.physicalSizeYUm,
                zSpacingUm: snap.physicalSizeZUm,
                manualZUm: snap.manualCalibrationZUm,
                hasOverride: snap.hasManualCalibrationOverride
            )
        }

        // Live GPU Threshold State
        thresholdEnabled = snap.thresholdEnabled
        thresholdChannelIndex = snap.thresholdChannelIndex
        thresholdLower = snap.thresholdLower
        thresholdUpper = snap.thresholdUpper
        activeAutoThresholdMethod = snap.thresholdMethod

        // Clear stale analysis results and bump request/revision tokens cleanly on every Undo/Redo.
        lastParticleSummary = nil
        lastParticlePopulationMeanIntensity = nil
        lastColocalization = nil
        particleRequestToken &+= 1
        colocRequestToken &+= 1

        // Ruler, Clip/Raw Toggles & Channel Display Settings
        restoreUndoState(
            ruler: snap.ruler,
            channelDisplays: snap.channelDisplays,
            showClipOverlay: snap.showClipOverlay,
            showRaw: snap.showRaw
        )

        syncLockedRecipeIfNeeded()
        thresholdPrefixCache = nil
        invalidateSpotCaches()
        let shouldRefreshCompartments = (maskLayersChanged || spatialOverlayChanged || spotsChanged || roisChanged)
            && (cachedCompartmentAnalysis != nil || openWorkbenchWindows.contains(.exportStudio))
        if maskLayersChanged || maskVisualChanged {
            bumpMaskLayerVersion()
        } else {
            bumpMaskLayerVersion()
        }
        bumpROIGeometryRevision()
        if shouldRefreshCompartments {
            refreshCompartmentAnalysis()
        }
        if backgroundROIsChanged {
            refreshAfterBackgroundROIChange(forceMaskStatsRefresh: hadMaskStatsBeforeUndo)
        } else {
            if maskLayersChanged || spotsChanged {
                lastMaskStats = nil
                lastMaskStatsFingerprint = nil
                if showMaskManager && activeMaskLayer != nil {
                    extractActiveMaskStats()
                }
            }
            if !managedROIs.isEmpty || spotROIRect != nil {
                measureManagedROIs()
            } else {
                roiMeasurements = []
            }
        }
        scheduleAutoSaveSidecarIfEnabled()
        bumpDisplayRevision()
        requestRedraw()
        return restoredFromTrashPaths
    }
}
