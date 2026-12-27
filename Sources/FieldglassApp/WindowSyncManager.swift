import AppKit
import Foundation
import FieldglassCore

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
        for entry in entries {
            if entry.model?.remoteSyncedCursor != nil {
                entry.model?.remoteSyncedCursor = nil
                entry.model?.requestRedraw()
            }
        }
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
            if !enabled, entry.model?.remoteSyncedCursor != nil {
                entry.model?.remoteSyncedCursor = nil
                entry.model?.requestRedraw()
            }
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
        let sourceSize = source.bundle.map { ($0.width, $0.height) }
        let logicalScale = scale / max(source.backingScale, 0.5)
        for entry in entries {
            guard let target = entry.model, target !== source, let tb = target.bundle else { continue }
            if !isFitMode, let (sw, sh) = sourceSize {
                let tw = tb.width
                let th = tb.height
                if abs(sw - tw) > max(4, sw / 20) || abs(sh - th) > max(4, sh / 20) {
                    continue
                }
            }
            let targetDeviceScale = logicalScale * max(target.backingScale, 0.5)
            target.applySyncedViewport(center: center, scale: targetDeviceScale, isFitMode: isFitMode)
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

    func broadcastMIP(from source: AppModel, isMIP: Bool, projectionKind: ZProjectionKind) {
        guard syncEnabled, !isBroadcasting else { return }
        isBroadcasting = true
        defer { isBroadcasting = false }
        prune()
        for entry in entries {
            guard let target = entry.model, target !== source else { continue }
            target.applySyncedMIP(isMIP: isMIP, projectionKind: projectionKind)
        }
    }

    func broadcastCursor(from source: AppModel, imageCoord: PixelCoord?) {
        guard syncEnabled, !isBroadcasting else { return }
        isBroadcasting = true
        defer { isBroadcasting = false }
        prune()
        if imageCoord == nil {
            for entry in entries {
                guard let target = entry.model, target !== source else { continue }
                if target.remoteSyncedCursor != nil {
                    target.remoteSyncedCursor = nil
                    target.requestRedraw()
                }
            }
            return
        }
        let sourceSize = source.bundle.map { ($0.width, $0.height) }
        for entry in entries {
            guard let target = entry.model, target !== source, let tb = target.bundle else { continue }
            if let (sw, sh) = sourceSize {
                let tw = tb.width
                let th = tb.height
                if abs(sw - tw) > max(4, sw / 20) || abs(sh - th) > max(4, sh / 20) {
                    if target.remoteSyncedCursor != nil {
                        target.remoteSyncedCursor = nil
                        target.requestRedraw()
                    }
                    continue
                }
            }
            if target.remoteSyncedCursor != imageCoord {
                target.remoteSyncedCursor = imageCoord
                target.requestRedraw()
            }
        }
    }

    func broadcastRecentItemsReload(from source: AppModel? = nil) {
        prune()
        for entry in entries {
            guard let target = entry.model, target !== source else { continue }
            target.reloadRecentItemsFromStore()
        }
    }

    private func prune() {
        entries.removeAll { $0.model == nil }
    }
}
