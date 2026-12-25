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
    let activeMaskLayerID: UUID?
    let dirtyMaskLayerIDs: Set<UUID>
    let customColoredMaskLayerIDs: Set<UUID>
    let showMasks: Bool
    let maskOpacity: Float
    let maskRenderStyle: Int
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
            activeMaskLayerID: activeMaskLayerID,
            dirtyMaskLayerIDs: dirtyMaskLayerIDs,
            customColoredMaskLayerIDs: customColoredMaskLayerIDs,
            showMasks: showMasks,
            maskOpacity: maskOpacity,
            maskRenderStyle: maskRenderStyle,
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
        managedROIs = snap.managedROIs
        selectedROIID = snap.selectedROIID
        selectedROIIDs = snap.selectedROIIDs
        showManagedROIs = snap.showManagedROIs
        spotROIRect = snap.spotROIRect

        // BigWarp Landmarks & Partner Channels / Alignment
        bigWarpLandmarks = snap.bigWarpLandmarks
        spatialBundle?.bigWarpLandmarks = bigWarpLandmarks
        recomputeLandmarkAffineFit()
        if !snap.partnerChannelStates.isEmpty, snap.partnerChannelStates.count == partnerChannelStates.count {
            partnerChannelStates = snap.partnerChannelStates
        }
        partnerNudge = snap.partnerNudge

        // Segmentation Masks (Copy-on-Write value arrays — re-attach GPU mask plane only when mask layers changed)
        let prevMaskLayers = maskLayers
        let prevActiveMaskID = activeMaskLayerID
        let maskLayersChanged = prevMaskLayers != snap.maskLayers || prevActiveMaskID != snap.activeMaskLayerID
        let maskVisualChanged = maskLayersChanged
            || dirtyMaskLayerIDs != snap.dirtyMaskLayerIDs
            || customColoredMaskLayerIDs != snap.customColoredMaskLayerIDs
            || showMasks != snap.showMasks
            || maskOpacity != snap.maskOpacity
            || maskRenderStyle != snap.maskRenderStyle

        maskLayers = snap.maskLayers
        activeMaskLayerID = snap.activeMaskLayerID
        dirtyMaskLayerIDs = snap.dirtyMaskLayerIDs
        customColoredMaskLayerIDs = snap.customColoredMaskLayerIDs
        showMasks = snap.showMasks
        maskOpacity = snap.maskOpacity
        maskRenderStyle = snap.maskRenderStyle

        if maskLayersChanged {
            if let active = activeMaskLayer {
                let eff = active.effectivePlane()
                attachMaskPlane(
                    eff,
                    url: active.url,
                    cellCount: active.activeObjectCount,
                    sourceLayerID: active.id,
                    forceShowMasks: snap.showMasks
                )
                showMasks = snap.showMasks
                if let sel = selectedCellID {
                    let excluded = active.excludedCellIDs.contains(UInt32(sel))
                    if excluded || !eff.pixels.contains(sel) {
                        selectedCellID = nil
                        if selectedCellID32 == UInt32(sel) { selectedCellID32 = nil }
                    }
                }
            } else if maskLayers.isEmpty, bundle?.isLabelMask != true {
                if !prevMaskLayers.isEmpty || bundleMaskSourceLayerID != nil {
                    clearMaskPlane()
                }
                if selectedCellID != nil, bundle?.maskPlane == nil {
                    selectedCellID = nil
                }
            }
            bumpMaskLayerVersion()
            lastMaskStats = nil
            if showMaskManager && activeMaskLayer != nil {
                extractActiveMaskStats()
            }
        } else if maskVisualChanged {
            bumpMaskLayerVersion()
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
        if (maskLayersChanged || spotsChanged), (cachedCompartmentAnalysis != nil || openWorkbenchWindows.contains(.exportStudio)) {
            refreshCompartmentAnalysis()
        }
        bumpROIGeometryRevision()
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
