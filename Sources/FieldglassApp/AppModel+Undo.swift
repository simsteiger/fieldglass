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
            bigWarpLandmarks: bigWarpLandmarks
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
    }

    func clearUndoHistory() {
        undoStack.removeAll()
        redoStack.removeAll()
    }

    func performUndo() {
        guard let prev = undoStack.popLast() else { return }
        let current = captureUndoSnapshot(actionName: prev.actionName)
        redoStack.append(current)
        applyUndoSnapshot(prev)
        flashStatus("Undo: \(prev.actionName)")
    }

    func performRedo() {
        guard let next = redoStack.popLast() else { return }
        let current = captureUndoSnapshot(actionName: next.actionName)
        undoStack.append(current)
        applyUndoSnapshot(next)
        flashStatus("Redo: \(next.actionName)")
    }

    private func applyUndoSnapshot(_ snap: FieldglassUndoSnapshot) {
        isApplyingUndoRedo = true
        defer { isApplyingUndoRedo = false }

        managedROIs = snap.managedROIs
        selectedROIID = snap.selectedROIID
        selectedROIIDs = snap.selectedROIIDs
        spotROIRect = snap.spotROIRect
        bigWarpLandmarks = snap.bigWarpLandmarks
        if !managedROIs.isEmpty { showManagedROIs = true }
        restoreUndoState(ruler: snap.ruler, channelDisplays: snap.channelDisplays)
        thresholdPrefixCache = nil
        if !managedROIs.isEmpty {
            measureManagedROIs()
        } else {
            roiMeasurements = []
        }
        scheduleAutoSaveSidecarIfEnabled()
        requestRedraw()
    }
}
