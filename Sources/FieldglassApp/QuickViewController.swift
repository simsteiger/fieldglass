import AppKit
import SwiftUI
import FieldglassCore

// MARK: - Controller

/// Floating QuickView HUD (Services menu, menu bar, optional opt-in hotkey): own lightweight AppModel, same Metal r16Uint compositor.
@MainActor
final class QuickViewController: NSObject, NSWindowDelegate {
    let model = AppModel()
    private var panel: NSPanel?
    private var keyMonitor: Any?

    override init() {
        super.init()
        model.isQuickView = true
        model.onPromoteFromQuickView = { [weak self] in
            self?.promote()
        }
    }

    /// Promotes the HUD's bundle and full view state into the main window (wired by AppDelegate).
    var onPromote: ((ViewStateSnapshot) -> Void)?

    var isVisible: Bool { panel?.isVisible == true }
    var isKeyPanel: Bool { panel?.isKeyWindow == true }
    var hudPanel: NSPanel? { panel }

    // MARK: Show / hide

    func show(urls: [URL]) {
        let panel = ensurePanel()
        model.hint = nil
        if urls.contains(where: { ["fgproject", "roi", "lut"].contains($0.pathExtension.lowercased()) }) {
            model.handleDroppedURLs(urls)
        } else {
            model.reload(urls: urls)
        }
        present(panel)
    }

    func show(hint: String) {
        let panel = ensurePanel()
        if model.bundle != nil {
            model.hint = nil
            model.flashStatus(hint)
        } else {
            model.hint = hint
        }
        present(panel)
    }

    /// Hides the HUD and immediately drops its bundle, stage cache and GPU textures.
    func close() {
        panel?.orderOut(nil)
        model.clear()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        AppDelegate.shared?.noteQuickViewFocused()
    }

    /// Opt-in global hotkey: close if open, otherwise QuickView whatever is selected in Finder.
    func toggleFromHotKey() {
        if let panel, panel.isVisible, NSApp.isActive {
            close()
            return
        }
        quickViewFinderSelection()
    }

    func quickViewFinderSelection() {
        switch FinderBridge.currentSelection() {
        case .items(let urls):
            show(urls: urls)
        case .frontFolder(let folder):
            Task { [weak self] in
                let first = await Task.detached(priority: .userInitiated) {
                    ChannelLoader.listTIFFsInDirectory(of: folder.appendingPathComponent("_")).first
                }.value
                guard let self else { return }
                if let first {
                    self.show(urls: [first])
                } else {
                    self.show(hint: "No .tif/.tiff selected in Finder — and \(folder.lastPathComponent) has none")
                }
            }
        case .unavailable(let hint):
            show(hint: hint)
        }
    }

    private func present(_ panel: NSPanel) {
        let pointerScreen = WindowPlacement.screen(containing: NSEvent.mouseLocation)
        let targetFrame = WindowPlacement.ensureOnScreen(panel.frame, preferredScreen: pointerScreen)
        if targetFrame != panel.frame {
            panel.setFrame(targetFrame, display: true)
        }
        // macOS 14+ often ignores a lone activate() when triggered from Finder/Services; use every lever.
        // (.activateIgnoringOtherApps is a deprecated no-op since macOS 14, so it is omitted.)
        NSApp.activate()
        NSRunningApplication.current.activate(options: [.activateAllWindows])
        panel.orderFrontRegardless()
        panel.makeKeyAndOrderFront(nil)
    }

    private func ensurePanel() -> NSPanel {
        if let panel { return panel }
        let p = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 740),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        p.title = "Fieldglass QuickView"
        p.titleVisibility = .hidden
        p.titlebarAppearsTransparent = true
        p.level = .floating
        p.isFloatingPanel = true
        p.hidesOnDeactivate = false
        p.becomesKeyOnlyIfNeeded = false
        p.isReleasedWhenClosed = false
        p.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        p.backgroundColor = NSColor(srgbRed: 0x0B / 255, green: 0x0E / 255, blue: 0x13 / 255, alpha: 1)
        p.minSize = NSSize(width: 620, height: 440)
        p.delegate = self
        p.contentView = makeResizableHostingView(QuickViewHUD(model: model, controller: self))
        if !p.setFrameUsingName("FieldglassQuickView") {
            if let screen = NSScreen.main?.visibleFrame {
                p.setFrame(NSRect(x: screen.midX - 480, y: screen.midY - 370, width: 960, height: 740), display: false)
            } else {
                p.center()
            }
        }
        p.setFrameAutosaveName("FieldglassQuickView")
        model.window = p
        panel = p
        installKeyMonitor()
        return p
    }

    // MARK: Actions

    func promote() {
        guard !model.isLoading, let bundle = model.bundle else { return }
        // Bundle carries per-channel LUTs, windows, gamma and visibility; the rest is view state.
        let state = ViewStateSnapshot(
            bundle: bundle,
            urls: model.loadedFileURLs,
            showClipOverlay: model.showClipOverlay,
            showMasks: model.showMasks,
            showRaw: model.showRaw,
            showScaleBar: model.showScaleBar,
            splitGrid: model.splitGrid,
            scale: model.scale,
            center: model.center,
            isFitMode: model.isFitMode,
            zProjectionMode: model.zProjectionMode,
            preDepthColorDisplay: model.preDepthColorDisplay,
            ruler: model.ruler,
            rulerLineWidthPx: model.rulerLineWidthPx,
            rulerProfileMode: model.rulerProfileMode
        )
        close() // hide the HUD and free its textures first, so nothing is held twice
        onPromote?(state)
    }

    func openInFiji() { model.openActiveInFiji() }

    // MARK: Keyboard

    private func installKeyMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let handled = MainActor.assumeIsolated { () -> Bool in
                guard let self, let panel = self.panel, event.window === panel, panel.isKeyWindow else { return false }
                return self.handleKey(event)
            }
            return handled ? nil : event
        }
    }

    private func handleKey(_ event: NSEvent) -> Bool {
        if let fr = NSApp.keyWindow?.firstResponder {
            if let text = fr as? NSText, text.isEditable { return false }
            if let field = fr as? NSTextField, field.isEditable { return false }
        }
        let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""

        if mods == [.command, .shift] {
            switch chars {
            case "f": openInFiji(); return true
            case "c": model.copyCompositeToPasteboard(); return true
            case "=", "+": model.zoomStep(in: true); return true
            default: return false
            }
        }
        if mods == [.command] {
            switch chars {
            case "l": model.loadSiblingStack(); return true
            case "w":
                if let panel, AppDelegate.shared?.dismissTopmostPopover(in: panel) == true { return true }
                close()
                return true
            case "1": model.actualSize(); return true
            case "=", "+": model.zoomStep(in: true); return true
            case "-": model.zoomStep(in: false); return true
            default: return false
            }
        }
        if mods == [.shift] {
            switch event.charactersIgnoringModifiers ?? "" {
            case "{": model.stepT(-1); return true
            case "}": model.stepT(1); return true
            case "A", "a": model.smartBrightnessAll(); return true
            case "F", "f": model.toggleFullWindowAll(); return true
            case "+", "=": model.zoomStep(in: true); return true
            case "-", "_": model.zoomStep(in: false); return true
            default: return false
            }
        }
        if mods == [.option] {
            if let n = Int(chars), (1...9).contains(n) {
                model.solo(n - 1)
                return true
            }
            return false
        }
        guard mods.isEmpty else { return false }

        switch Int(event.keyCode) {
        case 53:                                                 // Escape: dismiss popover, cancel load, dismiss error, then ruler, then close
            if let panel, AppDelegate.shared?.dismissTopmostPopover(in: panel) == true { return true }
            if model.isLoading { model.cancelLoad(); return true }
            if model.errorMessage != nil { model.dismissError(); return true }
            if !model.escapeAction() { close() }
            return true
        case 49:                                                 // Space
            // While a draw/ruler tool is active, Space is strictly for temporary panning (never blink or dismiss!).
            if model.hasActiveDrawTool {
                model.isSpacePanning = true
                return true
            }
            if event.isARepeat { return true }
            // DIPS stage blink, else raw blink, else dismiss.
            if model.canSpaceBlink { model.spaceAction() } else { close() }
            return true
        case 123: model.stepFolder(by: -1); return true          // ←
        case 124: model.stepFolder(by: 1); return true           // →
        case 36, 76: promote(); return true                      // Return / Enter
        default: break
        }

        switch event.charactersIgnoringModifiers ?? "" {
        case "[": model.stepZ(-1); return true
        case "]": model.stepZ(1); return true
        case "\\": model.toggleCine(); return true
        default: break
        }

        switch chars {
        case "b": model.toggleScaleBar()
        case "r": model.toggleRulerMode()
        case "g": model.toggleSplitGrid()
        case "p": model.toggleMIP()
        case "m": model.toggleMasks()
        case "i": if model.bundle != nil { model.showProvenancePopover.toggle() } else { return false }
        case "w": if model.canCompare || model.compareMode != .off { model.toggleCompare(.wipe) } else { return false }
        case "d": if model.canCompare || model.compareMode != .off { model.toggleCompare(.difference) } else { return false }
        case "1", "2", "3", "4", "5", "6", "7", "8", "9":
            model.toggleVisibility(Int(chars)! - 1)
        case "f": model.cycleLUT()
        case "l": model.toggleLogGamma()
        case "c": model.toggleClipOverlay()
        case "a": model.autoWindowAll()
        case "0": model.fit()
        case "=", "+": model.zoomStep(in: true)
        case "-": model.zoomStep(in: false)
        default: return false
        }
        return true
    }

    // MARK: NSWindowDelegate

    func windowDidResignKey(_ notification: Notification) {
        if model.isSpacePanning {
            model.isSpacePanning = false
            model.canvas?.refreshCanvasCursor()
        }
    }

    func windowWillClose(_ notification: Notification) {
        model.clear()
    }
}

// MARK: - HUD view

struct QuickViewHUD: View {
    let model: AppModel
    let controller: QuickViewController

    var body: some View {
        VStack(spacing: 0) {
            QuickTopBar(model: model)
            ZStack(alignment: .top) {
                Darkroom.canvas
                if model.bundle != nil {
                    MetalCompositorView(model: model)
                        .overlay { CanvasOverlays(model: model, showWorkbench: false) }
                    if let stage = model.stageHUD {
                        StageHUDPill(text: stage).padding(.top, 40)
                    }
                } else if !model.isLoading {
                    VStack(spacing: 10) {
                        Image(systemName: "viewfinder.circle")
                            .font(.system(size: 30, weight: .light))
                            .foregroundStyle(Darkroom.secondary)
                        Text(verbatim: model.hint ?? "Right-click a TIFF / OME-TIFF / .ims in Finder › Services › QuickView in Fieldglass, or drop one here")
                            .font(.system(size: 12))
                            .foregroundStyle(Darkroom.secondary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 520)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                VStack(spacing: 8) {
                    if let message = model.errorMessage {
                        ErrorBanner(
                            message: message,
                            actionTitle: model.errorActionTitle,
                            onAction: model.errorAction
                        ) { model.dismissError() }
                    }
                    if let status = model.statusMessage {
                        StatusToast(text: status)
                    }
                    if model.bundle != nil, let hint = model.hint {
                        StatusToast(text: hint)
                    }
                }
                .padding(.top, 10)
                .padding(.horizontal, 18)
                if model.isLoading { LoadingOverlay(state: model.loadingState, onCancel: { model.cancelLoad() }) }
            }
            HyperstackBar(model: model)
                .fixedSize(horizontal: false, vertical: true)
                .layoutPriority(1)
            QuickBottomBar(model: model, controller: controller)
                .layoutPriority(1)
        }
        .background(Darkroom.canvas)
        .dropDestination(for: URL.self) { urls, _ in
            let files = urls.filter(\.isFileURL)
            guard !files.isEmpty else { return false }
            model.handleDroppedURLs(files)
            return true
        }
        .preferredColorScheme(.dark)
        .ignoresSafeArea(edges: .top)
    }
}

private struct QuickTopBar: View {
    let model: AppModel

    private var title: String {
        guard let b = model.bundle else { return "QuickView" }
        return b.channels.count == 1 ? b.channels[0].plane.url.lastPathComponent : b.title
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(verbatim: title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(Darkroom.text)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let b = model.bundle {
                    Text(verbatim: AppModel.metadataLine(for: b))
                        .font(Darkroom.mono)
                        .foregroundStyle(Darkroom.secondary)
                        .lineLimit(1)
                    DIPSInfoButton(model: model, bundle: b, info: b.dipsInfo)
                    if b.isLabelMask {
                        LabelMaskBadge(cells: b.maskCellCount)
                    }
                }
                if let position = model.folderPositionLabel {
                    HStack(spacing: 2) {
                        Button { model.stepFolder(by: -1) } label: { Image(systemName: "chevron.left") }
                            .help("Previous image in folder (←)")
                        Text(verbatim: position)
                            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(Darkroom.secondary)
                            .padding(.horizontal, 4)
                        Button { model.stepFolder(by: 1) } label: { Image(systemName: "chevron.right") }
                            .help("Next image in folder (→)")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                }
                Spacer(minLength: 6)
                if let b = model.bundle, b.dipsStages.count > 1 {
                    DIPSStageBar(model: model, stages: b.dipsStages)
                        .frame(maxWidth: 300)
                }
                if model.canLoadSiblings {
                    Button { model.loadSiblingStack() } label: {
                        Label("Stack all \(model.siblingChannelURLs.count) ch  ⌘L", systemImage: "square.stack.3d.up.fill")
                    }
                    .buttonStyle(EmeraldPillStyle())
                    .help("Load every same-shape wavelength sibling in this folder")
                }
            }
            .padding(.leading, 70) // traffic lights

            HStack(spacing: 8) {
                ViewThatFits(in: .horizontal) {
                    controlsRow(compact: false)
                    controlsRow(compact: true)
                    ScrollView(.horizontal, showsIndicators: false) {
                        controlsRow(compact: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Text(verbatim: model.zoomBadge)
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Darkroom.tertiary)
                    .fixedSize()
            }
            .disabled(model.bundle == nil)
        }
        .padding(.horizontal, 12)
        .padding(.top, 7)
        .padding(.bottom, 8)
        .background(Darkroom.sidebar)
        .overlay(alignment: .bottom) { Rectangle().fill(Darkroom.hairline).frame(height: 1) }
    }

    @ViewBuilder
    private func controlsRow(compact: Bool) -> some View {
        HStack(spacing: compact ? 5 : 10) {
            if model.bundle?.isStandardRGB == true {
                Button(compact ? "Linear" : "Linear 0–65535") { model.resetLinearAll() }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .help("Restore true photo colours (linear, γ 1)")
            } else if model.bundle?.isLabelMask != true {
                PillGroup {
                    Button("1–99%") { model.autoWindowAll() }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: model.isAutoWindowAll))
                    DarkroomTogglePill(
                        "Smart",
                        isOn: model.smartAutoLevelAll > 0,
                        helpText: "Toggle Smart Brightness on/off (⇧A)"
                    ) {
                        model.smartBrightnessAll()
                    }
                    DarkroomTogglePill(
                        "Log",
                        isOn: model.isLogGammaAll,
                        helpText: "Toggle log gamma 0.45 ↔ 1.00 (L)"
                    ) {
                        model.toggleLogGamma()
                    }
                    DarkroomTogglePill(
                        "Full",
                        isOn: model.isFullWindowAll,
                        helpText: "Toggle Full range on/off (⇧F)"
                    ) {
                        model.toggleFullWindowAll()
                    }
                }
                .fixedSize()
                LUTMenu(selection: model.uniformLUT) { model.setLUTAll($0) }
                    .fixedSize()
                    .help("LUT for all channels (F cycles)")
            }
            if model.bundle?.isLabelMask != true {
                DarkroomTogglePill(
                    compact ? nil : "Clip",
                    systemImage: "exclamationmark.square",
                    isOn: model.showClipOverlay,
                    activeTint: Darkroom.amber,
                    helpText: "HiLo clipping & 65535 saturation overlay (C)"
                ) {
                    model.toggleClipOverlay()
                }
                .fixedSize()
            }
            if let b = model.bundle {
                MasksToggleButton(model: model, bundle: b)
                    .fixedSize()
            }
            if model.bundle?.dipsStages.count ?? 0 <= 1, model.bundle?.isLabelMask != true, model.bundle?.hasAnyRawSibling == true {
                DarkroomTogglePill(
                    "Raw",
                    isOn: model.showRaw,
                    helpText: "Toggle raw sibling view (Space blinks)"
                ) {
                    model.toggleRawBlink()
                }
                .fixedSize()
            }
            OverlayToggleButtons(model: model, allowWorkbenchTools: false)
                .fixedSize()
        }
        .fixedSize()
    }
}

private struct QuickBottomBar: View {
    let model: AppModel
    let controller: QuickViewController

    var body: some View {
        HStack(spacing: 12) {
            CursorReadoutView(model: model)
                .clipped()
            if model.bundle?.isLabelMask != true,
               model.bundle?.channels.count == 1,
               let ch = model.bundle?.channels.first {
                Text(verbatim: "p01–p99 \(Fmt.grouped(ch.stats.p01))–\(Fmt.grouped(ch.stats.p99)) · med \(Fmt.grouped(ch.stats.median)) · max \(Fmt.grouped(ch.stats.maxValue))")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Darkroom.tertiary)
                    .lineLimit(1)
                    .layoutPriority(-1)
            }
            Spacer(minLength: 8)
            Button { controller.promote() } label: {
                Label("Open in Fieldglass  ↩", systemImage: "rectangle.expand.vertical")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
            .help("Promote to the full darkroom window (Return)")
            Button { controller.openInFiji() } label: {
                Label("Fiji", systemImage: "arrow.up.forward.app")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .help("Open in Fiji (⇧⌘F)")
            Button { model.copyCompositeToPasteboard() } label: {
                Label("Copy PNG", systemImage: "doc.on.doc")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .help("Copy composite PNG (⇧⌘C)")
        }
        .disabled(model.bundle == nil)
        .font(.system(size: 11))
        .padding(.horizontal, 12)
        .frame(height: 38)
        .background(Darkroom.sidebar)
        .overlay(alignment: .top) { Rectangle().fill(Darkroom.hairline).frame(height: 1) }
    }
}

private struct PillGroup<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        HStack(spacing: 2) { content }
            .padding(2)
            .background(RoundedRectangle(cornerRadius: 7).fill(Color.white.opacity(0.03)))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Darkroom.hairline))
    }
}

struct EmeraldPillStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        let emerald = Color(red: 0.20, green: 0.86, blue: 0.56)
        return configuration.label
            .font(.system(size: 11, weight: .semibold))
            .padding(.horizontal, 9)
            .padding(.vertical, 3)
            .foregroundStyle(emerald)
            .background(Capsule().fill(emerald.opacity(configuration.isPressed ? 0.28 : 0.16)))
            .overlay(Capsule().strokeBorder(emerald.opacity(0.55)))
            .contentShape(Rectangle())
            .shadow(color: emerald.opacity(0.45), radius: 6)
    }
}
