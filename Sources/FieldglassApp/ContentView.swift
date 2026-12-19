import AppKit
import SwiftUI
import UniformTypeIdentifiers
import FieldglassCore

// MARK: - Darkroom palette (neutral, achromatic chrome so fluorophore hues stay honest)

enum Darkroom {
    static let canvas = Color(hex: 0x0B0E13)
    static let sidebar = Color(hex: 0x12161F)
    static let card = Color(hex: 0x181D29)
    static let hairline = Color.white.opacity(0.08)
    static let text = Color.white.opacity(0.92)
    static let secondary = Color.white.opacity(0.55)
    static let tertiary = Color.white.opacity(0.32)
    static let amber = Color(red: 1.0, green: 0.71, blue: 0.20)
    static let clipRed = Color(red: 1.0, green: 0.24, blue: 0.12)
    static let mono = Font.system(size: 11, weight: .regular, design: .monospaced)
}

extension Color {
    init(hex: UInt32) {
        self.init(red: Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255)
    }
}

// MARK: - Root

struct ContentView: View {
    let model: AppModel
    @ViewState private var isDropTargeted = false

    var body: some View {
        ZStack(alignment: .top) {
            Darkroom.canvas.ignoresSafeArea()

            if model.bundle != nil {
                HStack(spacing: 0) {
                    VStack(spacing: 0) {
                        // The MTKView only takes leftover space; it can never push the bars off-screen.
                        MetalCompositorView(model: model)
                            .frame(minWidth: 320, maxWidth: .infinity, minHeight: 240, maxHeight: .infinity)
                            .overlay { CanvasOverlays(model: model) }
                            .overlay(alignment: .top) {
                                if let stage = model.stageHUD {
                                    StageHUDPill(text: stage).padding(.top, 40)
                                }
                            }
                            .animation(.easeOut(duration: 0.15), value: model.stageHUD)
                        if !model.cleanView {
                            HyperstackBar(model: model)
                                .fixedSize(horizontal: false, vertical: true)
                                .layoutPriority(1)
                            InspectorBar(model: model)
                                .fixedSize(horizontal: false, vertical: true)
                                .layoutPriority(1)
                        }
                    }
                    if !model.cleanView {
                        Rectangle().fill(Darkroom.hairline).frame(width: 1)
                        ChannelSidebarView(model: model)
                            .frame(width: 320)
                            .frame(maxHeight: .infinity)
                            .layoutPriority(1)
                    }
                }
                .ignoresSafeArea(edges: .top)
                .overlay(alignment: .topTrailing) {
                    if model.cleanView {
                        Button {
                            model.setCleanView(false)
                        } label: {
                            Label("Show Controls  ⇥ Tab", systemImage: "sidebar.right")
                                .padding(.horizontal, 4)
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                        .shadow(color: .black.opacity(0.5), radius: 8, y: 3)
                        .padding(.top, 10)
                        .padding(.trailing, 14)
                        .help("Show sidebar and inspector (Tab)")
                    }
                }
            } else if !model.isLoading {
                // While a fresh image decodes the canvas stays empty: the previous image is never shown.
                WelcomeView(model: model, isDropTargeted: isDropTargeted)
            }

            VStack(spacing: 8) {
                if let message = model.errorMessage {
                    ErrorBanner(message: message) { model.dismissError() }
                }
                if let status = model.statusMessage {
                    StatusToast(text: status)
                }
            }
            .padding(.top, 34)
            .padding(.horizontal, 24)
            .animation(.easeOut(duration: 0.18), value: model.errorMessage)
            .animation(.easeOut(duration: 0.18), value: model.statusMessage)

            if model.isLoading {
                LoadingOverlay()
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            let files = urls.filter(\.isFileURL)
            guard !files.isEmpty else { return false }
            model.reload(urls: files) // re-dropping the same file always reloads cleanly
            return true
        } isTargeted: { isDropTargeted = $0 }
        .sheet(isPresented: Binding(get: { model.showRunnerSheet }, set: { model.showRunnerSheet = $0 })) {
            DIPSRunnerSheet(model: model)
        }
        .sheet(isPresented: Binding(get: { model.showStitchInspector }, set: { model.showStitchInspector = $0 })) {
            StitchInspectorView(model: model)
        }
        .sheet(isPresented: Binding(get: { model.showIMSTileGrid }, set: { model.showIMSTileGrid = $0 })) {
            IMSTileGridView(model: model, urls: model.imsTileGridURLs)
        }
        .sheet(isPresented: Binding(get: { model.showSpotiflowInvestigator }, set: { model.showSpotiflowInvestigator = $0 })) {
            SpotiflowInvestigatorView(model: model)
        }
        .preferredColorScheme(.dark)
        .tint(Color.white.opacity(0.85))
    }
}

// MARK: - Welcome / empty state

struct WelcomeView: View {
    let model: AppModel
    let isDropTargeted: Bool

    var body: some View {
        VStack(spacing: 26) {
            VStack(spacing: 6) {
                Text("Fieldglass")
                    .font(.system(size: 30, weight: .semibold, design: .default))
                    .foregroundStyle(Darkroom.text)
                Text("GPU darkroom for multichannel fluorescence · TIFF · OME-TIFF · Imaris .ims")
                    .font(.system(size: 13))
                    .foregroundStyle(Darkroom.secondary)
            }

            VStack(spacing: 14) {
                Image(systemName: "square.stack.3d.down.right")
                    .font(.system(size: 34, weight: .light))
                    .foregroundStyle(isDropTargeted ? Darkroom.text : Darkroom.secondary)
                Text("Drop TIFF / OME-TIFF / .ims files or a folder")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(Darkroom.text)
                Text("8/16-bit & float channels · Z/T hyperstacks · up to 6 channels · µm calibration")
                    .font(.system(size: 11))
                    .foregroundStyle(Darkroom.tertiary)
            }
            .frame(width: 520, height: 220)
            .background(
                RoundedRectangle(cornerRadius: 14)
                    .fill(isDropTargeted ? Color.white.opacity(0.05) : Darkroom.card.opacity(0.6))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(isDropTargeted ? Color.white.opacity(0.5) : Color.white.opacity(0.16),
                                  style: StrokeStyle(lineWidth: 1.2, dash: [6, 5]))
            )
            .animation(.easeOut(duration: 0.12), value: isDropTargeted)

            Button {
                model.presentOpenPanel()
            } label: {
                Text("Open Files or Folder…  ⌘O")
                    .font(.system(size: 13, weight: .medium))
                    .padding(.horizontal, 18)
                    .padding(.vertical, 8)
            }
            .buttonStyle(DarkroomButtonStyle(prominent: true))
            .keyboardShortcut("o", modifiers: .command)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Bottom precision inspector

struct InspectorBar: View {
    let model: AppModel

    var body: some View {
        HStack(spacing: 8) {
            CursorReadoutView(model: model)
                .layoutPriority(-1)
            Spacer(minLength: 4)
            OverlayToggleButtons(model: model)
                .fixedSize()
            Divider().frame(height: 16).overlay(Darkroom.hairline)
            ZoomControls(model: model)
                .fixedSize()
            Divider().frame(height: 16).overlay(Darkroom.hairline)
            Button {
                model.copyCompositeToPasteboard()
            } label: {
                Label("Copy Composite", systemImage: "doc.on.doc")
                    .labelStyle(.iconOnly)
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .help("Copy composite PNG to clipboard (⇧⌘C)")
            Button {
                model.openActiveInFiji()
            } label: {
                Label("Fiji", systemImage: "arrow.up.forward.app")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .fixedSize()
            .help("Open the loaded stack (or the soloed channel) in Fiji (⇧⌘F)")
            Button {
                model.presentExportPanel()
            } label: {
                Label("Export", systemImage: "square.and.arrow.up")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
            .fixedSize()
            .help("Export composite PNG (⌘E)")
        }
        .font(.system(size: 11))
        .padding(.horizontal, 10)
        .frame(height: 40)
        .background(Darkroom.sidebar)
        .overlay(alignment: .top) { Rectangle().fill(Darkroom.hairline).frame(height: 1) }
    }
}

struct CursorReadoutView: View {
    let model: AppModel

    var body: some View {
        HStack(spacing: 8) {
            if let p = model.cursor {
                let samples = model.samples(at: p)
                let compact = samples.count >= 3
                Text(compact ? "x\(p.x) y\(p.y)" : "x \(String(p.x).leftPad(5))  y \(String(p.y).leftPad(5))")
                    .font(Darkroom.mono)
                    .monospacedDigit()
                    .foregroundStyle(Darkroom.secondary)
                    .fixedSize()
                ForEach(model.bundle?.isLabelMask == true ? [] : samples) { s in
                    let shortLabel = compact ? s.label.replacingOccurrences(of: " nm", with: "") : s.label
                    HStack(spacing: 4) {
                        Circle().fill(s.tint.color).frame(width: 7, height: 7)
                            .opacity(s.isVisible ? 1 : 0.35)
                        Text(verbatim: "\(shortLabel)\(s.isRaw ? " raw" : ""):")
                            .foregroundStyle(Darkroom.secondary)
                        Text(compact ? Fmt.grouped(s.value) : Fmt.grouped(s.value).leftPad(6))
                            .foregroundStyle(s.value == 65535 ? Darkroom.amber : Darkroom.text)
                    }
                    .font(Darkroom.mono)
                    .monospacedDigit()
                    .fixedSize()
                }
                if let label = model.labelID(at: p) {
                    CellIDPill(id: label)
                        .fixedSize()
                }
                if model.bundle?.isLabelMask != true, samples.contains(where: { $0.value == 65535 }) {
                    Text("SAT")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 5).padding(.vertical, 2)
                        .background(Capsule().fill(Darkroom.clipRed.opacity(0.22)))
                        .foregroundStyle(Darkroom.clipRed)
                        .fixedSize()
                }
            } else {
                Text("Hover for raw uint16 values")
                    .font(Darkroom.mono)
                    .foregroundStyle(Darkroom.tertiary)
            }
        }
        .lineLimit(1)
    }
}

struct ZoomControls: View {
    let model: AppModel

    var body: some View {
        HStack(spacing: 4) {
            Button { model.zoomStep(in: false) } label: { Image(systemName: "minus") }
                .help("Zoom out (-)")
            Button("Fit") { model.fit() }
                .help("Fit to window (0)")
            Button("1:1") { model.actualSize() }
                .help("Actual size, one image pixel per device pixel (⌘1)")
            Button { model.zoomStep(in: true) } label: { Image(systemName: "plus") }
                .help("Zoom in (+)")
            Text(model.zoomBadge)
                .font(Darkroom.mono)
                .monospacedDigit()
                .foregroundStyle(Darkroom.secondary)
                .frame(width: 50, alignment: .trailing)
        }
        .buttonStyle(DarkroomButtonStyle(compact: true))
    }
}

// MARK: - Banners & overlays

struct ErrorBanner: View {
    let message: String
    let onDismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Darkroom.amber)
            Text(message)
                .font(.system(size: 12))
                .foregroundStyle(Darkroom.text)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(action: onDismiss) {
                Image(systemName: "xmark").font(.system(size: 10, weight: .bold))
            }
            .buttonStyle(.plain)
            .foregroundStyle(Darkroom.secondary)
            .keyboardShortcut(.cancelAction)
            .help("Dismiss")
        }
        .padding(12)
        .frame(maxWidth: 620)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(hex: 0x2A1B14)))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Darkroom.amber.opacity(0.45)))
        .shadow(color: .black.opacity(0.5), radius: 14, y: 6)
        .transition(.move(edge: .top).combined(with: .opacity))
    }
}

struct StatusToast: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(Darkroom.text)
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(Capsule().fill(Darkroom.card))
            .overlay(Capsule().strokeBorder(Darkroom.hairline))
            .shadow(color: .black.opacity(0.4), radius: 8, y: 3)
            .transition(.opacity)
    }
}

struct LoadingOverlay: View {
    var body: some View {
        ZStack {
            Color.black.opacity(0.45).ignoresSafeArea()
            VStack(spacing: 10) {
                ProgressView().controlSize(.regular)
                Text("Decoding TIFF / OME-TIFF / .ims · computing exact histograms…")
                    .font(.system(size: 12))
                    .foregroundStyle(Darkroom.secondary)
            }
            .padding(22)
            .background(RoundedRectangle(cornerRadius: 12).fill(Darkroom.card))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Darkroom.hairline))
        }
    }
}

// MARK: - Shared controls

struct DarkroomButtonStyle: ButtonStyle {
    var compact = false
    var prominent = false
    var active = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: compact ? 11 : 12, weight: .medium))
            .padding(.horizontal, compact ? 7 : 0)
            .padding(.vertical, compact ? 3 : 0)
            .foregroundStyle(active ? Color.black.opacity(0.85) : Darkroom.text)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(active ? Color.white.opacity(0.86)
                          : Color.white.opacity(configuration.isPressed ? 0.16 : (prominent ? 0.11 : 0.05)))
            )
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Darkroom.hairline))
            .contentShape(Rectangle())
    }
}

extension String {
    func leftPad(_ width: Int) -> String {
        count >= width ? self : String(repeating: " ", count: width - count) + self
    }
}

/// The CLT-only SDK declares `@State` as a macro whose plugin (SwiftUIMacros) ships only with Xcode.
/// Aliasing the underlying `State` property-wrapper type sidesteps the macro entirely.
typealias ViewState<Value> = SwiftUI.State<Value>
