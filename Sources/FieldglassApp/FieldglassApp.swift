import AppKit
import Darwin
import Foundation
import SwiftUI
import FieldglassCore

// MARK: - Entry point

/// Explicit entry point: headless `--export` mode is decided BEFORE NSApplication exists,
/// so CI/agent runs never create a window or touch the WindowServer.
@main
enum FieldglassMain {
    static func main() {
        _ = Darwin.signal(SIGPIPE, SIG_IGN)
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
          [--t <1..N>]   select a 1-based time frame T (default 1)
    """

    /// Returns an exit code when the invocation is headless (export / help), nil to launch the GUI.
    static func runIfRequested(arguments args: [String]) -> Int32? {
        if args.contains("--help") || args.contains("-h") {
            print(usage)
            return 0
        }
        guard args.contains(where: { $0 == "--export" || $0.hasPrefix("--export=") }) else { return nil }

        var outputURL: URL?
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
        var requestedT: Int = 0
        var inputs: [URL] = []
        var parsingFlags = true
        var i = 0
        while i < args.count {
            let rawArg = args[i]
            i += 1
            if parsingFlags && rawArg == "--" {
                parsingFlags = false
                continue
            }
            if parsingFlags && rawArg.hasPrefix("-") {
                let flag: String
                let inlineValue: String?
                if rawArg.hasPrefix("--"), let eqIdx = rawArg.firstIndex(of: "=") {
                    flag = String(rawArg[..<eqIdx])
                    inlineValue = String(rawArg[rawArg.index(after: eqIdx)...])
                } else {
                    flag = rawArg
                    inlineValue = nil
                }

                func consumeValue(allowLeadingDash: Bool = false) -> String? {
                    if let inlineValue {
                        return inlineValue.isEmpty ? nil : inlineValue
                    }
                    guard i < args.count else { return nil }
                    let next = args[i]
                    if !allowLeadingDash && next.hasPrefix("-") { return nil }
                    i += 1
                    return next
                }

                if inlineValue != nil,
                   ["--raw", "--clip", "--masks", "--scale-bar", "--seams", "--grid", "--mip"].contains(flag) {
                    printError("flag '\(flag)' does not take a value.\n\n\(usage)")
                    return 2
                }

                switch flag {
                case "--export":
                    guard let val = consumeValue() else {
                        printError("--export requires an output PNG path.\n\n\(usage)")
                        return 2
                    }
                    outputURL = resolve(val)
                case "--raw": showRaw = true
                case "--clip": showClip = true
                case "--masks": showMasks = true
                case "--scale-bar": showScaleBar = true
                case "--seams": showSeams = true
                case "--grid": exportGrid = true
                case "--diff":
                    guard let val = consumeValue() else {
                        printError("--diff requires a partner image path.\n\n\(usage)")
                        return 2
                    }
                    diffPartnerURL = resolve(val)
                case "--diff-gain":
                    guard let val = consumeValue(allowLeadingDash: true) else {
                        printError("--diff-gain requires a positive number (e.g. --diff-gain 3.0).\n\n\(usage)")
                        return 2
                    }
                    guard let g = Float(val), g.isFinite, g > 0 else {
                        printError("invalid --diff-gain value '\(val)' (must be > 0).\n\n\(usage)")
                        return 2
                    }
                    diffGain = g
                case "--recipe":
                    guard let val = consumeValue() else {
                        printError("--recipe requires a .fieldglass.json path.\n\n\(usage)")
                        return 2
                    }
                    recipeURL = resolve(val)
                case "--mip": computeMIP = true
                case "--z":
                    guard let val = consumeValue(allowLeadingDash: true) else {
                        printError("--z requires a 1-based slice index (>= 1).\n\n\(usage)")
                        return 2
                    }
                    guard let z1 = Int(val), z1 >= 1 else {
                        printError("invalid --z slice index '\(val)' (must be an integer >= 1).\n\n\(usage)")
                        return 2
                    }
                    requestedZ = z1 - 1
                case "--t":
                    guard let val = consumeValue(allowLeadingDash: true) else {
                        printError("--t requires a 1-based time frame index (>= 1).\n\n\(usage)")
                        return 2
                    }
                    guard let t1 = Int(val), t1 >= 1 else {
                        printError("invalid --t time frame index '\(val)' (must be an integer >= 1).\n\n\(usage)")
                        return 2
                    }
                    requestedT = t1 - 1
                default:
                    printError("unrecognized flag '\(rawArg)'.\n\n\(usage)")
                    return 2
                }
                continue
            }
            inputs.append(resolve(rawArg))
        }
        guard let outputURL else {
            printError("--export requires an output PNG path.\n\n\(usage)")
            return 2
        }
        guard !inputs.isEmpty else {
            printError("no input TIFF files or folder given.\n\n\(usage)")
            return 2
        }

        let effectiveShowRaw: Bool
        let effectiveShowClip: Bool
        let effectiveShowMasks: Bool
        let effectiveShowSeams: Bool
        let effectiveExportGrid: Bool
        if diffPartnerURL != nil {
            let unsupported: [String] = [
                showRaw ? "--raw" : nil,
                showMasks ? "--masks" : nil,
                showClip ? "--clip" : nil,
                showSeams ? "--seams" : nil,
                exportGrid ? "--grid" : nil,
            ].compactMap { $0 }
            if !unsupported.isEmpty {
                printWarning("--diff does not support \(unsupported.joined(separator: ", ")); ignoring unsupported flag\(unsupported.count == 1 ? "" : "s") for stage residual export.")
            }
            effectiveShowRaw = false
            effectiveShowClip = false
            effectiveShowMasks = false
            effectiveShowSeams = false
            effectiveExportGrid = false
        } else {
            effectiveShowRaw = showRaw
            effectiveShowClip = showClip
            effectiveShowMasks = showMasks
            effectiveShowSeams = showSeams
            effectiveExportGrid = exportGrid
        }

        do {
            let started = Date()
            var bundle = try ChannelLoader.load(urls: inputs, zIndex: requestedZ, tIndex: requestedT, mip: computeMIP)
            if let recipeURL {
                let recipe = try DisplayRecipe.load(from: recipeURL)
                bundle = recipe.applied(to: bundle)
            }
            if let partnerURL = diffPartnerURL {
                let partner = try ChannelLoader.load(urls: [partnerURL], zIndex: requestedZ, tIndex: requestedT, mip: computeMIP)
                try HeadlessExporter.exportStageDifferencePNG(current: bundle, partner: partner, to: outputURL,
                                                              gain: diffGain, showScaleBar: showScaleBar)
            } else if effectiveExportGrid {
                var cfg = ExportConfiguration()
                cfg.format = .png
                cfg.layout = .splitGrid
                cfg.showRaw = effectiveShowRaw
                cfg.showClipOverlay = effectiveShowClip
                cfg.showMasks = effectiveShowMasks
                cfg.showScaleBar = showScaleBar
                cfg.showStitchSeams = effectiveShowSeams
                cfg.splitGridVisibleOnly = false
                try HeadlessExporter.exportConfigured(bundle: bundle, config: cfg, to: outputURL)
            } else {
                try HeadlessExporter.exportPNG(bundle: bundle, to: outputURL, showRaw: effectiveShowRaw,
                                               showClipOverlay: effectiveShowClip, showMasks: effectiveShowMasks,
                                               showScaleBar: showScaleBar, showStitchSeams: effectiveShowSeams)
            }
            printSummary(bundle: bundle, output: outputURL, showRaw: effectiveShowRaw, showClip: effectiveShowClip, showMasks: effectiveShowMasks,
                         showScaleBar: showScaleBar, showSeams: effectiveShowSeams, exportGrid: effectiveExportGrid,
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

    static func printWarning(_ message: String) {
        FileHandle.standardError.write(Data("fieldglass: warning: \(message)\n".utf8))
    }
}

// MARK: - App delegate

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation, NSWindowDelegate, NSMenuDelegate {
    static var shared: AppDelegate?

    let model = AppModel()
    private var isQuickViewLoaded = false
    lazy var quickView: QuickViewController = {
        isQuickViewLoaded = true
        let qv = QuickViewController()
        qv.onPromote = { [weak self] state in
            self?.promoteFromQuickView(state)
        }
        return qv
    }()
    private var loadedQuickView: QuickViewController? {
        isQuickViewLoaded ? quickView : nil
    }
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
    private weak var lastFocusedNonQuickViewModel: AppModel?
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

    /// Resolves the logical owner (darkroom window, model, workbench manager, and optional workbench kind)
    /// for any window, walking through `_NSPopoverWindow` parents and routing singleton windows
    /// (`.preferences`, `.shortcuts`) to the last focused darkroom model.
    private func resolvedOwner(for rawWindow: NSWindow?) -> (
        effectiveWindow: NSWindow?,
        model: AppModel,
        workbench: WorkbenchWindowManager?,
        kind: WorkbenchWindowKind?
    ) {
        var w = rawWindow
        while let cur = w, Self.isPopoverWindow(cur), let parent = cur.parent {
            w = parent
        }
        if let w {
            if let qv = loadedQuickView, w === qv.hudPanel {
                return (w, qv.model, nil, nil)
            }
            if w === self.window {
                return (w, self.model, self.workbenchWindows, nil)
            }
            if let kind = workbenchWindows.kind(for: w) {
                if kind == .preferences || kind == .shortcuts {
                    let fallback = resolvedLastFocusedDarkroomModel()
                    return (w, fallback, workbenchWindows, kind)
                }
                return (w, self.model, self.workbenchWindows, kind)
            }
            if let extra = extraDarkroomWindows.first(where: { $0.window === w }) {
                return (w, extra.model, extra.workbench, nil)
            }
            if let extra = extraDarkroomWindows.first(where: { $0.workbench.isWorkbenchWindow(w) }) {
                return (w, extra.model, extra.workbench, extra.workbench.kind(for: w))
            }
        }
        let fallback = resolvedLastFocusedDarkroomModel()
        let fallbackWB: WorkbenchWindowManager? = {
            if fallback === self.model { return self.workbenchWindows }
            return extraDarkroomWindows.first(where: { $0.model === fallback })?.workbench
        }()
        return (w, fallback, fallbackWB, nil)
    }

    private static func isPopoverWindow(_ win: NSWindow) -> Bool {
        NSStringFromClass(type(of: win)).contains("Popover")
    }

    private func resolvedLastFocusedDarkroomModel() -> AppModel {
        if let last = lastFocusedDarkroomModel {
            if last === model {
                if window?.isVisible == true { return last }
            } else if let qv = loadedQuickView, last === qv.model {
                if qv.isVisible { return last }
            } else if extraDarkroomWindows.contains(where: { $0.model === last && $0.window.isVisible }) {
                return last
            }
        }
        if window?.isVisible == true {
            return model
        }
        return extraDarkroomWindows.first(where: { $0.window.isVisible })?.model ?? model
    }

    private func resolvedLastFocusedNonQuickViewModel() -> AppModel {
        if let last = lastFocusedNonQuickViewModel {
            if last === model {
                if window?.isVisible == true { return last }
            } else if extraDarkroomWindows.contains(where: { $0.model === last && $0.window.isVisible }) {
                return last
            }
        }
        if window?.isVisible == true {
            return model
        }
        return extraDarkroomWindows.first(where: { $0.window.isVisible })?.model ?? model
    }

    /// Dismisses the topmost visible popover window attached to (or represented by) `win`.
    @discardableResult
    func dismissTopmostPopover(in win: NSWindow) -> Bool {
        if Self.isPopoverWindow(win), win.isVisible {
            win.performClose(nil)
            if win.isVisible { win.close() }
            return true
        }
        if let children = win.childWindows {
            for child in children.reversed() where child.isVisible && Self.isPopoverWindow(child) {
                child.performClose(nil)
                if child.isVisible { child.close() }
                return true
            }
        }
        return false
    }

    func canvas(for win: NSWindow?) -> CompositorMTKView? {
        guard let win else { return nil }
        if win === window { return model.canvas }
        if let qv = loadedQuickView, win === qv.hudPanel { return qv.model.canvas }
        return extraDarkroomWindows.first(where: { $0.window === win })?.model.canvas
    }

    private func model(for win: NSWindow?) -> AppModel? {
        guard let win else { return nil }
        if win === window { return model }
        if let qv = loadedQuickView, win === qv.hudPanel { return qv.model }
        return extraDarkroomWindows.first(where: { $0.window === win })?.model
    }

    func isDarkroomDocumentWindow(_ win: NSWindow) -> Bool {
        win === window || extraDarkroomWindows.contains(where: { $0.window === win })
    }

    func noteWorkbenchWindowFocused(model focusedModel: AppModel?) {
        guard let focusedModel else { return }
        lastFocusedDarkroomModel = focusedModel
        if !focusedModel.isQuickView {
            lastFocusedNonQuickViewModel = focusedModel
        }
    }

    /// App-scoped & active-darkroom floating level reconciliation:
    /// - When Fieldglass is active: ONLY `activeOwner`'s pinned workbenches (plus pinned global singletons
    ///   and pinned cropout darkrooms) have `.floating`; all other darkrooms' workbenches demote to `.normal`.
    /// - When Fieldglass resigns active: ALL `.floating` workbenches and cropouts demote to `.normal`
    ///   so Fiji, Safari, Terminal, and Notes never get trapped underneath Fieldglass!
    func reconcileFloatingLevels(activeOwner: AppModel?, appIsActive: Bool? = nil) {
        let isActive = appIsActive ?? NSApp.isActive
        if !isActive {
            workbenchWindows.setFloatingActive(false, keepPinnedSingletonsFloating: false)
            for extra in extraDarkroomWindows {
                extra.workbench.setFloatingActive(false, keepPinnedSingletonsFloating: false)
                if extra.window.level != .normal {
                    extra.window.level = .normal
                }
            }
            if let qvPanel = loadedQuickView?.hudPanel, qvPanel.level != .normal {
                qvPanel.level = .normal
            }
            return
        }

        if let qvPanel = loadedQuickView?.hudPanel, qvPanel.level != .floating {
            qvPanel.level = .floating
        }
        let mainIsActive = (activeOwner == nil || activeOwner === model)
        workbenchWindows.setFloatingActive(mainIsActive, keepPinnedSingletonsFloating: true)
        for extra in extraDarkroomWindows {
            let isExtraActive = (activeOwner === extra.model)
            extra.workbench.setFloatingActive(isExtraActive, keepPinnedSingletonsFloating: false)
            if extra.model.isCropoutWindowPinned {
                extra.window.hidesOnDeactivate = false
                if extra.window.level != .floating {
                    extra.window.level = .floating
                }
            } else if extra.window.level != .normal {
                extra.window.level = .normal
            }
        }
    }

    /// The model the user is looking at: resolved through popovers, singletons, QuickView, and secondary darkrooms.
    private var activeModel: AppModel {
        resolvedOwner(for: NSApp.keyWindow).model
    }

    /// Active darkroom/QuickView model even when a global singleton window (Preferences / Shortcuts) is key.
    static var activeWindowModel: AppModel? {
        guard let app = shared else { return nil }
        return app.resolvedOwner(for: NSApp.keyWindow).model
    }

    /// Active non-QuickView darkroom model (used by Settings sidecar actions & footer status so
    /// QuickView HUD never hijacks sidecar saves or auto-save toggles).
    static var activeDarkroomModel: AppModel? {
        guard let app = shared else { return nil }
        let candidate = app.resolvedOwner(for: NSApp.keyWindow).model
        if !candidate.isQuickView {
            return candidate
        }
        return app.resolvedLastFocusedNonQuickViewModel()
    }

    /// True while an editable text field (e.g. numeric B/W entry, search, rename) has keyboard focus:
    /// read-only `.textSelection(.enabled)` labels (`isEditable == false`) never block shortcuts!
    private var isEditingText: Bool {
        isEditingText(in: NSApp.keyWindow)
    }

    private func isEditingText(in keyWin: NSWindow?) -> Bool {
        guard let fr = keyWin?.firstResponder else { return false }
        if let text = fr as? NSText {
            return text.isEditable
        }
        if let field = fr as? NSTextField {
            return field.isEditable
        }
        return false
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
                displayState: displayState,
                sourceWindow: self?.window
            )
        }
        model.onResetAllWindowPositions = { [weak self] in
            self?.performResetAllWindowPositions()
        }
        NSApp.mainMenu = buildMainMenu()
        installStatusItem()
        NSApp.servicesProvider = self
        CompositorPipelines.prewarmAsync()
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
                if event.phase == .mayBegin || event.phase == .began {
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
                guard let canvas = self.activeMagnifyCanvas,
                      canvas.hasModelBundle,
                      !canvas.isHiddenOrHasHiddenAncestor else {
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
                let isUnphased = (event.phase == [] && event.momentumPhase == [])
                if event.phase == .mayBegin || event.phase == .began || isUnphased {
                    if let (win, canvas) = self.canvasUnderPointer(for: screenPt),
                       canvas.hasModelBundle,
                       !self.isInsideScrollView(screenPoint: screenPt, in: win) {
                        self.activeScrollCanvas = canvas
                    } else {
                        self.activeScrollCanvas = nil
                        return event
                    }
                }
                guard let canvas = self.activeScrollCanvas,
                      canvas.hasModelBundle,
                      !canvas.isHiddenOrHasHiddenAncestor else {
                    self.activeScrollCanvas = nil
                    return event
                }
                canvas.handleScrollWheel(event, screenPoint: screenPt)
                if isUnphased
                    || event.phase == .cancelled
                    || event.momentumPhase == .ended
                    || event.momentumPhase == .cancelled {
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
        if !quickViewURLs.isEmpty {
            quickView.show(urls: quickViewURLs)
            DispatchQueue.main.async { NSUpdateDynamicServices() }
            return
        }
        // --background: menu bar companion only; the window appears on Dock click / Open / Finder.
        if startInBackground && initialURLs.isEmpty {
            DispatchQueue.main.async { NSUpdateDynamicServices() }
            return
        }
        showMainWindow()
        DispatchQueue.main.async { NSUpdateDynamicServices() }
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
        let owner: (model: AppModel, canvas: CompositorMTKView?)? = {
            if targetWin === self.window { return (self.model, self.model.canvas) }
            if let qv = self.loadedQuickView, targetWin === qv.hudPanel { return (qv.model, qv.model.canvas) }
            if let extra = self.extraDarkroomWindows.first(where: { $0.window === targetWin }) {
                return (extra.model, extra.model.canvas)
            }
            return nil
        }()
        guard let owner,
              !owner.model.showCommandPalette,
              !(owner.model.isLoading && !owner.model.isFolderStepLoading),
              let canvas = owner.canvas,
              canvas.window === targetWin,
              !canvas.isHiddenOrHasHiddenAncestor else { return nil }
        let winPt = targetWin.convertPoint(fromScreen: screenPoint)
        let canvasPt = canvas.convert(winPt, from: nil)
        guard canvas.bounds.contains(canvasPt) else { return nil }
        if let content = targetWin.contentView {
            let hitPt = content.superview?.convert(winPt, from: nil) ?? winPt
            if let hit = content.hitTest(hitPt), hit !== canvas, !hit.isDescendant(of: canvas) {
                return nil
            }
        }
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

        // If any window has a pending debounce timer, queued follow-up write, or currently executing
        // background auto-save write, wait/flush asynchronously via `.terminateLater` (bounded) so
        // edits written at quit are never truncated or dropped before checking unsaved-work guards.
        let allModels: [AppModel] = [model] + extraDarkroomWindows.map(\.model)
        if allModels.contains(where: \.hasPendingOrActiveAutoSaveWork) {
            Task { @MainActor [weak self] in
                guard let self else {
                    NSApp.reply(toApplicationShouldTerminate: true)
                    return
                }
                let modelsToFlush: [AppModel] = [self.model] + self.extraDarkroomWindows.map(\.model)
                for m in modelsToFlush where m.hasPendingOrActiveAutoSaveWork {
                    await m.flushAutoSaveAsync(timeoutSeconds: 10.0)
                }
                let guarded = self.collectGuardedWindowsForQuit()
                if guarded.isEmpty {
                    self.finalizeTerminationCleanup()
                    NSApp.reply(toApplicationShouldTerminate: true)
                    return
                }
                self.promptUnsavedWorkBeforeQuit(remaining: guarded, pendingDiscards: [], pendingJobCancels: [])
            }
            return .terminateLater
        }

        let guarded = collectGuardedWindowsForQuit()
        if guarded.isEmpty {
            finalizeTerminationCleanup()
            return .terminateNow
        }
        Task { @MainActor [weak self] in
            self?.promptUnsavedWorkBeforeQuit(remaining: guarded, pendingDiscards: [], pendingJobCancels: [])
        }
        return .terminateLater
    }

    private func collectGuardedWindowsForQuit() -> [(window: NSWindow?, model: AppModel)] {
        var guarded: [(window: NSWindow?, model: AppModel)] = []
        if let win = window, (model.bundle != nil || model.runner.isRunning || model.isRefittingRegistration),
           modelNeedsCloseOrQuitGuard(model) {
            guarded.append((win, model))
        }
        for extra in extraDarkroomWindows
            where (extra.model.bundle != nil || extra.model.runner.isRunning || extra.model.isRefittingRegistration) && modelNeedsCloseOrQuitGuard(extra.model) {
            guarded.append((extra.window, extra.model))
        }
        if let qv = loadedQuickView, (qv.model.runner.isRunning || qv.model.isRefittingRegistration) {
            guarded.append((qv.hudPanel, qv.model))
        }
        return guarded
    }

    private func modelNeedsCloseOrQuitGuard(_ m: AppModel) -> Bool {
        let hasUnsavedCrop = m.isUnsavedCropWorkspace && m.bundle != nil
        let hasDirtyMasks = !m.dirtyMaskLayerIDs.isEmpty && m.bundle != nil
        let hasRunningJob = m.runner.isRunning || m.isRefittingRegistration
        return hasUnsavedCrop || hasDirtyMasks || hasRunningJob
    }

    private func cancelRunningBackgroundJobs(on m: AppModel) {
        if m.runner.isRunning {
            m.runner.cancel()
        }
        m.activeSpatialRegProcess?.cancel()
        m.activeSpatialRegProcess = nil
        m.activeSpatialRegTask?.cancel()
        m.activeSpatialRegTask = nil
        m.isRefittingRegistration = false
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
            let hasRunningJob = m.runner.isRunning || m.isRefittingRegistration
            guard hasUnsavedCrop || hasDirtyMasks || hasRunningJob else { continue }
            let runningJobLabel = m.runner.isRunning ? m.runner.kind.rawValue : "Spatial Registration"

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
                    details += " Quitting will also cancel the running \(runningJobLabel) job."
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
                    presentSaveBeforeQuit(
                        for: m,
                        windowTitle: winTitle,
                        hasRunningJob: hasRunningJob,
                        remaining: rest,
                        pendingDiscards: capturedDiscards,
                        pendingJobCancels: capturedCancels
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
                    details += " Quitting will also cancel the running \(runningJobLabel) job."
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
                    presentSaveBeforeQuit(
                        for: m,
                        windowTitle: winTitle,
                        hasRunningJob: hasRunningJob,
                        remaining: rest,
                        pendingDiscards: capturedDiscards,
                        pendingJobCancels: capturedCancels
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
                alert.messageText = "Cancel running \(runningJobLabel) job in “\(winTitle)” and quit?"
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
            cancelRunningBackgroundJobs(on: m)
        }
        for m in discards {
            m.isUnsavedCropWorkspace = false
            m.dirtyMaskLayerIDs.removeAll()
            m.cleanupStagedCropCacheDirectory()
        }
        finalizeTerminationCleanup()
        NSApp.reply(toApplicationShouldTerminate: true)
    }

    private func presentSaveBeforeQuit(
        for m: AppModel,
        windowTitle: String,
        hasRunningJob: Bool,
        remaining: [(window: NSWindow?, model: AppModel)],
        pendingDiscards: [AppModel],
        pendingJobCancels: [AppModel]
    ) {
        m.presentSaveDatasetPanel(
            onSaved: { [weak self] in
                guard let self else {
                    NSApp.reply(toApplicationShouldTerminate: false)
                    return
                }
                let stillDirty = (m.isUnsavedCropWorkspace || !m.dirtyMaskLayerIDs.isEmpty) && m.bundle != nil
                if stillDirty {
                    switch m.promptRemainingUnsavedAfterPartialSave(
                        documentTitle: windowTitle,
                        actionDescription: "quitting",
                        discardButtonTitle: hasRunningJob ? "Discard & Stop Job" : "Discard Remaining"
                    ) {
                    case .saveAgain:
                        self.presentSaveBeforeQuit(
                            for: m,
                            windowTitle: windowTitle,
                            hasRunningJob: hasRunningJob,
                            remaining: remaining,
                            pendingDiscards: pendingDiscards,
                            pendingJobCancels: pendingJobCancels
                        )
                        return
                    case .discard:
                        var nextDiscards = pendingDiscards
                        nextDiscards.append(m)
                        self.promptUnsavedWorkBeforeQuit(
                            remaining: remaining,
                            pendingDiscards: nextDiscards,
                            pendingJobCancels: pendingJobCancels
                        )
                        return
                    case .cancel:
                        NSApp.reply(toApplicationShouldTerminate: false)
                        return
                    }
                }
                self.promptUnsavedWorkBeforeQuit(
                    remaining: remaining,
                    pendingDiscards: pendingDiscards,
                    pendingJobCancels: pendingJobCancels
                )
            },
            onDismissWithoutSaving: {
                NSApp.reply(toApplicationShouldTerminate: false)
            }
        )
    }

    private func finalizeTerminationCleanup() {
        if let m = pointerZoomMonitor { NSEvent.removeMonitor(m); pointerZoomMonitor = nil }
        if let m = mainKeyMonitor { NSEvent.removeMonitor(m); mainKeyMonitor = nil }
        if let m = keyUpMonitor { NSEvent.removeMonitor(m); keyUpMonitor = nil }
        cancelRunningBackgroundJobs(on: model)
        model.flushPendingAutoSaveSidecarIfNeeded(synchronous: true)
        workbenchWindows.closeAll()
        model.cleanupStagedCropCacheDirectory()
        model.runner.cleanupStagedTempTIFF()
        for extra in extraDarkroomWindows {
            cancelRunningBackgroundJobs(on: extra.model)
            extra.model.flushPendingAutoSaveSidecarIfNeeded(synchronous: true)
            extra.workbench.closeAll()
            extra.model.cleanupStagedCropCacheDirectory()
            extra.model.runner.cleanupStagedTempTIFF()
        }
        if let qv = loadedQuickView {
            cancelRunningBackgroundJobs(on: qv.model)
            qv.model.runner.cleanupStagedTempTIFF()
            qv.close()
        }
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
        if let qv = loadedQuickView, qv.model.isSpacePanning {
            qv.model.isSpacePanning = false
            qv.model.canvas?.refreshCanvasCursor()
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
        model.endActiveCanvasInteractionsOnFocusLoss()
        model.canvas?.resetAllDragStates()
        loadedQuickView?.model.endActiveCanvasInteractionsOnFocusLoss()
        loadedQuickView?.model.canvas?.resetAllDragStates()
        for extra in extraDarkroomWindows {
            extra.model.endActiveCanvasInteractionsOnFocusLoss()
            extra.model.canvas?.resetAllDragStates()
        }
        reconcileFloatingLevels(activeOwner: nil, appIsActive: false)
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        reconcileFloatingLevels(activeOwner: Self.activeWindowModel, appIsActive: true)
    }

    // MARK: Windows

    func showMainWindow() {
        if window == nil { makeWindow() }
        guard let win = window else { return }
        WindowSyncManager.shared.register(model)
        model.setCleanView(false) // controls must never be hidden when the window is (re)opened
        if win.isMiniaturized { win.deminiaturize(nil) }
        let targetScreen = win.screen ?? WindowPlacement.bestScreen(for: win.frame) ?? NSScreen.main
        var frame = win.frame
        if frame.width < win.minSize.width || frame.height < win.minSize.height {
            frame.size = NSSize(width: 1380, height: 880)
        }
        let clamped = WindowPlacement.ensureOnScreen(frame, preferredScreen: targetScreen)
        if clamped != win.frame {
            win.setFrame(clamped, display: true)
        }
        // macOS 14+ frequently ignores a lone activate() from Finder/Services; use every lever.
        // (.activateIgnoringOtherApps is a deprecated no-op since macOS 14, so it is omitted.)
        NSApp.activate()
        NSRunningApplication.current.activate(options: [.activateAllWindows])
        win.orderFrontRegardless()
        win.makeKeyAndOrderFront(nil)
        reconcileFloatingLevels(activeOwner: model, appIsActive: true)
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
        win.backgroundColor = NSColor(srgbRed: 0x0D / 255.0, green: 0x0D / 255.0, blue: 0x0E / 255.0, alpha: 1)
        win.minSize = NSSize(width: 760, height: 520)
        win.isReleasedWhenClosed = false
        // Finder double-click brings the window to the user's current Space and allows native macOS full-screen.
        win.collectionBehavior = [.moveToActiveSpace, .fullScreenPrimary]
        win.delegate = self
        win.contentView = makeResizableHostingView(ContentView(model: model))
        win.center()
        win.setFrameAutosaveName("FieldglassMainWindow")
        let ensured = WindowPlacement.ensureOnScreen(win.frame, preferredScreen: win.screen ?? NSScreen.main)
        if ensured != win.frame {
            win.setFrame(ensured, display: false)
        }
        window = win
        model.window = win
    }

    private func promoteFromQuickView(_ state: ViewStateSnapshot) {
        model.confirmDiscardUnsavedWorkIfNeeded { [weak self] in
            guard let self else { return }
            self.loadedQuickView?.close()
            self.showMainWindow()
            self.model.adopt(state)
        }
    }

    // MARK: NSWindowDelegate

    func noteQuickViewFocused() {
        lastFocusedDarkroomModel = quickView.model
        reconcileFloatingLevels(activeOwner: quickView.model, appIsActive: NSApp.isActive)
    }

    func windowDidBecomeKey(_ notification: Notification) {
        guard let win = notification.object as? NSWindow else { return }
        if win === window {
            lastFocusedDarkroomModel = model
            lastFocusedNonQuickViewModel = model
            reconcileFloatingLevels(activeOwner: model, appIsActive: NSApp.isActive)
        } else if let match = extraDarkroomWindows.first(where: { $0.window === win }) {
            lastFocusedDarkroomModel = match.model
            lastFocusedNonQuickViewModel = match.model
            reconcileFloatingLevels(activeOwner: match.model, appIsActive: NSApp.isActive)
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        clearAllSpacePanning()
        if let win = notification.object as? NSWindow {
            if activeScrollCanvas?.window === win { activeScrollCanvas = nil }
            if activeMagnifyCanvas?.window === win { activeMagnifyCanvas = nil }
            model(for: win)?.endActiveCanvasInteractionsOnFocusLoss()
            canvas(for: win)?.resetAllDragStates()
        }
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
        targetModel.flushPendingAutoSaveSidecarIfNeeded(synchronous: true)

        let hasUnsavedCrop = targetModel.isUnsavedCropWorkspace && targetModel.bundle != nil
        let hasDirtyMasks = !targetModel.dirtyMaskLayerIDs.isEmpty && targetModel.bundle != nil
        let hasRunningJob = targetModel.runner.isRunning || targetModel.isRefittingRegistration
        guard hasUnsavedCrop || hasDirtyMasks || hasRunningJob else {
            return true
        }
        let runningJobLabel = targetModel.runner.isRunning ? targetModel.runner.kind.rawValue : "Spatial Registration"

        let alert = NSAlert()
        alert.alertStyle = .warning
        NSApp.activate()

        if hasUnsavedCrop {
            alert.messageText = "Save cropped dataset before closing?"
            var details = "This cropped workspace has not been saved yet. Save it as a 16-bit TIFF or .fgproject, or discard it."
            if hasRunningJob {
                details += " Closing will also cancel the running \(runningJobLabel) job."
            }
            alert.informativeText = details
            alert.addButton(withTitle: "Save Dataset…")
            alert.addButton(withTitle: hasRunningJob ? "Discard & Stop Job" : "Discard")
            alert.addButton(withTitle: "Cancel")
            let response = alert.runModal()
            switch response {
            case .alertFirstButtonReturn:
                presentSaveBeforeClose(for: targetModel, window: sender, hasRunningJob: hasRunningJob)
                return false
            case .alertSecondButtonReturn:
                targetModel.isUnsavedCropWorkspace = false
                targetModel.dirtyMaskLayerIDs.removeAll()
                targetModel.cleanupStagedCropCacheDirectory()
                if hasRunningJob { cancelRunningBackgroundJobs(on: targetModel) }
                return true
            default:
                return false
            }
        } else if hasDirtyMasks {
            let dirtyCount = targetModel.dirtyMaskLayerIDs.count
            alert.messageText = "Save \(dirtyCount) edited mask layer\(dirtyCount == 1 ? "" : "s") before closing?"
            var details = "Unsaved segmentation mask edits exist in this workspace. Save them before closing, or discard your mask edits."
            if hasRunningJob {
                details += " Closing will also cancel the running \(runningJobLabel) job."
            }
            alert.informativeText = details
            alert.addButton(withTitle: "Save Dataset / Masks…")
            alert.addButton(withTitle: hasRunningJob ? "Discard & Stop Job" : "Discard")
            alert.addButton(withTitle: "Cancel")
            let response = alert.runModal()
            switch response {
            case .alertFirstButtonReturn:
                presentSaveBeforeClose(for: targetModel, window: sender, hasRunningJob: hasRunningJob)
                return false
            case .alertSecondButtonReturn:
                targetModel.dirtyMaskLayerIDs.removeAll()
                if hasRunningJob { cancelRunningBackgroundJobs(on: targetModel) }
                return true
            default:
                return false
            }
        } else {
            alert.messageText = "Cancel running \(runningJobLabel) job and close?"
            alert.informativeText = "A background processing job is still running. Closing this window will cancel it."
            alert.addButton(withTitle: "Stop Job & Close")
            alert.addButton(withTitle: "Cancel")
            let response = alert.runModal()
            switch response {
            case .alertFirstButtonReturn:
                cancelRunningBackgroundJobs(on: targetModel)
                return true
            default:
                return false
            }
        }
    }

    private func presentSaveBeforeClose(
        for targetModel: AppModel,
        window sender: NSWindow,
        hasRunningJob: Bool
    ) {
        let winTitle = sender.title.isEmpty ? (targetModel.bundle?.title ?? "Fieldglass") : sender.title
        targetModel.presentSaveDatasetPanel(onSaved: { [weak self, weak sender, weak targetModel] in
            guard let self, let sender, let targetModel else { return }
            let stillDirty = (targetModel.isUnsavedCropWorkspace || !targetModel.dirtyMaskLayerIDs.isEmpty) && targetModel.bundle != nil
            if stillDirty {
                switch targetModel.promptRemainingUnsavedAfterPartialSave(
                    documentTitle: winTitle,
                    actionDescription: "closing this window",
                    discardButtonTitle: hasRunningJob ? "Discard & Stop Job" : "Discard & Close"
                ) {
                case .saveAgain:
                    self.presentSaveBeforeClose(for: targetModel, window: sender, hasRunningJob: hasRunningJob)
                    return
                case .discard:
                    targetModel.isUnsavedCropWorkspace = false
                    targetModel.dirtyMaskLayerIDs.removeAll()
                    targetModel.cleanupStagedCropCacheDirectory()
                    if hasRunningJob {
                        self.cancelRunningBackgroundJobs(on: targetModel)
                    }
                    sender.close()
                    return
                case .cancel:
                    return
                }
            }
            if hasRunningJob {
                self.cancelRunningBackgroundJobs(on: targetModel)
            }
            sender.close()
        })
    }

    /// ⌘W / red close button: drop the bundle, caches, dataset-bound subwindows and GPU textures at once,
    /// so memory returns to baseline and the old image can never reappear when the window is reopened.
    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow else { return }
        if closing === window {
            workbenchWindows.closeDataBoundWindows(keepRunningRunner: !model.runner.wasCancelled)
            model.cleanupStagedCropCacheDirectory()
            model.clear(purgeCaches: true)
            WindowSyncManager.shared.unregister(model)
            let fallbackVisibleExtra = extraDarkroomWindows.first(where: { $0.window.isVisible })?.model
            if lastFocusedDarkroomModel === model {
                lastFocusedDarkroomModel = fallbackVisibleExtra
            }
            if lastFocusedNonQuickViewModel === model {
                lastFocusedNonQuickViewModel = fallbackVisibleExtra
            }
            return
        }
        if let idx = extraDarkroomWindows.firstIndex(where: { $0.window === closing }) {
            let entry = extraDarkroomWindows.remove(at: idx)
            let fallbackVisible: AppModel? = (window?.isVisible == true)
                ? model
                : extraDarkroomWindows.first(where: { $0.window.isVisible })?.model
            if lastFocusedDarkroomModel === entry.model {
                lastFocusedDarkroomModel = fallbackVisible
            }
            if lastFocusedNonQuickViewModel === entry.model {
                lastFocusedNonQuickViewModel = fallbackVisible
            }
            entry.workbench.closeAll()
            entry.model.cleanupStagedCropCacheDirectory()
            entry.model.clear(purgeCaches: true)
            WindowSyncManager.shared.unregister(entry.model)
            entry.window.contentView = nil
        }
    }

    private func openGlobalSingletonWorkbenchWindow(_ sheet: ActiveWorkbenchSheet, preferencesTab: PreferencesTab?) {
        let owner = resolvedOwner(for: NSApp.keyWindow)
        if owner.kind != .preferences && owner.kind != .shortcuts {
            lastFocusedDarkroomModel = owner.model
            if !owner.model.isQuickView {
                lastFocusedNonQuickViewModel = owner.model
            }
        }
        if let tab = preferencesTab {
            model.activePreferencesTab = tab
        }
        let anchorWin = Self.activeWindowModel?.window ?? window
        model.openWorkbenchWindows.insert(sheet.windowKind)
        workbenchWindows.open(sheet, model: model, anchorWindow: anchorWin)
    }

    private func toggleOrFocusSingleton(_ sheet: ActiveWorkbenchSheet, preferencesTab: PreferencesTab? = nil) {
        let kind = sheet.windowKind
        let owner = resolvedOwner(for: NSApp.keyWindow)
        if owner.kind == kind, let wb = owner.workbench {
            wb.close(kind)
            return
        }
        openGlobalSingletonWorkbenchWindow(sheet, preferencesTab: preferencesTab)
    }

    private func toggleOrFocusWorkbench(
        _ kind: WorkbenchWindowKind,
        requiredSpotsTab: SpotsWorkspaceTab? = nil,
        open: (AppModel) -> Void
    ) {
        let owner = resolvedOwner(for: NSApp.keyWindow)
        if let wb = owner.workbench, owner.kind == kind {
            if let reqTab = requiredSpotsTab, owner.model.activeSpotsTab != reqTab {
                open(owner.model)
                return
            }
            wb.close(kind)
            return
        }
        let targetModel: AppModel
        if owner.model !== loadedQuickView?.model,
           (owner.model === model && window?.isVisible == true)
           || extraDarkroomWindows.contains(where: { $0.model === owner.model }) {
            targetModel = owner.model
        } else {
            targetModel = ensureDarkroomWindowVisible()
        }
        open(targetModel)
    }

    @objc private func menuNewWindow() {
        let m = AppModel()
        let wm = WorkbenchWindowManager(model: m, isSecondaryWindow: true)
        m.windowManager = wm
        m.onOpenGlobalSingletonWindow = { [weak self] sheet, tab in
            self?.openGlobalSingletonWorkbenchWindow(sheet, preferencesTab: tab)
        }
        m.onOpenBundleInNewWindow = { [weak self, weak m] bundle, masks, rois, spots, title, displayState in
            self?.openWorkspaceInNewWindow(
                bundle: bundle,
                maskLayers: masks,
                rois: rois,
                spotRuns: spots,
                windowTitle: title,
                displayState: displayState,
                sourceWindow: m?.window
            )
        }
        m.onResetAllWindowPositions = { [weak self] in
            self?.performResetAllWindowPositions()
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
        win.backgroundColor = NSColor(srgbRed: 0x0D / 255.0, green: 0x0D / 255.0, blue: 0x0E / 255.0, alpha: 1)
        win.minSize = NSSize(width: 680, height: 480)
        win.isReleasedWhenClosed = false
        win.collectionBehavior = [.moveToActiveSpace, .fullScreenPrimary]
        win.delegate = self
        win.contentView = makeResizableHostingView(ContentView(model: m))
        let anchorWin = Self.activeWindowModel?.window ?? window
        let targetScreen = anchorWin?.screen ?? NSScreen.main
        let offset = CGFloat((extraDarkroomWindows.count + 1) * 28)
        let allExistingDarkroomWindows: [NSWindow] = {
            var existing: [NSWindow] = []
            if let mainWin = window, mainWin.isVisible, !mainWin.isMiniaturized {
                existing.append(mainWin)
            }
            for extra in extraDarkroomWindows where extra.window.isVisible && !extra.window.isMiniaturized {
                existing.append(extra.window)
            }
            return existing
        }()
        let proposed: NSRect
        if let base = anchorWin?.frame {
            proposed = NSRect(x: base.minX + offset, y: base.minY - offset, width: win.frame.width, height: win.frame.height)
        } else {
            win.center()
            proposed = win.frame
        }
        let cascaded = WindowPlacement.cascadeAvoidingCollision(
            WindowPlacement.ensureOnScreen(proposed, preferredScreen: targetScreen),
            against: allExistingDarkroomWindows,
            on: targetScreen
        )
        win.setFrame(WindowPlacement.ensureOnScreen(cascaded, preferredScreen: targetScreen), display: false)
        m.window = win
        extraDarkroomWindows.append((win, m, wm))
        NSApp.activate()
        win.makeKeyAndOrderFront(nil)
        reconcileFloatingLevels(activeOwner: m, appIsActive: true)
    }

    /// Spawns a fresh independent darkroom window pre-loaded with a cropped lossless 16-bit workspace
    /// (including cropped mask layers, translated ROIs, translated spots, active LUTs, and calibration),
    /// using aspect-aware sizing and side-by-side placement beside `sourceWindow`.
    func openWorkspaceInNewWindow(
        bundle: ChannelBundle,
        maskLayers: [SegmentationMaskLayer],
        rois: [ImageJROI],
        spotRuns: [SpotiflowRun],
        windowTitle: String,
        displayState: CroppedWorkspaceDisplayState = CroppedWorkspaceDisplayState(),
        sourceWindow: NSWindow? = nil
    ) {
        let m = AppModel()
        let wm = WorkbenchWindowManager(model: m, isSecondaryWindow: true)
        m.windowManager = wm
        m.onOpenGlobalSingletonWindow = { [weak self] sheet, tab in
            self?.openGlobalSingletonWorkbenchWindow(sheet, preferencesTab: tab)
        }
        m.onOpenBundleInNewWindow = { [weak self, weak m] b2, m2, r2, s2, t2, ds2 in
            self?.openWorkspaceInNewWindow(
                bundle: b2,
                maskLayers: m2,
                rois: r2,
                spotRuns: s2,
                windowTitle: t2,
                displayState: ds2,
                sourceWindow: m?.window
            )
        }
        m.onResetAllWindowPositions = { [weak self] in
            self?.performResetAllWindowPositions()
        }
        WindowSyncManager.shared.register(m)

        let anchorWin = sourceWindow ?? Self.activeWindowModel?.window ?? window
        let targetScreen = anchorWin?.screen ?? NSScreen.main ?? NSScreen.screens.first
        let vis = targetScreen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let minSize = NSSize(width: 680, height: 480)

        // Aspect-aware smart sizing: longer canvas edge ~440–640 pt + sidebar + bottom inspector, clamped to [minSize, vis * 0.72]
        let imgW = max(1.0, Double(bundle.width))
        let imgH = max(1.0, Double(bundle.height))
        let aspect = imgW / imgH
        let longEdge = min(640.0, max(440.0, max(imgW, imgH)))
        let canvasW = aspect >= 1.0 ? longEdge : max(320.0, longEdge * aspect)
        let canvasH = aspect >= 1.0 ? max(320.0, longEdge / aspect) : longEdge
        let sidebarW = Double(displayState.workspaceMode == .simple ? 280.0 : 316.0)
        let maxW = max(minSize.width, floor(vis.width * 0.72))
        let maxH = max(minSize.height, floor(vis.height * 0.72))
        let targetW = min(max(minSize.width, ceil(canvasW + sidebarW)), maxW)
        let targetH = min(max(minSize.height, ceil(canvasH + 86.0)), maxH)
        let targetSize = NSSize(width: targetW, height: targetH)

        let win = NSWindow(
            contentRect: NSRect(origin: .zero, size: targetSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.title = windowTitle
        win.titlebarAppearsTransparent = true
        win.titleVisibility = .hidden
        win.backgroundColor = NSColor(srgbRed: 0x0D / 255.0, green: 0x0D / 255.0, blue: 0x0E / 255.0, alpha: 1)
        win.minSize = minSize
        win.isReleasedWhenClosed = false
        win.collectionBehavior = [.moveToActiveSpace, .fullScreenPrimary]
        win.delegate = self
        win.contentView = makeResizableHostingView(ContentView(model: m))

        let flanked = WindowPlacement.flankFrame(
            size: targetSize,
            minSize: minSize,
            relativeTo: anchorWin,
            screen: targetScreen
        )
        let existingCropWindows = extraDarkroomWindows.map(\.window).filter { $0 !== anchorWin && $0.isVisible && !$0.isMiniaturized }
        let finalFrame = WindowPlacement.cascadeAvoidingCollision(flanked, against: existingCropWindows, on: targetScreen)
        win.setFrame(WindowPlacement.ensureOnScreen(finalFrame, preferredScreen: targetScreen), display: false)

        m.onToggleCropoutPinned = { [weak self, weak win, weak m] pinned in
            guard let self, let win, let m else { return }
            let appActive = NSApp.isActive
            win.hidesOnDeactivate = false
            win.level = (pinned && appActive) ? .floating : .normal
            if pinned && appActive {
                win.orderFront(nil)
            }
            self.reconcileFloatingLevels(activeOwner: m, appIsActive: appActive)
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
        reconcileFloatingLevels(activeOwner: m, appIsActive: true)
    }

    private var visibleDarkroomWindowsOrdered: [NSWindow] {
        var darkrooms = Set<ObjectIdentifier>()
        if let w = window { darkrooms.insert(ObjectIdentifier(w)) }
        for extra in extraDarkroomWindows { darkrooms.insert(ObjectIdentifier(extra.window)) }
        let ordered = NSApp.orderedWindows.filter {
            darkrooms.contains(ObjectIdentifier($0)) && $0.isVisible && !$0.isMiniaturized
        }
        if ordered.count >= 2 { return ordered }
        var fallback: [NSWindow] = []
        if let w = window, w.isVisible, !w.isMiniaturized { fallback.append(w) }
        for extra in extraDarkroomWindows where extra.window.isVisible && !extra.window.isMiniaturized {
            if !fallback.contains(where: { $0 === extra.window }) {
                fallback.append(extra.window)
            }
        }
        return fallback
    }

    @objc private func menuTileDarkroomWindowsSideBySide() {
        let visible = visibleDarkroomWindowsOrdered
        guard visible.count >= 2 else {
            activeModel.flashStatus("Open at least 2 darkroom windows to tile side by side")
            return
        }
        let first = visible[0]
        let second = visible[1]
        let (leftWin, rightWin) = (first.frame.midX <= second.frame.midX) ? (first, second) : (second, first)
        guard let screen = first.screen ?? NSScreen.main ?? NSScreen.screens.first else { return }
        let vis = screen.visibleFrame
        let gap: CGFloat = 4
        let halfW = floor((vis.width - gap) / 2.0)
        let leftW = max(leftWin.minSize.width, halfW)
        let rightW = max(rightWin.minSize.width, vis.width - halfW - gap)
        let leftFrame = WindowPlacement.ensureOnScreen(
            NSRect(x: vis.minX, y: vis.minY, width: min(leftW, vis.width), height: vis.height),
            preferredScreen: screen
        )
        let rightOriginX = max(vis.minX, vis.maxX - min(rightW, vis.width))
        let rightFrame = WindowPlacement.ensureOnScreen(
            NSRect(x: rightOriginX, y: vis.minY, width: min(rightW, vis.width), height: vis.height),
            preferredScreen: screen
        )
        leftWin.setFrame(leftFrame, display: true, animate: true)
        rightWin.setFrame(rightFrame, display: true, animate: true)
        first.makeKeyAndOrderFront(nil)
        activeModel.flashStatus("Tiled 2 darkroom windows side by side")
    }

    private func performResetAllWindowPositions() {
        let ud = UserDefaults.standard
        for key in ud.dictionaryRepresentation().keys where key.hasPrefix("NSWindow Frame FieldglassSubwindow_") {
            ud.removeObject(forKey: key)
        }
        workbenchWindows.repositionOpenWindows()
        for extra in extraDarkroomWindows {
            extra.workbench.repositionOpenWindows()
        }
    }

    @objc private func menuResetWindowPositions() {
        activeModel.resetAllWindowPositions()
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
        toggleOrFocusSingleton(.preferences, preferencesTab: nil)
    }
    @objc private func menuShortcuts() {
        toggleOrFocusSingleton(.shortcuts, preferencesTab: nil)
    }
    @objc private func menuToggleWorkspaceMode() { activeModel.toggleWorkspaceMode() }
    @objc private func menuPrevFolderImage() { activeModel.stepFolder(by: -1) }
    @objc private func menuNextFolderImage() { activeModel.stepFolder(by: 1) }
    @objc private func menuToggleCompactChannelCards() { activeModel.toggleCompactChannelCards() }
    /// Ensures a darkroom window is visible without stealing focus from an active secondary darkroom window.
    private func ensureDarkroomWindowVisible() -> AppModel {
        let owner = resolvedOwner(for: NSApp.keyWindow)
        if owner.model !== model && owner.model !== loadedQuickView?.model,
           let extra = extraDarkroomWindows.first(where: { $0.model === owner.model }) {
            if extra.window.isMiniaturized { extra.window.deminiaturize(nil) }
            return extra.model
        }
        showMainWindow()
        return model
    }

    @objc private func menuMaskManager() {
        toggleOrFocusWorkbench(.maskManager) { $0.openMaskManager() }
    }
    @objc private func menuSpotManager() {
        toggleOrFocusWorkbench(.spotManager, requiredSpotsTab: .layers) { $0.openSpotManager(tab: .layers) }
    }
    @objc private func menuRunInstantRadialSymmetry() {
        ensureDarkroomWindowVisible().runInstantRadialSymmetryLayer()
    }
    @objc private func menuFindFilter() {
        let owner = resolvedOwner(for: NSApp.keyWindow)
        if loadedQuickView?.hudPanel != nil && owner.effectiveWindow === loadedQuickView?.hudPanel {
            return
        }
        if owner.kind == .shortcuts {
            self.model.triggerFocusSearch(for: .shortcuts)
        } else {
            owner.model.triggerFocusSearch(for: owner.kind)
        }
    }
    @objc private func menuDuplicateROI() {
        guard !isEditingText else { return }
        let owner = resolvedOwner(for: NSApp.keyWindow)
        if owner.kind == .roiManager || (owner.model.showManagedROIs && !owner.model.visibleSelectedROIIDs.isEmpty) {
            owner.model.duplicateSelectedManagedROIs()
        }
    }
    private func isCommandPaletteBlockingKeyWindow() -> Bool {
        let owner = resolvedOwner(for: NSApp.keyWindow)
        guard owner.model.showCommandPalette else { return false }
        if owner.model === model {
            return owner.effectiveWindow === window
        }
        return extraDarkroomWindows.contains(where: { $0.model === owner.model && $0.window === owner.effectiveWindow })
    }

    @objc private func menuUndo() {
        if isEditingText {
            NSApp.sendAction(Selector(("undo:")), to: nil, from: nil)
            return
        }
        guard !isCommandPaletteBlockingKeyWindow() else { return }
        if activeModel.canUndo {
            activeModel.performUndo()
        }
    }
    @objc private func menuRedo() {
        if isEditingText {
            NSApp.sendAction(Selector(("redo:")), to: nil, from: nil)
            return
        }
        guard !isCommandPaletteBlockingKeyWindow() else { return }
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
            model.confirmDiscardUnsavedWorkIfNeeded { [weak self] in
                guard let self else { return }
                self.model.pendingOpenWithSeams = wantsSeams
                self.model.pendingSchemeDiffURL = diffURL
                self.model.pendingSchemeRecipeURL = recipeURL
                self.model.pendingSchemePanel = panelName
                if paths.count == 1, paths[0].pathExtension.lowercased() == "fgproject" {
                    self.model.openProjectSession(from: paths[0])
                } else if paths.count == 1 {
                    let first = paths[0]
                    let startLoadToken = self.model.loadToken
                    self.model.beginImmediateLoadingFeedback(
                        title: first.lastPathComponent,
                        stage: "Opening…",
                        detail: "Scanning sibling channels…",
                        isRemoteVolume: RecentItemsStore.looksRemote(first.path),
                        keepMountedIfOpen: true
                    )
                    Task { [weak self] in
                        let stack = await Task.detached(priority: .userInitiated) {
                            ChannelLoader.findSiblingChannelURLs(for: first)
                        }.value
                        guard let self, self.model.loadToken == startLoadToken else { return }
                        self.model.reload(urls: stack.isEmpty ? paths : stack)
                    }
                } else {
                    self.model.reload(urls: paths)
                }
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
        add(file, "Compare with…", #selector(menuComparePartner), "d", [.control, .command])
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
        edit.addItem(.separator())
        add(edit, "Duplicate ROI", #selector(menuDuplicateROI), "d")
        add(edit, "Find / Filter…", #selector(menuFindFilter), "f")
        addSubmenu(edit, to: main)

        // View
        let view = NSMenu(title: "View")
        add(view, "Command Palette…", #selector(menuCommandPalette), "p", [.command, .shift])
        add(view, "Folder Lightbox…", #selector(menuFolderLightbox), "G", [.shift])
        view.addItem(.separator())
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
        add(compareSub, "Previous 2-Up Partner FOV", #selector(menuPrevComparePartner), "[", [.command])
        add(compareSub, "Next 2-Up Partner FOV", #selector(menuNextComparePartner), "]", [.command])
        add(compareSub, "Swap 2-Up Primary & Partner", #selector(menuSwapTwoUpCompare), "", [])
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
        add(analyze, "Spots (DoG · RS-FISH · Spotiflow)…", #selector(menuSpotManager), "o", [.command, .shift])
        add(analyze, "Spot PSF & Overlap…", #selector(menuSpotiflowInvestigator), "o", [.command, .option])
        add(analyze, "Run Spotiflow Batch…", #selector(menuRunSpotiflow), "", [])
        add(analyze, "Import Spots CSV…", #selector(menuLoadSpotiflowCSV), "", [])
        add(analyze, "Analysis Studio (Threshold & Colocalization)…", #selector(menuAnalysisStudio), "t", [.command, .shift])
        add(analyze, "Spatial Compartments…", #selector(menuSpatialCompartments), "k", [.command, .option])
        add(analyze, "Set Scale / Calibration…", #selector(menuSetCalibration), "k", [.command, .shift])
        analyze.addItem(.separator())
        add(analyze, "Jump to Best-Focus Z", #selector(menuJumpToBestFocusZ), "", [])
        add(analyze, "Cell Counter Mode", #selector(menuToggleCellCounterMode), "", [])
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
        add(windowMenu, "Tile Darkroom Windows Side by Side", #selector(menuTileDarkroomWindowsSideBySide), "")
        add(windowMenu, "Reset Panel Positions", #selector(menuResetWindowPositions), "")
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
        toggleOrFocusWorkbench(.spatialCompanion) { $0.openSpatialWorkbench() }
    }
    @objc private func menuExport() {
        if loadedQuickView?.isKeyPanel == true {
            activeModel.presentQuickExportPNGPanel()
        } else {
            toggleOrFocusWorkbench(.exportStudio) { $0.presentExportPanel() }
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
        loadedQuickView?.model.reloadRecentItemsFromStore()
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
                let mi = NSMenuItem(title: "\(item.title)  (\(item.detailBadge))", action: #selector(menuOpenRecentProject(_:)), keyEquivalent: "")
                if let img = NSImage(systemSymbolName: "shippingbox", accessibilityDescription: nil) {
                    img.isTemplate = true
                    mi.image = img
                }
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
                let mi = NSMenuItem(title: "\(folder.name) — \(folder.parentPath)", action: #selector(menuOpenRecentFolder(_:)), keyEquivalent: "")
                if let img = NSImage(systemSymbolName: "folder", accessibilityDescription: nil) {
                    img.isTemplate = true
                    mi.image = img
                }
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
    /// Excludes Preferences, Pipeline Runner, Shortcuts, and Folder Lightbox (which owns its own star/pick/reject
    /// and navigation shortcuts; `Esc`, `⌘Z`, `⇧⌘Z`, `⌘.`, `⌘↩` still work where applicable).
    private func supportsFloatingWorkbenchShortcuts(_ kind: WorkbenchWindowKind) -> Bool {
        kind != .preferences && kind != .runner && kind != .shortcuts && kind != .folderLightbox
    }

    private var activeWorkbenchWindowKind: WorkbenchWindowKind? {
        resolvedOwner(for: NSApp.keyWindow).kind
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
        let owner = resolvedOwner(for: effectiveKey)
        let ownerModel = owner.model
        let ownerWorkbench = owner.workbench
        let isQuickViewKey = (loadedQuickView?.hudPanel != nil && owner.effectiveWindow === loadedQuickView?.hudPanel)
        let ownerDarkroomWindow: NSWindow? = {
            if isQuickViewKey { return loadedQuickView?.hudPanel }
            if ownerModel === model { return window }
            return extraDarkroomWindows.first(where: { $0.model === ownerModel })?.window
        }()

        // Safe ⌘W: close topmost popover first, else close floating workbench window — never close Darkroom behind!
        if lowerChars == "w", mods == [.command] {
            if ownerModel.showCommandPalette {
                ownerModel.showCommandPalette = false
                return nil
            }
            if let rawKey = effectiveKey, dismissTopmostPopover(in: rawKey) {
                return nil
            }
            if let hostWin = owner.effectiveWindow, hostWin !== effectiveKey, dismissTopmostPopover(in: hostWin) {
                return nil
            }
            if let wb = ownerWorkbench, let kind = owner.kind {
                wb.close(kind)
                return nil
            }
            return event
        }

        // Universal ⇧⌘P: toggle fuzzy Command Palette (works even while typing so ⇧⌘P dismisses cleanly).
        if lowerChars == "p", mods == [.command, .shift], !isQuickViewKey {
            if ownerModel.showCommandPalette {
                ownerModel.showCommandPalette = false
                if let canvas = ownerModel.canvas {
                    ownerDarkroomWindow?.makeFirstResponder(canvas)
                }
            } else {
                let targetModel = (ownerModel === model) ? ensureDarkroomWindowVisible() : ownerModel
                if owner.kind != nil || targetModel.window?.isVisible != true {
                    targetModel.bringMainWindowToFront()
                }
                targetModel.showCommandPalette = true
            }
            return nil
        }

        // ⌘[ / ⌘]: step right-pane Partner FOV in Synced 2-Up Folder Compare.
        if mods == [.command], (rawChars == "[" || rawChars == "]"), !isQuickViewKey,
           !(ownerModel.showCommandPalette && owner.effectiveWindow === ownerDarkroomWindow),
           ownerModel.isSideBySideCompareActive {
            ownerModel.stepComparePartnerInFolder(by: rawChars == "]" ? 1 : -1)
            return nil
        }

        // ⌘. in DIPS Runner: stop running job cleanly (never close behind a running subprocess!);
        // when idle and not editing text, close the Runner window.
        if rawChars == ".", mods == [.command], owner.kind == .runner {
            if ownerModel.runner.isRunning {
                ownerModel.runner.cancel()
                return nil
            }
            if !editing, let wb = ownerWorkbench {
                wb.close(.runner)
                return nil
            }
        }

        // Universal ⌘F: focus the active window's search / filter field (Sidebar, ROI, Mask, Spot, Spatial, Shortcuts).
        if lowerChars == "f", mods == [.command], !isQuickViewKey,
           !(ownerModel.showCommandPalette && owner.effectiveWindow === ownerDarkroomWindow) {
            if owner.kind == .shortcuts {
                self.model.triggerFocusSearch(for: .shortcuts)
            } else {
                ownerModel.triggerFocusSearch(for: owner.kind)
            }
            return nil
        }

        // Universal ⌘Z / ⇧⌘Z Undo & Redo across ALL windows (darkroom, secondary darkrooms,
        // QuickView, and every floating workbench window). When editing text, NEVER fall through an empty
        // text-field undo stack into the microscopy canvas undo stack!
        if lowerChars == "z", (mods == [.command] || mods == [.command, .shift]) {
            if editing {
                return event
            }
            guard !(ownerModel.showCommandPalette && owner.effectiveWindow === ownerDarkroomWindow) else {
                return nil
            }
            let isRedo = mods.contains(.shift)
            if isRedo {
                if ownerModel.canRedo {
                    ownerModel.performRedo()
                    return nil
                }
            } else {
                if ownerModel.canUndo {
                    ownerModel.performUndo()
                    return nil
                }
            }
            return event
        }

        // Esc while editing text: dismiss Command Palette first if open, else dispatch cancelOperation so
        // SwiftUI `.onExitCommand` fires cleanly and restore canvas responder on darkroom windows.
        if event.keyCode == 53, editing {
            if ownerModel.showCommandPalette {
                ownerModel.showCommandPalette = false
                if let canvas = ownerModel.canvas {
                    ownerDarkroomWindow?.makeFirstResponder(canvas)
                }
                return nil
            }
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

        // While Command Palette is open on the active darkroom window (and focus is outside its search field),
        // Esc closes the palette, ↑/↓/Return pass through to CommandPaletteView, and all other darkroom keys
        // are consumed so nothing deletes ROIs/masks or alters canvas state behind the open palette.
        if ownerModel.showCommandPalette, owner.effectiveWindow === ownerDarkroomWindow, !isQuickViewKey {
            switch event.keyCode {
            case 53: // Esc
                ownerModel.showCommandPalette = false
                if let canvas = ownerModel.canvas {
                    ownerDarkroomWindow?.makeFirstResponder(canvas)
                }
                return nil
            case 125, 126, 36, 76: // ↓ / ↑ / Return / Enter
                return event
            default:
                if mods.contains(.command) && (lowerChars == "q" || lowerChars == "h" || lowerChars == "m") {
                    return event
                }
                return nil
            }
        }

        // Multi-Class Cell Counter: plain 1–8 switches active counter class instead of toggling channels.
        if mods.isEmpty, !isQuickViewKey, ownerModel.isCellCounterMode,
           owner.kind != .exportStudio,
           (owner.kind.map(supportsFloatingWorkbenchShortcuts) ?? true),
           let n = Int(lowerChars), (1...8).contains(n) {
            ownerModel.setActiveCounterClass(n)
            return nil
        }

        // ⇧G: open Folder Lightbox / Contact Sheet.
        if lowerChars == "g", mods == [.shift], !isQuickViewKey,
           (ownerModel.bundle != nil || !ownerModel.folderTIFFs.isEmpty) {
            let allowLightbox = owner.kind.map(supportsFloatingWorkbenchShortcuts) ?? true
            if allowLightbox {
                ownerModel.openFolderLightbox()
                return nil
            }
        }

        // `?` toggles the app-wide singleton Shortcuts overlay.
        if rawChars == "?", nonShiftMods.isEmpty {
            toggleOrFocusSingleton(.shortcuts, preferencesTab: nil)
            return nil
        }

        // ⌘A (Select All when not editing text): ROI Manager selects all filtered ROIs;
        // Darkroom canvas selects all visible ROIs when ROIs are shown.
        if lowerChars == "a", mods == [.command] {
            if owner.kind == .roiManager {
                ownerModel.roiSelectAllSignal &+= 1
                return nil
            }
            if owner.kind == nil, owner.effectiveWindow === ownerDarkroomWindow, !isQuickViewKey,
               ownerModel.showManagedROIs, !ownerModel.managedROIs.isEmpty {
                let visible = ownerModel.managedROIs.filter(\.isVisible)
                if !visible.isEmpty {
                    ownerModel.selectAllROIs(visible)
                    ownerModel.flashStatus("Selected all \(visible.count) visible ROI\(visible.count == 1 ? "" : "s")")
                    return nil
                }
            }
        }

        // ⌘D (Duplicate ROI when not editing text): works in ROI Manager and on Darkroom canvas.
        if lowerChars == "d", mods == [.command], !isQuickViewKey {
            if owner.kind == .roiManager, !ownerModel.effectiveSelectedROIIDs.isEmpty {
                ownerModel.duplicateSelectedManagedROIs()
                return nil
            }
            if owner.kind == nil, owner.effectiveWindow === ownerDarkroomWindow,
               ownerModel.showManagedROIs, !ownerModel.visibleSelectedROIIDs.isEmpty {
                ownerModel.duplicateSelectedManagedROIs()
                return nil
            }
        }

        // Spacebar: during any active draw/ruler/crop/landmark mode, Space strictly activates temporary pan
        // (NEVER fires Blink or clicks random focused buttons!). Outside draw tools, suppress key-repeat strobing
        // and consume plain Space on Darkroom & canvas-forwarding workbenches even when `!canSpaceBlink`.
        if event.keyCode == 49, nonShiftMods.isEmpty {
            if ownerModel.hasActiveDrawTool {
                ownerModel.isSpacePanning = true
                ownerModel.canvas?.refreshCanvasCursor()
                return nil
            }
            if event.isARepeat { return nil }
            if owner.kind == nil, !isQuickViewKey, mods.isEmpty, ownerModel.bundle != nil {
                if ownerModel.canSpaceBlink {
                    ownerModel.spaceAction()
                } else {
                    ownerModel.flashStatus("Space blink needs a partner image (⌃⌘D), DIPS stage, or raw sibling")
                }
                return nil
            }
        }

        // Universal ⌘= / ⌘+ / ⌘- / ⌘_ zoom support (excluded in Preferences, Runner, and Shortcuts).
        if mods == [.command] || mods == [.command, .shift] {
            let allowZoom = owner.kind.map(supportsFloatingWorkbenchShortcuts) ?? true
            if allowZoom, ownerModel.bundle != nil {
                if rawChars == "=" || rawChars == "+" {
                    ownerModel.zoomStep(in: true)
                    return nil
                } else if rawChars == "-" || rawChars == "_" {
                    ownerModel.zoomStep(in: false)
                    return nil
                }
            }
        }

        // Hierarchical Esc:
        // 1. Dismiss topmost popover
        // 2. Cancel active image load
        // 3. Cancel active ROI move / resize drag
        // 4. Floating workbench: cancel active draw tool -> else close workbench
        // 5. Darkroom: dismiss error banner -> else escapeAction()
        if event.keyCode == 53 {
            if dismissTopmostPopover(in: key) {
                return nil
            }
            if let hostWin = owner.effectiveWindow, hostWin !== key, dismissTopmostPopover(in: hostWin) {
                return nil
            }
            if ownerModel.isLoading {
                ownerModel.cancelLoad()
                return nil
            }
            if ownerModel.cancelActiveROIMoveOrResize() {
                return nil
            }
            if let wb = ownerWorkbench, let kind = owner.kind {
                guard wb.window(for: kind)?.attachedSheet == nil else { return event }
                let isDrawToolHost = (kind == .roiManager || kind == .maskManager || kind == .spotManager || kind == .analysisStudio || kind == .spatialCompanion)
                if isDrawToolHost, ownerModel.cancelActiveDrawToolOnly() {
                    return nil
                }
                if ownerModel.consumeSubwindowEscape(for: kind) {
                    return nil
                }
                wb.close(kind)
                return nil
            }
            guard owner.effectiveWindow === ownerDarkroomWindow, ownerDarkroomWindow?.attachedSheet == nil else { return event }
            if ownerModel.errorMessage != nil {
                ownerModel.dismissError()
                return nil
            }
            return ownerModel.escapeAction() ? nil : event
        }

        // Unified floating workbench shortcut forwarding (all non-modal floating windows except Preferences, Runner & Shortcuts).
        if let wb = ownerWorkbench, let kind = owner.kind {
            if handleFloatingWorkbenchKeyEvent(event, ownerModel: ownerModel, ownerWorkbench: wb, kind: kind, isEditing: editing) {
                return nil
            }
        }

        // Darkroom non-editing keyboard fallbacks (work even when SwiftUI sidebar/toolbar has focus instead of Metal canvas):
        if owner.kind == nil, owner.effectiveWindow === ownerDarkroomWindow, !isQuickViewKey, nonShiftMods.isEmpty {
            // Return / Enter: commit active polygon/multi-point -> zoom selected ROI -> zoom selected cell -> zoom selected spot.
            if mods.isEmpty, (event.keyCode == 36 || event.keyCode == 76) {
                if ownerModel.activePolygonPoints.count >= 3 {
                    ownerModel.commitActivePolygonROI()
                    return nil
                }
                if !ownerModel.activeMultiPoints.isEmpty {
                    ownerModel.commitActiveMultiPointROI()
                    return nil
                }
                if ownerModel.showManagedROIs,
                   let selID = ownerModel.selectedROIID,
                   ownerModel.visibleSelectedROIIDs.contains(selID) {
                    ownerModel.zoomToManagedROI(selID)
                    return nil
                }
                if let cell16 = ownerModel.selectedCellID {
                    ownerModel.selectAndCenter(cell: cell16)
                    return nil
                }
                if let spotID = ownerModel.selectedSpotID,
                   let targetRun = ownerModel.allSpotiflowRuns.first(where: { $0.id == ownerModel.selectedSpotRunID }) ?? ownerModel.activeSpotiflowRun,
                   let sp = targetRun.dataset.spots.first(where: { $0.id == spotID }) {
                    ownerModel.zoomToSpot(sp, runID: targetRun.id)
                    return nil
                }
            }
            // Delete / Forward Delete: pop last active ROI vertex -> visible selected managed ROIs ->
            // undoable Crop box -> undoable Ruler -> undoable hide selected mask cell!
            if mods.isEmpty, (event.keyCode == 51 || event.keyCode == 117) {
                if ownerModel.popLastActiveROIVertex() {
                    return nil
                }
                if ownerModel.showManagedROIs, !ownerModel.visibleSelectedROIIDs.isEmpty {
                    ownerModel.deleteSelectedManagedROI()
                    return nil
                }
                if ownerModel.spotROIRect != nil {
                    ownerModel.clearSpotROI(recordUndoHistory: true)
                    ownerModel.flashStatus("Cleared Crop / ROI box (⌘Z to undo)")
                    return nil
                }
                if ownerModel.ruler != nil {
                    ownerModel.clearRuler(recordUndoHistory: true)
                    ownerModel.flashStatus("Cleared ruler (⌘Z to undo)")
                    return nil
                }
                if ownerModel.showMasks,
                   let sel32 = ownerModel.selectedCellID32 ?? ownerModel.selectedCellID.map(UInt32.init) {
                    ownerModel.toggleExcludeMaskCell(sel32)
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
            // Plain ← / → folder & drop-queue browsing whenever no visible ROI selection or draw tool is active.
            if mods.isEmpty, (event.keyCode == 123 || event.keyCode == 124),
               (!ownerModel.showManagedROIs || ownerModel.visibleSelectedROIIDs.isEmpty),
               !ownerModel.hasActiveDrawTool,
               ownerModel.folderTIFFs.count > 1 {
                ownerModel.stepFolder(by: event.keyCode == 123 ? -1 : 1)
                return nil
            }
            // Main/secondary darkroom fallback for Shift+= (`+`), unshifted `=`, Shift+- (`_`), and `-`.
            if ownerModel.bundle != nil {
                if rawChars == "=" || rawChars == "+" {
                    ownerModel.zoomStep(in: true)
                    return nil
                }
                if rawChars == "-" || rawChars == "_" {
                    ownerModel.zoomStep(in: false)
                    return nil
                }
            }
        }
        return event
    }

    /// Unified keyboard router for ALL non-modal floating workbench windows.
    /// Checks context-local keys first, then capability-validated universal canvas/view/channel/hyperstack shortcuts.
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
        let bundle = ownerModel.bundle
        let hasBundle = (bundle != nil)
        let isLabelMask = bundle?.isLabelMask == true
        let isRGB = bundle?.isStandardRGB == true

        // ⌘⌫ in Spots Manager (Layers & Table tab) removes the active spot layer (session-only, undoable).
        if kind == .spotManager, ownerModel.activeSpotsTab == .layers, mods == [.command], (event.keyCode == 51 || event.keyCode == 117) {
            if event.isARepeat { return true }
            if let activeID = ownerModel.activeSpotiflowRun?.id {
                ownerModel.removeSpotLayer(activeID)
                return true
            }
            return false
        }

        // ⌘⌫ in Masks Manager removes/trashes the selected mask layer(s) (undoable with ⌘Z; protected upstream files stay on disk).
        if kind == .maskManager, mods == [.command], (event.keyCode == 51 || event.keyCode == 117) {
            if event.isARepeat { return true }
            if !ownerModel.maskLayers.isEmpty, ownerModel.bundle?.isLabelMask != true {
                ownerModel.maskLayerDeleteKeySignal &+= 1
                return true
            }
            return false
        }

        // ⌥+Arrows / ⌥⇧+Arrows in ROI Manager nudge visible selected ROIs (1 px / 10 px).
        if kind == .roiManager, (mods == [.option] || mods == [.option, .shift]),
           ownerModel.showManagedROIs, !ownerModel.visibleSelectedROIIDs.isEmpty {
            let step: Double = mods.contains(.shift) ? 10.0 : 1.0
            switch event.keyCode {
            case 123: ownerModel.nudgeSelectedROIs(dx: -step, dy: 0); return true
            case 124: ownerModel.nudgeSelectedROIs(dx: step, dy: 0); return true
            case 125: ownerModel.nudgeSelectedROIs(dx: 0, dy: step); return true
            case 126: ownerModel.nudgeSelectedROIs(dx: 0, dy: -step); return true
            default: break
            }
        }

        // Option-modified universal shortcuts (⌥1–9 Solo channel, ⌥←/⌥→ Folder browse)
        if mods == [.option] {
            if let b = bundle, !isLabelMask, b.channels.count > 1,
               let n = Int(lowerChars), (1...min(9, b.channels.count)).contains(n) {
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
            if mods.isEmpty {
                if event.keyCode == 125 || event.keyCode == 126 {
                    ownerModel.roiStepRowDelta = (event.keyCode == 125 ? 1 : -1)
                    ownerModel.roiStepRowSignal &+= 1
                    return true
                }
                if event.keyCode == 51 || event.keyCode == 117 {
                    if ownerModel.popLastActiveROIVertex() { return true }
                    if !ownerModel.effectiveSelectedROIIDs.isEmpty {
                        ownerModel.deleteSelectedROIs()
                        return true
                    }
                }
                if event.keyCode == 36 || event.keyCode == 76 {
                    if ownerModel.activePolygonPoints.count >= 3 {
                        ownerModel.commitActivePolygonROI()
                        return true
                    }
                    if !ownerModel.activeMultiPoints.isEmpty {
                        ownerModel.commitActiveMultiPointROI()
                        return true
                    }
                    if let selID = ownerModel.selectedROIID ?? ownerModel.effectiveSelectedROIIDs.first {
                        ownerModel.zoomToManagedROI(selID)
                        return true
                    }
                }
                if hasBundle {
                    switch lowerChars {
                    case "t": ownerModel.addCurrentSelectionToROIManager(); return true
                    case "r":
                        if !ownerModel.splitGrid { ownerModel.toggleRulerMode(); return true }
                    case "x": ownerModel.toggleSpotROIMode(autoOpenInvestigator: false); return true
                    default: break
                    }
                }
            }
        case .maskManager:
            if mods.isEmpty {
                if event.keyCode == 125 || event.keyCode == 126 {
                    ownerModel.maskStepRowDelta = (event.keyCode == 125 ? 1 : -1)
                    ownerModel.maskStepRowSignal &+= 1
                    return true
                }
                if event.keyCode == 51 || event.keyCode == 117 {
                    ownerModel.maskDeleteKeySignal &+= 1
                    return true
                }
                if event.keyCode == 36 || event.keyCode == 76 {
                    if let cell16 = ownerModel.selectedCellID {
                        ownerModel.selectAndCenter(cell: cell16)
                        return true
                    }
                    if let id32 = ownerModel.selectedCellID32,
                       let stat = ownerModel.lastMaskStats?.objects.first(where: { $0.id == id32 }) {
                        ownerModel.focus(onImage: CGPoint(x: stat.centroidX, y: stat.centroidY), atScale: 2.0)
                        return true
                    }
                }
            }
        case .spotManager:
            if mods.isEmpty {
                if [123, 124, 125, 126].contains(event.keyCode) {
                    let delta = (event.keyCode == 123 || event.keyCode == 126) ? -1 : 1
                    if ownerModel.activeSpotInvestigatorListTabIsOverlap {
                        ownerModel.spotOverlapClusterStepDelta = delta
                        ownerModel.spotOverlapClusterStepSignal &+= 1
                        return true
                    }
                    ownerModel.spotStepRowDelta = delta
                    ownerModel.spotStepRowSignal &+= 1
                    return true
                }
                if event.keyCode == 51 || event.keyCode == 117 {
                    ownerModel.spotDeleteKeySignal &+= 1
                    return true
                }
                if event.keyCode == 36 || event.keyCode == 76,
                   let spotID = ownerModel.selectedSpotID,
                   let targetRun = ownerModel.allSpotiflowRuns.first(where: { $0.id == ownerModel.selectedSpotRunID }) ?? ownerModel.activeSpotiflowRun,
                   let sp = targetRun.dataset.spots.first(where: { $0.id == spotID }) {
                    ownerModel.zoomToSpot(sp, runID: targetRun.id)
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
                if event.keyCode == 123 || event.keyCode == 124 {
                    ownerModel.zOrthoStepCellDelta = (event.keyCode == 123 ? -1 : 1)
                    ownerModel.zOrthoStepCellSignal &+= 1
                    return true
                }
            }
        default:
            break
        }

        // 2. Universal Canvas / View / Channel / Compare / Hyperstack shortcuts (strictly capability-validated)
        guard let b = bundle else { return false }

        if mods == [.shift] {
            if lowerChars == "a" {
                guard !isLabelMask && !isRGB else { return false }
                ownerModel.smartBrightnessAll(); return true
            }
            if lowerChars == "f" {
                guard !isLabelMask else { return false }
                ownerModel.toggleFullWindowAll(); return true
            }
            if lowerChars == "g" {
                ownerModel.openFolderLightbox(); return true
            }
            if rawChars == "{" || rawChars == "[" {
                if b.stackDimensions?.hasT == true {
                    ownerModel.stepT(-1)
                    return true
                }
                return false
            }
            if rawChars == "}" || rawChars == "]" {
                if b.stackDimensions?.hasT == true {
                    ownerModel.stepT(1)
                    return true
                }
                return false
            }
            if rawChars == "+" || rawChars == "=" {
                ownerModel.zoomStep(in: true)
                return true
            }
            if rawChars == "_" || rawChars == "-" {
                ownerModel.zoomStep(in: false)
                return true
            }
            return false
        }

        guard mods.isEmpty else { return false }

        if let n = Int(lowerChars), (1...9).contains(n) {
            guard !isLabelMask, n <= b.channels.count else { return false }
            ownerModel.toggleVisibility(n - 1)
            return true
        }
        if event.keyCode == 49 {
            if event.isARepeat || ownerModel.hasActiveDrawTool { return true }
            if ownerModel.canSpaceBlink {
                ownerModel.spaceAction()
            } else {
                ownerModel.flashStatus("Space blink needs a partner image (⌃⌘D), DIPS stage, or raw sibling")
            }
            return true
        }

        switch lowerChars {
        case "0": ownerModel.fit(); return true
        case "=", "+": ownerModel.zoomStep(in: true); return true
        case "-", "_": ownerModel.zoomStep(in: false); return true
        case "a":
            guard !isLabelMask && !isRGB else { return false }
            ownerModel.autoWindowAll(); return true
        case "l":
            guard !isLabelMask && !isRGB else { return false }
            ownerModel.toggleLogGamma(); return true
        case "f":
            guard !isLabelMask else { return false }
            ownerModel.cycleLUT(); return true
        case "c":
            guard !isLabelMask else { return false }
            ownerModel.toggleClipOverlay(); return true
        case "m":
            let hasLoadedMask = b.hasMaskOverlay || ownerModel.spatialMaskA != nil || !ownerModel.maskLayers.isEmpty
            let hasDeferredMask = !isLabelMask && b.maskURL != nil
            guard !isLabelMask, (hasLoadedMask || hasDeferredMask), !ownerModel.isMaskLoading else { return false }
            ownerModel.toggleMasks(); return true
        case "o":
            guard ownerModel.canShowSpots else { return false }
            ownerModel.toggleSpots(); return true
        case "s":
            guard ownerModel.canShowSeams else { return false }
            ownerModel.toggleSeams(); return true
        case "b":
            guard ownerModel.canShowScaleBar else { return false }
            ownerModel.toggleScaleBar(); return true
        case "g":
            guard ownerModel.canSplitGrid else { return false }
            ownerModel.toggleSplitGrid(); return true
        case "i":
            if ownerModel.cleanView { ownerModel.setCleanView(false) }
            ownerModel.showProvenancePopover.toggle()
            return true
        case "w":
            guard !ownerModel.splitGrid && (ownerModel.canCompare || ownerModel.compareMode != .off) else { return false }
            ownerModel.toggleCompare(.wipe); return true
        case "d":
            guard !ownerModel.splitGrid && (ownerModel.canCompare || ownerModel.compareMode != .off) else { return false }
            ownerModel.toggleCompare(.difference); return true
        case "[":
            if b.stackDimensions?.hasZ == true { ownerModel.stepZ(-1); return true }
            return false
        case "]":
            if b.stackDimensions?.hasZ == true { ownerModel.stepZ(1); return true }
            return false
        case "p":
            if ownerModel.supportsZProjectionModes, !ownerModel.isMIPComputing {
                ownerModel.toggleMIP()
                return true
            }
            return false
        case "\\":
            if ownerModel.canPlayCine { ownerModel.toggleCine(); return true }
            return false
        case "r":
            guard kind != .exportStudio, !ownerModel.splitGrid else { return false }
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
        return (isDarkroom || loadedQuickView?.isKeyPanel == true) && key?.sheetParent == nil && key?.attachedSheet == nil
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
        toggleOrFocusWorkbench(.zOrtho) { $0.openZOrthoForSelectedCell() }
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
        toggleOrFocusWorkbench(.spotManager, requiredSpotsTab: .inspector) { $0.openSpotiflowInvestigator() }
    }
    @objc private func menuROIManager() {
        toggleOrFocusWorkbench(.roiManager) { $0.openROIManager() }
    }
    @objc private func menuAddSelectionToROI() { plainKey { $0.addCurrentSelectionToROIManager() } }
    @objc private func menuMeasureROIs() {
        let m = ensureDarkroomWindowVisible()
        m.measureManagedROIs()
        m.openROIManager()
    }
    @objc private func menuAnalysisStudio() {
        toggleOrFocusWorkbench(.analysisStudio) { $0.openAnalysisStudio() }
    }
    @objc private func menuSpatialCompartments() {
        ensureDarkroomWindowVisible().openSpatialCompartments()
    }
    @objc private func menuSetCalibration() {
        ensureDarkroomWindowVisible().openCalibrationPopover()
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
        toggleOrFocusWorkbench(.runner) { $0.openRunner() }
    }
    @objc private func menuRunSpotiflow() {
        ensureDarkroomWindowVisible().openRunner(.spots)
    }
    @objc private func menuCommandPalette() {
        let m = ensureDarkroomWindowVisible()
        m.showCommandPalette.toggle()
        if !m.showCommandPalette, let canvas = m.canvas {
            m.window?.makeFirstResponder(canvas)
        }
    }
    @objc private func menuFolderLightbox() {
        ensureDarkroomWindowVisible().openFolderLightbox()
    }
    @objc private func menuPrevComparePartner() {
        activeModel.stepComparePartnerInFolder(by: -1)
    }
    @objc private func menuNextComparePartner() {
        activeModel.stepComparePartnerInFolder(by: 1)
    }
    @objc private func menuSwapTwoUpCompare() {
        activeModel.swapTwoUpPrimaryAndPartner()
    }
    @objc private func menuJumpToBestFocusZ() {
        activeModel.computeFocusCurveAndJumpToBestZ(jumpToBest: true)
    }
    @objc private func menuToggleCellCounterMode() {
        let m = ensureDarkroomWindowVisible()
        m.setCellCounterMode(!m.isCellCounterMode)
    }
    @objc private func menuPixelGrid() { activeModel.togglePixelGrid() }
    @objc private func menuPeakMip() { activeModel.togglePeakPreservingMip() }
    @objc private func menuToggleChannel(_ sender: NSMenuItem) {
        activeModel.toggleVisibility(sender.tag)
    }
    @objc private func menuSoloChannel(_ sender: NSMenuItem) { activeModel.solo(sender.tag) }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        let owner = resolvedOwner(for: NSApp.keyWindow)
        let model = owner.model
        let hasBundle = model.bundle != nil
        let isLabelMask = model.bundle?.isLabelMask == true
        let isRGB = model.bundle?.isStandardRGB == true
        let inQuickView = (loadedQuickView?.hudPanel != nil && owner.effectiveWindow === loadedQuickView?.hudPanel)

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
        case #selector(menuCommandPalette):
            item.state = model.showCommandPalette ? .on : .off
            return !inQuickView
        case #selector(menuFolderLightbox):
            item.state = model.showFolderLightbox ? .on : .off
            return !inQuickView && (hasBundle || !model.folderTIFFs.isEmpty)
        case #selector(menuPrevComparePartner), #selector(menuNextComparePartner):
            return !inQuickView && model.isSideBySideCompareActive && model.folderTIFFs.count > 1
        case #selector(menuSwapTwoUpCompare):
            return !inQuickView && model.isSideBySideCompareActive
        case #selector(menuJumpToBestFocusZ):
            return !inQuickView && hasBundle && model.bundle?.stackDimensions?.hasZ == true && !model.isComputingFocusCurve
        case #selector(menuToggleCellCounterMode):
            item.state = model.isCellCounterMode ? .on : .off
            return !inQuickView && hasBundle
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
            let wbKind = activeWorkbenchWindowKind
            if wbKind == .zOrtho || wbKind == .exportStudio {
                return false
            }
            return hasBundle
        case #selector(menuFindFilter):
            return !inQuickView
        case #selector(menuDuplicateROI):
            guard !isEditingText, !inQuickView, hasBundle else { return false }
            if activeWorkbenchWindowKind == .roiManager {
                return !model.effectiveSelectedROIIDs.isEmpty
            }
            return model.showManagedROIs && !model.visibleSelectedROIIDs.isEmpty
        case #selector(menuTileDarkroomWindowsSideBySide):
            return visibleDarkroomWindowsOrdered.count >= 2
        case #selector(menuResetWindowPositions):
            return true
        case #selector(menuUndo):
            if isEditingText {
                if let um = (NSApp.keyWindow?.firstResponder as? NSTextView)?.undoManager, um.canUndo {
                    item.title = um.undoMenuItemTitle
                    return true
                }
                item.title = "Undo"
                return false
            }
            if isCommandPaletteBlockingKeyWindow() {
                item.title = "Undo"
                return false
            }
            item.title = model.undoActionName.map { "Undo \($0)" } ?? "Undo"
            return model.canUndo
        case #selector(menuRedo):
            if isEditingText {
                if let um = (NSApp.keyWindow?.firstResponder as? NSTextView)?.undoManager, um.canRedo {
                    item.title = um.redoMenuItemTitle
                    return true
                }
                item.title = "Redo"
                return false
            }
            if isCommandPaletteBlockingKeyWindow() {
                item.title = "Redo"
                return false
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
        case #selector(menuSetCalibration):
            return !inQuickView && hasBundle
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
            return hasBundle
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
            if isLabelMask {
                item.state = .off
                return false
            }
            let hasLoaded = model.bundle?.hasMaskOverlay == true || model.spatialMaskA != nil || !model.maskLayers.isEmpty
            let hasDeferred = model.bundle?.maskURL != nil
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
            return !inQuickView && hasBundle && activeWorkbenchWindowKind != .exportStudio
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
