import Foundation
import FieldglassCore

// MARK: - Native Undo / Redo Stack (⌘Z / ⇧⌘Z) for ROIs, Crop Box, Ruler, Channel Display & Landmarks

struct FieldglassUndoSnapshot: Sendable {
    let actionName: String
    let managedROIs: [ImageJROI]
    let selectedROIID: UUID?
    let selectedROIIDs: Set<UUID>
    let spotROIRect: CGRect?
    let ruler: RulerLine?
    let channelDisplays: [ChannelDisplaySettings]
    let partnerChannelStates: [PartnerChannelState]
    let bigWarpLandmarks: [BigWarpLandmark]
}

extension AppModel {
    static let maxUndoDepth = 25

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
            spotROIRect: spotROIRect,
            ruler: ruler,
            channelDisplays: bundle?.channels.map(\.display) ?? [],
            partnerChannelStates: partnerChannelStates,
            bigWarpLandmarks: bigWarpLandmarks
        )
    }

    /// Saves the state *before* a user edit so `⌘Z` restores cleanly.
    func recordUndo(_ actionName: String) {
        guard !isApplyingUndoRedo else { return }
        lastCoalescedUndo = nil
        let snap = captureUndoSnapshot(actionName: actionName)
        undoStack.append(snap)
        if undoStack.count > Self.maxUndoDepth {
            undoStack.removeFirst(undoStack.count - Self.maxUndoDepth)
        }
        redoStack.removeAll()
    }

    /// Coalesces rapid repeated edits (such as Arrow-key ROI nudging or partner slider drags)
    /// within `window` seconds into a single undo snapshot so the 25-deep history isn't flooded.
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
        managedROIs = snap.managedROIs
        selectedROIID = snap.selectedROIID
        selectedROIIDs = snap.selectedROIIDs
        spotROIRect = snap.spotROIRect
        bigWarpLandmarks = snap.bigWarpLandmarks
        spatialBundle?.bigWarpLandmarks = bigWarpLandmarks
        recomputeLandmarkAffineFit()
        if !snap.partnerChannelStates.isEmpty, snap.partnerChannelStates.count == partnerChannelStates.count {
            partnerChannelStates = snap.partnerChannelStates
        }
        if !managedROIs.isEmpty { showManagedROIs = true }
        restoreUndoState(ruler: snap.ruler, channelDisplays: snap.channelDisplays)
        thresholdPrefixCache = nil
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
