import Foundation
import FieldglassCore

// MARK: - Native Undo / Redo Stack (⌘Z / ⇧⌘Z) for ROIs, Masks, Spots, Alignment, Ruler, Channel Display & Landmarks

struct FieldglassUndoSnapshot: Sendable {
    let actionName: String
    let managedROIs: [ImageJROI]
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
            thresholdMethod: activeAutoThresholdMethod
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
        roiMeasureDebounceTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(delayMs))
            guard !Task.isCancelled, let self else { return }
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
        let current = captureUndoSnapshot(actionName: prev.actionName)
        redoStack.append(current)
        applyUndoSnapshot(prev)
        flashStatus("Undo: \(prev.actionName)")
    }

    func performRedo() {
        guard let next = redoStack.popLast() else { return }
        lastCoalescedUndo = nil
        let current = captureUndoSnapshot(actionName: next.actionName)
        undoStack.append(current)
        applyUndoSnapshot(next)
        flashStatus("Redo: \(next.actionName)")
    }

    private func applyUndoSnapshot(_ snap: FieldglassUndoSnapshot) {
        isApplyingUndoRedo = true
        defer { isApplyingUndoRedo = false }

        roiMeasureDebounceTask?.cancel()
        roiMeasureDebounceTask = nil

        // ROIs & Crop Box
        let prevROIs = managedROIs
        let roisChanged = (prevROIs != snap.managedROIs)
        managedROIs = snap.managedROIs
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
        let prevActiveMaskID = activeMaskLayerID
        let maskPlanes32Changed: Bool = {
            if maskPlanes32ByID.count != snap.maskPlanes32ByID.count { return true }
            for (k, v) in maskPlanes32ByID {
                guard let other = snap.maskPlanes32ByID[k],
                      other.width == v.width, other.height == v.height,
                      other.uniqueCellCount == v.uniqueCellCount,
                      other.maxLabelID == v.maxLabelID,
                      other.url == v.url else { return true }
            }
            return false
        }()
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
        if spatialOverlayChanged {
            spatialMaskGeneration += 1
        }
        showMasks = snap.showMasks
        maskOpacity = snap.maskOpacity
        maskRenderStyle = snap.maskRenderStyle

        if maskLayersChanged {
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
            if showMaskManager && activeMaskLayer != nil {
                extractActiveMaskStats()
            }
        }

        // Spot Layers, Thresholds & Channel Filters
        let spotsChanged = showSpotiflowOverlay != snap.showSpotiflowOverlay
            || activeSpotiflowRunID != snap.activeSpotiflowRunID
            || hiddenSpotLayerIDs != snap.hiddenSpotLayerIDs
            || removedSpotLayerIDs != snap.removedSpotLayerIDs
            || customSpotiflowRuns != snap.customSpotiflowRuns
            || spotProbThreshold != snap.spotProbThreshold
            || spotChannelThresholds != snap.spotChannelThresholds
            || hiddenSpotChannels != snap.hiddenSpotChannels
            || spotSyncWithImageChannels != snap.spotSyncWithImageChannels
        showSpotiflowOverlay = snap.showSpotiflowOverlay
        activeSpotiflowRunID = snap.activeSpotiflowRunID
        hiddenSpotLayerIDs = snap.hiddenSpotLayerIDs
        removedSpotLayerIDs = snap.removedSpotLayerIDs
        customSpotiflowRuns = snap.customSpotiflowRuns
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
        spotSpatialIndexCache = nil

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
        if spotsChanged {
            lastMaskStats = nil
            if showMaskManager && activeMaskLayer != nil {
                extractActiveMaskStats()
            }
        }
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
        if !managedROIs.isEmpty {
            measureManagedROIs()
        } else {
            roiMeasurements = []
        }
        scheduleAutoSaveSidecarIfEnabled()
        bumpDisplayRevision()
        requestRedraw()
    }
}
