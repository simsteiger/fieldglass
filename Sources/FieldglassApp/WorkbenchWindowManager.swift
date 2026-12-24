import AppKit
import SwiftUI
import FieldglassCore

// MARK: - Native Resizable Workbench Subwindows (Replaces Modal Sheets · Full ⌘Q / ⌘W / Multi-Monitor Support)

enum WorkbenchWindowKind: String, CaseIterable, Hashable {
    case runner
    case stitchInspector
    case imsTileGrid
    case spotiflowInvestigator
    case processInspector
    case zOrtho
    case exportStudio
    case spatialCompanion
    case roiManager
    case maskManager
    case spotManager
    case analysisStudio
    case shortcuts
    case preferences

    var title: String {
        switch self {
        case .runner: return "DIPS & AI Pipeline Runner"
        case .stitchInspector: return "Stitch Graph & Pre-Stitch Inspector"
        case .imsTileGrid: return "Raw Imaris (.ims) Pre-Stitch Tile Grid"
        case .spotiflowInvestigator: return "Spotiflow & RS-FISH Spot Investigator"
        case .processInspector: return "DIPS Process Correction Investigator"
        case .zOrtho: return "3D Orthogonal Z-View"
        case .exportStudio: return "Export & Crop Studio"
        case .spatialCompanion: return "Spatial Companion Workbench"
        case .roiManager: return "ROI Manager & Multi-Channel Measure"
        case .maskManager: return "Masks & Cellpose Manager"
        case .spotManager: return "Spots & RS-FISH Manager"
        case .analysisStudio: return "Analysis Studio — Threshold & Colocalization"
        case .shortcuts: return "Keyboard Shortcuts & Gestures"
        case .preferences: return "Fieldglass Settings"
        }
    }

    var defaultSize: NSSize {
        switch self {
        case .runner: return NSSize(width: 820, height: 700)
        case .stitchInspector: return NSSize(width: 1180, height: 780)
        case .imsTileGrid: return NSSize(width: 1120, height: 760)
        case .spotiflowInvestigator: return NSSize(width: 1260, height: 820)
        case .processInspector: return NSSize(width: 1180, height: 780)
        case .zOrtho: return NSSize(width: 1180, height: 800)
        case .exportStudio: return NSSize(width: 1140, height: 780)
        case .spatialCompanion: return NSSize(width: 1180, height: 800)
        case .roiManager: return NSSize(width: 1140, height: 690)
        case .maskManager: return NSSize(width: 1120, height: 690)
        case .spotManager: return NSSize(width: 980, height: 620)
        case .analysisStudio: return NSSize(width: 980, height: 720)
        case .shortcuts: return NSSize(width: 780, height: 620)
        case .preferences: return NSSize(width: 720, height: 540)
        }
    }

    var minSize: NSSize {
        switch self {
        case .runner: return NSSize(width: 680, height: 540)
        case .stitchInspector: return NSSize(width: 940, height: 640)
        case .imsTileGrid: return NSSize(width: 860, height: 620)
        case .spotiflowInvestigator: return NSSize(width: 980, height: 660)
        case .processInspector: return NSSize(width: 940, height: 640)
        case .zOrtho: return NSSize(width: 920, height: 640)
        case .exportStudio: return NSSize(width: 920, height: 640)
        case .spatialCompanion: return NSSize(width: 900, height: 620)
        case .roiManager: return NSSize(width: 900, height: 540)
        case .maskManager: return NSSize(width: 880, height: 540)
        case .spotManager: return NSSize(width: 780, height: 480)
        case .analysisStudio: return NSSize(width: 800, height: 580)
        case .shortcuts: return NSSize(width: 620, height: 480)
        case .preferences: return NSSize(width: 620, height: 460)
        }
    }

    var autosaveName: String { "FieldglassSubwindow_\(rawValue)" }

    /// Dataset-bound windows are automatically closed when the main image is closed or replaced.
    var isDataBound: Bool { self != .runner && self != .shortcuts && self != .preferences }
}

/// Manages real, native, resizable macOS auxiliary `NSWindow`s for all Fieldglass workbench tools.
/// Unlike modal `.sheet(...)` panels, real subwindows:
/// - Never block `⌘Q` (Quit Fieldglass) or AppKit window closing.
/// - Can be freely resized, dragged onto a second monitor, and viewed side-by-side with the main canvas.
/// - Allow opening multiple tools simultaneously (e.g., Spotiflow Investigator + 3D Z-View).
/// - Release their SwiftUI hosting hierarchy & GPU/CPU previews immediately on close (`⌘W` / `Esc` / `Done`).
@MainActor
final class WorkbenchWindowManager: NSObject, NSWindowDelegate {
    private weak var model: AppModel?
    private var windows: [WorkbenchWindowKind: NSWindow] = [:]
    private var windowKinds: [ObjectIdentifier: WorkbenchWindowKind] = [:]
    private var activeRequests: [WorkbenchWindowKind: ActiveWorkbenchSheet] = [:]

    init(model: AppModel) {
        self.model = model
        super.init()
    }

    var openKinds: Set<WorkbenchWindowKind> {
        Set(windows.keys)
    }

    func window(for kind: WorkbenchWindowKind) -> NSWindow? {
        windows[kind]
    }

    func kind(for window: NSWindow?) -> WorkbenchWindowKind? {
        guard let window else { return nil }
        return windowKinds[ObjectIdentifier(window)]
    }

    func isWorkbenchWindow(_ window: NSWindow?) -> Bool {
        kind(for: window) != nil
    }

    func open(_ sheet: ActiveWorkbenchSheet, model: AppModel) {
        self.model = model
        let kind = sheet.windowKind

        if let existing = windows[kind] {
            let needsFreshContent = activeRequests[kind] != sheet || kind == .zOrtho || kind == .exportStudio || kind == .imsTileGrid
            if needsFreshContent {
                activeRequests[kind] = sheet
                existing.title = windowTitle(for: sheet)
                existing.contentView = NSHostingView(rootView: makeRootView(for: sheet, model: model))
            }
            if existing.isMiniaturized { existing.deminiaturize(nil) }
            ensureOnScreen(existing, minSize: kind.minSize, defaultSize: kind.defaultSize)
            NSApp.activate()
            existing.makeKeyAndOrderFront(nil)
            model.openWorkbenchWindows.insert(kind)
            return
        }

        let screen = (model.window?.screen ?? NSScreen.main)?.visibleFrame
        let desired = clampedSize(kind.defaultSize, minSize: kind.minSize, within: screen)
        let win = NSWindow(
            contentRect: NSRect(origin: .zero, size: desired),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.title = windowTitle(for: sheet)
        win.appearance = NSAppearance(named: .darkAqua)
        win.backgroundColor = NSColor(srgbRed: 0x0B / 255, green: 0x0E / 255, blue: 0x13 / 255, alpha: 1)
        win.minSize = NSSize(
            width: min(kind.minSize.width, screen?.width ?? kind.minSize.width),
            height: min(kind.minSize.height, screen?.height ?? kind.minSize.height)
        )
        win.isReleasedWhenClosed = false
        win.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        let isFloating = model.floatingSubwindows.contains(kind)
        win.level = isFloating ? .floating : .normal
        win.hidesOnDeactivate = isFloating
        win.delegate = self
        win.contentView = NSHostingView(rootView: makeRootView(for: sheet, model: model))

        let restored = win.setFrameAutosaveName(kind.autosaveName)
        if !restored {
            positionWindow(win, relativeTo: model.window, on: screen, cascadeIndex: windows.count)
        }
        ensureOnScreen(win, minSize: win.minSize, defaultSize: desired)

        windows[kind] = win
        windowKinds[ObjectIdentifier(win)] = kind
        activeRequests[kind] = sheet
        model.openWorkbenchWindows.insert(kind)

        NSApp.activate()
        win.makeKeyAndOrderFront(nil)
    }

    func close(_ kind: WorkbenchWindowKind) {
        guard let win = windows[kind] else {
            model?.openWorkbenchWindows.remove(kind)
            return
        }
        // Detach delegate first, hide immediately, then close & release hosting view cleanly
        // so closing a floating utility window (ROI Manager / Mask Manager) NEVER stalls or leaves ghosts!
        win.delegate = nil
        win.orderOut(nil)
        win.close()
        cleanup(kind: kind, window: win)
    }

    func setFloating(_ kind: WorkbenchWindowKind, floating: Bool) {
        guard let win = windows[kind] else { return }
        win.level = floating ? .floating : .normal
        win.hidesOnDeactivate = floating
        if floating { win.orderFront(nil) }
    }

    func closeKeyWorkbenchWindow() -> Bool {
        guard let key = NSApp.keyWindow, let kind = kind(for: key) else { return false }
        close(kind)
        return true
    }

    func closeDataBoundWindows(keepRunningRunner: Bool = true) {
        for kind in Array(windows.keys) {
            if kind.isDataBound {
                close(kind)
            } else if kind == .runner && (!keepRunningRunner || model?.runner.isRunning != true) {
                close(kind)
            }
        }
    }

    func closeAll() {
        for kind in Array(windows.keys) {
            close(kind)
        }
    }

    // MARK: - NSWindowDelegate

    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow,
              let kind = windowKinds[ObjectIdentifier(closing)] else { return }
        cleanup(kind: kind, window: closing)
    }

    private func cleanup(kind: WorkbenchWindowKind, window: NSWindow) {
        windows.removeValue(forKey: kind)
        windowKinds.removeValue(forKey: ObjectIdentifier(window))
        activeRequests.removeValue(forKey: kind)
        // Drop the SwiftUI hosting view immediately so cached CGImages, 3D voxels & loupes free right away.
        window.contentView = nil
        model?.openWorkbenchWindows.remove(kind)
    }

    // MARK: - View Factory & Smart Placement

    private func windowTitle(for sheet: ActiveWorkbenchSheet) -> String {
        switch sheet {
        case .zOrtho(.cell(_, _, let title)): return "3D Orthogonal Z-View — \(title)"
        case .zOrtho(.line): return "3D Oblique Line-Z Cross-Section"
        default: return sheet.windowKind.title
        }
    }

    @ViewBuilder
    private func makeRootView(for sheet: ActiveWorkbenchSheet, model: AppModel) -> some View {
        switch sheet {
        case .runner:
            DIPSRunnerSheet(model: model)
        case .stitchInspector:
            StitchInspectorView(model: model)
        case .imsTileGrid:
            IMSTileGridView(model: model, urls: model.imsTileGridURLs)
        case .spotiflowInvestigator:
            SpotiflowInvestigatorView(model: model)
        case .processInspector:
            ProcessInspectorView(model: model)
        case .zOrtho(let req):
            ZOrthoViewerView(model: model, request: req)
        case .exportStudio(let scope):
            ExportStudioView(model: model, initialScope: scope)
        case .spatialCompanion:
            SpatialWorkbenchView(model: model)
        case .roiManager:
            ROIManagerView(model: model)
        case .maskManager:
            MaskManagerView(model: model)
        case .spotManager:
            SpotManagerView(model: model)
        case .analysisStudio:
            AnalysisToolsView(model: model)
        case .shortcuts:
            ShortcutsOverlayView(model: model)
        case .preferences:
            PreferencesView(model: model)
        }
    }

    private func clampedSize(_ desired: NSSize, minSize: NSSize, within screen: NSRect?) -> NSSize {
        guard let screen else { return desired }
        let maxW = max(minSize.width, screen.width - 36)
        let maxH = max(minSize.height, screen.height - 36)
        return NSSize(
            width: min(desired.width, maxW),
            height: min(desired.height, maxH)
        )
    }

    private func positionWindow(_ win: NSWindow, relativeTo parent: NSWindow?, on screen: NSRect?, cascadeIndex: Int) {
        let size = win.frame.size
        let offset = CGFloat(cascadeIndex % 5) * 26.0
        if let screen {
            let baseX = parent.map { $0.frame.midX - size.width * 0.5 + 28 + offset } ?? (screen.midX - size.width * 0.5 + offset)
            let baseY = parent.map { $0.frame.midY - size.height * 0.5 - 18 - offset } ?? (screen.midY - size.height * 0.5 - offset)
            let clampedX = min(max(screen.minX + 12, baseX), max(screen.minX + 12, screen.maxX - size.width - 12))
            let clampedY = min(max(screen.minY + 12, baseY), max(screen.minY + 12, screen.maxY - size.height - 12))
            win.setFrame(NSRect(x: clampedX, y: clampedY, width: size.width, height: size.height), display: false)
        } else {
            win.center()
        }
    }

    private func ensureOnScreen(_ win: NSWindow, minSize: NSSize, defaultSize: NSSize) {
        guard let screen = (win.screen ?? NSScreen.main)?.visibleFrame else { return }
        var f = win.frame
        var changed = false
        if f.width < minSize.width || f.height < minSize.height {
            f.size = clampedSize(defaultSize, minSize: minSize, within: screen)
            changed = true
        }
        if f.width > screen.width {
            f.size.width = screen.width - 24
            changed = true
        }
        if f.height > screen.height {
            f.size.height = screen.height - 24
            changed = true
        }
        if !screen.intersects(f) {
            f.origin.x = screen.midX - f.width * 0.5
            f.origin.y = screen.midY - f.height * 0.5
            changed = true
        } else {
            let clampedX = min(max(screen.minX, f.origin.x), max(screen.minX, screen.maxX - f.width))
            let clampedY = min(max(screen.minY, f.origin.y), max(screen.minY, screen.maxY - f.height))
            if abs(clampedX - f.origin.x) > 1 || abs(clampedY - f.origin.y) > 1 {
                f.origin = CGPoint(x: clampedX, y: clampedY)
                changed = true
            }
        }
        if changed {
            win.setFrame(f, display: true)
        }
    }
}

extension ActiveWorkbenchSheet {
    var windowKind: WorkbenchWindowKind {
        switch self {
        case .runner: return .runner
        case .stitchInspector: return .stitchInspector
        case .imsTileGrid: return .imsTileGrid
        case .spotiflowInvestigator: return .spotiflowInvestigator
        case .processInspector: return .processInspector
        case .zOrtho: return .zOrtho
        case .exportStudio: return .exportStudio
        case .spatialCompanion: return .spatialCompanion
        case .roiManager: return .roiManager
        case .maskManager: return .maskManager
        case .spotManager: return .spotManager
        case .analysisStudio: return .analysisStudio
        case .shortcuts: return .shortcuts
        case .preferences: return .preferences
        }
    }
}
