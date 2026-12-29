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

// MARK: - Shared Multi-Display Window Placement & Collision Avoidance

/// Shared placement helper for darkroom windows, cropouts, floating workbenches, and QuickView.
@MainActor
enum WindowPlacement {
    /// Returns the display containing `point` (or `NSScreen.main` / first screen fallback).
    static func screen(containing point: NSPoint) -> NSScreen? {
        NSScreen.screens.first(where: { $0.frame.contains(point) }) ?? NSScreen.main ?? NSScreen.screens.first
    }

    /// Picks the screen with the largest intersection area with `frame`, else `NSScreen.main`.
    static func bestScreen(for frame: NSRect) -> NSScreen? {
        var best: NSScreen?
        var bestArea: CGFloat = 0
        for s in NSScreen.screens {
            let inter = s.visibleFrame.intersection(frame)
            if !inter.isNull {
                let area = inter.width * inter.height
                if area > bestArea {
                    bestArea = area
                    best = s
                }
            }
        }
        return best ?? NSScreen.main ?? NSScreen.screens.first
    }

    /// Clamps `frame` cleanly inside `preferredScreen` (or the best overlapping display) so windows
    /// never reopen stranded off-screen after monitor disconnects or display arrangement changes.
    static func ensureOnScreen(_ frame: NSRect, preferredScreen: NSScreen? = nil) -> NSRect {
        guard let screen = preferredScreen ?? bestScreen(for: frame) else { return frame }
        let vis = screen.visibleFrame
        guard vis.width > 0, vis.height > 0 else { return frame }

        var f = frame
        if f.width > vis.width { f.size.width = vis.width }
        if f.height > vis.height { f.size.height = vis.height }

        if !vis.intersects(f) {
            f.origin.x = vis.midX - f.width * 0.5
            f.origin.y = vis.midY - f.height * 0.5
        }
        let maxX = max(vis.minX, vis.maxX - f.width)
        let maxY = max(vis.minY, vis.maxY - f.height)
        f.origin.x = min(max(vis.minX, f.origin.x), maxX)
        f.origin.y = min(max(vis.minY, f.origin.y), maxY)
        return f
    }

    /// Real visible titled Fieldglass windows (strictly excludes status bar windows, popovers, and tooltips).
    static func visibleTitledWindows(excluding excluded: NSWindow? = nil) -> [NSWindow] {
        NSApp.windows.filter { w in
            guard w !== excluded, w.isVisible, !w.isMiniaturized else { return false }
            guard w.styleMask.contains(.titled) else { return false }
            let className = NSStringFromClass(type(of: w))
            if className.contains("StatusBar") || className.contains("Popover") || className.contains("Tooltip") {
                return false
            }
            if w.level.rawValue >= NSWindow.Level.statusBar.rawValue { return false }
            return true
        }
    }

    /// Smart flanking placement:
    /// 1. Dock right of `parent` if free space fits `min(size.width, minSize.width)`.
    /// 2. Else dock left of `parent` if free space fits.
    /// 3. Else anchor cleanly to the trailing/right edge so the left/center microscopy canvas stays unobstructed.
    static func flankFrame(
        size: NSSize,
        minSize: NSSize,
        relativeTo parent: NSWindow?,
        screen: NSScreen? = nil,
        gap: CGFloat = 12,
        edgeMargin: CGFloat = 14
    ) -> NSRect {
        let targetScreen = screen ?? parent?.screen ?? NSScreen.main ?? NSScreen.screens.first
        guard let vis = targetScreen?.visibleFrame, vis.width > 0, vis.height > 0 else {
            return NSRect(origin: .zero, size: size)
        }

        let maxW = max(min(minSize.width, vis.width), vis.width - edgeMargin * 2)
        let maxH = max(min(minSize.height, vis.height), vis.height - edgeMargin * 2)
        var w = min(size.width, maxW)
        let h = min(size.height, maxH)
        let minRequiredW = min(w, minSize.width)

        var origin: CGPoint
        if let parent, parent.isVisible {
            let pFrame = parent.frame
            let rightSpace = vis.maxX - pFrame.maxX - gap
            let leftSpace = pFrame.minX - vis.minX - gap

            if rightSpace >= minRequiredW {
                w = min(w, rightSpace)
                origin = CGPoint(x: pFrame.maxX + gap, y: pFrame.maxY - h)
            } else if leftSpace >= minRequiredW {
                w = min(w, leftSpace)
                origin = CGPoint(x: pFrame.minX - gap - w, y: pFrame.maxY - h)
            } else {
                // Parent fills laptop screen: anchor cleanly to the trailing/right edge
                // so the left/center Metal microscopy canvas remains unobstructed.
                let anchoredX = vis.maxX - w - edgeMargin
                let preferredY = min(vis.maxY - h - edgeMargin, pFrame.maxY - h - 24)
                origin = CGPoint(x: anchoredX, y: preferredY)
            }
        } else {
            origin = CGPoint(x: vis.maxX - w - edgeMargin, y: vis.midY - h * 0.5)
        }

        return ensureOnScreen(NSRect(origin: origin, size: NSSize(width: w, height: h)), preferredScreen: targetScreen)
    }

    /// Cascades `initialFrame` cleanly by `(24, -24)` (or `(-24, -24)` if already against the trailing edge)
    /// whenever its top-left corner lands within 20 pt of any visible window in `others`.
    static func cascadeAvoidingCollision(
        _ initialFrame: NSRect,
        against others: [NSWindow],
        on screen: NSScreen?
    ) -> NSRect {
        guard !others.isEmpty else { return initialFrame }
        let vis = (screen ?? bestScreen(for: initialFrame))?.visibleFrame
        var frame = initialFrame
        var attempts = 0
        while attempts < 10,
              others.contains(where: { hypot($0.frame.minX - frame.minX, $0.frame.maxY - frame.maxY) < 20.0 }) {
            let stepX: CGFloat = {
                guard let vis else { return 24.0 }
                return (frame.maxX + 24.0 <= vis.maxX - 10.0) ? 24.0 : -24.0
            }()
            frame.origin.x += stepX
            frame.origin.y -= 24.0
            if let vis {
                if frame.minX < vis.minX + 12.0 {
                    frame.origin.x = max(vis.minX + 12.0, vis.maxX - frame.width - 14.0)
                }
                if frame.minY < vis.minY + 12.0 {
                    frame.origin.y = max(vis.minY + 12.0, vis.maxY - frame.height - 20.0)
                }
            }
            attempts += 1
        }
        return ensureOnScreen(frame, preferredScreen: screen)
    }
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
    case folderLightbox
    case kymograph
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
        case .folderLightbox: return "Folder Lightbox"
        case .kymograph: return "Line × T Kymograph"
        case .shortcuts: return "Keyboard Shortcuts & Gestures"
        case .preferences: return "Fieldglass Settings"
        }
    }

    /// Clean short name used in uniform trailing controls and tooltips.
    var shortTitle: String {
        switch self {
        case .runner: return "Runner"
        case .stitchInspector: return "Stitch"
        case .imsTileGrid: return "Tile Grid"
        case .processInspector: return "Process QC"
        case .zOrtho: return "Z-Ortho"
        case .exportStudio: return "Export"
        case .spatialCompanion: return "Spatial"
        case .roiManager: return "ROIs"
        case .maskManager: return "Masks"
        case .spotManager: return "Spots"
        case .analysisStudio: return "Analysis"
        case .folderLightbox: return "Lightbox"
        case .kymograph: return "Kymograph"
        case .shortcuts: return "Shortcuts"
        case .preferences: return "Settings"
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
        case .roiManager: return NSSize(width: 1040, height: 660)
        case .maskManager: return NSSize(width: 1020, height: 660)
        case .spotManager: return NSSize(width: 1080, height: 700)
        case .analysisStudio: return NSSize(width: 960, height: 700)
        case .folderLightbox: return NSSize(width: 1120, height: 740)
        case .kymograph: return NSSize(width: 960, height: 640)
        case .shortcuts: return NSSize(width: 800, height: 620)
        case .preferences: return NSSize(width: 740, height: 760)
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
        case .roiManager: return NSSize(width: 740, height: 480)
        case .maskManager: return NSSize(width: 740, height: 480)
        case .spotManager: return NSSize(width: 760, height: 500)
        case .analysisStudio: return NSSize(width: 760, height: 520)
        case .folderLightbox: return NSSize(width: 820, height: 520)
        case .kymograph: return NSSize(width: 720, height: 480)
        case .shortcuts: return NSSize(width: 720, height: 500)
        case .preferences: return NSSize(width: 700, height: 520)
        }
    }

    var autosaveName: String { "FieldglassSubwindow_\(rawValue)" }

    /// Dataset-bound windows are automatically closed when the main image is closed or replaced.
    var isDataBound: Bool { self != .runner && self != .shortcuts && self != .preferences }

    /// Reactive manager windows stay open and follow folder/queue stepping cleanly; one-shot dataset views close.
    var survivesFolderStep: Bool {
        switch self {
        case .roiManager, .maskManager, .spotManager, .analysisStudio, .exportStudio, .folderLightbox, .runner, .shortcuts, .preferences:
            return true
        case .zOrtho, .stitchInspector, .processInspector, .imsTileGrid, .spatialCompanion, .kymograph:
            return false
        }
    }
}

private enum WorkbenchWindowRequest: Equatable {
    case sheet(ActiveWorkbenchSheet)
    case folderLightbox
    case kymograph

    var windowKind: WorkbenchWindowKind {
        switch self {
        case .sheet(let s): return s.windowKind
        case .folderLightbox: return .folderLightbox
        case .kymograph: return .kymograph
        }
    }
}

private final class WeakWindowBox {
    weak var window: NSWindow?
    init(_ window: NSWindow?) { self.window = window }
}

/// Manages real, native, resizable macOS auxiliary `NSWindow`s for all Fieldglass workbench tools.
/// Unlike modal `.sheet(...)` panels, real subwindows:
/// - Never block `⌘Q` (Quit Fieldglass) or AppKit window closing.
/// - Can be freely resized, dragged onto a second monitor, and viewed side-by-side with the main canvas.
/// - Allow opening multiple tools simultaneously (e.g., Spotiflow Investigator + 3D Z-View).
/// - Release their SwiftUI hosting hierarchy & GPU/CPU previews immediately on close (`⌘W` / `Esc` / `Done`).
@MainActor
final class WorkbenchWindowManager: NSObject, NSWindowDelegate {
    private static let darkroomTitlebarBackground = NSColor(
        srgbRed: 0x17 / 255.0,
        green: 0x17 / 255.0,
        blue: 0x18 / 255.0,
        alpha: 1.0
    )

    private weak var model: AppModel?
    private let isSecondaryWindow: Bool
    private var windows: [WorkbenchWindowKind: NSWindow] = [:]
    private var windowKinds: [ObjectIdentifier: WorkbenchWindowKind] = [:]
    private var activeRequests: [WorkbenchWindowKind: WorkbenchWindowRequest] = [:]
    private var anchorWindows: [WorkbenchWindowKind: WeakWindowBox] = [:]
    private var sessionFrames: [WorkbenchWindowKind: NSRect] = [:]
    private(set) var placementSequence: Int = 0
    private var lastIMSTileGridURLs: [URL] = []

    init(model: AppModel, isSecondaryWindow: Bool = false) {
        self.model = model
        self.isSecondaryWindow = isSecondaryWindow
        super.init()
        bindModelHooks(model)
    }

    func bindModelHooks(_ model: AppModel) {
        model.onOpenFolderLightbox = { [weak self, weak model] in
            guard let self, let model else { return }
            self.open(.folderLightbox, model: model)
        }
        model.onOpenKymograph = { [weak self, weak model] in
            guard let self, let model else { return }
            self.open(.kymograph, model: model)
        }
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

    func clearSessionFrames() {
        sessionFrames.removeAll()
        placementSequence = 0
    }

    func bringToFront(_ kind: WorkbenchWindowKind) {
        guard let win = windows[kind] else { return }
        if win.isMiniaturized { win.deminiaturize(nil) }
        NSApp.activate()
        win.makeKeyAndOrderFront(nil)
    }

    func repositionOpenWindows() {
        clearSessionFrames()
        var placed: [NSWindow] = []
        for kind in WorkbenchWindowKind.allCases {
            guard let win = windows[kind] else { continue }
            let anchor = anchorWindows[kind]?.window ?? model?.window
            let targetScreen = anchor?.screen ?? win.screen ?? NSScreen.main ?? NSScreen.screens.first
            positionWindow(win, kind: kind, relativeTo: anchor, on: targetScreen)
            if !placed.isEmpty {
                let adjusted = WindowPlacement.cascadeAvoidingCollision(win.frame, against: placed, on: targetScreen)
                if adjusted != win.frame {
                    win.setFrame(adjusted, display: false)
                }
            }
            ensureOnScreen(win, minSize: win.minSize, defaultSize: screenAwareSize(for: kind, within: targetScreen?.visibleFrame))
            win.displayIfNeeded()
            sessionFrames[kind] = win.frame
            placed.append(win)
        }
    }

    func open(_ sheet: ActiveWorkbenchSheet, model: AppModel, anchorWindow: NSWindow? = nil) {
        openRequest(.sheet(sheet), model: model, anchorWindow: anchorWindow)
    }

    func open(_ kind: WorkbenchWindowKind, model: AppModel, anchorWindow: NSWindow? = nil) {
        switch kind {
        case .folderLightbox:
            openRequest(.folderLightbox, model: model, anchorWindow: anchorWindow)
        case .kymograph:
            openRequest(.kymograph, model: model, anchorWindow: anchorWindow)
        case .runner:
            openRequest(.sheet(.runner), model: model, anchorWindow: anchorWindow)
        case .stitchInspector:
            openRequest(.sheet(.stitchInspector), model: model, anchorWindow: anchorWindow)
        case .imsTileGrid:
            openRequest(.sheet(.imsTileGrid), model: model, anchorWindow: anchorWindow)
        case .processInspector:
            openRequest(.sheet(.processInspector), model: model, anchorWindow: anchorWindow)
        case .roiManager:
            openRequest(.sheet(.roiManager), model: model, anchorWindow: anchorWindow)
        case .maskManager:
            openRequest(.sheet(.maskManager), model: model, anchorWindow: anchorWindow)
        case .spotManager:
            openRequest(.sheet(.spotManager), model: model, anchorWindow: anchorWindow)
        case .analysisStudio:
            openRequest(.sheet(.analysisStudio), model: model, anchorWindow: anchorWindow)
        case .shortcuts:
            openRequest(.sheet(.shortcuts), model: model, anchorWindow: anchorWindow)
        case .preferences:
            openRequest(.sheet(.preferences), model: model, anchorWindow: anchorWindow)
        case .zOrtho, .exportStudio, .spatialCompanion:
            break
        }
    }

    private func syncAuxiliaryVisibilityFlags(for kind: WorkbenchWindowKind, isOpen: Bool, model: AppModel?) {
        switch kind {
        case .folderLightbox:
            if model?.showFolderLightbox != isOpen {
                model?.showFolderLightbox = isOpen
            }
        case .kymograph:
            if model?.showKymographSheet != isOpen {
                model?.showKymographSheet = isOpen
            }
        default:
            break
        }
    }

    private func openRequest(_ request: WorkbenchWindowRequest, model: AppModel, anchorWindow: NSWindow? = nil) {
        self.model = model
        bindModelHooks(model)
        let kind = request.windowKind
        if kind == .spotManager && model.bundle?.isLabelMask == true {
            if windows[.spotManager] != nil {
                close(.spotManager)
            } else {
                model.openWorkbenchWindows.remove(.spotManager)
            }
            model.flashStatus("Spots require a fluorescence image — standalone label masks contain integer cell IDs.")
            return
        }
        let effectiveAnchor = anchorWindow ?? model.window
        anchorWindows[kind] = WeakWindowBox(effectiveAnchor)

        if let existing = windows[kind] {
            // Preserve SwiftUI hosting views for reactive windows so Export Studio settings, 3D Z-View
            // presets, Spatial Workbench state, Spots tab/loupe state, Lightbox triage state, and Preferences tabs are NEVER wiped on re-open.
            let preserveHostingView = (
                kind == .exportStudio
                    || kind == .zOrtho
                    || kind == .spatialCompanion
                    || kind == .preferences
                    || kind == .analysisStudio
                    || kind == .spotManager
                    || kind == .folderLightbox
            )
            let imsChanged = (kind == .imsTileGrid && model.imsTileGridURLs != lastIMSTileGridURLs)
            let needsFreshContent = !preserveHostingView && (activeRequests[kind] != request || imsChanged)
            activeRequests[kind] = request
            existing.title = windowTitle(for: request, model: model)
            if needsFreshContent {
                if kind == .imsTileGrid { lastIMSTileGridURLs = model.imsTileGridURLs }
                existing.contentView = makeResizableHostingView(makeRootView(for: request, model: model))
            }
            if existing.isMiniaturized { existing.deminiaturize(nil) }
            ensureOnScreen(existing, minSize: existing.minSize, defaultSize: kind.defaultSize)
            NSApp.activate()
            existing.makeKeyAndOrderFront(nil)
            if kind != .preferences && kind != .runner && kind != .shortcuts && existing.firstResponder is NSTextView {
                existing.makeFirstResponder(nil)
            }
            model.openWorkbenchWindows.insert(kind)
            syncAuxiliaryVisibilityFlags(for: kind, isOpen: true, model: model)
            let ownerForFloat: AppModel = (kind == .preferences || kind == .shortcuts)
                ? (AppDelegate.activeWindowModel ?? model)
                : model
            AppDelegate.shared?.reconcileFloatingLevels(activeOwner: ownerForFloat)
            return
        }

        let targetScreen = effectiveAnchor?.screen ?? NSScreen.main ?? NSScreen.screens.first
        let vis = targetScreen?.visibleFrame
        let desired = screenAwareSize(for: kind, within: vis)
        let win = NSWindow(
            contentRect: NSRect(origin: .zero, size: desired),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.title = windowTitle(for: request, model: model)
        win.appearance = NSAppearance(named: .darkAqua)
        win.titlebarAppearsTransparent = true
        win.titlebarSeparatorStyle = .none
        win.backgroundColor = Self.darkroomTitlebarBackground
        win.minSize = NSSize(
            width: min(kind.minSize.width, vis?.width ?? kind.minSize.width),
            height: min(kind.minSize.height, vis?.height ?? kind.minSize.height)
        )
        win.isReleasedWhenClosed = false
        win.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        let isFloating = model.floatingSubwindows.contains(kind) && NSApp.isActive
        win.level = isFloating ? .floating : .normal
        win.hidesOnDeactivate = false
        win.delegate = self
        if kind == .imsTileGrid { lastIMSTileGridURLs = model.imsTileGridURLs }
        win.contentView = makeResizableHostingView(makeRootView(for: request, model: model))

        var restored = false
        if !isSecondaryWindow {
            restored = win.setFrameUsingName(kind.autosaveName)
        }
        if !restored, let remembered = sessionFrames[kind] {
            let clamped = WindowPlacement.ensureOnScreen(remembered, preferredScreen: targetScreen)
            win.setFrame(clamped, display: false)
            restored = true
        }
        if !restored {
            positionWindow(win, kind: kind, relativeTo: effectiveAnchor, on: targetScreen)
        }
        if !isSecondaryWindow {
            _ = win.setFrameAutosaveName(kind.autosaveName)
        }
        // Collision avoidance across ALL windows (primary + secondary) against visible workbench windows
        let collisionTargets = visibleWorkbenchCollisionWindows(excluding: win)
        if !collisionTargets.isEmpty {
            let adjusted = WindowPlacement.cascadeAvoidingCollision(win.frame, against: collisionTargets, on: targetScreen)
            if adjusted != win.frame {
                win.setFrame(adjusted, display: false)
            }
        }
        ensureOnScreen(win, minSize: win.minSize, defaultSize: desired)
        placementSequence &+= 1
        sessionFrames[kind] = win.frame

        windows[kind] = win
        windowKinds[ObjectIdentifier(win)] = kind
        activeRequests[kind] = request
        model.openWorkbenchWindows.insert(kind)
        syncAuxiliaryVisibilityFlags(for: kind, isOpen: true, model: model)

        NSApp.activate()
        win.makeKeyAndOrderFront(nil)
        if kind != .preferences && kind != .runner && kind != .shortcuts {
            if win.firstResponder is NSTextView {
                win.makeFirstResponder(nil)
            }
            DispatchQueue.main.async { [weak win] in
                if win?.firstResponder is NSTextView {
                    win?.makeFirstResponder(nil)
                }
            }
        }
        let ownerForFloat: AppModel = (kind == .preferences || kind == .shortcuts)
            ? (AppDelegate.activeWindowModel ?? model)
            : model
        AppDelegate.shared?.reconcileFloatingLevels(activeOwner: ownerForFloat)
    }

    func close(_ kind: WorkbenchWindowKind) {
        guard let win = windows[kind] else {
            model?.openWorkbenchWindows.remove(kind)
            syncAuxiliaryVisibilityFlags(for: kind, isOpen: false, model: model)
            return
        }
        sessionFrames[kind] = win.frame
        let wasKey = win.isKeyWindow
        let restoreWin = anchorWindows[kind]?.window ?? model?.window
        let restoreCanvas = (restoreWin === model?.window) ? model?.canvas : AppDelegate.shared?.canvas(for: restoreWin)

        // Detach delegate first, hide immediately, then close & release hosting view cleanly
        // so closing a floating utility window (ROI Manager / Mask Manager) NEVER stalls or leaves ghosts!
        win.delegate = nil
        win.orderOut(nil)
        win.close()
        cleanup(kind: kind, window: win)

        if wasKey, let restoreWin, restoreWin.isVisible, !restoreWin.isMiniaturized {
            restoreWin.makeKeyAndOrderFront(nil)
            if let restoreCanvas {
                restoreWin.makeFirstResponder(restoreCanvas)
            }
        }
    }

    func setFloating(_ kind: WorkbenchWindowKind, floating: Bool) {
        guard let win = windows[kind] else { return }
        let shouldFloatNow = floating && NSApp.isActive
        win.level = shouldFloatNow ? .floating : .normal
        win.hidesOnDeactivate = false
        if shouldFloatNow {
            if let parentWin = model?.window, parentWin.isVisible, !win.isKeyWindow {
                win.order(.above, relativeTo: parentWin.windowNumber)
            } else {
                win.orderFront(nil)
            }
        }
    }

    /// Promotes or demotes all open pinned workbench windows for app-scoped & active-darkroom floating.
    /// Keeps `hidesOnDeactivate = false` so second-monitor panels stay readable while typing in Notes/R.
    func setFloatingActive(_ active: Bool, keepPinnedSingletonsFloating: Bool = false) {
        let pinnedKinds = model?.floatingSubwindows ?? []
        let parentWin = model?.window
        for (kind, win) in windows {
            let isSingleton = (kind == .preferences || kind == .shortcuts)
            let shouldFloat: Bool
            if pinnedKinds.contains(kind) {
                shouldFloat = active || (keepPinnedSingletonsFloating && isSingleton)
            } else {
                shouldFloat = false
            }
            win.hidesOnDeactivate = false
            let targetLevel: NSWindow.Level = shouldFloat ? .floating : .normal
            if win.level != targetLevel {
                win.level = targetLevel
            }
            if active && shouldFloat,
               win.isVisible,
               !win.isMiniaturized,
               !win.isKeyWindow,
               let parentWin,
               parentWin.isVisible {
                win.order(.above, relativeTo: parentWin.windowNumber)
            }
        }
    }

    private func closeFluorescenceOnlyWindowsForLabelMask(model: AppModel) {
        guard model.bundle?.isLabelMask == true else { return }
        if windows[.spotManager] != nil {
            close(.spotManager)
        }
        if windows[.analysisStudio] != nil && model.analysisStudioTab != .batchQC {
            close(.analysisStudio)
        }
    }

    func refreshDataBoundTitles(model: AppModel) {
        closeFluorescenceOnlyWindowsForLabelMask(model: model)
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

    func closeDataBoundWindows(keepRunningRunner: Bool = true, preserveReactiveManagers: Bool = false) {
        let isLabelMask = model?.bundle?.isLabelMask == true
        for kind in Array(windows.keys) {
            if preserveReactiveManagers && kind.survivesFolderStep {
                let closeForLabelMask = isLabelMask && (
                    kind == .spotManager
                    || (kind == .analysisStudio && model?.analysisStudioTab != .batchQC)
                )
                if !closeForLabelMask {
                    continue
                }
            }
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

    func windowDidMove(_ notification: Notification) {
        recordSessionFrame(for: notification.object as? NSWindow)
    }

    func windowDidResize(_ notification: Notification) {
        recordSessionFrame(for: notification.object as? NSWindow)
    }

    func windowDidBecomeKey(_ notification: Notification) {
        guard let win = notification.object as? NSWindow,
              let kind = windowKinds[ObjectIdentifier(win)] else { return }
        if kind != .preferences && kind != .shortcuts {
            AppDelegate.shared?.noteWorkbenchWindowFocused(model: model)
        }
        let ownerModel: AppModel? = (kind == .preferences || kind == .shortcuts)
            ? AppDelegate.activeWindowModel
            : model
        AppDelegate.shared?.reconcileFloatingLevels(activeOwner: ownerModel)
    }

    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow,
              let kind = windowKinds[ObjectIdentifier(closing)] else { return }
        sessionFrames[kind] = closing.frame
        let wasKey = closing.isKeyWindow
        let restoreWin = anchorWindows[kind]?.window ?? model?.window
        let restoreCanvas = (restoreWin === model?.window) ? model?.canvas : AppDelegate.shared?.canvas(for: restoreWin)
        cleanup(kind: kind, window: closing)
        if wasKey, let restoreWin, restoreWin.isVisible, !restoreWin.isMiniaturized {
            DispatchQueue.main.async { [weak restoreWin, weak restoreCanvas] in
                guard let restoreWin, restoreWin.isVisible, !restoreWin.isMiniaturized else { return }
                restoreWin.makeKeyAndOrderFront(nil)
                if let restoreCanvas {
                    restoreWin.makeFirstResponder(restoreCanvas)
                }
            }
        }
    }

    private func recordSessionFrame(for window: NSWindow?) {
        guard let window, let kind = windowKinds[ObjectIdentifier(window)] else { return }
        sessionFrames[kind] = window.frame
    }

    private func cleanup(kind: WorkbenchWindowKind, window: NSWindow) {
        windows.removeValue(forKey: kind)
        windowKinds.removeValue(forKey: ObjectIdentifier(window))
        activeRequests.removeValue(forKey: kind)
        anchorWindows.removeValue(forKey: kind)
        // Drop the SwiftUI hosting view immediately so cached CGImages, 3D voxels & loupes free right away.
        window.contentView = nil
        model?.openWorkbenchWindows.remove(kind)
        syncAuxiliaryVisibilityFlags(for: kind, isOpen: false, model: model)
        if kind == .maskManager, model?.gatedCellHighlightIDs != nil {
            model?.setGatedCellHighlightIDs(nil)
        }
        if kind == .exportStudio || (kind == .folderLightbox && windows[.exportStudio] == nil) {
            model?.showFigureComposer = false
        }
    }

    // MARK: - View Factory & Smart Placement

    private func windowTitle(for request: WorkbenchWindowRequest, model: AppModel) -> String {
        let dataset = model.bundle?.title.trimmingCharacters(in: .whitespacesAndNewlines)
        switch request {
        case .folderLightbox:
            if let folder = model.activeFolderURL?.lastPathComponent, !folder.isEmpty {
                return "Folder Lightbox — \(folder)"
            }
            return WorkbenchWindowKind.folderLightbox.title
        case .kymograph:
            if let dataset, !dataset.isEmpty {
                return "Line × T Kymograph — \(dataset)"
            }
            return WorkbenchWindowKind.kymograph.title
        case .sheet(.zOrtho(.cell(_, _, let title))):
            if let dataset, !dataset.isEmpty, dataset != title {
                return "3D Orthogonal Z-View — \(title) (\(dataset))"
            }
            return "3D Orthogonal Z-View — \(title)"
        case .sheet(.zOrtho(.line)):
            if let dataset, !dataset.isEmpty {
                return "3D Oblique Line-Z Cross-Section — \(dataset)"
            }
            return "3D Oblique Line-Z Cross-Section"
        case .sheet(let sheet):
            let base = sheet.windowKind.title
            if sheet.windowKind.isDataBound, let dataset, !dataset.isEmpty {
                return "\(base) — \(dataset)"
            }
            return base
        }
    }

    @ViewBuilder
    private func makeRootView(for request: WorkbenchWindowRequest, model: AppModel) -> some View {
        switch request {
        case .folderLightbox:
            FolderLightboxView(model: model)
        case .kymograph:
            KymographSheetView(model: model)
        case .sheet(.runner):
            DIPSRunnerSheet(model: model)
        case .sheet(.stitchInspector):
            StitchInspectorView(model: model)
        case .sheet(.imsTileGrid):
            IMSTileGridView(model: model, urls: model.imsTileGridURLs)
        case .sheet(.spotManager):
            SpotManagerView(model: model)
        case .sheet(.processInspector):
            ProcessInspectorView(model: model)
        case .sheet(.zOrtho(let req)):
            ZOrthoViewerView(model: model, request: req)
        case .sheet(.exportStudio(let scope)):
            ExportStudioView(model: model, initialScope: scope, initialMode: model.pendingExportInitialMode ?? .imageFigure)
        case .sheet(.spatialCompanion):
            SpatialWorkbenchView(model: model)
        case .sheet(.roiManager):
            ROIManagerView(model: model)
        case .sheet(.maskManager):
            MaskManagerView(model: model)
        case .sheet(.analysisStudio):
            AnalysisToolsView(model: model)
        case .sheet(.shortcuts):
            ShortcutsOverlayView(model: model)
        case .sheet(.preferences):
            PreferencesView(model: model)
        }
    }

    private func screenAwareSize(for kind: WorkbenchWindowKind, within vis: NSRect?) -> NSSize {
        guard let vis else { return kind.defaultSize }
        let widthFraction: CGFloat = (kind == .folderLightbox) ? 0.72 : 0.52
        let targetW = min(kind.defaultSize.width, max(kind.minSize.width, floor(vis.width * widthFraction)))
        let targetH = min(kind.defaultSize.height, max(kind.minSize.height, floor(vis.height * 0.80)))
        return clampedSize(NSSize(width: targetW, height: targetH), minSize: kind.minSize, within: vis)
    }

    private func clampedSize(_ desired: NSSize, minSize: NSSize, within screen: NSRect?) -> NSSize {
        guard let screen else { return desired }
        let maxW = max(min(minSize.width, screen.width), screen.width - 28)
        let maxH = max(min(minSize.height, screen.height), screen.height - 28)
        return NSSize(
            width: min(desired.width, maxW),
            height: min(desired.height, maxH)
        )
    }

    private func positionWindow(_ win: NSWindow, kind: WorkbenchWindowKind, relativeTo parent: NSWindow?, on screen: NSScreen?) {
        let vis = screen?.visibleFrame
        let targetSize = screenAwareSize(for: kind, within: vis)
        let frame = WindowPlacement.flankFrame(
            size: targetSize,
            minSize: kind.minSize,
            relativeTo: parent,
            screen: screen
        )
        win.setFrame(frame, display: false)
    }

    /// Returns visible Fieldglass workbench windows (excluding `win` itself, darkroom parent canvases,
    /// status bar items, and popovers) so panels stagger cleanly without bouncing off the parent darkroom.
    private func visibleWorkbenchCollisionWindows(excluding win: NSWindow) -> [NSWindow] {
        WindowPlacement.visibleTitledWindows(excluding: win).filter { candidate in
            if candidate === model?.window { return false }
            if AppDelegate.shared?.isDarkroomDocumentWindow(candidate) == true { return false }
            return true
        }
    }

    private func ensureOnScreen(_ win: NSWindow, minSize: NSSize, defaultSize: NSSize) {
        let targetScreen = win.screen ?? WindowPlacement.bestScreen(for: win.frame)
        guard let vis = targetScreen?.visibleFrame else { return }
        var f = win.frame
        if f.width < minSize.width || f.height < minSize.height {
            f.size = clampedSize(defaultSize, minSize: minSize, within: vis)
        }
        let clamped = WindowPlacement.ensureOnScreen(f, preferredScreen: targetScreen)
        if abs(clamped.origin.x - win.frame.origin.x) > 1
            || abs(clamped.origin.y - win.frame.origin.y) > 1
            || abs(clamped.width - win.frame.width) > 1
            || abs(clamped.height - win.frame.height) > 1 {
            win.setFrame(clamped, display: true)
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
