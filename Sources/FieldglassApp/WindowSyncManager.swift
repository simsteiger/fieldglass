import AppKit
import Foundation

// MARK: - Synchronized Multi-Window Manager (Fiji "Synchronize Windows" Parity at 60 fps)

/// Lightweight `@MainActor` coordinator that tracks all active Fieldglass darkroom windows (`AppModel`s)
/// and locks pan, zoom, Z slice, and cursor crosshair across windows when `syncEnabled` is ON.
@MainActor
final class WindowSyncManager {
    static let shared = WindowSyncManager()

    private struct WeakModel {
        weak var model: AppModel?
    }

    private var entries: [WeakModel] = []
    private var isBroadcasting = false
    private(set) var syncEnabled = false

    func register(_ model: AppModel) {
        prune()
        if !entries.contains(where: { $0.model === model }) {
            entries.append(WeakModel(model: model))
        }
        model.syncWindowsEnabled = syncEnabled
    }

    func unregister(_ model: AppModel) {
        entries.removeAll { $0.model == nil || $0.model === model }
    }

    var liveWindowCount: Int {
        prune()
        return entries.count
    }

    func setSyncEnabled(_ enabled: Bool) {
        syncEnabled = enabled
        prune()
        for entry in entries {
            entry.model?.syncWindowsEnabled = enabled
        }
    }

    func toggleSync() {
        setSyncEnabled(!syncEnabled)
    }

    func broadcastViewport(from source: AppModel, center: CGPoint, scale: Double, isFitMode: Bool) {
        guard syncEnabled, !isBroadcasting else { return }
        isBroadcasting = true
        defer { isBroadcasting = false }
        prune()
        for entry in entries {
            guard let target = entry.model, target !== source, target.bundle != nil else { continue }
            target.applySyncedViewport(center: center, scale: scale, isFitMode: isFitMode)
        }
    }

    func broadcastZ(from source: AppModel, zIndex: Int) {
        guard syncEnabled, !isBroadcasting else { return }
        isBroadcasting = true
        defer { isBroadcasting = false }
        prune()
        for entry in entries {
            guard let target = entry.model, target !== source else { continue }
            target.setZ(zIndex)
        }
    }

    func broadcastT(from source: AppModel, t: Int) {
        guard syncEnabled, !isBroadcasting else { return }
        isBroadcasting = true
        defer { isBroadcasting = false }
        prune()
        for entry in entries {
            guard let target = entry.model, target !== source else { continue }
            target.setT(t)
        }
    }

    private func prune() {
        entries.removeAll { $0.model == nil }
    }
}
