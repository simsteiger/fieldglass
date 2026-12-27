import AppKit
import Foundation
import SwiftUI
import FieldglassCore

// MARK: - Entry point

/// Explicit entry point: headless `--export` mode is decided BEFORE NSApplication exists,
/// so CI/agent runs never create a window or touch the WindowServer.
@main
enum FieldglassMain {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        if args.contains("--mcp") {
            exit(FieldglassMCPServer.runStdioLoop())
        }
        if let selfTestIdx = args.firstIndex(of: "--gui-self-test") {
            let outPath = selfTestIdx + 1 < args.count ? args[selfTestIdx + 1] : "/tmp/fieldglass-gui-selftest"
            MainActor.assumeIsolated {
                GUISelfTest.run(outputDirectory: HeadlessCLI.resolve(outPath))
            }
            return
        }
        if let demoIdx = args.firstIndex(of: "--render-demo-frames") {
            let outPath = demoIdx + 1 < args.count ? args[demoIdx + 1] : "/tmp/fieldglass-demo-frames"
            MainActor.assumeIsolated {
                GUISelfTest.renderDemoFrames(outputDirectory: HeadlessCLI.resolve(outPath))
            }
            return
        }
        if let auditIdx = args.firstIndex(of: "--capture-design-audit") {
            let outPath = auditIdx + 1 < args.count ? args[auditIdx + 1] : "/tmp/fieldglass-design-audit"
            MainActor.assumeIsolated {
                GUISelfTest.captureDesignAudit(outputDirectory: HeadlessCLI.resolve(outPath))
            }
            return
        }
        if let exitCode = HeadlessCLI.runIfRequested(arguments: args) {
            exit(exitCode)
        }
        // We route argv paths ourselves; stop AppKit from also re-delivering them as open events.
        UserDefaults.standard.register(defaults: ["NSTreatUnknownArgumentsAsOpen": "NO"])
        let paths = HeadlessCLI.existingPathURLs(from: args)
        let quickView = args.contains("--quickview")
        let background = args.contains("--background")
        let openWithSeams = args.contains("--seams")
        MainActor.assumeIsolated {
            let app = NSApplication.shared
            let delegate = AppDelegate(initialURLs: quickView ? [] : paths, quickViewURLs: quickView ? paths : [],
                                       startInBackground: background, openWithSeams: openWithSeams)
            AppDelegate.shared = delegate // NSApplication.delegate is weak
            app.delegate = delegate
            app.setActivationPolicy(.regular)
            app.run()
        }
    }
}

// MARK: - Headless CLI

enum HeadlessCLI {
    static let usage = """
    Usage:
      Fieldglass [file1.tif file2.tif ... | folder]              Launch the GUI
      Fieldglass --quickview <file.tif ...|folder>               Launch straight into the QuickView HUD
      Fieldglass --background                                    Start the menu bar companion without a window
      Fieldglass --mcp                                           Start the native MCP JSON-RPC 2.0 server over stdio
      Fieldglass --export <out.png> <file1.tif|.ims ...|folder>  Headless composite export
          [--raw]        use matching raw siblings where present
          [--clip]       paint 65535 pixels with the clip highlight
          [--masks]      draw the auto-discovered Cellpose mask outlines
          [--scale-bar]  burn in a calibrated scale bar (needs µm/px metadata)
          [--seams]      draw color-coded DIPS stitching seam confidence lines
          [--grid]       export a multi-panel Split-Channel Grid (each channel + Composite)
          [--diff <p>]   export a signed stage residual map (input − partner)
          [--diff-gain <F>] amplification gain for --diff (default 3.0)
          [--recipe <r>] apply a saved .fieldglass.json display recipe
          [--mip]        compute Max Intensity Projection across all Z slices
          [--z <1..N>]   select a 1-based Z slice instead of the middle slice
    """

    /// Returns an exit code when the invocation is headless (export / help), nil to launch the GUI.
    static func runIfRequested(arguments args: [String]) -> Int32? {
        if args.contains("--help") || args.contains("-h") {
            print(usage)
            return 0
        }
        guard let exportIndex = args.firstIndex(of: "--export") else { return nil }

        guard exportIndex + 1 < args.count, !args[exportIndex + 1].hasPrefix("--") else {
            printError("--export requires an output PNG path.\n\n\(usage)")
            return 2
        }
        let outputURL = resolve(args[exportIndex + 1])
        var showRaw = false
        var showClip = false
        var showMasks = false
        var showScaleBar = false
        var showSeams = false
        var exportGrid = false
        var diffPartnerURL: URL?
        var diffGain: Float = 3.0
        var recipeURL: URL?
        var computeMIP = false
        var requestedZ: Int?
        var inputs: [URL] = []
        var i = 0
        while i < args.count {
            defer { i += 1 }
            if i == exportIndex || i == exportIndex + 1 { continue }
            let a = args[i]
            switch a {
            case "--raw": showRaw = true
            case "--clip": showClip = true
            case "--masks": showMasks = true
            case "--scale-bar": showScaleBar = true
            case "--seams": showSeams = true
            case "--grid": exportGrid = true
            case "--diff":
                guard i + 1 < args.count, !args[i + 1].hasPrefix("--") else {
                    printError("--diff requires a partner image path.\n\n\(usage)")
                    return 2
                }
                diffPartnerURL = resolve(args[i + 1])
                i += 1
            case "--diff-gain":
                guard i + 1 < args.count else {
                    printError("--diff-gain requires a positive number (e.g. --diff-gain 3.0).\n\n\(usage)")
                    return 2
                }
                guard let g = Float(args[i + 1]), g.isFinite, g > 0 else {
                    printError("invalid --diff-gain value '\(args[i + 1])' (must be > 0).\n\n\(usage)")
                    return 2
                }
                diffGain = g
                i += 1
            case "--recipe":
                guard i + 1 < args.count, !args[i + 1].hasPrefix("--") else {
                    printError("--recipe requires a .fieldglass.json path.\n\n\(usage)")
                    return 2
                }
                recipeURL = resolve(args[i + 1])
                i += 1
            case "--mip": computeMIP = true
            case "--z":
                guard i + 1 < args.count else {
                    printError("--z requires a 1-based slice index (>= 1).\n\n\(usage)")
                    return 2
                }
                guard let z1 = Int(args[i + 1]), z1 >= 1 else {
                    printError("invalid --z slice index '\(args[i + 1])' (must be an integer >= 1).\n\n\(usage)")
                    return 2
                }
                requestedZ = z1 - 1
                i += 1
            default:
                if a.hasPrefix("-") { continue }
                inputs.append(resolve(a))
            }
        }
        guard !inputs.isEmpty else {
            printError("no input TIFF files or folder given.\n\n\(usage)")
            return 2
        }

        do {
            let started = Date()
            var bundle = try ChannelLoader.load(urls: inputs, zIndex: requestedZ, tIndex: 0, mip: computeMIP)
            if let recipeURL {
                let recipe = try DisplayRecipe.load(from: recipeURL)
                bundle = recipe.applied(to: bundle)
            }
            if let partnerURL = diffPartnerURL {
                let partner = try ChannelLoader.load(urls: [partnerURL], zIndex: requestedZ, tIndex: 0, mip: computeMIP)
                try HeadlessExporter.exportStageDifferencePNG(current: bundle, partner: partner, to: outputURL,
                                                              gain: diffGain, showScaleBar: showScaleBar)
            } else if exportGrid && showSeams {
                var cfg = ExportConfiguration()
                cfg.format = .png
                cfg.layout = .splitGrid
                cfg.showRaw = showRaw
                cfg.showClipOverlay = showClip
                cfg.showMasks = showMasks
                cfg.showScaleBar = showScaleBar
                cfg.showStitchSeams = true
                cfg.splitGridVisibleOnly = false
                try HeadlessExporter.exportConfigured(bundle: bundle, config: cfg, to: outputURL)
            } else if exportGrid {
                try HeadlessExporter.exportSplitGridPNG(bundle: bundle, to: outputURL, showRaw: showRaw,
                                                        showClipOverlay: showClip, showMasks: showMasks, showScaleBar: showScaleBar)
            } else {
                try HeadlessExporter.exportPNG(bundle: bundle, to: outputURL, showRaw: showRaw,
                                               showClipOverlay: showClip, showMasks: showMasks,
                                               showScaleBar: showScaleBar, showStitchSeams: showSeams)
            }
            printSummary(bundle: bundle, output: outputURL, showRaw: showRaw, showClip: showClip, showMasks: showMasks,
                         showScaleBar: showScaleBar, showSeams: showSeams, exportGrid: exportGrid,
                         diffPartnerURL: diffPartnerURL, diffGain: diffGain,
                         elapsed: Date().timeIntervalSince(started))
            return 0
        } catch {
            printError(error.localizedDescription)
            return 1
        }
    }

    /// Non-flag CLI arguments that exist on disk (ignores `-psn_…`, `-NSFoo YES` and similar noise).
    static func existingPathURLs(from args: [String]) -> [URL] {
        args.filter { !$0.hasPrefix("-") }
            .map(resolve)
            .filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    static func resolve(_ path: String) -> URL {
        URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL
    }

    private static func printSummary(bundle: ChannelBundle, output: URL, showRaw: Bool, showClip: Bool, showMasks: Bool,
                                     showScaleBar: Bool, showSeams: Bool, exportGrid: Bool,
                                     diffPartnerURL: URL?, diffGain: Float, elapsed: TimeInterval) {
        var lines: [String] = []
        lines.append("Fieldglass headless export")
        lines.append("  source     : \(bundle.title)  (\(bundle.sourceDirectory.path))")
        lines.append("  format     : \(bundle.fileFormat ?? (bundle.isStandardRGB ? "RGB TIFF" : "TIFF"))")
        lines.append("  dimensions : \(bundle.width) × \(bundle.height)")
        if bundle.hasValidCalibration, let x = bundle.physicalSizeXUm {
            let y = bundle.effectivePhysicalSizeYUm ?? x
            lines.append(abs(y - x) > x * 0.001
                         ? String(format: "  calibration: %.4f × %.4f µm/px", x, y)
                         : String(format: "  calibration: %.4f µm/px", x))
        } else {
            lines.append("  calibration: none (uncalibrated pixels)\(showScaleBar ? "  [scale bar skipped]" : "")")
        }
        lines.append("  channels   : \(bundle.channels.count)\(bundle.hasAnyRawSibling ? "  (raw siblings present)" : "")")
        if let d = bundle.stackDimensions, d.hasZ || d.hasT {
            var stack = "Z \(d.sizeZ) · T \(d.sizeT) · C \(d.sizeC)  (showing \(d.isMIP ? "MIP" : "z \(d.currentZ + 1)"), t \(d.currentT + 1))"
            if let dz = d.spacingZUm { stack += String(format: "  Δz %.3f µm", dz) }
            lines.append("  hyperstack : \(stack)")
        }
        if bundle.isLabelMask {
            lines.append("  label mask : \(bundle.maskCellCount) cells")
        } else if bundle.hasMaskOverlay {
            lines.append("  masks      : \(bundle.maskCellCount) cells (\(bundle.maskURL?.lastPathComponent ?? "mask"))\(showMasks ? "  [drawn]" : "")")
        }
        if let stage = bundle.dipsStages.first(where: \.isCurrent) {
            let others = bundle.dipsStages.filter { !$0.isCurrent }.map(\.displayName)
            lines.append("  DIPS stage : \(stage.displayName)\(others.isEmpty ? "" : "  (also: \(others.joined(separator: ", ")))")")
        } else if let stageName = bundle.dipsInfo?.stageName {
            lines.append("  DIPS stage : \(stageName)")
        }
        var clipChannels = 0
        var clipPixels = 0
        for ch in bundle.channels {
            let s = ch.stats
            let d = ch.display
            if s.hasClipWarning { clipChannels += 1; clipPixels += s.clippedHighCount }
            let name = ch.label.padding(toLength: max(ch.label.count, 10), withPad: " ", startingAt: 0)
            var line = "  [\(ch.index + 1)] \(name) \(d.tint.name.padding(toLength: 8, withPad: " ", startingAt: 0))"
            line += " p01–p99 \(s.p01)–\(s.p99)"
            line += "  window \(d.blackPoint)–\(d.whitePoint)"
            line += "  median \(s.median)  max \(s.maxValue)"
            line += "  clip65535 \(s.clippedHighCount)"
            line += "  raw:\(ch.hasMatchingRawSibling ? "yes" : "no")"
            lines.append(line)
        }
        lines.append("  clip warns : \(clipChannels) channel(s), \(clipPixels) saturated px")
        let opts: [String] = [
            showRaw ? "raw" : nil,
            showClip ? "clip-overlay" : nil,
            showMasks ? "masks" : nil,
            showScaleBar && bundle.hasValidCalibration ? "scale-bar" : nil,
            showSeams ? "seams" : nil,
            exportGrid ? "grid" : nil,
            diffPartnerURL.map { String(format: "diff(%@ ×%.1f)", $0.lastPathComponent, diffGain) },
        ].compactMap { $0 }
        if !opts.isEmpty {
            lines.append("  options    : \(opts.joined(separator: " "))")
        }
        lines.append("  output     : \(output.path)")
        lines.append(String(format: "  elapsed    : %.2fs", elapsed))
        print(lines.joined(separator: "\n"))
    }

    static func printError(_ message: String) {
        FileHandle.standardError.write(Data("fieldglass: error: \(message)\n".utf8))
    }
}

// MARK: - App delegate

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation, NSWindowDelegate, NSMenuDelegate {
    static var shared: AppDelegate?

    let model = AppModel()
    let quickView = QuickViewController()
    lazy var workbenchWindows = WorkbenchWindowManager(model: model)
    private var extraDarkroomWindows: [(window: NSWindow, model: AppModel, workbench: WorkbenchWindowManager)] = []
    private var window: NSWindow?
    var mainWindow: NSWindow? { window }
    private var statusItem: NSStatusItem?
    private var hotKey: GlobalHotKey?
    private var mainKeyMonitor: Any?
    private var keyUpMonitor: Any?
    private var pointerZoomMonitor: Any?
    private weak var activeScrollCanvas: CompositorMTKView?
    private weak var activeMagnifyCanvas: CompositorMTKView?
    private weak var lastFocusedDarkroomModel: AppModel?
    private var openRecentMenu: NSMenu?
    private let initialURLs: [URL]
    private let quickViewURLs: [URL]
    private let startInBackground: Bool
    private let openWithSeams: Bool
    var isRunningSelfTest: Bool = false

    init(initialURLs: [URL], quickViewURLs: [URL] = [], startInBackground: Bool = false, openWithSeams: Bool = false) {
        self.initialURLs = initialURLs
        self.quickViewURLs = quickViewURLs
        self.startInBackground = startInBackground
        self.openWithSeams = openWithSeams
        super.init()
    }

    /// The model the user is looking at: the QuickView HUD's, the focused secondary darkroom window's, or the main window's.
    private var activeModel: AppModel {
        if quickView.isKeyPanel { return quickView.model }
        if let key = NSApp.keyWindow,
           let match = extraDarkroomWindows.first(where: { $0.window === key || $0.workbench.isWorkbenchWindow(key) }) {
            return match.model
        }
        return model
    }

    /// Active darkroom/QuickView model even when a global singleton window (Preferences / Shortcuts) is key.
    static var activeWindowModel: AppModel? {
        guard let app = shared else { return nil }
        if app.quickView.isKeyPanel { return app.quickView.model }
        if let key = NSApp.keyWindow {
            if key === app.window { return app.model }
            if let match = app.extraDarkroomWindows.first(where: { $0.window === key || $0.workbench.isWorkbenchWindow(key) }) {
                return match.model
            }
        }
        if let last = app.lastFocusedDarkroomModel {
            if last === app.model || last === app.quickView.model
                || app.extraDarkroomWindows.contains(where: { $0.model === last }) {
                return last
            }
        }
        return app.model
    }

    /// True while a text field (e.g. the numeric B/W entry) has keyboard focus: plain-letter menu
    /// equivalents must never steal its keystrokes.
    private var isEditingText: Bool {
        isEditingText(in: NSApp.keyWindow)
    }

    private func isEditingText(in keyWin: NSWindow?) -> Bool {
        keyWin?.firstResponder is NSTextView
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.appearance = NSAppearance(named: .darkAqua)
        model.windowManager = workbenchWindows
        model.onOpenGlobalSingletonWindow = { [weak self] sheet, tab in
            self?.openGlobalSingletonWorkbenchWindow(sheet, preferencesTab: tab)
        }
        model.onOpenBundleInNewWindow = { [weak self] bundle, masks, rois, spots, title, displayState in
            self?.openWorkspaceInNewWindow(
                bundle: bundle,
                maskLayers: masks,
                rois: rois,
                spotRuns: spots,
                windowTitle: title,
                displayState: displayState
            )
        }
        WindowSyncManager.shared.register(model)
        NSApp.mainMenu = buildMainMenu()
        installStatusItem()
        NSApp.servicesProvider = self
        NSUpdateDynamicServices()
        applyHotKeyPreset(QuickViewHotKeyPreset.stored, announceConflict: false)
        // Pointer-targeted zoom & pan monitor:
        // AppKit routes trackpad pinch (.magnify) and two-finger double-tap (.smartMagnify) only to `keyWindow`,
        // so hovering over a background darkroom window while another image window or floating inspector is key
        // previously zoomed the wrong window or did nothing. Hit-test the topmost visible window under the pointer
        // in true Z-order so pinch, double-tap, and scroll zoom always act on the canvas directly under the cursor.
        pointerZoomMonitor = NSEvent.addLocalMonitorForEvents(matching: [.magnify, .smartMagnify, .scrollWheel]) { [weak self] event in
            guard let self, NSApp.modalWindow == nil else { return event }
            let screenPt = NSEvent.mouseLocation
            switch event.type {
            case .magnify:
                if event.phase == [] {
                    self.activeMagnifyCanvas = nil
                    guard let (_, canvas) = self.canvasUnderPointer(for: screenPt), canvas.hasModelBundle else { return event }
                    canvas.handleMagnify(magnification: Double(event.magnification), screenPoint: screenPt)
                    return nil
                }
                if event.phase == .began {
                    if let (_, canvas) = self.canvasUnderPointer(for: screenPt), canvas.hasModelBundle {
                        self.activeMagnifyCanvas = canvas
                    } else {
                        self.activeMagnifyCanvas = nil
                        return event
                    }
                } else if self.activeMagnifyCanvas == nil {
                    if let (_, canvas) = self.canvasUnderPointer(for: screenPt), canvas.hasModelBundle {
                        self.activeMagnifyCanvas = canvas
                    } else {
                        return event
                    }
                }
                guard let canvas = self.activeMagnifyCanvas, canvas.hasModelBundle else {
                    self.activeMagnifyCanvas = nil
                    return event
                }
                canvas.handleMagnify(magnification: Double(event.magnification), screenPoint: screenPt)
                if event.phase == .ended || event.phase == .cancelled {
                    self.activeMagnifyCanvas = nil
                }
                return nil
            case .smartMagnify:
                guard let (_, canvas) = self.canvasUnderPointer(for: screenPt), canvas.hasModelBundle else { return event }
                canvas.handleSmartMagnify(screenPoint: screenPt)
                return nil
            case .scrollWheel:
                if !event.hasPreciseScrollingDeltas {
                    self.activeScrollCanvas = nil
                    guard let (win, canvas) = self.canvasUnderPointer(for: screenPt),
                          canvas.hasModelBundle,
                          !self.isInsideScrollView(screenPoint: screenPt, in: win) else { return event }
                    canvas.handleScrollWheel(event, screenPoint: screenPt)
                    return nil
                }
                if event.phase == .began || (event.phase == [] && event.momentumPhase == []) {
                    if let (win, canvas) = self.canvasUnderPointer(for: screenPt),
                       canvas.hasModelBundle,
                       !self.isInsideScrollView(screenPoint: screenPt, in: win) {
                        self.activeScrollCanvas = canvas
                    } else {
                        self.activeScrollCanvas = nil
                        return event
                    }
                }
                guard let canvas = self.activeScrollCanvas else { return event }
                canvas.handleScrollWheel(event, screenPoint: screenPt)
                if event.phase == .cancelled || event.momentumPhase == .ended || event.momentumPhase == .cancelled {
                    self.activeScrollCanvas = nil
                }
                return nil
            default:
                return event
            }
        }
        // Clear temporary Space-pan state cleanly on keyUp across all windows (including QuickView).
        keyUpMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyUp) { [weak self] event in
            guard let self, event.keyCode == 49 else { return event }
            self.clearAllSpacePanning()
            return event
        }
        // Window-level ⌘Z/⇧⌘Z, `?`, Space-pan, Zoom, Floating-Workbench forwarding & Esc monitor:
        // - Never steals keys while a modal dialog/sheet is active.
        // - ⌘Z / ⇧⌘Z Undo & Redo work immediately across ALL windows (darkroom, QuickView, and every floating
        //   workbench window), deferring to NSTextView ONLY when the focused text editor actually has undoable text.
        // - Esc while editing text dispatches cancelOperation so SwiftUI `.onExitCommand` runs cleanly,
        //   then blurs first responder (restoring the Metal canvas on darkroom windows).
        // - Esc while loading immediately calls cancelLoad() (1 press even if cleanView was active).
        // - Inside floating workbench windows (except Preferences & Pipeline Runner), context-local keys and
        //   universal canvas/view/channel/hyperstack shortcuts forward cleanly while never hijacking text fields!
        // - Plain `?` opens Keyboard Shortcuts (routing QuickView to main model's windowManager).
        mainKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return self.handleLocalKeyDownEvent(event, keyWindowOverride: nil)
        }
        quickView.onPromote = { [weak self] state in
            self?.promoteFromQuickView(state)
        }

        if !quickViewURLs.isEmpty {
            quickView.show(urls: quickViewURLs)
            return
        }
        // --background: menu bar companion only; the window appears on Dock click / Open / Finder.
        if startInBackground && initialURLs.isEmpty { return }
        showMainWindow()
        if !initialURLs.isEmpty {
            if openWithSeams { model.pendingOpenWithSeams = true }
            model.handleDroppedURLs(initialURLs)
        }
    }

    /// Finder double-click, Dock drop, `open -a Fieldglass.app a.tif`, and `fieldglass://` URLs.
    func application(_ application: NSApplication, open urls: [URL]) {
        let schemeURLs = urls.filter { $0.scheme?.lowercased() == "fieldglass" }
        schemeURLs.forEach(handleSchemeURL)
        let files = urls.filter(\.isFileURL)
        guard !files.isEmpty else { return }
        showMainWindow()
        // Route .fgproject, .roi, RoiSet.zip, .lut, .fgspatial, OME-Zarr, or images cleanly!
        model.handleDroppedURLs(files)
    }

    // MARK: Services (Finder › right-click › Services)

    @objc func quickViewService(_ pboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        let urls = Self.fileURLs(from: pboard)
        guard !urls.isEmpty else {
            error.pointee = "No .tif/.tiff files or folders were passed to Fieldglass QuickView." as NSString
            return
        }
        quickView.show(urls: urls)
    }

    @objc func openInFijiService(_ pboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        let urls = Self.fileURLs(from: pboard)
        guard !urls.isEmpty else {
            error.pointee = "No files were passed to Open in Fiji." as NSString
            return
        }
        Task { [weak self] in
            let files = await Task.detached(priority: .userInitiated) {
                FijiBridge.stageFijiIncompatibleFiles(urls, expandDirectories: true)
            }.value
            FijiBridge.open(files) { [weak self] message, isError in
                if isError { self?.showError(message) }
            }
        }
    }

    private static func fileURLs(from pboard: NSPasteboard) -> [URL] {
        let objects = pboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
        return (objects as? [URL]) ?? []
    }

    // MARK: Optional QuickView hotkey (Off by default; never Option-Space)

    private func applyHotKeyPreset(_ preset: QuickViewHotKeyPreset, announceConflict: Bool) {
        hotKey?.unregister()
        hotKey = nil
        QuickViewHotKeyPreset.stored = preset
        guard preset != .off else { return }
        hotKey = preset.register { [weak self] in self?.quickView.toggleFromHotKey() }
        if hotKey == nil {
            QuickViewHotKeyPreset.stored = .off
            if announceConflict {
                showError("\(preset.title) is already taken by macOS or another app, so the QuickView hotkey stays Off. Pick another shortcut in the menu bar › QuickView Hotkey.")
            }
        }
    }

    @objc private func menuSetHotKey(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let preset = QuickViewHotKeyPreset(rawValue: raw) else { return }
        applyHotKeyPreset(preset, announceConflict: true)
    }

    /// The menu bar companion keeps Services/QuickView alive after the last window closes; quit via ⌘Q or the menu bar.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { statusItem == nil }

    /// Returns the Fieldglass window and live Metal canvas directly beneath `screenPoint` (respecting true Z-order).
    private func canvasUnderPointer(for screenPoint: NSPoint) -> (window: NSWindow, canvas: CompositorMTKView)? {
        let winNum = NSWindow.windowNumber(at: screenPoint, belowWindowWithWindowNumber: 0)
        guard winNum > 0, let targetWin = NSApp.window(withWindowNumber: winNum) else { return nil }
        guard targetWin.isVisible, targetWin.attachedSheet == nil else { return nil }
        let candidateCanvas: CompositorMTKView? = {
            if targetWin === self.window { return self.model.canvas }
            if targetWin === self.quickView.hudPanel { return self.quickView.model.canvas }
            if let extra = self.extraDarkroomWindows.first(where: { $0.window === targetWin }) {
                return extra.model.canvas
            }
            return nil
        }()
        guard let canvas = candidateCanvas,
              canvas.window === targetWin,
              !canvas.isHiddenOrHasHiddenAncestor else { return nil }
        let winPt = targetWin.convertPoint(fromScreen: screenPoint)
        let canvasPt = canvas.convert(winPt, from: nil)
        guard canvas.bounds.contains(canvasPt) else { return nil }
        return (targetWin, canvas)
    }

    /// True if `screenPoint` sits inside an embedded scrollable overlay (e.g. tall cell forensics card) above the canvas.
    private func isInsideScrollView(screenPoint: NSPoint, in window: NSWindow) -> Bool {
        guard let content = window.contentView else { return false }
        let pt = content.convert(window.convertPoint(fromScreen: screenPoint), from: nil)
        var v = content.hitTest(pt)
        while let cur = v {
            if cur is NSScrollView { return true }
            v = cur.superview
        }
        return false
    }

    /// ⌘Q / Quit Fieldglass: checks ALL darkroom windows (even when minimized/hidden) for unsaved cropouts,
    /// unsaved dirty mask layers, and active running DIPS/Cellpose/Spotiflow jobs before terminating.
    /// Defers destructive discard actions across multi-window prompts until EVERY window is confirmed!
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if isRunningSelfTest
            || CommandLine.arguments.contains("--gui-self-test")
            || CommandLine.arguments.contains("--capture-design-audit") {
            finalizeTerminationCleanup()
            return .terminateNow
        }

        // Flush any pending auto-save sidecars first so auto-saved mask edits never cause false prompts.
        model.flushPendingAutoSaveSidecarIfNeeded()
        for extra in extraDarkroomWindows {
            extra.model.flushPendingAutoSaveSidecarIfNeeded()
        }

        var guarded: [(window: NSWindow?, model: AppModel)] = []
        if let win = window, (model.bundle != nil || model.runner.isRunning),
           modelNeedsCloseOrQuitGuard(model) {
            guarded.append((win, model))
        }
        for extra in extraDarkroomWindows
            where (extra.model.bundle != nil || extra.model.runner.isRunning) && modelNeedsCloseOrQuitGuard(extra.model) {
            guarded.append((extra.window, extra.model))
        }
        if quickView.model.runner.isRunning {
            guarded.append((quickView.hudPanel, quickView.model))
        }

        if guarded.isEmpty {
            finalizeTerminationCleanup()
            return .terminateNow
        }
        Task { @MainActor [weak self] in
            self?.promptUnsavedWorkBeforeQuit(remaining: guarded, pendingDiscards: [], pendingJobCancels: [])
        }
        return .terminateLater
    }

    private func modelNeedsCloseOrQuitGuard(_ m: AppModel) -> Bool {
        let hasUnsavedCrop = m.isUnsavedCropWorkspace && m.bundle != nil
        let hasDirtyMasks = !m.dirtyMaskLayerIDs.isEmpty && m.bundle != nil
        let hasRunningJob = m.runner.isRunning
        return hasUnsavedCrop || hasDirtyMasks || hasRunningJob
    }

    private func promptUnsavedWorkBeforeQuit(
        remaining: [(window: NSWindow?, model: AppModel)],
        pendingDiscards: [AppModel],
        pendingJobCancels: [AppModel]
    ) {
        var queue = remaining
        var discards = pendingDiscards
        var jobCancels = pendingJobCancels

        while !queue.isEmpty {
            let next = queue.removeFirst()
            let m = next.model
            let hasUnsavedCrop = m.isUnsavedCropWorkspace && m.bundle != nil
            let hasDirtyMasks = !m.dirtyMaskLayerIDs.isEmpty && m.bundle != nil
            let hasRunningJob = m.runner.isRunning
            guard hasUnsavedCrop || hasDirtyMasks || hasRunningJob else { continue }

            if let win = next.window {
                if win.isMiniaturized { win.deminiaturize(nil) }
                win.makeKeyAndOrderFront(nil)
            }
            NSApp.activate()

            let winTitle = next.window?.title ?? m.bundle?.title ?? "Fieldglass"
            let alert = NSAlert()
            alert.alertStyle = .warning

            if hasUnsavedCrop {
                alert.messageText = "Save cropped dataset “\(winTitle)” before quitting?"
                var details = "This cropped workspace has not been saved yet. Save it as a 16-bit TIFF, .fgproject, or split-channel folder, or discard it."
                if hasRunningJob {
                    details += " Quitting will also cancel the running \(m.runner.kind.rawValue) job."
                }
                alert.informativeText = details
                alert.addButton(withTitle: "Save Dataset…")
                alert.addButton(withTitle: hasRunningJob ? "Discard & Stop Job" : "Discard")
                alert.addButton(withTitle: "Cancel")
                let response = alert.runModal()
                switch response {
                case .alertFirstButtonReturn:
                    let rest = queue
                    let capturedDiscards = discards
                    var capturedCancels = jobCancels
                    if hasRunningJob { capturedCancels.append(m) }
                    m.presentSaveDatasetPanel(
                        onSaved: { [weak self] in
                            self?.promptUnsavedWorkBeforeQuit(
                                remaining: rest,
                                pendingDiscards: capturedDiscards,
                                pendingJobCancels: capturedCancels
                            )
                        },
                        onDismissWithoutSaving: {
                            NSApp.reply(toApplicationShouldTerminate: false)
                        }
                    )
                    return
                case .alertSecondButtonReturn:
                    discards.append(m)
                    if hasRunningJob { jobCancels.append(m) }
                    continue
                default:
                    NSApp.reply(toApplicationShouldTerminate: false)
                    return
                }
            } else if hasDirtyMasks {
                let dirtyCount = m.dirtyMaskLayerIDs.count
                alert.messageText = "Save \(dirtyCount) edited mask layer\(dirtyCount == 1 ? "" : "s") in “\(winTitle)” before quitting?"
                var details = "Unsaved segmentation mask edits exist in this workspace. Save them before quitting, or discard your mask edits."
                if hasRunningJob {
                    details += " Quitting will also cancel the running \(m.runner.kind.rawValue) job."
                }
                alert.informativeText = details
                alert.addButton(withTitle: "Save Dataset / Masks…")
                alert.addButton(withTitle: hasRunningJob ? "Discard & Stop Job" : "Discard")
                alert.addButton(withTitle: "Cancel")
                let response = alert.runModal()
                switch response {
                case .alertFirstButtonReturn:
                    let rest = queue
                    let capturedDiscards = discards
                    var capturedCancels = jobCancels
                    if hasRunningJob { capturedCancels.append(m) }
                    m.presentSaveDatasetPanel(
                        onSaved: { [weak self] in
                            self?.promptUnsavedWorkBeforeQuit(
                                remaining: rest,
                                pendingDiscards: capturedDiscards,
                                pendingJobCancels: capturedCancels
                            )
                        },
                        onDismissWithoutSaving: {
                            NSApp.reply(toApplicationShouldTerminate: false)
                        }
                    )
                    return
                case .alertSecondButtonReturn:
                    discards.append(m)
                    if hasRunningJob { jobCancels.append(m) }
                    continue
                default:
                    NSApp.reply(toApplicationShouldTerminate: false)
                    return
                }
            } else {
                alert.messageText = "Cancel running \(m.runner.kind.rawValue) job in “\(winTitle)” and quit?"
                alert.informativeText = "A background processing job is still running. Quitting now will terminate the subprocess."
                alert.addButton(withTitle: "Stop Job & Quit")
                alert.addButton(withTitle: "Cancel")
                let response = alert.runModal()
                switch response {
                case .alertFirstButtonReturn:
                    jobCancels.append(m)
                    continue
                default:
                    NSApp.reply(toApplicationShouldTerminate: false)
                    return
                }
            }
        }

        // All windows confirmed: apply deferred destructive discard & job-cancel actions atomically before exiting.
        for m in jobCancels {
            m.runner.cancel()
        }
        for m in discards {
            m.isUnsavedCropWorkspace = false
            m.dirtyMaskLayerIDs.removeAll()
            m.cleanupStagedCropCacheDirectory()
        }
        finalizeTerminationCleanup()
        NSApp.reply(toApplicationShouldTerminate: true)
    }

    private func finalizeTerminationCleanup() {
        if let m = pointerZoomMonitor { NSEvent.removeMonitor(m); pointerZoomMonitor = nil }
        if let m = mainKeyMonitor { NSEvent.removeMonitor(m); mainKeyMonitor = nil }
        if let m = keyUpMonitor { NSEvent.removeMonitor(m); keyUpMonitor = nil }
        model.flushPendingAutoSaveSidecarIfNeeded()
        workbenchWindows.closeAll()
        model.cleanupStagedCropCacheDirectory()
        model.runner.cleanupStagedTempTIFF()
        for extra in extraDarkroomWindows {
            extra.model.flushPendingAutoSaveSidecarIfNeeded()
            extra.workbench.closeAll()
            extra.model.cleanupStagedCropCacheDirectory()
            extra.model.runner.cleanupStagedTempTIFF()
        }
        quickView.model.runner.cleanupStagedTempTIFF()
        quickView.close()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { showMainWindow() }
        return true
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }

    private func clearAllSpacePanning() {
        if model.isSpacePanning {
            model.isSpacePanning = false
            model.canvas?.refreshCanvasCursor()
        }
        if quickView.model.isSpacePanning {
            quickView.model.isSpacePanning = false
            quickView.model.canvas?.refreshCanvasCursor()
        }
        for extra in extraDarkroomWindows where extra.model.isSpacePanning {
            extra.model.isSpacePanning = false
            extra.model.canvas?.refreshCanvasCursor()
        }
    }

    func applicationWillResignActive(_ notification: Notification) {
        activeScrollCanvas = nil
        activeMagnifyCanvas = nil
        clearAllSpacePanning()
    }

    // MARK: Windows

    func showMainWindow() {
        if window == nil { makeWindow() }
        guard let win = window else { return }
        WindowSyncManager.shared.register(model)
        model.setCleanView(false) // controls must never be hidden when the window is (re)opened
        if win.isMiniaturized { win.deminiaturize(nil) }
        let screen = (NSScreen.main ?? win.screen)?.visibleFrame
        let frame = win.frame
        let offScreen = screen.map { !$0.intersects(frame) } ?? false
        if frame.width < win.minSize.width || frame.height < win.minSize.height || offScreen {
            let size = NSSize(width: 1380, height: 880)
            if let screen {
                let w = min(size.width, screen.width)
                let h = min(size.height, screen.height)
                win.setFrame(NSRect(x: screen.midX - w / 2, y: screen.midY - h / 2, width: w, height: h), display: true)
            } else {
                win.setContentSize(size)
                win.center()
            }
        }
        // macOS 14+ frequently ignores a lone activate() from Finder/Services; use every lever.
        // (.activateIgnoringOtherApps is a deprecated no-op since macOS 14, so it is omitted.)
        NSApp.activate()
        NSRunningApplication.current.activate(options: [.activateAllWindows])
        win.orderFrontRegardless()
        win.makeKeyAndOrderFront(nil)
    }

    private func makeWindow() {
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1380, height: 880),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.title = "Fieldglass"
        win.titlebarAppearsTransparent = true
        win.titleVisibility = .hidden
        win.backgroundColor = NSColor(srgbRed: 0x0B / 255, green: 0x0E / 255, blue: 0x13 / 255, alpha: 1)
        win.minSize = NSSize(width: 1020, height: 660)
        win.isReleasedWhenClosed = false
        // Finder double-click brings the window to the user's current Space instead of switching Spaces.
        win.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        win.delegate = self
        win.contentView = makeResizableHostingView(ContentView(model: model))
        win.center()
        win.setFrameAutosaveName("FieldglassMainWindow")
        window = win
        model.window = win
    }

    private func promoteFromQuickView(_ state: ViewStateSnapshot) {
        showMainWindow()
        model.adopt(state)
    }

    // MARK: NSWindowDelegate

    func noteQuickViewFocused() {
        lastFocusedDarkroomModel = quickView.model
    }

    func windowDidBecomeKey(_ notification: Notification) {
        guard let win = notification.object as? NSWindow else { return }
        if win === window {
            lastFocusedDarkroomModel = model
        } else if let match = extraDarkroomWindows.first(where: { $0.window === win }) {
            lastFocusedDarkroomModel = match.model
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        clearAllSpacePanning()
    }

    /// Prompts to save or discard unsaved cropped workspaces, edited mask layers, or running jobs
    /// before closing a window, so accidental ⌘W never silently destroys unsaved work.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if isRunningSelfTest || CommandLine.arguments.contains("--gui-self-test") {
            return true
        }
        let targetModel: AppModel?
        if sender === window {
            targetModel = model
        } else {
            targetModel = extraDarkroomWindows.first(where: { $0.window === sender })?.model
        }
        guard let targetModel else { return true }
        targetModel.flushPendingAutoSaveSidecarIfNeeded()

        let hasUnsavedCrop = targetModel.isUnsavedCropWorkspace && targetModel.bundle != nil
        let hasDirtyMasks = !targetModel.dirtyMaskLayerIDs.isEmpty && targetModel.bundle != nil
        let hasRunningJob = targetModel.runner.isRunning
        guard hasUnsavedCrop || hasDirtyMasks || hasRunningJob else {
            return true
        }

        let alert = NSAlert()
        alert.alertStyle = .warning
        NSApp.activate()

        if hasUnsavedCrop {
            alert.messageText = "Save cropped dataset before closing?"
            var details = "This cropped workspace has not been saved yet. Save it as a 16-bit TIFF or .fgproject, or discard it."
            if hasRunningJob {
                details += " Closing will also cancel the running \(targetModel.runner.kind.rawValue) job."
            }
            alert.informativeText = details
            alert.addButton(withTitle: "Save Dataset…")
            alert.addButton(withTitle: hasRunningJob ? "Discard & Stop Job" : "Discard")
            alert.addButton(withTitle: "Cancel")
            let response = alert.runModal()
            switch response {
            case .alertFirstButtonReturn:
                targetModel.presentSaveDatasetPanel(onSaved: { [weak sender, weak targetModel] in
                    if targetModel?.runner.isRunning == true {
                        targetModel?.runner.cancel()
                    }
                    targetModel?.dirtyMaskLayerIDs.removeAll()
                    sender?.close()
                })
                return false
            case .alertSecondButtonReturn:
                targetModel.isUnsavedCropWorkspace = false
                targetModel.dirtyMaskLayerIDs.removeAll()
                targetModel.cleanupStagedCropCacheDirectory()
                if hasRunningJob { targetModel.runner.cancel() }
                return true
            default:
                return false
            }
        } else if hasDirtyMasks {
            let dirtyCount = targetModel.dirtyMaskLayerIDs.count
            alert.messageText = "Save \(dirtyCount) edited mask layer\(dirtyCount == 1 ? "" : "s") before closing?"
            var details = "Unsaved segmentation mask edits exist in this workspace. Save them before closing, or discard your mask edits."
            if hasRunningJob {
                details += " Closing will also cancel the running \(targetModel.runner.kind.rawValue) job."
            }
            alert.informativeText = details
            alert.addButton(withTitle: "Save Dataset / Masks…")
            alert.addButton(withTitle: hasRunningJob ? "Discard & Stop Job" : "Discard")
            alert.addButton(withTitle: "Cancel")
            let response = alert.runModal()
            switch response {
            case .alertFirstButtonReturn:
                targetModel.presentSaveDatasetPanel(onSaved: { [weak sender, weak targetModel] in
                    if targetModel?.runner.isRunning == true {
                        targetModel?.runner.cancel()
                    }
                    targetModel?.dirtyMaskLayerIDs.removeAll()
                    sender?.close()
                })
                return false
            case .alertSecondButtonReturn:
                targetModel.dirtyMaskLayerIDs.removeAll()
                if hasRunningJob { targetModel.runner.cancel() }
                return true
            default:
                return false
            }
        } else {
            alert.messageText = "Cancel running \(targetModel.runner.kind.rawValue) job and close?"
            alert.informativeText = "A background processing job is still running. Closing this window will cancel it."
            alert.addButton(withTitle: "Stop Job & Close")
            alert.addButton(withTitle: "Cancel")
            let response = alert.runModal()
            switch response {
            case .alertFirstButtonReturn:
                targetModel.runner.cancel()
                return true
            default:
                return false
            }
        }
    }

    /// ⌘W / red close button: drop the bundle, caches, dataset-bound subwindows and GPU textures at once,
    /// so memory returns to baseline and the old image can never reappear when the window is reopened.
    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow else { return }
        if closing === window {
            workbenchWindows.closeDataBoundWindows(keepRunningRunner: true)
            model.cleanupStagedCropCacheDirectory()
            model.clear(purgeCaches: true)
            WindowSyncManager.shared.unregister(model)
            return
        }
        if let idx = extraDarkroomWindows.firstIndex(where: { $0.window === closing }) {
            let entry = extraDarkroomWindows.remove(at: idx)
            entry.workbench.closeAll()
            entry.model.cleanupStagedCropCacheDirectory()
            entry.model.clear(purgeCaches: true)
            WindowSyncManager.shared.unregister(entry.model)
            entry.window.contentView = nil
        }
    }

    private func openGlobalSingletonWorkbenchWindow(_ sheet: ActiveWorkbenchSheet, preferencesTab: PreferencesTab?) {
        if quickView.isKeyPanel {
            lastFocusedDarkroomModel = quickView.model
        } else if let key = NSApp.keyWindow {
            if key === window {
                lastFocusedDarkroomModel = model
            } else if let match = extraDarkroomWindows.first(where: { $0.window === key || $0.workbench.isWorkbenchWindow(key) }) {
                lastFocusedDarkroomModel = match.model
            }
        }
        if let tab = preferencesTab {
            model.activePreferencesTab = tab
        }
        model.openWorkbenchWindows.insert(sheet.windowKind)
        workbenchWindows.open(sheet, model: model)
    }

    @objc private func menuNewWindow() {
        let m = AppModel()
        let wm = WorkbenchWindowManager(model: m, isSecondaryWindow: true)
        m.windowManager = wm
        m.onOpenGlobalSingletonWindow = { [weak self] sheet, tab in
            self?.openGlobalSingletonWorkbenchWindow(sheet, preferencesTab: tab)
        }
        m.onOpenBundleInNewWindow = { [weak self] bundle, masks, rois, spots, title, displayState in
            self?.openWorkspaceInNewWindow(
                bundle: bundle,
                maskLayers: masks,
                rois: rois,
                spotRuns: spots,
                windowTitle: title,
                displayState: displayState
            )
        }
        WindowSyncManager.shared.register(m)
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: 820),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.title = "Fieldglass — Window \(extraDarkroomWindows.count + 2)"
        win.titlebarAppearsTransparent = true
        win.titleVisibility = .hidden
        win.backgroundColor = NSColor(srgbRed: 0x0B / 255, green: 0x0E / 255, blue: 0x13 / 255, alpha: 1)
        win.minSize = NSSize(width: 960, height: 620)
        win.isReleasedWhenClosed = false
        win.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        win.delegate = self
        win.contentView = makeResizableHostingView(ContentView(model: m))
        let offset = CGFloat((extraDarkroomWindows.count + 1) * 28)
        if let base = window?.frame {
            win.setFrameOrigin(NSPoint(x: base.minX + offset, y: max(40, base.minY - offset)))
        } else {
            win.center()
        }
        m.window = win
        extraDarkroomWindows.append((win, m, wm))
        NSApp.activate()
        win.makeKeyAndOrderFront(nil)
    }

    /// Spawns a fresh independent darkroom window pre-loaded with a cropped lossless 16-bit workspace
    /// (including cropped mask layers, translated ROIs, translated spots, active LUTs, and calibration).
    func openWorkspaceInNewWindow(
        bundle: ChannelBundle,
        maskLayers: [SegmentationMaskLayer],
        rois: [ImageJROI],
        spotRuns: [SpotiflowRun],
        windowTitle: String,
        displayState: CroppedWorkspaceDisplayState = CroppedWorkspaceDisplayState()
    ) {
        let m = AppModel()
        let wm = WorkbenchWindowManager(model: m, isSecondaryWindow: true)
        m.windowManager = wm
        m.onOpenGlobalSingletonWindow = { [weak self] sheet, tab in
            self?.openGlobalSingletonWorkbenchWindow(sheet, preferencesTab: tab)
        }
        m.onOpenBundleInNewWindow = { [weak self] b2, m2, r2, s2, t2, ds2 in
            self?.openWorkspaceInNewWindow(
                bundle: b2,
                maskLayers: m2,
                rois: r2,
                spotRuns: s2,
                windowTitle: t2,
                displayState: ds2
            )
        }
        WindowSyncManager.shared.register(m)
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1240, height: 800),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.title = windowTitle
        win.titlebarAppearsTransparent = true
        win.titleVisibility = .hidden
        win.backgroundColor = NSColor(srgbRed: 0x0B / 255, green: 0x0E / 255, blue: 0x13 / 255, alpha: 1)
        win.minSize = NSSize(width: 960, height: 620)
        win.isReleasedWhenClosed = false
        win.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        win.delegate = self
        win.contentView = makeResizableHostingView(ContentView(model: m))
        let offset = CGFloat((extraDarkroomWindows.count + 1) * 30)
        if let base = NSApp.keyWindow?.frame ?? window?.frame {
            win.setFrameOrigin(NSPoint(x: base.minX + offset, y: max(40, base.minY - offset)))
        } else {
            win.center()
        }
        m.window = win
        extraDarkroomWindows.append((win, m, wm))
        m.installCroppedWorkspace(
            bundle: bundle,
            maskLayers: maskLayers,
            rois: rois,
            spotRuns: spotRuns,
            title: windowTitle,
            displayState: displayState
        )
        NSApp.activate()
        win.makeKeyAndOrderFront(nil)
    }

    @objc private func menuToggleWindowSync() {
        WindowSyncManager.shared.toggleSync()
        let on = WindowSyncManager.shared.syncEnabled
        activeModel.flashStatus(on ? "Window Sync ON — pan, zoom & Z locked across \(WindowSyncManager.shared.liveWindowCount) windows" : "Window Sync OFF")
    }

    @objc private func menuSaveDataset() { activeModel.presentSaveDatasetPanel() }
    @objc private func menuSaveRegionDataset() {
        guard let ctx = activeModel.activeRegionContext else { return }
        activeModel.presentSaveDatasetPanel(cropRect: ctx.rect, suggestedTitle: ctx.title)
    }
    @objc private func menuSaveProject() { activeModel.presentSaveProjectPanel() }
    @objc private func menuOpenProject() { ensureDarkroomWindowVisible().presentOpenProjectPanel() }
    @objc private func menuOpenSampleDataset() { ensureDarkroomWindowVisible().openSampleDataset() }
    @objc private func menuSaveROIsAndMasksPackage() { activeModel.presentSaveROIsAndMasksPackagePanel() }
    @objc private func menuPreferences() {
        openGlobalSingletonWorkbenchWindow(.preferences, preferencesTab: nil)
    }
    @objc private func menuShortcuts() {
        openGlobalSingletonWorkbenchWindow(.shortcuts, preferencesTab: nil)
    }
    @objc private func menuToggleWorkspaceMode() { activeModel.toggleWorkspaceMode() }
    @objc private func menuPrevFolderImage() { activeModel.stepFolder(by: -1) }
    @objc private func menuNextFolderImage() { activeModel.stepFolder(by: 1) }
    @objc private func menuToggleCompactChannelCards() { activeModel.toggleCompactChannelCards() }
    /// Ensures a darkroom window is visible without stealing focus from an active secondary darkroom window.
    private func ensureDarkroomWindowVisible() -> AppModel {
        if let key = NSApp.keyWindow,
           let match = extraDarkroomWindows.first(where: { $0.window === key || $0.workbench.isWorkbenchWindow(key) }) {
            return match.model
        }
        showMainWindow()
        return model
    }

    @objc private func menuMaskManager() {
        ensureDarkroomWindowVisible().openMaskManager()
    }
    @objc private func menuSpotManager() {
        ensureDarkroomWindowVisible().openSpotManager()
    }
    @objc private func menuRunInstantRadialSymmetry() {
        ensureDarkroomWindowVisible().runInstantRadialSymmetryLayer()
    }
    @objc private func menuUndo() {
        if isEditingText,
           let um = (NSApp.keyWindow?.firstResponder as? NSTextView)?.undoManager,
           um.canUndo {
            NSApp.sendAction(Selector(("undo:")), to: nil, from: nil)
            return
        }
        if activeModel.canUndo {
            activeModel.performUndo()
        }
    }
    @objc private func menuRedo() {
        if isEditingText,
           let um = (NSApp.keyWindow?.firstResponder as? NSTextView)?.undoManager,
           um.canRedo {
            NSApp.sendAction(Selector(("redo:")), to: nil, from: nil)
            return
        }
        if activeModel.canRedo {
            activeModel.performRedo()
        }
    }

    // MARK: fieldglass:// URL scheme

    private func handleSchemeURL(_ url: URL) {
        let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let queryItems = comps?.queryItems ?? []
        let paths = queryItems
            .filter { $0.name == "path" }
            .compactMap(\.value)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .map(HeadlessCLI.resolve)
        let wantsSeams: Bool = queryItems
            .first(where: { $0.name == "seams" })?.value
            .map { ["1", "true", "yes"].contains($0.lowercased()) } ?? false
        let diffURL: URL? = queryItems
            .first(where: { $0.name == "diff" })?.value
            .flatMap { val -> URL? in
                let trimmed = val.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : HeadlessCLI.resolve(trimmed)
            }
        let recipeURL: URL? = queryItems
            .first(where: { $0.name == "recipe" })?.value
            .flatMap { val -> URL? in
                let trimmed = val.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : HeadlessCLI.resolve(trimmed)
            }
        let panelName: String? = queryItems
            .first(where: { $0.name == "panel" })?.value
            .flatMap { val -> String? in
                let trimmed = val.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                return trimmed.isEmpty ? nil : trimmed
            }
        let action = (url.host ?? comps?.path ?? "").lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/"))

        if action == "open", paths.isEmpty, let panelName, model.bundle != nil {
            showMainWindow()
            if wantsSeams, model.canShowSeams { model.showStitchSeams = true }
            if let recipeURL, FileManager.default.fileExists(atPath: recipeURL.path),
               let recipe = try? DisplayRecipe.load(from: recipeURL) {
                model.applyDisplayRecipe(recipe)
            }
            if let diffURL, FileManager.default.fileExists(atPath: diffURL.path) {
                model.loadExternalPartnerImage(url: diffURL, defaultMode: .difference)
            }
            model.openNamedWorkbenchPanel(panelName)
            return
        }

        guard !paths.isEmpty else {
            showError("fieldglass://\(action) needs at least one ?path=<percent-encoded path>")
            return
        }
        switch action {
        case "open":
            showMainWindow()
            model.pendingOpenWithSeams = wantsSeams
            model.pendingSchemeDiffURL = diffURL
            model.pendingSchemeRecipeURL = recipeURL
            model.pendingSchemePanel = panelName
            model.handleDroppedURLs(paths)
        case "quickview":
            quickView.show(urls: paths)
        case "open-stack":
            showMainWindow()
            model.pendingOpenWithSeams = wantsSeams
            model.pendingSchemeDiffURL = diffURL
            model.pendingSchemeRecipeURL = recipeURL
            model.pendingSchemePanel = panelName
            if paths.count == 1, paths[0].pathExtension.lowercased() == "fgproject" {
                model.openProjectSession(from: paths[0])
            } else if paths.count == 1 {
                let first = paths[0]
                Task { [weak self] in
                    let stack = await Task.detached(priority: .userInitiated) {
                        ChannelLoader.findSiblingChannelURLs(for: first)
                    }.value
                    self?.model.reload(urls: stack.isEmpty ? paths : stack)
                }
            } else {
                model.reload(urls: paths)
            }
        case "fiji":
            Task { [weak self] in
                let staged = await Task.detached(priority: .userInitiated) {
                    FijiBridge.stageFijiIncompatibleFiles(paths, expandDirectories: true)
                }.value
                FijiBridge.open(staged) { [weak self] message, isError in
                    if isError { self?.showError(message) }
                }
            }
        default:
            showError("Unknown Fieldglass URL action “\(action)”. Use open, quickview, open-stack or fiji.")
        }
    }

    private func showError(_ message: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Fieldglass"
        alert.informativeText = message
        NSApp.activate()
        alert.runModal()
    }

    // MARK: Menu bar companion

    private func installStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            let image = NSImage(systemSymbolName: "viewfinder.circle", accessibilityDescription: "Fieldglass")
            image?.isTemplate = true
            button.image = image
            button.toolTip = "Fieldglass — QuickView & darkroom"
        }
        let menu = NSMenu()
        let qv = add(menu, "QuickView Finder Selection", #selector(menuQuickViewFinder), "")
        qv.image = NSImage(systemSymbolName: "viewfinder", accessibilityDescription: nil)
        add(menu, "Open…", #selector(menuOpen), "o")
        add(menu, "Show Fieldglass Window", #selector(menuShowWindow), "")
        menu.addItem(.separator())
        let hotKeyMenu = NSMenu(title: "QuickView Hotkey")
        for preset in QuickViewHotKeyPreset.allCases {
            let item = add(hotKeyMenu, preset.title, #selector(menuSetHotKey(_:)), "")
            item.representedObject = preset.rawValue
        }
        let hotKeyItem = NSMenuItem(title: "QuickView Hotkey", action: nil, keyEquivalent: "")
        hotKeyItem.submenu = hotKeyMenu
        menu.addItem(hotKeyItem)
        menu.addItem(.separator())
        add(menu, "Set Fieldglass as Default for .tif / .tiff", #selector(menuSetDefaultTIFF), "")
        add(menu, "Restore Preview as Default for .tif / .tiff", #selector(menuRestorePreviewDefault), "")
        add(menu, "Open Selected in Fiji", #selector(menuFijiFinderSelection), "f", [.command, .shift])
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Fieldglass", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        item.menu = menu
        statusItem = item
    }

    @objc private func menuQuickViewFinder() { quickView.quickViewFinderSelection() }
    @objc private func menuShowWindow() { showMainWindow() }

    @objc private func menuFijiFinderSelection() {
        switch FinderBridge.currentSelection() {
        case .items(let urls):
            Task { [weak self] in
                let files = await Task.detached(priority: .userInitiated) {
                    FijiBridge.stageFijiIncompatibleFiles(urls, expandDirectories: true)
                }.value
                FijiBridge.open(files) { [weak self] message, isError in
                    if isError { self?.showError(message) }
                }
            }
        case .frontFolder:
            showError("Select one or more .tif/.tiff files in Finder first.")
        case .unavailable(let hint):
            showError(hint)
        }
    }

    @objc private func menuSetDefaultTIFF() {
        let bundleURL = Bundle.main.bundleURL
        guard bundleURL.pathExtension == "app", Bundle.main.bundleIdentifier != nil else {
            showError("Run Fieldglass from Fieldglass.app (scripts/build-app.sh) to register it as the default TIFF viewer.")
            return
        }
        Task { @MainActor [weak self] in
            do {
                try await NSWorkspace.shared.setDefaultApplication(at: bundleURL, toOpen: .tiff)
                let alert = NSAlert()
                alert.messageText = "Fieldglass is now the default for .tif / .tiff"
                alert.informativeText = "Double-clicking a TIFF in Finder now opens it in the Fieldglass darkroom. Right-click › Services › QuickView in Fieldglass gives an instant QuickView."
                NSApp.activate()
                alert.runModal()
            } catch {
                self?.showError("Could not set default app: \(error.localizedDescription)")
            }
        }
    }

    @objc private func menuRestorePreviewDefault() {
        guard let preview = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Preview") else {
            showError("Preview.app was not found.")
            return
        }
        Task { @MainActor [weak self] in
            do {
                try await NSWorkspace.shared.setDefaultApplication(at: preview, toOpen: .tiff)
            } catch {
                self?.showError("Could not restore Preview as default: \(error.localizedDescription)")
            }
        }
    }

    private var isDefaultTIFFApp: Bool {
        guard let current = NSWorkspace.shared.urlForApplication(toOpen: .tiff) else { return false }
        return current.standardizedFileURL.resolvingSymlinksInPath() == Bundle.main.bundleURL.standardizedFileURL.resolvingSymlinksInPath()
    }

    // MARK: Menu

    private func buildMainMenu() -> NSMenu {
        let main = NSMenu()

        // App menu
        let appMenu = NSMenu(title: "Fieldglass")
        appMenu.addItem(withTitle: "About Fieldglass", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        add(appMenu, "Settings…", #selector(menuPreferences), ",")
        appMenu.addItem(.separator())
        add(appMenu, "Set as Default for .tif / .tiff", #selector(menuSetDefaultTIFF), "")
        add(appMenu, "Install “fieldglass” CLI Tool…", #selector(menuInstallCLI), "")
        add(appMenu, "Copy MCP Server Config (Claude / Cursor / Antigravity)…", #selector(menuCopyMCPConfig), "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide Fieldglass", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = appMenu.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Fieldglass", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        addSubmenu(appMenu, to: main)

        // File
        let file = NSMenu(title: "File")
        add(file, "New Darkroom Window", #selector(menuNewWindow), "n")
        add(file, "Open Active Region in New Window", #selector(menuOpenRegionInNewWindow), "n", [.command, .shift])
        add(file, "Save Active Region as Dataset…", #selector(menuSaveRegionDataset), "", [])
        file.addItem(.separator())
        add(file, "Open…", #selector(menuOpen), "o")
        let recentSub = NSMenu(title: "Open Recent")
        recentSub.delegate = self
        openRecentMenu = recentSub
        let recentItem = NSMenuItem(title: "Open Recent", action: nil, keyEquivalent: "")
        recentItem.submenu = recentSub
        file.addItem(recentItem)
        add(file, "QuickView Finder Selection", #selector(menuQuickViewFinder), "")
        add(file, "Open Sample Dataset", #selector(menuOpenSampleDataset), "", [])
        file.addItem(.separator())
        add(file, "Load Sibling Channels", #selector(menuLoadSiblings), "l")
        add(file, "Compare with…", #selector(menuComparePartner), "d")
        add(file, "Open Spatial Bundle…", #selector(menuOpenSpatialBundle), "b", [.command, .shift])
        file.addItem(.separator())
        add(file, "Save Image / Dataset…", #selector(menuSaveDataset), "s")
        add(file, "Open Project…", #selector(menuOpenProject), "o", [.command, .control])
        add(file, "Save Project…", #selector(menuSaveProject), "s", [.command, .control])
        add(file, "Save ROIs + Masks Bundle…", #selector(menuSaveROIsAndMasksPackage), "", [])
        let recipeSub = NSMenu(title: "Display Recipe")
        add(recipeSub, "Lock Contrast Across FOVs", #selector(menuContrastLock), "k")
        recipeSub.addItem(.separator())
        add(recipeSub, "Save Display Recipe…", #selector(menuSaveRecipe), "s", [.command, .shift])
        add(recipeSub, "Apply Display Recipe…", #selector(menuApplyRecipe), "r", [.command, .option])
        add(recipeSub, "Copy Display Recipe JSON", #selector(menuCopyRecipe), "", [])
        let recipeItem = NSMenuItem(title: "Display Recipe", action: nil, keyEquivalent: "")
        recipeItem.submenu = recipeSub
        file.addItem(recipeItem)
        file.addItem(.separator())
        add(file, "Export…", #selector(menuExport), "e")
        add(file, "Quick Export Composite PNG…", #selector(menuQuickExport), "e", [.command, .shift])
        add(file, "Copy Composite", #selector(menuCopy), "c", [.command, .shift])
        file.addItem(.separator())
        add(file, "Open Active Stack in Fiji", #selector(menuFiji), "f", [.command, .shift])
        let fijiSub = NSMenu(title: "Fiji Companion")
        add(fijiSub, "Send Cropped ROI (16-bit Lossless) to Fiji", #selector(menuFijiCrop), "", [])
        add(fijiSub, "Refine Registration in Fiji BigWarp…", #selector(menuFijiBigWarp), "", [])
        fijiSub.addItem(.separator())
        add(fijiSub, "Import ImageJ ROIs (.roi / RoiSet.zip)…", #selector(menuImportROIs), "", [])
        add(fijiSub, "Export ImageJ RoiSet.zip…", #selector(menuExportROIs), "", [])
        fijiSub.addItem(.separator())
        add(fijiSub, "Install Fieldglass Bridge Plugin in Fiji…", #selector(menuToggleFijiBridge), "", [])
        let fijiItem = NSMenuItem(title: "Fiji Companion", action: nil, keyEquivalent: "")
        fijiItem.submenu = fijiSub
        file.addItem(fijiItem)
        file.addItem(.separator())
        file.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        addSubmenu(file, to: main)

        // Edit
        let edit = NSMenu(title: "Edit")
        add(edit, "Undo", #selector(menuUndo), "z")
        add(edit, "Redo", #selector(menuRedo), "z", [.command, .shift])
        edit.addItem(.separator())
        let cutItem = edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        cutItem.target = nil
        let copyItem = edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        copyItem.target = nil
        let pasteItem = edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        pasteItem.target = nil
        let selectAllItem = edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        selectAllItem.target = nil
        addSubmenu(edit, to: main)

        // View
        let view = NSMenu(title: "View")
        add(view, "Fit to Window", #selector(menuFit), "0", [])
        add(view, "Actual Size (1:1)", #selector(menuActualSize), "1")
        add(view, "Zoom In", #selector(menuZoomIn), "=", [])
        add(view, "Zoom Out", #selector(menuZoomOut), "-", [])
        add(view, "Previous Image in Folder", #selector(menuPrevFolderImage), String(UnicodeScalar(NSLeftArrowFunctionKey)!), [.option])
        add(view, "Next Image in Folder", #selector(menuNextFolderImage), String(UnicodeScalar(NSRightArrowFunctionKey)!), [.option])
        view.addItem(.separator())
        add(view, "Auto 1–99% All Channels", #selector(menuAutoAll), "a", [])
        add(view, "Smart Brightness (All Channels)", #selector(menuSmartAutoAll), "A", [.shift])
        add(view, "Full Range (All Channels)", #selector(menuFullAll), "F", [.shift])
        add(view, "Toggle Log γ 0.45", #selector(menuToggleLog), "l", [])
        add(view, "Cycle LUT", #selector(menuCycleLUT), "f", [])
        add(view, "Clip Overlay", #selector(menuToggleClip), "c", [])
        add(view, "Blink Raw / Stage", #selector(menuSpace), " ", [])
        view.addItem(.separator())
        add(view, "Split Channel Grid", #selector(menuSplitGrid), "g", [])
        add(view, "Scale Bar", #selector(menuScaleBar), "b", [])
        add(view, "Ruler & Line Profile", #selector(menuRuler), "r", [])
        add(view, "Crop / Region Box", #selector(menuCanvasROI), "x", [])
        add(view, "Segmentation Masks", #selector(menuMasks), "m", [])
        add(view, "Spot Overlay", #selector(menuSpots), "o", [])
        add(view, "Stitching Seams", #selector(menuSeams), "s", [])
        view.addItem(.separator())
        let compareSub = NSMenu(title: "Compare & Spatial")
        add(compareSub, "Wipe", #selector(menuWipe), "w", [])
        add(compareSub, "Residual / Difference", #selector(menuDiff), "d", [])
        add(compareSub, "Anaglyph (Cyan / Magenta)", #selector(menuAnaglyph), "", [])
        add(compareSub, "Partner Overlay", #selector(menuPartnerOverlay), "", [])
        compareSub.addItem(.separator())
        add(compareSub, "Registration Error Heatmap", #selector(menuErrorHeatmap), "", [])
        add(compareSub, "Dual-Mask Disagreement", #selector(menuDualMask), "", [])
        add(compareSub, "Spatial Transcript Points", #selector(menuSpatialPoints), "", [])
        compareSub.addItem(.separator())
        add(compareSub, "Spatial Imaging…", #selector(menuSpatialWorkbench), "x", [.command, .option])
        let compareItem = NSMenuItem(title: "Compare & Spatial", action: nil, keyEquivalent: "")
        compareItem.submenu = compareSub
        view.addItem(compareItem)

        let stackSub = NSMenu(title: "Z-Stack & Time")
        add(stackSub, "Previous Z Slice", #selector(menuZPrev), "[", [])
        add(stackSub, "Next Z Slice", #selector(menuZNext), "]", [])
        add(stackSub, "Previous Time Frame", #selector(menuTPrev), "{", [.shift])
        add(stackSub, "Next Time Frame", #selector(menuTNext), "}", [.shift])
        add(stackSub, "Max Intensity Projection (MIP)", #selector(menuMIP), "p", [])
        add(stackSub, "Play Z / T", #selector(menuCine), "\\", [])
        stackSub.addItem(.separator())
        add(stackSub, "3D Orthogonal Z-View…", #selector(menuZOrtho), "z", [.command, .option])
        let stackItem = NSMenuItem(title: "Z-Stack & Time", action: nil, keyEquivalent: "")
        stackItem.submenu = stackSub
        view.addItem(stackItem)
        view.addItem(.separator())
        add(view, "Pixel Grid at ≥ 800%", #selector(menuPixelGrid), "", [])
        add(view, "Peak-Preserving Downsampling (Max Mip)", #selector(menuPeakMip), "", [])
        add(view, "Simple Mode", #selector(menuToggleWorkspaceMode), "e", [.command, .option])
        add(view, "Compact Channel Cards", #selector(menuToggleCompactChannelCards), "l", [.command, .option])
        add(view, "Clean View (Hide Panels)", #selector(menuCleanView), "\t", [])
        add(view, "Image Info", #selector(menuProvenance), "i", [])
        view.addItem(.separator())
        let fullScreen = view.addItem(withTitle: "Enter Full Screen", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        fullScreen.keyEquivalentModifierMask = [.command, .control]
        addSubmenu(view, to: main)

        // Analyze (All interactive measurement, managers & segmentation — works on any file)
        let analyze = NSMenu(title: "Analyze")
        add(analyze, "ROI Manager…", #selector(menuROIManager), "r", [.command, .shift])
        add(analyze, "Masks & Cellpose Manager…", #selector(menuMaskManager), "m", [.command, .shift])
        add(analyze, "Spots & RS-FISH…", #selector(menuSpotManager), "o", [.command, .shift])
        add(analyze, "Spot PSF & Overlap…", #selector(menuSpotiflowInvestigator), "o", [.command, .option])
        add(analyze, "Run Spotiflow Batch…", #selector(menuRunSpotiflow), "", [])
        add(analyze, "Import Spots CSV…", #selector(menuLoadSpotiflowCSV), "", [])
        add(analyze, "Analysis Studio (Threshold & Colocalization)…", #selector(menuAnalysisStudio), "t", [.command, .shift])
        add(analyze, "Spatial Compartments…", #selector(menuSpatialCompartments), "k", [.command, .option])
        analyze.addItem(.separator())
        add(analyze, "Add Selection to ROI Manager", #selector(menuAddSelectionToROI), "t", [])
        add(analyze, "Measure ROIs", #selector(menuMeasureROIs), "m", [.command, .option])
        add(analyze, "Find Spots (DoG + Radial Symmetry)", #selector(menuRunInstantRadialSymmetry), "", [])
        add(analyze, "Run Cellpose / SAM…", #selector(menuRunCellpose), "c", [.command, .option])
        add(analyze, "Toggle Live Threshold Overlay", #selector(menuToggleThreshold), "", [])
        add(analyze, "9×9 Raw Pixel Matrix", #selector(menuPixelMatrix), "", [])
        analyze.addItem(.separator())
        let borderSub = NSMenu(title: "Black Stitch Borders")
        add(borderSub, "Preview Black Border Trim", #selector(menuPreviewBlackBorderTrim), "", [])
        add(borderSub, "Trim Black Borders in New Window", #selector(menuTrimBlackBordersInNewWindow), "", [])
        let borderItem = NSMenuItem(title: "Black Stitch Borders", action: nil, keyEquivalent: "")
        borderItem.submenu = borderSub
        analyze.addItem(borderItem)
        let zProjSub = NSMenu(title: "Z-Projection Mode")
        for kind in ZProjectionKind.allCases {
            let mi = add(zProjSub, kind.rawValue, #selector(menuSelectZProjection(_:)), "", [])
            mi.representedObject = kind.rawValue
        }
        let zProjItem = NSMenuItem(title: "Z-Projection Mode", action: nil, keyEquivalent: "")
        zProjItem.submenu = zProjSub
        analyze.addItem(zProjItem)
        addSubmenu(analyze, to: main)

        // DIPS (DIPS Studio Handoff, Quick Runner & QC Inspectors — zero duplication with Analyze/View)
        let dips = NSMenu(title: "DIPS")
        add(dips, "Open Dataset in DIPS Studio…", #selector(menuOpenInDIPSStudio), "", [])
        add(dips, "Quick Pipeline Runner…", #selector(menuRunDIPS), "d", [.command, .shift])
        dips.addItem(.separator())
        add(dips, "Stitch Graph & Seam Inspector…", #selector(menuStitchInspector), "s", [.command, .option])
        add(dips, "Process Correction QC (FFC & CA)…", #selector(menuProcessInspector), "p", [.command, .option])
        add(dips, "Raw .ims Tile Grid…", #selector(menuIMSTileGrid), "i", [.command, .option])
        dips.addItem(.separator())
        add(dips, "Jump to Worst Stitching Seam", #selector(menuWorstSeam), "", [])
        add(dips, "Clear Cell Selection", #selector(menuClearCell), "", [])
        addSubmenu(dips, to: main)

        // Channels
        let channels = NSMenu(title: "Channels")
        for i in 1...AppModel.maxChannels {
            let key = i <= 9 ? "\(i)" : ""
            let item = add(channels, "Toggle Channel \(i)", #selector(menuToggleChannel(_:)), key, [])
            item.tag = i - 1
        }
        channels.addItem(.separator())
        for i in 1...AppModel.maxChannels {
            let key = i <= 9 ? "\(i)" : ""
            let item = add(channels, "Solo Channel \(i)", #selector(menuSoloChannel(_:)), key, key.isEmpty ? [] : [.option])
            item.tag = i - 1
        }
        addSubmenu(channels, to: main)

        // Window
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        add(windowMenu, "Show Fieldglass Window", #selector(menuShowWindow), "")
        add(windowMenu, "Synchronize All Windows (Pan · Zoom · Z)", #selector(menuToggleWindowSync), "y", [.command, .shift])
        windowMenu.addItem(.separator())
        windowMenu.addItem(withTitle: "Bring All to Front", action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
        addSubmenu(windowMenu, to: main)
        NSApp.windowsMenu = windowMenu

        // Help
        let helpMenu = NSMenu(title: "Help")
        add(helpMenu, "Keyboard Shortcuts & Gestures…", #selector(menuShortcuts), "/")
        addSubmenu(helpMenu, to: main)
        NSApp.helpMenu = helpMenu

        return main
    }

    private func addSubmenu(_ menu: NSMenu, to main: NSMenu) {
        let item = NSMenuItem(title: menu.title, action: nil, keyEquivalent: "")
        item.submenu = menu
        main.addItem(item)
    }

    @discardableResult
    private func add(_ menu: NSMenu, _ title: String, _ action: Selector, _ key: String,
                     _ mods: NSEvent.ModifierFlags = [.command]) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = mods
        item.target = self
        menu.addItem(item)
        return item
    }

    @objc private func menuOpen() {
        ensureDarkroomWindowVisible().presentOpenPanel()
    }
    @objc private func menuComparePartner() {
        ensureDarkroomWindowVisible().presentComparePartnerPanel()
    }
    @objc private func menuOpenSpatialBundle() {
        ensureDarkroomWindowVisible().presentOpenSpatialBundlePanel()
    }
    @objc private func menuAnaglyph() { activeModel.toggleCompare(.anaglyph) }
    @objc private func menuPartnerOverlay() { activeModel.toggleCompare(.partnerOverlay) }
    @objc private func menuErrorHeatmap() { activeModel.toggleRegistrationErrorHeatmap() }
    @objc private func menuDualMask() { activeModel.toggleDualMaskOverlay() }
    @objc private func menuSpatialPoints() { activeModel.toggleSpatialPoints() }
    @objc private func menuSpatialWorkbench() {
        ensureDarkroomWindowVisible().openSpatialWorkbench()
    }
    @objc private func menuExport() {
        if quickView.isKeyPanel {
            activeModel.presentQuickExportPNGPanel()
        } else {
            ensureDarkroomWindowVisible().presentExportPanel()
        }
    }
    @objc private func menuQuickExport() { activeModel.presentQuickExportPNGPanel() }
    @objc private func menuOpenRecentFile(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String,
              let item = RecentItemsStore.loadFiles().first(where: { $0.id == id }) else { return }
        ensureDarkroomWindowVisible().openRecent(item)
    }
    @objc private func menuOpenRecentProject(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String,
              let item = RecentItemsStore.loadProjects().first(where: { $0.id == id }) else { return }
        ensureDarkroomWindowVisible().openRecentProject(item)
    }
    @objc private func menuOpenRecentFolder(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String,
              let folder = RecentItemsStore.loadFolders().first(where: { $0.path == path }) else { return }
        ensureDarkroomWindowVisible().openRecentFolder(folder, browseInPanel: false)
    }
    @objc private func menuClearRecent() {
        activeModel.clearRecentItems()
        model.reloadRecentItemsFromStore()
        quickView.model.reloadRecentItemsFromStore()
        for extra in extraDarkroomWindows {
            extra.model.reloadRecentItemsFromStore()
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === openRecentMenu else { return }
        menu.removeAllItems()
        let projects = RecentItemsStore.loadProjects()
        let files = RecentItemsStore.loadFiles()
        let folders = RecentItemsStore.loadFolders()
        if projects.isEmpty && files.isEmpty && folders.isEmpty {
            let empty = NSMenuItem(title: "No Recent Files, Projects or Folders", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
            return
        }
        if !projects.isEmpty {
            let header = NSMenuItem(title: "Recent Projects (.fgproject)", action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)
            for item in projects.prefix(6) {
                let mi = NSMenuItem(title: "📦 \(item.title)  (\(item.detailBadge))", action: #selector(menuOpenRecentProject(_:)), keyEquivalent: "")
                mi.target = self
                mi.representedObject = item.id
                menu.addItem(mi)
            }
            if !files.isEmpty || !folders.isEmpty { menu.addItem(.separator()) }
        }
        for item in files.prefix(10) {
            let mi = NSMenuItem(title: "\(item.title)  (\(item.formatBadge))", action: #selector(menuOpenRecentFile(_:)), keyEquivalent: "")
            mi.target = self
            mi.representedObject = item.id
            menu.addItem(mi)
        }
        if !folders.isEmpty {
            if !files.isEmpty { menu.addItem(.separator()) }
            let header = NSMenuItem(title: "Recent Folders", action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)
            for folder in folders.prefix(6) {
                let mi = NSMenuItem(title: "📁 \(folder.name) — \(folder.parentPath)", action: #selector(menuOpenRecentFolder(_:)), keyEquivalent: "")
                mi.target = self
                mi.representedObject = folder.path
                menu.addItem(mi)
            }
        }
        menu.addItem(.separator())
        let clear = NSMenuItem(title: "Clear Menu", action: #selector(menuClearRecent), keyEquivalent: "")
        clear.target = self
        menu.addItem(clear)
    }
    @objc private func menuContrastLock() { activeModel.toggleContrastLock() }
    @objc private func menuSaveRecipe() { activeModel.presentSaveRecipePanel() }
    @objc private func menuApplyRecipe() { activeModel.presentApplyRecipePanel() }
    @objc private func menuCopyRecipe() { activeModel.copyRecipeToPasteboard() }
    @objc private func menuCopyMCPConfig() {
        let cfg = FieldglassMCPServer.sampleClientConfigJSON()
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(cfg, forType: .string)
        activeModel.flashStatus("Copied MCP server config JSON (paste into Claude Desktop, Cursor, or .mcp.json)")
    }

    @objc private func menuRunCellpose() {
        ensureDarkroomWindowVisible().openCellposeForActiveRegion(restrictToROI: false)
    }

    @objc private func menuInstallCLI() {
        let fm = FileManager.default
        let appBinary = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/Fieldglass").path
        let exe = fm.isExecutableFile(atPath: appBinary)
            ? appBinary
            : (Bundle.main.executableURL?.path ?? appBinary)
        let targetDir = fm.fileExists(atPath: "/opt/homebrew/bin") ? "/opt/homebrew/bin" : "/usr/local/bin"
        let linkPath = "\(targetDir)/fieldglass"
        do {
            if (try? fm.attributesOfItem(atPath: linkPath)) != nil {
                try fm.removeItem(atPath: linkPath)
            }
            try fm.createSymbolicLink(atPath: linkPath, withDestinationPath: exe)
            let alert = NSAlert()
            alert.messageText = "Installed CLI tool at \(linkPath)"
            alert.informativeText = "You can now run `fieldglass image.ims`, `fieldglass --export out.png --grid --mip --scale-bar image.ims`, or `fieldglass --help` from Terminal."
            NSApp.activate()
            alert.runModal()
        } catch {
            showError("Could not link \(linkPath): \(error.localizedDescription)\nRun: ln -sf '\(exe)' '\(linkPath)'")
        }
    }
    @objc private func menuCopy() { activeModel.copyCompositeToPasteboard() }
    @objc private func menuFiji() { activeModel.openActiveInFiji() }
    @objc private func menuFijiCrop() { activeModel.sendActiveRegionToFiji() }
    @objc private func menuFijiBigWarp() { activeModel.launchFijiBigWarp() }
    @objc private func menuImportROIs() { activeModel.presentImportROIPanel() }
    @objc private func menuExportROIs() { activeModel.presentExportRoiSetPanel() }
    @objc private func menuToggleFijiBridge() {
        if activeModel.fijiAutoRunInstalled {
            activeModel.uninstallFijiBridgePlugin()
        } else {
            activeModel.installFijiBridgePlugin()
        }
    }
    @objc private func menuLoadSiblings() { activeModel.loadSiblingStack() }
    @objc private func menuActualSize() { activeModel.actualSize() }

    /// Floating workbench windows that forward universal canvas, view, channel & hyperstack shortcuts.
    /// Excludes Preferences, Pipeline Runner, and Shortcuts (where users type filters or edit paths/commands;
    /// `Esc`, `⌘Z`, `⇧⌘Z`, `⌘.`, `⌘↩` still work there).
    private func supportsFloatingWorkbenchShortcuts(_ kind: WorkbenchWindowKind) -> Bool {
        kind != .preferences && kind != .runner && kind != .shortcuts
    }

    private var activeWorkbenchWindowKind: WorkbenchWindowKind? {
        guard let key = NSApp.keyWindow else { return nil }
        if let k = workbenchWindows.kind(for: key) { return k }
        return extraDarkroomWindows.compactMap { $0.workbench.kind(for: key) }.first
    }

    /// Unified key-down router invoked by `mainKeyMonitor` (and directly testable with a synthetic key window).
    func handleLocalKeyDownEvent(_ event: NSEvent, keyWindowOverride: NSWindow? = nil) -> NSEvent? {
        let effectiveKey = keyWindowOverride ?? NSApp.keyWindow
        guard NSApp.modalWindow == nil, effectiveKey?.attachedSheet == nil else { return event }

        let editing = isEditingText(in: effectiveKey)
        let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let nonShiftMods = mods.intersection([.command, .control, .option])
        let rawChars = event.charactersIgnoringModifiers ?? ""
        let lowerChars = rawChars.lowercased()

        // Universal ⌘Z / ⇧⌘Z Undo & Redo across ALL windows (darkroom, secondary darkrooms,
        // QuickView, and every floating workbench window). Defer to NSTextView ONLY if its own
        // undoManager actually has text edits to undo/redo!
        if lowerChars == "z", (mods == [.command] || mods == [.command, .shift]) {
            let isRedo = mods.contains(.shift)
            if editing,
               let um = (effectiveKey?.firstResponder as? NSTextView)?.undoManager {
                if isRedo ? um.canRedo : um.canUndo {
                    return event
                }
            }
            let target: AppModel = {
                if let k = effectiveKey,
                   let extra = extraDarkroomWindows.first(where: { $0.window === k || $0.workbench.isWorkbenchWindow(k) }) {
                    return extra.model
                }
                return activeModel
            }()
            if isRedo {
                if target.canRedo {
                    target.performRedo()
                    return nil
                }
            } else {
                if target.canUndo {
                    target.performUndo()
                    return nil
                }
            }
            return event
        }

        // Esc while editing text: dispatch cancelOperation so SwiftUI `.onExitCommand` fires cleanly,
        // then restore the canvas responder on darkroom windows (or blur elsewhere) so ROI keys keep working.
        if event.keyCode == 53, editing {
            NSApp.sendAction(#selector(NSResponder.cancelOperation(_:)), to: nil, from: nil)
            if effectiveKey === window {
                effectiveKey?.makeFirstResponder(model.canvas)
            } else if let extra = extraDarkroomWindows.first(where: { $0.window === effectiveKey }) {
                effectiveKey?.makeFirstResponder(extra.model.canvas)
            } else {
                effectiveKey?.makeFirstResponder(nil)
            }
            return nil
        }
        guard !editing else { return event }
        guard let key = effectiveKey else { return event }

        // `?` opens the app-wide singleton Shortcuts overlay.
        if rawChars == "?", nonShiftMods.isEmpty {
            openGlobalSingletonWorkbenchWindow(.shortcuts, preferencesTab: nil)
            return nil
        }

        let ownerWindow: NSWindow?
        let ownerModel: AppModel
        let ownerWorkbench: WorkbenchWindowManager?
        if keyWindowOverride == nil && quickView.isKeyPanel {
            ownerWindow = quickView.hudPanel
            ownerModel = quickView.model
            ownerWorkbench = nil
        } else if let extra = extraDarkroomWindows.first(where: { $0.window === key || $0.workbench.isWorkbenchWindow(key) }) {
            ownerWindow = extra.window
            ownerModel = extra.model
            ownerWorkbench = extra.workbench
        } else {
            ownerWindow = window
            ownerModel = model
            ownerWorkbench = workbenchWindows
        }

        // Spacebar: during any active draw/ruler/crop/landmark mode, Space strictly activates temporary pan
        // (NEVER fires Blink or closes QuickView!). Outside draw tools, suppress key-repeat strobing!
        if event.keyCode == 49, nonShiftMods.isEmpty {
            if ownerModel.hasActiveDrawTool {
                ownerModel.isSpacePanning = true
                ownerModel.canvas?.refreshCanvasCursor()
                return nil
            }
            if event.isARepeat { return nil }
        }

        // Universal ⌘= / ⌘+ / ⌘- zoom support (in addition to unshifted = / -).
        if mods == [.command] || mods == [.command, .shift] {
            if rawChars == "=" || rawChars == "+" {
                if ownerModel.bundle != nil { ownerModel.zoomStep(in: true); return nil }
            } else if rawChars == "-" {
                if ownerModel.bundle != nil { ownerModel.zoomStep(in: false); return nil }
            }
        }

        // Esc handling: LoadingOverlay cancel takes absolute top priority!
        if event.keyCode == 53 {
            if ownerModel.isLoading {
                ownerModel.cancelLoad()
                return nil
            }
            if let wb = ownerWorkbench, let kind = wb.kind(for: key) {
                let isDrawToolHost = (kind == .roiManager || kind == .maskManager || kind == .spotManager || kind == .analysisStudio || kind == .spatialCompanion)
                if isDrawToolHost, ownerModel.cancelActiveDrawToolOnly() {
                    return nil
                }
                wb.close(kind)
                return nil
            }
            guard key === ownerWindow, key.attachedSheet == nil else { return event }
            if ownerModel.errorMessage != nil {
                ownerModel.dismissError()
                return nil
            }
            return ownerModel.escapeAction() ? nil : event
        }

        // Unified floating workbench shortcut forwarding (all non-modal floating windows except Preferences & Pipeline Runner).
        if let wb = ownerWorkbench, let kind = wb.kind(for: key) {
            if handleFloatingWorkbenchKeyEvent(event, ownerModel: ownerModel, ownerWorkbench: wb, kind: kind, isEditing: editing) {
                return nil
            }
        }

        // Darkroom non-editing keyboard fallbacks (work even when SwiftUI sidebar/toolbar has focus instead of Metal canvas):
        if key === ownerWindow, nonShiftMods.isEmpty {
            // Return / Enter: commit active polygon (>=3 vertices) or multi-point ROI.
            if mods.isEmpty, (event.keyCode == 36 || event.keyCode == 76) {
                if ownerModel.activePolygonPoints.count >= 3 {
                    ownerModel.commitActivePolygonROI()
                    return nil
                }
                if !ownerModel.activeMultiPoints.isEmpty {
                    ownerModel.commitActiveMultiPointROI()
                    return nil
                }
            }
            // Delete / Forward Delete: pop last active ROI vertex, else delete visible selected managed ROI(s).
            if mods.isEmpty, (event.keyCode == 51 || event.keyCode == 117) {
                if ownerModel.popLastActiveROIVertex() {
                    return nil
                }
                if ownerModel.showManagedROIs, !ownerModel.visibleSelectedROIIDs.isEmpty {
                    ownerModel.deleteSelectedManagedROI()
                    return nil
                }
            }
            // Arrow / Shift+Arrow: nudge visible selected ROI(s) by 1 px / 10 px.
            if ownerModel.showManagedROIs, !ownerModel.visibleSelectedROIIDs.isEmpty,
               (mods.isEmpty || mods == [.shift]) {
                let step: Double = mods.contains(.shift) ? 10.0 : 1.0
                switch event.keyCode {
                case 123: ownerModel.nudgeSelectedROIs(dx: -step, dy: 0); return nil
                case 124: ownerModel.nudgeSelectedROIs(dx: step, dy: 0); return nil
                case 125: ownerModel.nudgeSelectedROIs(dx: 0, dy: step); return nil
                case 126: ownerModel.nudgeSelectedROIs(dx: 0, dy: -step); return nil
                default: break
                }
            }
            // Plain ← / → folder & drop-queue browsing in BOTH Simple & Advanced Mode whenever no visible ROI/draw/landmark mode is active!
            if mods.isEmpty, (event.keyCode == 123 || event.keyCode == 124),
               ownerModel.visibleSelectedROIIDs.isEmpty,
               ownerModel.roiDrawTool == .none,
               !ownerModel.isPlacingLandmark,
               ownerModel.folderTIFFs.count > 1 {
                ownerModel.stepFolder(by: event.keyCode == 123 ? -1 : 1)
                return nil
            }
            // Main/secondary darkroom fallback for Shift+= (`+`) and unshifted `=` when canvas isn't first responder.
            if (rawChars == "=" || rawChars == "+"), ownerModel.bundle != nil {
                ownerModel.zoomStep(in: true)
                return nil
            }
        }
        return event
    }

    /// Unified keyboard router for ALL non-modal floating workbench windows.
    /// Checks context-local keys first, then universal canvas/view/channel/hyperstack shortcuts.
    /// Keeps `Tab` strictly darkroom-only so macOS keyboard focus navigation in floating windows still works.
    private func handleFloatingWorkbenchKeyEvent(
        _ event: NSEvent,
        ownerModel: AppModel,
        ownerWorkbench: WorkbenchWindowManager,
        kind: WorkbenchWindowKind,
        isEditing: Bool
    ) -> Bool {
        _ = ownerWorkbench
        guard !isEditing, supportsFloatingWorkbenchShortcuts(kind) else { return false }

        let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let nonShiftMods = mods.intersection([.command, .control, .option])
        let rawChars = event.charactersIgnoringModifiers ?? ""
        let lowerChars = rawChars.lowercased()
        let hasBundle = ownerModel.bundle != nil

        // Option-modified universal shortcuts (⌥1–9 Solo channel, ⌥←/⌥→ Folder browse)
        if mods == [.option] {
            if hasBundle, let n = Int(lowerChars), (1...9).contains(n) {
                ownerModel.solo(n - 1)
                return true
            }
            if event.keyCode == 123, ownerModel.folderTIFFs.count > 1 {
                ownerModel.stepFolder(by: -1)
                return true
            }
            if event.keyCode == 124, ownerModel.folderTIFFs.count > 1 {
                ownerModel.stepFolder(by: 1)
                return true
            }
            return false
        }

        guard nonShiftMods.isEmpty else { return false }

        // 1. Context-local shortcuts (checked before universal canvas shortcuts)
        switch kind {
        case .roiManager:
            if ownerModel.showManagedROIs, !ownerModel.visibleSelectedROIIDs.isEmpty {
                let step: Double = mods.contains(.shift) ? 10.0 : 1.0
                switch event.keyCode {
                case 123: ownerModel.nudgeSelectedROIs(dx: -step, dy: 0); return true
                case 124: ownerModel.nudgeSelectedROIs(dx: step, dy: 0); return true
                case 125: ownerModel.nudgeSelectedROIs(dx: 0, dy: step); return true
                case 126: ownerModel.nudgeSelectedROIs(dx: 0, dy: -step); return true
                default: break
                }
                if mods.isEmpty, (event.keyCode == 51 || event.keyCode == 117) {
                    ownerModel.deleteSelectedManagedROI()
                    return true
                }
            }
            if mods.isEmpty, hasBundle {
                switch lowerChars {
                case "t": ownerModel.addCurrentSelectionToROIManager(); return true
                case "r": ownerModel.toggleRulerMode(); return true
                case "x": ownerModel.toggleSpotROIMode(autoOpenInvestigator: false); return true
                default: break
                }
            }
        case .spotManager:
            if mods.isEmpty, (event.keyCode == 123 || event.keyCode == 124) {
                let delta = (event.keyCode == 123 ? -1 : 1)
                if ownerModel.activeSpotInvestigatorListTabIsOverlap {
                    ownerModel.spotOverlapClusterStepDelta = delta
                    ownerModel.spotOverlapClusterStepSignal &+= 1
                    return true
                }
                if ownerModel.stepSelectedSpot(by: delta) {
                    return true
                }
            }
        case .zOrtho:
            if mods.isEmpty {
                if rawChars == "[" {
                    ownerModel.zOrthoStepDelta = -1
                    ownerModel.zOrthoStepSignal &+= 1
                    return true
                }
                if rawChars == "]" {
                    ownerModel.zOrthoStepDelta = 1
                    ownerModel.zOrthoStepSignal &+= 1
                    return true
                }
            }
        default:
            break
        }

        // 2. Universal Canvas / View / Channel / Compare / Hyperstack shortcuts
        guard hasBundle else { return false }

        if mods == [.shift] {
            if lowerChars == "a" { ownerModel.smartBrightnessAll(); return true }
            if lowerChars == "f" { ownerModel.toggleFullWindowAll(); return true }
            if rawChars == "{" || rawChars == "[" {
                if ownerModel.bundle?.stackDimensions?.hasT == true {
                    ownerModel.stepT(-1)
                    return true
                }
                return false
            }
            if rawChars == "}" || rawChars == "]" {
                if ownerModel.bundle?.stackDimensions?.hasT == true {
                    ownerModel.stepT(1)
                    return true
                }
                return false
            }
            if rawChars == "+" || rawChars == "=" {
                ownerModel.zoomStep(in: true)
                return true
            }
            return false
        }

        guard mods.isEmpty else { return false }

        if let n = Int(lowerChars), (1...9).contains(n) {
            ownerModel.toggleVisibility(n - 1)
            return true
        }
        if event.keyCode == 49 {
            if !event.isARepeat, !ownerModel.hasActiveDrawTool, ownerModel.canSpaceBlink {
                ownerModel.spaceAction()
                return true
            }
            return false
        }

        switch lowerChars {
        case "0": ownerModel.fit(); return true
        case "=", "+": ownerModel.zoomStep(in: true); return true
        case "-": ownerModel.zoomStep(in: false); return true
        case "a": ownerModel.autoWindowAll(); return true
        case "l": ownerModel.toggleLogGamma(); return true
        case "f": ownerModel.cycleLUT(); return true
        case "c": ownerModel.toggleClipOverlay(); return true
        case "m": ownerModel.toggleMasks(); return true
        case "o": ownerModel.toggleSpots(); return true
        case "s": ownerModel.toggleSeams(); return true
        case "b": ownerModel.toggleScaleBar(); return true
        case "g": ownerModel.toggleSplitGrid(); return true
        case "i":
            if ownerModel.cleanView { ownerModel.setCleanView(false) }
            ownerModel.showProvenancePopover.toggle()
            return true
        case "w": ownerModel.toggleCompare(.wipe); return true
        case "d": ownerModel.toggleCompare(.difference); return true
        case "[":
            if ownerModel.bundle?.stackDimensions?.hasZ == true { ownerModel.stepZ(-1); return true }
            return false
        case "]":
            if ownerModel.bundle?.stackDimensions?.hasZ == true { ownerModel.stepZ(1); return true }
            return false
        case "p":
            if ownerModel.bundle?.stackDimensions?.hasZ == true, !ownerModel.isMIPComputing {
                ownerModel.toggleMIP()
                return true
            }
            return false
        case "\\":
            if ownerModel.canPlayCine { ownerModel.toggleCine(); return true }
            return false
        case "r":
            guard kind != .exportStudio else { return false }
            ownerModel.toggleRulerMode(); return true
        case "x":
            guard kind != .exportStudio else { return false }
            ownerModel.toggleSpotROIMode(autoOpenInvestigator: false); return true
        case "t": ownerModel.addCurrentSelectionToROIManager(); return true
        default:
            return false
        }
    }

    /// Plain-key (non-Command/Control) actions: active in darkrooms, QuickView, and non-modal floating
    /// workbench windows (never while typing in a text field, Preferences, or Pipeline Runner).
    private func plainKey(_ body: (AppModel) -> Void) {
        guard !isEditingText, canHandleCanvasShortcutsInKeyWindow else { return }
        body(activeModel)
    }

    private var isMainOrQuickViewKey: Bool {
        let key = NSApp.keyWindow
        let isDarkroom = (key === window) || extraDarkroomWindows.contains { $0.window === key }
        return (isDarkroom || quickView.isKeyPanel) && key?.sheetParent == nil && key?.attachedSheet == nil
    }

    private var canHandleCanvasShortcutsInKeyWindow: Bool {
        if isMainOrQuickViewKey { return true }
        guard let key = NSApp.keyWindow, key.sheetParent == nil, key.attachedSheet == nil else { return false }
        guard let kind = activeWorkbenchWindowKind else { return false }
        return supportsFloatingWorkbenchShortcuts(kind)
    }

    @objc private func menuFit() { plainKey { $0.fit() } }
    @objc private func menuZoomIn() { plainKey { $0.zoomStep(in: true) } }
    @objc private func menuZoomOut() { plainKey { $0.zoomStep(in: false) } }
    @objc private func menuAutoAll() { plainKey { $0.autoWindowAll() } }
    @objc private func menuSmartAutoAll() { plainKey { $0.smartBrightnessAll() } }
    @objc private func menuFullAll() { plainKey { $0.toggleFullWindowAll() } }
    @objc private func menuToggleLog() { plainKey { $0.toggleLogGamma() } }
    @objc private func menuCycleLUT() { plainKey { $0.cycleLUT() } }
    @objc private func menuToggleClip() { plainKey { $0.toggleClipOverlay() } }
    @objc private func menuSpace() { plainKey { $0.spaceAction() } }
    @objc private func menuCleanView() {
        guard !isEditingText, isMainOrQuickViewKey else { return }
        activeModel.toggleCleanView()
    }
    @objc private func menuProvenance() {
        plainKey {
            guard $0.bundle != nil else { return }
            if $0.cleanView { $0.setCleanView(false) }
            $0.showProvenancePopover.toggle()
        }
    }
    @objc private func menuMasks() { plainKey { $0.toggleMasks() } }
    @objc private func menuZPrev() { plainKey { $0.stepZ(-1) } }
    @objc private func menuZNext() { plainKey { $0.stepZ(1) } }
    @objc private func menuTPrev() { plainKey { $0.stepT(-1) } }
    @objc private func menuTNext() { plainKey { $0.stepT(1) } }
    @objc private func menuMIP() { plainKey { $0.toggleMIP() } }
    @objc private func menuCine() { plainKey { $0.toggleCine() } }
    @objc private func menuScaleBar() { plainKey { $0.toggleScaleBar() } }
    @objc private func menuRuler() { plainKey { $0.toggleRulerMode() } }
    @objc private func menuCanvasROI() { plainKey { $0.toggleSpotROIMode(autoOpenInvestigator: false) } }
    @objc private func menuSplitGrid() { plainKey { $0.toggleSplitGrid() } }
    @objc private func menuZOrtho() {
        ensureDarkroomWindowVisible().openZOrthoForSelectedCell()
    }
    @objc private func menuWipe() { plainKey { $0.toggleCompare(.wipe) } }
    @objc private func menuDiff() { plainKey { $0.toggleCompare(.difference) } }
    @objc private func menuSeams() { plainKey { $0.toggleSeams() } }
    @objc private func menuSpots() { plainKey { $0.toggleSpots() } }
    @objc private func menuIMSTileGrid() {
        ensureDarkroomWindowVisible().openIMSTileGrid()
    }
    @objc private func menuProcessInspector() {
        ensureDarkroomWindowVisible().openProcessInspector()
    }
    @objc private func menuStitchInspector() {
        ensureDarkroomWindowVisible().openStitchInspector()
    }
    @objc private func menuSpotiflowInvestigator() {
        ensureDarkroomWindowVisible().openSpotiflowInvestigator()
    }
    @objc private func menuROIManager() {
        ensureDarkroomWindowVisible().openROIManager()
    }
    @objc private func menuAddSelectionToROI() { plainKey { $0.addCurrentSelectionToROIManager() } }
    @objc private func menuMeasureROIs() {
        let m = ensureDarkroomWindowVisible()
        m.measureManagedROIs()
        m.openROIManager()
    }
    @objc private func menuAnalysisStudio() {
        ensureDarkroomWindowVisible().openAnalysisStudio()
    }
    @objc private func menuSpatialCompartments() {
        ensureDarkroomWindowVisible().openSpatialCompartments()
    }
    @objc private func menuToggleThreshold() { activeModel.toggleThresholdOverlay() }
    @objc private func menuPixelMatrix() { activeModel.togglePixelMatrix() }
    @objc private func menuOpenRegionInNewWindow() { activeModel.openActiveRegionInNewWindow() }
    @objc private func menuPreviewBlackBorderTrim() { activeModel.previewBlackBorderTrim() }
    @objc private func menuTrimBlackBordersInNewWindow() { activeModel.trimBlackBordersIntoNewWindow() }
    @objc private func menuSelectZProjection(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let kind = ZProjectionKind(rawValue: raw) else { return }
        activeModel.setZProjectionMode(kind)
    }
    @objc private func menuLoadSpotiflowCSV() {
        ensureDarkroomWindowVisible().presentLoadSpotiflowCSVPanel()
    }
    @objc private func menuWorstSeam() { activeModel.jumpToWorstSeam() }
    @objc private func menuClearCell() { activeModel.clearSpatialCellSelection() }
    @objc private func menuOpenInDIPSStudio() {
        activeModel.openInDIPSStudio()
    }
    @objc private func menuRunDIPS() {
        ensureDarkroomWindowVisible().openRunner()
    }
    @objc private func menuRunSpotiflow() {
        ensureDarkroomWindowVisible().openRunner(.spots)
    }
    @objc private func menuPixelGrid() { activeModel.togglePixelGrid() }
    @objc private func menuPeakMip() { activeModel.togglePeakPreservingMip() }
    @objc private func menuToggleChannel(_ sender: NSMenuItem) { activeModel.toggleVisibility(sender.tag) }
    @objc private func menuSoloChannel(_ sender: NSMenuItem) { activeModel.solo(sender.tag) }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        let model = activeModel
        let hasBundle = model.bundle != nil
        let isLabelMask = model.bundle?.isLabelMask == true
        let isRGB = model.bundle?.isStandardRGB == true
        let inQuickView = quickView.isKeyPanel

        // Menu equivalents lacking Command or Control (plain letters, Shift+A, Shift+F, Option+1-9, Option+Arrows, Space)
        // never hijack text fields, Preferences, or Pipeline Runner — while staying enabled across darkroom, QuickView,
        // and all other floating workbench windows. Tab (Clean View) stays strictly darkroom-only so Tab focus works in panels.
        if !item.keyEquivalent.isEmpty,
           item.keyEquivalentModifierMask.intersection([.command, .control]).isEmpty {
            if isEditingText { return false }
            if item.action == #selector(menuCleanView) {
                if !isMainOrQuickViewKey { return false }
            } else if !canHandleCanvasShortcutsInKeyWindow {
                return false
            }
        }

        switch item.action {
        case #selector(menuWipe):
            item.state = model.activeCompare == .wipe ? .on : .off
            return !model.splitGrid && (model.canCompare || model.compareMode != .off)
        case #selector(menuDiff):
            item.state = model.activeCompare == .difference ? .on : .off
            return !model.splitGrid && (model.canCompare || model.compareMode != .off)
        case #selector(menuAnaglyph):
            item.state = model.activeCompare == .anaglyph ? .on : .off
            return !model.splitGrid && (model.canCompare || model.compareMode != .off)
        case #selector(menuPartnerOverlay):
            item.state = model.activeCompare == .partnerOverlay ? .on : .off
            return !model.splitGrid && (model.canCompare || model.compareMode != .off)
        case #selector(menuComparePartner):
            return !inQuickView && model.bundle != nil && model.bundle?.isLabelMask != true
        case #selector(menuOpenSpatialBundle):
            return true
        case #selector(menuErrorHeatmap):
            item.state = model.showRegistrationErrorHeatmap && model.canShowErrorHeatmap ? .on : .off
            return !inQuickView && model.canShowErrorHeatmap
        case #selector(menuDualMask):
            item.state = model.showDualMaskOverlay && model.canShowDualMask ? .on : .off
            return !inQuickView && model.canShowDualMask
        case #selector(menuSpatialPoints):
            item.state = model.showSpatialPoints && model.canShowSpatialPoints ? .on : .off
            return !inQuickView && model.canShowSpatialPoints
        case #selector(menuSpatialWorkbench):
            item.state = model.showSpatialWorkbench ? .on : .off
            return !inQuickView && (model.hasSpatialCompanionContext || model.bundle?.stitchOverlay != nil)
        case #selector(menuSeams):
            item.state = model.showStitchSeams ? .on : .off
            return !inQuickView && model.canShowSeams
        case #selector(menuSpots):
            item.state = model.showSpotiflowOverlay ? .on : .off
            return !inQuickView && model.canShowSpots
        case #selector(menuIMSTileGrid):
            return !inQuickView && model.canOpenIMSTileGrid
        case #selector(menuProcessInspector):
            return !inQuickView && model.canInspectProcessCorrection
        case #selector(menuZOrtho):
            return !inQuickView && model.canOpenZOrtho
        case #selector(menuSpotiflowInvestigator), #selector(menuLoadSpotiflowCSV):
            return !inQuickView && model.bundle != nil && model.bundle?.isLabelMask != true
        case #selector(menuWorstSeam):
            return !inQuickView && model.canShowSeams
        case #selector(menuStitchInspector):
            return !inQuickView && model.canShowSeams
        case #selector(menuClearCell):
            return !inQuickView && (model.selectedCellID != nil || model.selectedCellID32 != nil || model.selectedSpatialCellForensics != nil)
        case #selector(menuOpenInDIPSStudio):
            return activeModel.isDIPSStudioInstalled
        case #selector(menuRunDIPS), #selector(menuRunSpotiflow), #selector(menuRunCellpose), #selector(menuCopyMCPConfig):
            return true
        case #selector(menuOpen), #selector(menuShowWindow), #selector(menuQuickViewFinder),
             #selector(menuFijiFinderSelection), #selector(menuRestorePreviewDefault),
             #selector(menuInstallCLI), #selector(menuOpenRecentFile(_:)),
             #selector(menuOpenRecentProject(_:)),
             #selector(menuOpenRecentFolder(_:)), #selector(menuClearRecent):
            return true
        case #selector(menuToggleWorkspaceMode):
            item.state = model.isSimpleMode ? .on : .off
            return !inQuickView
        case #selector(menuPrevFolderImage), #selector(menuNextFolderImage):
            return model.folderTIFFs.count > 1
        case #selector(menuNewWindow), #selector(menuOpenProject), #selector(menuOpenSampleDataset), #selector(menuPreferences), #selector(menuShortcuts):
            return true
        case #selector(menuSaveDataset), #selector(menuSaveProject), #selector(menuSaveROIsAndMasksPackage):
            return !inQuickView && hasBundle
        case #selector(menuSaveRegionDataset):
            return !inQuickView && hasBundle && model.activeRegionContext != nil
        case #selector(menuCopy):
            if let key = NSApp.keyWindow {
                let wbKind = workbenchWindows.kind(for: key)
                    ?? extraDarkroomWindows.compactMap { $0.workbench.kind(for: key) }.first
                if wbKind == .zOrtho || wbKind == .exportStudio {
                    return false
                }
            }
            return hasBundle
        case #selector(menuUndo):
            if isEditingText,
               let um = (NSApp.keyWindow?.firstResponder as? NSTextView)?.undoManager,
               um.canUndo {
                item.title = um.undoMenuItemTitle
                return true
            }
            item.title = model.undoActionName.map { "Undo \($0)" } ?? "Undo"
            return model.canUndo
        case #selector(menuRedo):
            if isEditingText,
               let um = (NSApp.keyWindow?.firstResponder as? NSTextView)?.undoManager,
               um.canRedo {
                item.title = um.redoMenuItemTitle
                return true
            }
            item.title = model.redoActionName.map { "Redo \($0)" } ?? "Redo"
            return model.canRedo
        case #selector(menuToggleCompactChannelCards):
            item.state = (model.compactChannelCardsOverride == true) ? .on
                : (model.compactChannelCardsOverride == nil ? .mixed : .off)
            return !inQuickView
        case #selector(menuMaskManager):
            item.state = model.showMaskManager ? .on : .off
            return !inQuickView && hasBundle
        case #selector(menuSpotManager):
            item.state = model.showSpotManager ? .on : .off
            return !inQuickView && hasBundle && !isLabelMask
        case #selector(menuRunInstantRadialSymmetry):
            return !inQuickView && hasBundle && !isLabelMask && !model.isRunningInstantSpots
        case #selector(menuToggleWindowSync):
            item.state = WindowSyncManager.shared.syncEnabled ? .on : .off
            return true
        case #selector(menuROIManager):
            item.state = model.showROIManager ? .on : .off
            return !inQuickView && model.bundle != nil
        case #selector(menuAddSelectionToROI):
            return !inQuickView && hasBundle
        case #selector(menuMeasureROIs):
            return !inQuickView && hasBundle && !model.effectiveExportROIs().isEmpty
        case #selector(menuAnalysisStudio):
            item.state = model.showAnalysisStudio ? .on : .off
            return !inQuickView && hasBundle && !isLabelMask
        case #selector(menuSpatialCompartments):
            return !inQuickView && hasBundle && !isLabelMask
        case #selector(menuToggleThreshold):
            item.state = (model.thresholdEnabled && !model.isDepthColorProjectionActive) ? .on : .off
            return !inQuickView && hasBundle && !isLabelMask && !model.isDepthColorProjectionActive
        case #selector(menuPixelMatrix):
            item.state = model.showPixelMatrix ? .on : .off
            return !inQuickView && hasBundle
        case #selector(menuOpenRegionInNewWindow):
            return !inQuickView && hasBundle && model.activeRegionContext != nil
        case #selector(menuPreviewBlackBorderTrim), #selector(menuTrimBlackBordersInNewWindow):
            return !inQuickView && hasBundle && !isLabelMask
        case #selector(menuSelectZProjection(_:)):
            if let raw = item.representedObject as? String {
                item.state = (model.isMIP && model.zProjectionMode.rawValue == raw) ? .on : .off
            }
            return hasBundle && model.supportsZProjectionModes && !model.isMIPComputing
        case #selector(menuFijiCrop):
            return !inQuickView && hasBundle && model.activeRegionContext != nil
        case #selector(menuFijiBigWarp):
            return !inQuickView && hasBundle && (model.arbitraryPartnerURL != nil || model.compareBundle != nil)
        case #selector(menuImportROIs):
            return !inQuickView && hasBundle
        case #selector(menuExportROIs):
            return !inQuickView && hasBundle && !model.effectiveExportROIs().isEmpty
        case #selector(menuToggleFijiBridge):
            let installed = model.fijiAutoRunInstalled
            item.title = installed ? "✓ Uninstall Fieldglass Bridge from Fiji" : "Install Fieldglass Bridge Plugin in Fiji…"
            return FijiBridge.fijiURL() != nil
        case #selector(menuContrastLock):
            item.state = model.isContrastLocked ? .on : .off
            return hasBundle && !isLabelMask && !isRGB
        case #selector(menuSaveRecipe), #selector(menuApplyRecipe), #selector(menuCopyRecipe):
            return hasBundle && !isLabelMask
        case #selector(menuSetDefaultTIFF):
            let isDefault = isDefaultTIFFApp
            item.title = isDefault ? "✓ Default for .tif / .tiff" : "Set Fieldglass as Default for .tif / .tiff"
            return !isDefault
        case #selector(menuSetHotKey(_:)):
            item.state = (item.representedObject as? String) == QuickViewHotKeyPreset.stored.rawValue ? .on : .off
            return true
        case #selector(menuCleanView):
            item.state = model.cleanView ? .on : .off
            return !inQuickView && hasBundle
        case #selector(menuProvenance):
            item.state = model.showProvenancePopover ? .on : .off
            return !inQuickView && hasBundle
        case #selector(menuLoadSiblings):
            if model.canLoadSiblings {
                item.title = "Load Sibling Channels (\(model.siblingChannelURLs.count) ch)"
                return true
            }
            item.title = "Load Sibling Channels"
            return false
        case #selector(menuToggleChannel(_:)):
            let count = isLabelMask ? 0 : (model.bundle?.channels.count ?? 0)
            if item.tag < count, let ch = model.bundle?.channels[item.tag] {
                item.state = ch.display.isVisible ? .on : .off
                item.title = "Toggle Channel \(item.tag + 1) — \(ch.label)"
                return true
            }
            item.state = .off
            item.title = "Toggle Channel \(item.tag + 1)"
            return false
        case #selector(menuSoloChannel(_:)):
            let count = isLabelMask ? 0 : (model.bundle?.channels.count ?? 0)
            if count > 1, item.tag < count, let ch = model.bundle?.channels[item.tag] {
                item.state = model.isSoloed(item.tag) ? .on : .off
                item.title = "Solo Channel \(item.tag + 1) — \(ch.label)"
                return true
            }
            item.state = .off
            item.title = "Solo Channel \(item.tag + 1)"
            return false
        case #selector(menuAutoAll):
            item.state = model.isAutoWindowAll ? .on : .off
            return hasBundle && !isLabelMask && !isRGB
        case #selector(menuSmartAutoAll):
            item.state = model.smartAutoLevelAll > 0 ? .on : .off
            return hasBundle && !isLabelMask && !isRGB
        case #selector(menuFullAll):
            item.state = model.isFullWindowAll ? .on : .off
            return hasBundle && !isLabelMask
        case #selector(menuCycleLUT):
            return hasBundle && !isLabelMask
        case #selector(menuToggleClip):
            item.state = model.showClipOverlay ? .on : .off
            return hasBundle && !isLabelMask
        case #selector(menuToggleLog):
            item.state = model.isLogGammaAll ? .on : .off
            return hasBundle && !isLabelMask && !isRGB
        case #selector(menuSpace):
            if model.compareSource == .externalPartner && model.compareBundle != nil {
                let labels = model.compareLabels
                item.title = model.showPartnerBlink
                    ? "Blink to Primary (\(labels.current))"
                    : "Blink to Partner (\(labels.partner))"
                return true
            }
            if let b = model.bundle, b.dipsStages.count > 1 {
                item.title = "Blink DIPS Stage (now \(model.currentStage?.displayName ?? "—"))"
                return true
            }
            guard model.bundle?.hasAnyRawSibling == true else {
                item.title = "Blink (no partner, DIPS stage, or raw sibling)"
                return false
            }
            item.title = model.showRaw ? "Show Corrected (Raw Blink)" : "Show Raw (Raw Blink)"
            return true
        case #selector(menuMasks):
            let hasLoaded = model.bundle?.hasMaskOverlay == true || model.spatialMaskA != nil || !model.maskLayers.isEmpty
            let hasDeferred = !isLabelMask && model.bundle?.maskURL != nil
            item.state = model.showMasks && hasLoaded ? .on : .off
            return (hasLoaded || hasDeferred) && !model.isMaskLoading
        case #selector(menuZPrev), #selector(menuZNext):
            return model.bundle?.stackDimensions?.hasZ == true
        case #selector(menuTPrev), #selector(menuTNext):
            return model.bundle?.stackDimensions?.hasT == true
        case #selector(menuMIP):
            item.state = model.isMIP ? .on : .off
            return model.supportsZProjectionModes && !model.isMIPComputing
        case #selector(menuCine):
            item.state = model.isPlaying ? .on : .off
            item.title = model.isPlaying ? "Pause Z / T Playback" : "Play Z / T"
            return model.canPlayCine
        case #selector(menuScaleBar):
            item.state = model.showScaleBar && model.canShowScaleBar ? .on : .off
            return model.canShowScaleBar
        case #selector(menuRuler):
            item.state = model.rulerMode ? .on : .off
            return hasBundle && !model.splitGrid && activeWorkbenchWindowKind != .exportStudio
        case #selector(menuCanvasROI):
            item.state = (model.spotROIMode || model.spotROIRect != nil) ? .on : .off
            return !inQuickView && hasBundle && !model.splitGrid && activeWorkbenchWindowKind != .exportStudio
        case #selector(menuSplitGrid):
            item.state = model.splitGrid ? .on : .off
            return model.canSplitGrid
        case #selector(menuPixelGrid):
            item.state = model.showPixelGrid ? .on : .off
            return true
        case #selector(menuPeakMip):
            item.state = model.peakPreservingMip ? .on : .off
            return true
        default:
            return hasBundle
        }
    }
}
