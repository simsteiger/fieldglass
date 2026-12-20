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
                            .frame(width: 344)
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
                LoadingOverlay(state: model.loadingState, onCancel: { model.cancelLoad() })
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            let files = urls.filter(\.isFileURL)
            guard !files.isEmpty else { return false }
            model.reload(urls: files) // re-dropping the same file always reloads cleanly
            return true
        } isTargeted: { isDropTargeted = $0 }
        .preferredColorScheme(.dark)
        .tint(Color.white.opacity(0.85))
    }
}

// MARK: - Welcome / empty state (with instant Recent Files & Recent Folders)

enum WelcomeRecentTab: String, CaseIterable, Identifiable {
    case files = "Recent Files"
    case folders = "Recent Folders"
    var id: String { rawValue }
}

struct WelcomeView: View {
    let model: AppModel
    let isDropTargeted: Bool
    @ViewState private var recentTab: WelcomeRecentTab = .files

    var body: some View {
        let hasRecents = !model.recentFiles.isEmpty || !model.recentFolders.isEmpty
        ScrollView {
            VStack(spacing: hasRecents ? 18 : 26) {
                VStack(spacing: 5) {
                    Text("Fieldglass")
                        .font(.system(size: hasRecents ? 26 : 30, weight: .semibold, design: .default))
                        .foregroundStyle(Darkroom.text)
                    Text("GPU darkroom for multichannel fluorescence · TIFF · OME-TIFF · Imaris .ims")
                        .font(.system(size: 12.5))
                        .foregroundStyle(Darkroom.secondary)
                }

                VStack(spacing: 12) {
                    Image(systemName: "square.stack.3d.down.right")
                        .font(.system(size: hasRecents ? 28 : 34, weight: .light))
                        .foregroundStyle(isDropTargeted ? Darkroom.text : Darkroom.secondary)
                    Text("Drop TIFF / OME-TIFF / .ims files or a folder")
                        .font(.system(size: 14.5, weight: .medium))
                        .foregroundStyle(Darkroom.text)
                    Text("8/16-bit & float channels · Z/T hyperstacks · up to 6 channels · µm calibration")
                        .font(.system(size: 11))
                        .foregroundStyle(Darkroom.tertiary)
                }
                .frame(width: 580, height: hasRecents ? 156 : 210)
                .background(
                    RoundedRectangle(cornerRadius: 14)
                        .fill(isDropTargeted ? Color.white.opacity(0.05) : Darkroom.card.opacity(0.6))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 14)
                        .strokeBorder(isDropTargeted ? Color.white.opacity(0.5) : Color.white.opacity(0.16),
                                      style: StrokeStyle(lineWidth: 1.2, dash: [6, 5]))
                )
                .contentShape(RoundedRectangle(cornerRadius: 14))
                .onTapGesture { model.presentOpenPanel() }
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

                if hasRecents {
                    recentPanel
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, hasRecents ? 36 : 90)
            .padding(.horizontal, 24)
        }
        .scrollIndicators(.never)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var recentPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                HStack(spacing: 4) {
                    ForEach(WelcomeRecentTab.allCases) { tab in
                        let count = tab == .files ? model.recentFiles.count : model.recentFolders.count
                        Button {
                            recentTab = tab
                        } label: {
                            Text(verbatim: "\(tab.rawValue) (\(count))")
                                .font(.system(size: 10.5, weight: .semibold))
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: recentTab == tab))
                    }
                }
                Spacer()
                Button("Clear") { model.clearRecentItems() }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .help("Clear recent files and folders list")
            }

            if recentTab == .files {
                if model.recentFiles.isEmpty {
                    Text("No recent files yet.")
                        .font(.system(size: 11))
                        .foregroundStyle(Darkroom.tertiary)
                        .padding(.vertical, 12)
                } else {
                    VStack(spacing: 5) {
                        ForEach(model.recentFiles.prefix(8)) { item in
                            recentFileRow(item)
                        }
                    }
                }
            } else {
                if model.recentFolders.isEmpty {
                    Text("No recent folders yet.")
                        .font(.system(size: 11))
                        .foregroundStyle(Darkroom.tertiary)
                        .padding(.vertical, 12)
                } else {
                    VStack(spacing: 5) {
                        ForEach(model.recentFolders.prefix(8)) { folder in
                            recentFolderRow(folder)
                        }
                    }
                }
            }
        }
        .padding(12)
        .frame(width: 580, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).fill(Darkroom.sidebar.opacity(0.9)))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Darkroom.hairline))
    }

    private func recentFileRow(_ item: RecentOpenItem) -> some View {
        let iconName: String = switch item.formatBadge {
        case "IMS": "cube.transparent"
        case "FOLDER": "folder.fill"
        case "STACK", "OME-TIFF": "square.stack.3d.up"
        default: "photo"
        }
        let iconColor: Color = switch item.formatBadge {
        case "IMS": WorkbenchPalette.emerald
        case "FOLDER": Darkroom.amber
        case "STACK", "OME-TIFF": Color(red: 0.25, green: 0.86, blue: 0.96)
        default: Darkroom.secondary
        }
        return HStack(spacing: 9) {
            Button { model.openRecent(item) } label: {
                HStack(spacing: 9) {
                    Image(systemName: iconName)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(iconColor)
                        .frame(width: 20)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(verbatim: item.title)
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(Darkroom.text)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            if item.isRemoteVolume {
                                Text("Network")
                                    .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                                    .foregroundStyle(Darkroom.amber)
                                    .padding(.horizontal, 5).padding(.vertical, 1)
                                    .background(Capsule().fill(Darkroom.amber.opacity(0.14)))
                            }
                        }
                        Text(verbatim: item.parentPath)
                            .font(.system(size: 9.5, design: .monospaced))
                            .foregroundStyle(Darkroom.tertiary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer(minLength: 6)
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(verbatim: "\(item.formatBadge) · \(item.detailBadge)")
                            .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(Darkroom.secondary)
                            .lineLimit(1)
                        Text(verbatim: item.relativeTimeString)
                            .font(.system(size: 9, design: .monospaced))
                            .foregroundStyle(Darkroom.tertiary)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                if let p = item.paths.first { model.revealPathInFinder(p) }
            } label: {
                Image(systemName: "folder")
                    .font(.system(size: 10))
                    .foregroundStyle(Darkroom.tertiary)
            }
            .buttonStyle(.plain)
            .help("Reveal in Finder")

            Button { model.removeRecentFile(item) } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Darkroom.tertiary)
            }
            .buttonStyle(.plain)
            .help("Remove from Recent Files")
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 8).fill(Darkroom.card.opacity(0.72)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Darkroom.hairline))
    }

    private func recentFolderRow(_ folder: RecentFolderItem) -> some View {
        HStack(spacing: 9) {
            Button { model.openRecentFolder(folder, browseInPanel: false) } label: {
                HStack(spacing: 9) {
                    Image(systemName: "folder.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(Darkroom.amber)
                        .frame(width: 20)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(verbatim: folder.name)
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(Darkroom.text)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            if folder.isRemoteVolume {
                                Text("Network")
                                    .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                                    .foregroundStyle(Darkroom.amber)
                                    .padding(.horizontal, 5).padding(.vertical, 1)
                                    .background(Capsule().fill(Darkroom.amber.opacity(0.14)))
                            }
                        }
                        Text(verbatim: "\(folder.parentPath) · \(folder.subtitle)")
                            .font(.system(size: 9.5, design: .monospaced))
                            .foregroundStyle(Darkroom.tertiary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer(minLength: 6)
                    Text(verbatim: folder.relativeTimeString)
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(Darkroom.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Open folder directly (or browse its contents)")

            Button { model.openRecentFolder(folder, browseInPanel: true) } label: {
                Text("Browse…")
                    .font(.system(size: 9.5, weight: .medium))
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .help("Open file picker directly inside \(folder.name)")

            Button { model.revealPathInFinder(folder.path) } label: {
                Image(systemName: "arrow.up.forward.square")
                    .font(.system(size: 10))
                    .foregroundStyle(Darkroom.tertiary)
            }
            .buttonStyle(.plain)
            .help("Reveal folder in Finder")

            Button { model.removeRecentFolder(folder) } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Darkroom.tertiary)
            }
            .buttonStyle(.plain)
            .help("Remove from Recent Folders")
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 8).fill(Darkroom.card.opacity(0.72)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Darkroom.hairline))
    }
}

// MARK: - Bottom precision inspector

struct InspectorBar: View {
    let model: AppModel

    var body: some View {
        HStack(spacing: 8) {
            CursorReadoutView(model: model)
                .frame(maxWidth: .infinity, alignment: .leading)
                .clipped()
                .layoutPriority(-1)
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
            .help("Open Export & Crop Studio — PNG, TIFF, JPEG, Raw 16-bit, Split Grid, Inset (⌘E)")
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
                Text(verbatim: compact ? "x\(p.x) y\(p.y)" : "x \(String(p.x).leftPad(5))  y \(String(p.y).leftPad(5))")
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
                if let sp = model.hoveredSpot {
                    Text(verbatim: String(format: "Spot #%d · %@ p%.2f", sp.id, sp.channelLabel, sp.probability))
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(WorkbenchPalette.gold.opacity(0.18)))
                        .overlay(Capsule().strokeBorder(WorkbenchPalette.gold.opacity(0.55)))
                        .foregroundStyle(WorkbenchPalette.gold)
                        .fixedSize()
                }
                if model.bundle?.isLabelMask != true,
                   model.bundle?.isStandardRGB != true,
                   samples.contains(where: { $0.isVisible && $0.value == 65535 }) {
                    Text("SAT")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 5).padding(.vertical, 2)
                        .background(Capsule().fill(Darkroom.clipRed.opacity(0.22)))
                        .foregroundStyle(Darkroom.clipRed)
                        .fixedSize()
                }
            } else {
                let idleText: String = model.bundle?.isLabelMask == true
                    ? "Hover for Cell #ID"
                    : (model.bundle?.isStandardRGB == true ? "Hover for RGB pixel values" : "Hover for raw uint16 values")
                Text(verbatim: idleText)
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
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .help("Zoom out (-)")
            Button("Fit") { model.fit() }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: model.isFitMode))
                .help("Fit to window (0)")
            Button("1:1") { model.actualSize() }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: !model.isFitMode && abs(model.scale - 1.0) < 0.001))
                .help("Actual size, one image pixel per device pixel (⌘1)")
            Button { model.zoomStep(in: true) } label: { Image(systemName: "plus") }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .help("Zoom in (+)")
            Text(model.zoomBadge)
                .font(Darkroom.mono)
                .monospacedDigit()
                .foregroundStyle(Darkroom.secondary)
                .frame(width: 50, alignment: .trailing)
        }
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
            .allowsHitTesting(false)
    }
}

struct LoadingOverlay: View {
    var state: AppModel.LoadingState? = nil
    var onCancel: (() -> Void)? = nil

    var body: some View {
        ZStack {
            Color.black.opacity(0.48).ignoresSafeArea()
            TimelineView(.periodic(from: .now, by: 0.1)) { ctx in
                let elapsed = state.map { max(0, ctx.date.timeIntervalSince($0.startedAt)) } ?? 0
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(verbatim: state?.title ?? "Loading image…")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(Darkroom.text)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 8)
                        if let st = state {
                            let badgeText = st.isRemoteVolume
                                ? "Network · \(st.volumeName ?? "Share")"
                                : (st.volumeName ?? "Local SSD")
                            Text(verbatim: badgeText)
                                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .foregroundStyle(st.isRemoteVolume ? Darkroom.amber : WorkbenchPalette.emerald)
                                .background(Capsule().fill((st.isRemoteVolume ? Darkroom.amber : WorkbenchPalette.emerald).opacity(0.14)))
                        }
                    }

                    ProgressView(value: state?.fraction ?? 0.25, total: 1.0)
                        .progressViewStyle(.linear)
                        .tint(state?.isRemoteVolume == true ? Darkroom.amber : WorkbenchPalette.emerald)

                    HStack(spacing: 8) {
                        Text(verbatim: state?.stage ?? "Decoding TIFF / OME-TIFF / .ims…")
                            .font(.system(size: 11))
                            .foregroundStyle(Darkroom.secondary)
                            .lineLimit(1)
                        Spacer(minLength: 6)
                        if let sz = state?.formattedSize {
                            Text(verbatim: sz)
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(Darkroom.tertiary)
                        }
                        Text(verbatim: String(format: "%.1fs", elapsed))
                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(Darkroom.text)
                        if let onCancel {
                            Button("Cancel", action: onCancel)
                                .buttonStyle(DarkroomButtonStyle(compact: true))
                        }
                    }

                    if let hint = state?.bottleneckHint(elapsed: elapsed) {
                        HStack(spacing: 6) {
                            Image(systemName: state?.isRemoteVolume == true ? "externaldrive.connected.to.line.below" : "gauge.with.dots.needle.67percent")
                                .font(.system(size: 10))
                                .foregroundStyle(Darkroom.amber)
                            Text(verbatim: hint)
                                .font(.system(size: 10.5))
                                .foregroundStyle(Darkroom.amber)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.horizontal, 8).padding(.vertical, 5)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Darkroom.amber.opacity(0.10)))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Darkroom.amber.opacity(0.32)))
                    }
                }
                .padding(18)
                .frame(width: 440)
                .background(RoundedRectangle(cornerRadius: 12).fill(Darkroom.card))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Darkroom.hairline))
                .shadow(color: .black.opacity(0.55), radius: 18, y: 6)
            }
        }
    }
}

// MARK: - Shared controls

struct DarkroomButtonStyle: ButtonStyle {
    var compact = false
    var prominent = false
    var active = false

    func makeBody(configuration: Configuration) -> some View {
        DarkroomButtonBody(
            configuration: configuration,
            compact: compact,
            prominent: prominent,
            active: active
        )
    }
}

private struct DarkroomButtonBody: View {
    let configuration: ButtonStyle.Configuration
    let compact: Bool
    let prominent: Bool
    let active: Bool

    @Environment(\.isEnabled) private var isEnabled
    @ViewState private var isHovered = false

    var body: some View {
        let baseFill: Double = active ? 0.88
            : (configuration.isPressed ? 0.18 : (isHovered && isEnabled ? (prominent ? 0.17 : 0.11) : (prominent ? 0.11 : 0.05)))
        configuration.label
            .font(.system(size: compact ? 11 : 12, weight: .medium))
            .lineLimit(1)
            .fixedSize(horizontal: compact, vertical: false)
            .padding(.horizontal, compact ? 8 : 12)
            .padding(.vertical, compact ? 4 : 6)
            .foregroundStyle(active ? Color.black.opacity(0.88) : Darkroom.text)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(baseFill)))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(isHovered && isEnabled && !active ? Color.white.opacity(0.18) : Darkroom.hairline))
            .opacity(isEnabled ? 1.0 : 0.36)
            .contentShape(Rectangle())
            .onHover { isHovered = $0 }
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
