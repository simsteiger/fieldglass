import AppKit
import SwiftUI
import FieldglassCore

// MARK: - Native Resizable Workbench Subwindows (Replaces Modal Sheets · Full ⌘Q / ⌘W / Multi-Monitor Support)

/// Creates an AppKit-disciplined `NSHostingView` whose size tracks its `NSWindow` 1:1
/// without pushing SwiftUI intrinsic-size constraints back onto `NSWindow` (which otherwise
/// causes windows to jump on state changes or clip/shift symmetrically when dragged narrow).
@MainActor
func makeResizableHostingView<V: View>(_ rootView: V) -> NSHostingView<V> {
    let host = NSHostingView(rootView: rootView)
    host.sizingOptions = []
    host.translatesAutoresizingMaskIntoConstraints = true
    host.autoresizingMask = [.width, .height]
    return host
}

enum WorkbenchWindowKind: String, CaseIterable, Hashable {
    case runner
    case stitchInspector
    case imsTileGrid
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
        case .processInspector: return "DIPS Process Correction Investigator"
        case .zOrtho: return "3D Orthogonal Z-View"
        case .exportStudio: return "Export & Crop Studio"
        case .spatialCompanion: return "Spatial Companion Workbench"
        case .roiManager: return "ROI Manager & Multi-Channel Measure"
        case .maskManager: return "Masks & Cellpose Manager"
        case .spotManager: return "Spots"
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
        case .processInspector: return NSSize(width: 1180, height: 780)
        case .zOrtho: return NSSize(width: 1180, height: 800)
        case .exportStudio: return NSSize(width: 1140, height: 780)
        case .spatialCompanion: return NSSize(width: 1180, height: 800)
        case .roiManager: return NSSize(width: 1120, height: 680)
        case .maskManager: return NSSize(width: 1100, height: 680)
        case .spotManager: return NSSize(width: 1160, height: 720)
        case .analysisStudio: return NSSize(width: 980, height: 720)
        case .shortcuts: return NSSize(width: 800, height: 620)
        case .preferences: return NSSize(width: 740, height: 560)
        }
    }

    var minSize: NSSize {
        switch self {
        case .runner: return NSSize(width: 760, height: 580)
        case .stitchInspector: return NSSize(width: 940, height: 620)
        case .imsTileGrid: return NSSize(width: 860, height: 600)
        case .processInspector: return NSSize(width: 940, height: 620)
        case .zOrtho: return NSSize(width: 920, height: 620)
        case .exportStudio: return NSSize(width: 940, height: 640)
        case .spatialCompanion: return NSSize(width: 880, height: 600)
        case .roiManager: return NSSize(width: 880, height: 540)
        case .maskManager: return NSSize(width: 860, height: 520)
        case .spotManager: return NSSize(width: 860, height: 560)
        case .analysisStudio: return NSSize(width: 860, height: 580)
        case .shortcuts: return NSSize(width: 720, height: 500)
        case .preferences: return NSSize(width: 700, height: 500)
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
    private let isSecondaryWindow: Bool
    private var windows: [WorkbenchWindowKind: NSWindow] = [:]
    private var windowKinds: [ObjectIdentifier: WorkbenchWindowKind] = [:]
    private var activeRequests: [WorkbenchWindowKind: ActiveWorkbenchSheet] = [:]
    private var lastIMSTileGridURLs: [URL] = []

    init(model: AppModel, isSecondaryWindow: Bool = false) {
        self.model = model
        self.isSecondaryWindow = isSecondaryWindow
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
            // Preserve SwiftUI hosting views for reactive windows so Export Studio settings, 3D Z-View
            // presets, Spatial Workbench state, Spots tab/loupe state, and Preferences tabs are NEVER wiped on re-open.
            let preserveHostingView = (kind == .exportStudio || kind == .zOrtho || kind == .spatialCompanion || kind == .preferences || kind == .analysisStudio || kind == .spotManager)
            let imsChanged = (kind == .imsTileGrid && model.imsTileGridURLs != lastIMSTileGridURLs)
            let needsFreshContent = !preserveHostingView && (activeRequests[kind] != sheet || imsChanged)
            activeRequests[kind] = sheet
            existing.title = windowTitle(for: sheet, model: model)
            if needsFreshContent {
                if kind == .imsTileGrid { lastIMSTileGridURLs = model.imsTileGridURLs }
                existing.contentView = makeResizableHostingView(makeRootView(for: sheet, model: model))
            }
            if existing.isMiniaturized { existing.deminiaturize(nil) }
            ensureOnScreen(existing, minSize: existing.minSize, defaultSize: kind.defaultSize)
            NSApp.activate()
            existing.makeKeyAndOrderFront(nil)
            if kind != .preferences && kind != .runner && existing.firstResponder is NSTextView {
                existing.makeFirstResponder(nil)
            }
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
        win.title = windowTitle(for: sheet, model: model)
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
        win.hidesOnDeactivate = false
        win.delegate = self
        if kind == .imsTileGrid { lastIMSTileGridURLs = model.imsTileGridURLs }
        win.contentView = makeResizableHostingView(makeRootView(for: sheet, model: model))

        let restored = isSecondaryWindow ? false : win.setFrameUsingName(kind.autosaveName)
        if !restored {
            positionWindow(win, relativeTo: model.window, on: screen, cascadeIndex: windows.count)
        }
        if !isSecondaryWindow {
            _ = win.setFrameAutosaveName(kind.autosaveName)
        }
        if isSecondaryWindow {
            cascadeIfOverlappingExistingWindow(win, on: screen)
        }
        ensureOnScreen(win, minSize: win.minSize, defaultSize: desired)

        windows[kind] = win
        windowKinds[ObjectIdentifier(win)] = kind
        activeRequests[kind] = sheet
        model.openWorkbenchWindows.insert(kind)

        NSApp.activate()
        win.makeKeyAndOrderFront(nil)
        if kind != .preferences && kind != .runner {
            if win.firstResponder is NSTextView {
                win.makeFirstResponder(nil)
            }
            DispatchQueue.main.async { [weak win] in
                if win?.firstResponder is NSTextView {
                    win?.makeFirstResponder(nil)
                }
            }
        }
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
        win.hidesOnDeactivate = false
        if floating { win.orderFront(nil) }
    }

    func refreshDataBoundTitles(model: AppModel) {
        for (kind, win) in windows where kind.isDataBound {
            if let req = activeRequests[kind] {
                win.title = windowTitle(for: req, model: model)
            } else {
                let ds = model.bundle?.title
                win.title = (ds?.isEmpty == false) ? "\(kind.title) — \(ds!)" : kind.title
            }
        }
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

    private func windowTitle(for sheet: ActiveWorkbenchSheet, model: AppModel) -> String {
        let dataset = model.bundle?.title.trimmingCharacters(in: .whitespacesAndNewlines)
        switch sheet {
        case .zOrtho(.cell(_, _, let title)):
            if let dataset, !dataset.isEmpty, dataset != title {
                return "3D Orthogonal Z-View — \(title) (\(dataset))"
            }
            return "3D Orthogonal Z-View — \(title)"
        case .zOrtho(.line):
            if let dataset, !dataset.isEmpty {
                return "3D Oblique Line-Z Cross-Section — \(dataset)"
            }
            return "3D Oblique Line-Z Cross-Section"
        default:
            let base = sheet.windowKind.title
            if sheet.windowKind.isDataBound, let dataset, !dataset.isEmpty {
                return "\(base) — \(dataset)"
            }
            return base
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
        case .spotManager:
            SpotManagerView(model: model)
        case .processInspector:
            ProcessInspectorView(model: model)
        case .zOrtho(let req):
            ZOrthoViewerView(model: model, request: req)
        case .exportStudio(let scope):
            ExportStudioView(model: model, initialScope: scope, initialMode: model.pendingExportInitialMode ?? .imageFigure)
        case .spatialCompanion:
            SpatialWorkbenchView(model: model)
        case .roiManager:
            ROIManagerView(model: model)
        case .maskManager:
            MaskManagerView(model: model)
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

    private func cascadeIfOverlappingExistingWindow(_ win: NSWindow, on screen: NSRect?) {
        var frame = win.frame
        let others = NSApp.windows.filter { $0 !== win && $0.isVisible }
        var attempts = 0
        while attempts < 8,
              others.contains(where: { hypot($0.frame.minX - frame.minX, $0.frame.maxY - frame.maxY) < 16 }) {
            frame.origin.x += 26
            frame.origin.y -= 26
            if let screen {
                if frame.maxX > screen.maxX - 12 { frame.origin.x = screen.minX + 24 }
                if frame.minY < screen.minY + 12 { frame.origin.y = max(screen.minY + 12, screen.maxY - frame.height - 24) }
            }
            attempts += 1
        }
        if attempts > 0 {
            win.setFrame(frame, display: false)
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
        case .spotManager: return .spotManager
        case .processInspector: return .processInspector
        case .zOrtho: return .zOrtho
        case .exportStudio: return .exportStudio
        case .spatialCompanion: return .spatialCompanion
        case .roiManager: return .roiManager
        case .maskManager: return .maskManager
        case .analysisStudio: return .analysisStudio
        case .shortcuts: return .shortcuts
        case .preferences: return .preferences
        }
    }
}
