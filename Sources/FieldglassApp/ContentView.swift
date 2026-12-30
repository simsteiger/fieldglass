import AppKit
import SwiftUI
import UniformTypeIdentifiers
import FieldglassCore

// MARK: - Optical graphite palette (neutral, achromatic chrome so fluorophore hues stay honest)

enum Darkroom {
    static let canvas = Color(hex: 0x0D0D0E)
    static let sidebar = Color(hex: 0x171718)
    static let card = Color(hex: 0x1E1E20)
    static let raised = Color(hex: 0x2C2C2F)
    static let well = Color(hex: 0x101011)
    static let hairline = Color.white.opacity(0.07)
    static let hairlineStrong = Color.white.opacity(0.12)
    static let text = Color.white.opacity(0.92)
    static let secondary = Color.white.opacity(0.66)
    static let tertiary = Color.white.opacity(0.54)
    static let amber = Color(red: 1.0, green: 0.71, blue: 0.20)
    static let clipRed = Color(red: 1.0, green: 0.24, blue: 0.12)
    static let mono = Font.system(size: 11, weight: .regular, design: .monospaced)
}

enum DarkroomMetrics {
    static let spaceXS: CGFloat = 4
    static let spaceSM: CGFloat = 8
    static let spaceMD: CGFloat = 12
    static let spaceLG: CGFloat = 16
    static let radiusBadge: CGFloat = 4
    static let radiusControl: CGFloat = 6
    static let radiusCard: CGFloat = 8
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

            // Keep MetalCompositorView mounted across folder steps so stepping never flickers, while bumping
            // `canvasSessionID` on window close / unrelated image open to mount a virgin `CAMetalLayer` swapchain.
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    // The MTKView only takes leftover space; it can never push the bars off-screen.
                    MetalCompositorView(model: model)
                        .id(model.canvasSessionID)
                        .frame(minWidth: 320, maxWidth: .infinity, minHeight: 240, maxHeight: .infinity)
                        .overlay {
                            if model.bundle != nil {
                                CanvasOverlays(model: model, showBanners: true)
                            }
                        }
                    if model.bundle != nil && !model.cleanView {
                        HyperstackBar(model: model)
                            .fixedSize(horizontal: false, vertical: true)
                            .layoutPriority(1)
                        InspectorBar(model: model)
                            .fixedSize(horizontal: false, vertical: true)
                            .layoutPriority(1)
                    }
                }
                .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
                if model.bundle != nil && !model.cleanView {
                    SidebarResizeDivider(model: model)
                    ChannelSidebarView(model: model)
                        .frame(width: model.sidebarWidth)
                        .frame(maxHeight: .infinity)
                        .clipped()
                        .layoutPriority(1)
                }
            }
            .ignoresSafeArea(edges: .top)
            .allowsHitTesting(model.bundle != nil)
            .overlay(alignment: .topTrailing) {
                if model.bundle != nil && model.cleanView {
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

            if model.bundle == nil && !model.isLoading {
                // While a fresh image decodes the canvas stays empty: the previous image is never shown.
                WelcomeView(model: model, isDropTargeted: isDropTargeted)
                    .background(Darkroom.canvas.ignoresSafeArea())
            }

            if model.bundle == nil {
                VStack(spacing: 8) {
                    if let message = model.errorMessage {
                        ErrorBanner(
                            message: message,
                            actionTitle: model.errorActionTitle,
                            onAction: model.errorAction
                        ) { model.dismissError() }
                    }
                    if let notice = model.fijiRoundTripNotice {
                        FijiRoundTripBanner(notice: notice) { action in
                            model.performFijiRoundTripAction(action)
                        }
                    }
                    if let status = model.statusMessage {
                        StatusToast(text: status)
                    }
                }
                .padding(.top, 34)
                .padding(.horizontal, 24)
                .animation(.easeOut(duration: 0.18), value: model.errorMessage)
                .animation(.easeOut(duration: 0.18), value: model.fijiRoundTripNotice)
                .animation(.easeOut(duration: 0.18), value: model.statusMessage)
            }

            if model.isLoading {
                if model.isFolderStepLoading && model.bundle != nil {
                    FolderStepLoadingPill(state: model.loadingState, onCancel: { model.cancelLoad() })
                        .padding(.top, 36)
                        .transition(.opacity)
                } else {
                    LoadingOverlay(state: model.loadingState, onCancel: { model.cancelLoad() })
                }
            }

            if model.showCommandPalette {
                CommandPaletteOverlay(model: model)
                    .transition(.opacity)
                    .zIndex(50)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            let files = urls.filter(\.isFileURL)
            guard !files.isEmpty else { return false }
            model.handleDroppedURLs(files)
            return true
        } isTargeted: { isDropTargeted = $0 }
        .sheet(isPresented: Binding(
            get: {
                model.showFigureComposer
                    && !model.openWorkbenchWindows.contains(.exportStudio)
                    && !model.openWorkbenchWindows.contains(.folderLightbox)
            },
            set: { if !$0 { model.showFigureComposer = false } }
        )) {
            FigureComposerSheetView(model: model, seedURLs: model.figureComposerSeedURLs)
        }
        .preferredColorScheme(.dark)
        .tint(Color.white.opacity(0.85))
    }
}

// MARK: - Fiji Live Round-Trip Banner

struct FijiRoundTripBanner: View {
    let notice: FijiRoundTripNotice
    let onAction: (FijiRoundTripAction) -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: notice.kind == .bigWarpLandmarksUpdated
                  ? "scope"
                  : (notice.kind == .bUnwarpJTransformUpdated ? "grid" : "arrow.triangle.2.circlepath"))
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(Darkroom.secondary)
            Text(verbatim: notice.kind == .bigWarpLandmarksUpdated
                 ? "Fiji BigWarp synced landmarks (\(notice.label))"
                 : (notice.kind == .bUnwarpJTransformUpdated
                    ? "Fiji bUnwarpJ transform saved · \(notice.label)"
                    : "Updated in Fiji · \(notice.label)"))
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(Darkroom.text)
                .lineLimit(1)
                .truncationMode(.middle)
            if notice.kind == .bUnwarpJTransformUpdated {
                Button("Load bUnwarpJ Transform") { onAction(.loadBUnwarpJ) }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: true))
                    .help("Load \(notice.label) into live 60 fps GPU warp preview")
            }
            if notice.kind == .imageEdited {
                Button("Wipe") { onAction(.wipe) }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: true))
                    .help("Compare Fiji result against original with Wipe")
                Button("Residual") { onAction(.residual) }
                    .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
                    .help("Inspect signed pixel residual (Original − Fiji result)")
                Button("Reload") { onAction(.reload) }
                    .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
                    .help("Replace active canvas with Fiji-saved file")
            }
            Button { onAction(.dismiss) } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundStyle(Darkroom.secondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Dismiss notification")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .canvasHUDShell(cornerRadius: 10)
        .fixedSize(horizontal: true, vertical: false)
    }
}

// MARK: - Welcome / empty state (with instant Recent Files & Recent Folders)

enum WelcomeRecentTab: String, CaseIterable, Identifiable {
    case projects = "Projects"
    case files = "Recent Files"
    case folders = "Recent Folders"
    var id: String { rawValue }
}

struct WelcomeView: View {
    let model: AppModel
    let isDropTargeted: Bool
    @ViewState private var recentTab: WelcomeRecentTab = .files
    @ViewState private var didSelectInitialTab = false
    @ViewState private var showSamplePopover = false

    var body: some View {
        let hasRecents = !model.recentProjects.isEmpty || !model.recentFiles.isEmpty || !model.recentFolders.isEmpty
        ScrollView {
            VStack(spacing: hasRecents ? 18 : 26) {
                VStack(spacing: 5) {
                    Text("Fieldglass")
                        .font(.system(size: hasRecents ? 26 : 30, weight: .semibold, design: .default))
                        .foregroundStyle(Darkroom.text)
                    Text("16-bit microscopy darkroom")
                        .font(.system(size: 13))
                        .foregroundStyle(Darkroom.secondary)
                }

                VStack(spacing: 12) {
                    Image(systemName: "square.stack.3d.down.right")
                        .font(.system(size: hasRecents ? 28 : 34, weight: .light))
                        .foregroundStyle(isDropTargeted ? Darkroom.text : Darkroom.secondary)
                    Text("Drop images, folders, or projects")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(Darkroom.text)
                    Text("TIFF · OME-TIFF · .ims · OME-Zarr · .fgproject")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Darkroom.tertiary)
                }
                .frame(width: 600, height: hasRecents ? 150 : 210)
                .background(
                    RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard)
                        .fill(isDropTargeted ? Color.white.opacity(0.05) : Darkroom.card.opacity(0.6))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard)
                        .strokeBorder(isDropTargeted ? Color.white.opacity(0.5) : Color.white.opacity(0.16),
                                      style: StrokeStyle(lineWidth: 1.2, dash: [6, 5]))
                )
                .contentShape(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard))
                .onTapGesture { model.presentOpenPanel() }
                .animation(.easeOut(duration: 0.12), value: isDropTargeted)

                HStack(spacing: 10) {
                    Button {
                        model.presentOpenPanel()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "folder")
                            Text("Open…")
                            Text("⌘O")
                                .opacity(0.55)
                                .padding(.leading, 2)
                        }
                        .font(.system(size: 13, weight: .semibold))
                        .padding(.horizontal, 8)
                    }
                    .buttonStyle(DarkroomButtonStyle(prominent: true))

                    Button {
                        model.presentOpenProjectPanel()
                    } label: {
                        Label("Open Project…  ⌃⌘O", systemImage: "folder.badge.gearshape")
                            .font(.system(size: 12.5, weight: .medium))
                            .padding(.horizontal, 4)
                    }
                    .buttonStyle(DarkroomButtonStyle())

                    Button {
                        showSamplePopover.toggle()
                    } label: {
                        HStack(spacing: CGFloat(5)) {
                            Image(systemName: "photo.stack")
                            Text("Sample Image")
                            Image(systemName: "chevron.down")
                                .font(.system(size: CGFloat(10), weight: .bold))
                                .foregroundStyle(Darkroom.tertiary)
                        }
                        .font(.system(size: CGFloat(12.5), weight: .medium))
                        .padding(.horizontal, CGFloat(4))
                    }
                    .buttonStyle(DarkroomButtonStyle(active: showSamplePopover))
                    .help("Choose a built-in calibrated fluorescence sample dataset")
                    .popover(isPresented: $showSamplePopover, arrowEdge: .bottom) {
                        VStack(alignment: .leading, spacing: CGFloat(4)) {
                            sampleDatasetMenuRow(
                                icon: "photo.stack",
                                title: "Fluorescence + Masks + Spots (4-ch, 2 FOVs)",
                                subtitle: "1024×1024 · DAPI, F-Actin, RNA A/B & nuclear masks"
                            ) {
                                showSamplePopover = false
                                model.openSampleDataset()
                            }
                            Rectangle()
                                .fill(Darkroom.hairline)
                                .frame(height: CGFloat(1))
                                .padding(.horizontal, CGFloat(4))
                            sampleDatasetMenuRow(
                                icon: "square.on.square.intersection.dashed",
                                title: "Segmentation Compare & Partner Demo (3-ch, 2 Masks)",
                                subtitle: "512×512 · 2 competing masks, RNA-FISH spots & confocal partner"
                            ) {
                                showSamplePopover = false
                                model.openComparisonSampleDataset()
                            }
                        }
                        .padding(CGFloat(8))
                        .frame(width: CGFloat(396))
                        .background(Darkroom.card)
                    }
                }

                if hasRecents {
                    recentPanel
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, hasRecents ? 32 : 84)
            .padding(.horizontal, 24)
        }
        .scrollIndicators(.never)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            if !didSelectInitialTab {
                didSelectInitialTab = true
                if !model.recentProjects.isEmpty {
                    recentTab = .projects
                } else if !model.recentFiles.isEmpty {
                    recentTab = .files
                } else {
                    recentTab = .folders
                }
            }
        }
    }

    private var recentPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                HStack(spacing: 4) {
                    ForEach(WelcomeRecentTab.allCases) { tab in
                        let count: Int = switch tab {
                        case .projects: model.recentProjects.count
                        case .files: model.recentFiles.count
                        case .folders: model.recentFolders.count
                        }
                        Button {
                            recentTab = tab
                        } label: {
                            Text(verbatim: "\(tab.rawValue) (\(count))")
                                .font(.system(size: 11.5, weight: .semibold))
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: recentTab == tab))
                    }
                }
                Spacer()
                Button("Clear Tab") {
                    switch recentTab {
                    case .projects: model.clearRecentProjects()
                    case .files: model.clearRecentFiles()
                    case .folders: model.clearRecentFolders()
                    }
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .help("Clear the \(recentTab.rawValue) list")
            }

            if recentTab == .projects {
                if model.recentProjects.isEmpty {
                    Text("No saved projects yet. Save a project with File › Save Project… (⌃⌘S).")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Darkroom.tertiary)
                        .padding(.vertical, 12)
                } else {
                    let projects = Array(model.recentProjects.prefix(8))
                    VStack(spacing: 0) {
                        ForEach(Array(projects.enumerated()), id: \.element.id) { idx, proj in
                            if idx > 0 {
                                Rectangle().fill(Darkroom.hairline).frame(height: 1)
                            }
                            recentProjectRow(proj)
                        }
                    }
                }
            } else if recentTab == .files {
                if model.recentFiles.isEmpty {
                    Text("No recent files yet.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Darkroom.tertiary)
                        .padding(.vertical, 12)
                } else {
                    let files = Array(model.recentFiles.prefix(8))
                    VStack(spacing: 0) {
                        ForEach(Array(files.enumerated()), id: \.element.id) { idx, item in
                            if idx > 0 {
                                Rectangle().fill(Darkroom.hairline).frame(height: 1)
                            }
                            recentFileRow(item)
                        }
                    }
                }
            } else {
                if model.recentFolders.isEmpty {
                    Text("No recent folders yet.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Darkroom.tertiary)
                        .padding(.vertical, 12)
                } else {
                    let folders = Array(model.recentFolders.prefix(8))
                    VStack(spacing: 0) {
                        ForEach(Array(folders.enumerated()), id: \.element.id) { idx, folder in
                            if idx > 0 {
                                Rectangle().fill(Darkroom.hairline).frame(height: 1)
                            }
                            recentFolderRow(folder)
                        }
                    }
                }
            }
        }
        .padding(12)
        .frame(width: 600, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).fill(Darkroom.card))
        .overlay(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).strokeBorder(Darkroom.hairline))
    }

    private func recentProjectRow(_ item: RecentOpenItem) -> some View {
        HStack(spacing: 9) {
            Button {
                model.openRecentProject(item)
            } label: {
                HStack(spacing: 9) {
                    Image(systemName: "shippingbox.fill")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Darkroom.secondary)
                        .frame(width: 20)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: item.title)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(Darkroom.text)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(verbatim: item.parentPath)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(Darkroom.tertiary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer(minLength: 6)
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(verbatim: item.detailBadge)
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(Darkroom.secondary)
                            .lineLimit(1)
                        Text(verbatim: item.relativeTimeString)
                            .font(.system(size: 10.5, design: .monospaced))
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
                    .font(.system(size: 11))
                    .foregroundStyle(Darkroom.tertiary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Reveal project in Finder")

            Button { model.removeRecentProject(item) } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Darkroom.tertiary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Remove from Recent Projects")
        }
        .padding(.horizontal, 6).padding(.vertical, 8)
    }

    private func recentFileRow(_ item: RecentOpenItem) -> some View {
        let iconName: String = switch item.formatBadge {
        case "IMS": "cube.transparent"
        case "SPATIAL", "FGSPATIAL": "point.3.filled.connected.trianglepath.dotted"
        case "FOLDER": "folder.fill"
        case "STACK", "OME-TIFF": "square.stack.3d.up"
        default: "photo"
        }
        return HStack(spacing: 9) {
            Button { model.openRecent(item) } label: {
                HStack(spacing: 9) {
                    Image(systemName: iconName)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Darkroom.secondary)
                        .frame(width: 20)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(verbatim: item.title)
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundStyle(Darkroom.text)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            if item.isRemoteVolume {
                                Text("Network")
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(Darkroom.amber)
                                    .padding(.horizontal, 6).padding(.vertical, 1)
                                    .background(Capsule().fill(Darkroom.amber.opacity(0.12)))
                            }
                        }
                        Text(verbatim: item.parentPath)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(Darkroom.tertiary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer(minLength: 6)
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(verbatim: "\(item.formatBadge) · \(item.detailBadge)")
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(Darkroom.secondary)
                            .lineLimit(1)
                        Text(verbatim: item.relativeTimeString)
                            .font(.system(size: 10.5, design: .monospaced))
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
                    .font(.system(size: 11))
                    .foregroundStyle(Darkroom.tertiary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Reveal in Finder")

            Button { model.removeRecentFile(item) } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Darkroom.tertiary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Remove from Recent Files")
        }
        .padding(.horizontal, 6).padding(.vertical, 8)
    }

    private func recentFolderRow(_ folder: RecentFolderItem) -> some View {
        HStack(spacing: 9) {
            Button { model.openRecentFolder(folder, browseInPanel: false) } label: {
                HStack(spacing: 9) {
                    Image(systemName: "folder.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(Darkroom.secondary)
                        .frame(width: 20)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(verbatim: folder.name)
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundStyle(Darkroom.text)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            if folder.isRemoteVolume {
                                Text("Network")
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(Darkroom.amber)
                                    .padding(.horizontal, 6).padding(.vertical, 1)
                                    .background(Capsule().fill(Darkroom.amber.opacity(0.12)))
                            }
                        }
                        Text(verbatim: "\(folder.parentPath) · \(folder.subtitle)")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(Darkroom.tertiary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer(minLength: 6)
                    Text(verbatim: folder.relativeTimeString)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(Darkroom.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Open folder directly (or browse its contents)")

            Button { model.openRecentFolder(folder, browseInPanel: true) } label: {
                Text("Browse…")
                    .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .help("Open file picker directly inside \(folder.name)")

            Button { model.revealPathInFinder(folder.path) } label: {
                Image(systemName: "folder")
                    .font(.system(size: 11))
                    .foregroundStyle(Darkroom.tertiary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Reveal folder in Finder")

            Button { model.removeRecentFolder(folder) } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Darkroom.tertiary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Remove from Recent Folders")
        }
        .padding(.horizontal, 6).padding(.vertical, 8)
    }

    private func sampleDatasetMenuRow(
        icon: String,
        title: String,
        subtitle: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(alignment: .center, spacing: CGFloat(10)) {
                Image(systemName: icon)
                    .font(.system(size: CGFloat(14), weight: .medium))
                    .foregroundStyle(Darkroom.secondary)
                    .frame(width: CGFloat(22), height: CGFloat(22))
                VStack(alignment: .leading, spacing: CGFloat(2)) {
                    Text(verbatim: title)
                        .font(.system(size: CGFloat(12), weight: .semibold))
                        .foregroundStyle(Darkroom.text)
                        .lineLimit(1)
                    Text(verbatim: subtitle)
                        .font(.system(size: CGFloat(11)))
                        .foregroundStyle(Darkroom.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: CGFloat(4))
            }
            .padding(.horizontal, CGFloat(8))
            .padding(.vertical, CGFloat(7))
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(WelcomePopoverRowButtonStyle())
    }
}

private struct WelcomePopoverRowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        WelcomePopoverRowButtonBody(configuration: configuration)
    }
}

private struct WelcomePopoverRowButtonBody: View {
    let configuration: ButtonStyle.Configuration
    @ViewState private var isHovered = false

    var body: some View {
        let fillOpacity: Double = configuration.isPressed ? 0.14 : (isHovered ? 0.08 : 0.0)
        configuration.label
            .background(
                RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl)
                    .fill(Color.white.opacity(fillOpacity))
            )
            .contentShape(Rectangle())
            .onHover { isHovered = $0 }
    }
}

extension AppModel {
    /// Generates (or reuses cached) 3-channel dual-mask comparison & registration demo dataset,
    /// opens `fov_01_fluorescence.tif`, attaches the competing mask layer (`alt_mask.tif`) alongside
    /// Reference Mask A without duplication, attaches `fov_01_partner_confocal.tif` as the live
    /// comparison partner, and flashes a quick-start status toast.
    func openComparisonSampleDataset() {
        confirmDiscardUnsavedWorkIfNeeded { [weak self] in
            guard let self else { return }
            self.dismissError()
            self.flashStatus("Preparing Compare & Registration sample…")
            let tokenBeforeGen = self.loadToken
            Task { @MainActor [weak self] in
                let sampleResult = await Task.detached(priority: .userInitiated) { () -> Result<ComparisonSampleBundle, any Error> in
                    Result { try SampleDatasetGenerator.ensureComparisonSampleDataset() }
                }.value
                guard let self, self.loadToken == tokenBeforeGen else { return }
                let sample: ComparisonSampleBundle
                switch sampleResult {
                case .success(let generated):
                    sample = generated
                case .failure(let error):
                    self.errorMessage = error.localizedDescription
                    return
                }

                self.reload(urls: [sample.imageURL])
                let activeToken = self.loadToken

                let loadDeadline = Date().addingTimeInterval(10.0)
                while Date() < loadDeadline {
                    guard self.loadToken == activeToken else { return }
                    if !self.isLoading && !self.isEnrichingDIPS && self.bundle != nil {
                        break
                    }
                    try? await Task.sleep(for: .milliseconds(25))
                }
                guard self.loadToken == activeToken,
                      let loadedBundle = self.bundle,
                      loadedBundle.sourceURLs.first?.standardizedFileURL.resolvingSymlinksInPath()
                          == sample.imageURL.standardizedFileURL.resolvingSymlinksInPath() else {
                    return
                }

                let altStdPath = sample.competingMaskURL.standardizedFileURL.path
                let altResolvedPath = sample.competingMaskURL.standardizedFileURL.resolvingSymlinksInPath().path
                let refStdPath = sample.referenceMaskURL.standardizedFileURL.path
                let refResolvedPath = sample.referenceMaskURL.standardizedFileURL.resolvingSymlinksInPath().path

                @MainActor
                func hasMask(stdPath: String, resolvedPath: String) -> Bool {
                    self.maskLayers.contains { layer in
                        guard let u = layer.url else { return false }
                        let s = u.standardizedFileURL.path
                        let r = u.standardizedFileURL.resolvingSymlinksInPath().path
                        return s == stdPath || r == resolvedPath || s == resolvedPath || r == stdPath
                    }
                }

                let discoverDeadline = Date().addingTimeInterval(0.25)
                while Date() < discoverDeadline {
                    guard self.loadToken == activeToken else { return }
                    if hasMask(stdPath: altStdPath, resolvedPath: altResolvedPath) {
                        break
                    }
                    try? await Task.sleep(for: .milliseconds(25))
                }
                guard self.loadToken == activeToken else { return }

                if !hasMask(stdPath: refStdPath, resolvedPath: refResolvedPath) {
                    let refURL = sample.referenceMaskURL
                    if let refPlane = await Task.detached(priority: .userInitiated, operation: {
                        try? TIFFReader.read(url: refURL)
                    }).value {
                        guard self.loadToken == activeToken else { return }
                        if !hasMask(stdPath: refStdPath, resolvedPath: refResolvedPath) {
                            self.addMaskLayer(
                                plane: refPlane,
                                name: "Reference Mask A",
                                source: .imported,
                                url: refURL,
                                mode: .addNewLayer
                            )
                        }
                    }
                }

                if !hasMask(stdPath: altStdPath, resolvedPath: altResolvedPath) {
                    let altURL = sample.competingMaskURL
                    if let altPlane = await Task.detached(priority: .userInitiated, operation: {
                        try? TIFFReader.read(url: altURL)
                    }).value {
                        guard self.loadToken == activeToken else { return }
                        if !hasMask(stdPath: altStdPath, resolvedPath: altResolvedPath) {
                            self.addMaskLayer(
                                plane: altPlane,
                                name: "Competing Mask B",
                                source: .imported,
                                url: altURL,
                                mode: .addNewLayer
                            )
                        }
                    }
                }

                if let refLayer = self.maskLayers.first(where: { layer in
                    guard let u = layer.url else { return false }
                    let s = u.standardizedFileURL.path
                    let r = u.standardizedFileURL.resolvingSymlinksInPath().path
                    return s == refStdPath || r == refResolvedPath || s == refResolvedPath || r == refStdPath
                }) {
                    if self.activeMaskLayerID != refLayer.id {
                        self.selectMaskLayer(refLayer.id)
                    }
                }
                self.showMasks = true

                self.loadExternalPartnerImage(
                    url: sample.partnerImageURL,
                    label: "Confocal Partner",
                    defaultMode: .off,
                    forceAdvancedMode: true,
                    activateSideBySideOnLoad: false,
                    customStatusMessage: "Loaded Compare & Registration sample — open Masks (⌘M) › Compare or Wipe (W)"
                )
            }
        }
    }
}

// MARK: - Bottom precision inspector

struct InspectorBar: View {
    let model: AppModel

    var body: some View {
        GeometryReader { geo in
            let barW = geo.size.width
            let isSimple = model.isSimpleMode
            let isCompact = !isSimple && barW < 860
            let isTightActions = barW < 560
            let isCompactToolsLabel = !isSimple && barW < 640

            HStack(spacing: isCompact || isTightActions ? 6 : 8) {
                CursorReadoutView(model: model)
                    .frame(minWidth: barW < 700 ? 0 : 128, maxWidth: .infinity, alignment: .leading)
                    .clipped()
                    .layoutPriority(-1)
                ScientificQualityPill(model: model)
                OverlayToggleButtons(
                    model: model,
                    allowWorkbenchTools: !isSimple,
                    collapseManagersToPopover: isCompact,
                    compactToolsLabel: isCompactToolsLabel
                )
                .fixedSize()
                ZoomControls(model: model, compact: isCompact || isTightActions)
                    .fixedSize()
                DarkroomControlCluster {
                    Button {
                        model.copyCompositeToPasteboard()
                    } label: {
                        Label("Copy Composite", systemImage: "doc.on.doc")
                            .labelStyle(.iconOnly)
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
                    .help("Copy composite PNG to clipboard (⇧⌘C)")
                    Button {
                        model.openActiveInFiji()
                    } label: {
                        if isTightActions {
                            Label("Fiji", systemImage: "arrow.up.forward.app")
                                .labelStyle(.iconOnly)
                        } else {
                            Label("Fiji", systemImage: "arrow.up.forward.app")
                        }
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
                    .fixedSize()
                    .help("Open the loaded stack (or the soloed channel) in Fiji (⇧⌘F)")
                }
                .fixedSize()
                Button {
                    model.presentExportPanel()
                } label: {
                    if isTightActions {
                        Label("Export", systemImage: "square.and.arrow.up")
                            .labelStyle(.iconOnly)
                    } else {
                        Label("Export", systemImage: "square.and.arrow.up")
                    }
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                .fixedSize()
                .help("Open Export (⌘E)")
            }
            .font(.system(size: 11.5))
            .padding(.horizontal, isTightActions ? 8 : 10)
            .frame(width: barW, height: 38)
        }
        .frame(height: 38)
        .background(Darkroom.sidebar)
        .overlay(alignment: .top) { Rectangle().fill(Darkroom.hairline).frame(height: 1) }
    }
}

/// Interactive drag-to-resize vertical divider between canvas and sidebar (280...420 pt; double-click resets to 316 pt).
private struct SidebarResizeDivider: View {
    let model: AppModel
    @ViewState private var dragStartWidth: CGFloat? = nil
    @ViewState private var isHovering = false

    var body: some View {
        ZStack {
            Rectangle().fill(Darkroom.hairline).frame(width: 1)
        }
        .frame(width: 5)
        .contentShape(Rectangle())
        .onHover { inside in
            isHovering = inside
            (inside ? NSCursor.resizeLeftRight : NSCursor.arrow).set()
        }
        .onDisappear {
            if isHovering {
                isHovering = false
                NSCursor.arrow.set()
            }
        }
        .onTapGesture(count: 2) {
            model.setSidebarWidth(316)
        }
        .gesture(
            DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { g in
                    if dragStartWidth == nil { dragStartWidth = model.sidebarWidth }
                    if let start = dragStartWidth {
                        model.sidebarWidth = min(max(start - g.translation.width, 280), 420)
                    }
                }
                .onEnded { _ in
                    dragStartWidth = nil
                    model.setSidebarWidth(model.sidebarWidth)
                    if !isHovering { NSCursor.arrow.set() }
                }
        )
    }
}

struct CursorReadoutView: View {
    let model: AppModel

    var body: some View {
        HStack(spacing: 7) {
            if let p = model.cursor {
                let isPartner = model.hoveredCursorIsPartner
                let samples = model.liveCursorSamples()
                let displayCoord: PixelCoord = {
                    if isPartner, model.compareBundle != nil, let pPt = model.hoveredPartnerImagePoint {
                        return PixelCoord(x: Int(pPt.x.rounded(.down)), y: Int(pPt.y.rounded(.down)))
                    }
                    return p
                }()
                let isLabelMask = !isPartner && model.bundle?.isLabelMask == true
                let isStandardRGB = isPartner
                    ? (model.compareBundle?.isStandardRGB == true)
                    : (model.bundle?.isStandardRGB == true)
                let compact = samples.count >= 3
                if isPartner {
                    let partnerBadge = model.compareSource == .rawSibling
                        ? "RAW"
                        : (model.spatialBundle != nil ? "CONFOCAL" : "PARTNER")
                    Text(verbatim: partnerBadge)
                        .font(.system(size: 10, weight: .bold, design: .rounded))
                        .padding(.horizontal, 5.5).padding(.vertical, 1.5)
                        .background(Capsule().fill(Darkroom.amber.opacity(0.14)))
                        .foregroundStyle(Darkroom.amber)
                        .fixedSize()
                }
                Text(verbatim: compact ? "x\(displayCoord.x) y\(displayCoord.y)" : "x \(String(displayCoord.x).leftPad(5))  y \(String(displayCoord.y).leftPad(5))")
                    .font(Darkroom.mono)
                    .monospacedDigit()
                    .foregroundStyle(Darkroom.secondary)
                    .fixedSize()
                // Safety-critical badges pinned BEFORE per-channel intensities so they are NEVER clipped!
                if !isLabelMask,
                   !isStandardRGB,
                   samples.contains(where: { $0.isVisible && $0.value == 65535 }) {
                    Text("SAT")
                        .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 5.5).padding(.vertical, 1.5)
                        .background(Capsule().fill(Darkroom.clipRed.opacity(0.22)))
                        .foregroundStyle(Darkroom.clipRed)
                        .fixedSize()
                }
                if !isPartner {
                    if model.showDualMaskOverlay && (model.spatialMaskA != nil || model.spatialMaskB != nil) {
                        let pair = model.labelIDs32(at: p)
                        if pair.a != nil || pair.b != nil {
                            let text: String = model.spatialMaskB != nil
                                ? "A #\(pair.a.map(String.init) ?? "—") · B #\(pair.b.map(String.init) ?? "—")"
                                : "Cell #\(pair.a ?? pair.b ?? 0)"
                            Text(verbatim: text)
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .padding(.horizontal, 6).padding(.vertical, 1.5)
                                .foregroundStyle(Darkroom.text)
                                .background(Capsule().fill(Color.white.opacity(0.10)))
                                .fixedSize()
                        }
                    } else if let b = model.bundle,
                              (model.showMasks || b.isLabelMask || model.showDualMaskOverlay),
                              (b.isLabelMask || model.showDualMaskOverlay || model.maskLayers.isEmpty || model.activeMaskLayer?.isVisible == true),
                              let m32 = model.activeMask32Plane(for: b),
                              let lbl32 = m32.label(x: p.x, y: p.y), lbl32 > 0 {
                        Text(verbatim: "Cell #\(lbl32)")
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .padding(.horizontal, 6).padding(.vertical, 1.5)
                            .foregroundStyle(Darkroom.text)
                            .background(Capsule().fill(Color.white.opacity(0.10)))
                            .fixedSize()
                    } else if let label = model.labelID(at: p) {
                        CellIDPill(id: label)
                            .fixedSize()
                    }
                    if model.spatialBundle?.errorMap != nil, let errUm = model.registrationErrorUm(at: p) {
                        Text(verbatim: String(format: "Δreg %.2f µm", errUm))
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .padding(.horizontal, 6).padding(.vertical, 1.5)
                            .background(Capsule().fill((errUm > 1.5 ? WorkbenchPalette.red : Darkroom.amber).opacity(0.14)))
                            .foregroundStyle(errUm > 1.5 ? WorkbenchPalette.red : Darkroom.amber)
                            .fixedSize()
                    }
                    if let sp = model.hoveredSpot {
                        Text(verbatim: String(format: "Spot #%d · %@ p%.2f", sp.id, sp.channelLabel, sp.probability))
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .padding(.horizontal, 6).padding(.vertical, 1.5)
                            .background(Capsule().fill(WorkbenchPalette.gold.opacity(0.16)))
                            .foregroundStyle(WorkbenchPalette.gold)
                            .fixedSize()
                    }
                }
                ForEach(isLabelMask ? [] : samples) { s in
                    let shortLabel = compact ? s.label.replacingOccurrences(of: " nm", with: "") : s.label
                    HStack(spacing: 3.5) {
                        Circle().fill(s.tint.color).frame(width: 6.5, height: 6.5)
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
            } else {
                let baseIdleText: String = model.bundle?.isLabelMask == true
                    ? "Hover for Object #ID"
                    : (model.bundle?.isStandardRGB == true ? "Hover for RGB values" : "Hover for raw values")
                let fullIdleText = "\(baseIdleText) · Measure ⇧⌘R · Tools ⇧⌘P"
                let shortIdleText: String = model.bundle?.isLabelMask == true
                    ? "Hover for #ID"
                    : "Hover for values"
                ViewThatFits(in: .horizontal) {
                    Text(verbatim: fullIdleText)
                        .font(.system(size: 11, weight: .regular))
                        .foregroundStyle(Darkroom.tertiary)
                        .fixedSize()
                    Text(verbatim: baseIdleText)
                        .font(.system(size: 11, weight: .regular))
                        .foregroundStyle(Darkroom.tertiary)
                        .fixedSize()
                    Text(verbatim: shortIdleText)
                        .font(.system(size: 11, weight: .regular))
                        .foregroundStyle(Darkroom.tertiary)
                        .fixedSize()
                    Text("Hover")
                        .font(.system(size: 11, weight: .regular))
                        .foregroundStyle(Darkroom.tertiary)
                        .fixedSize()
                }
            }
        }
        .lineLimit(1)
    }
}

struct ZoomControls: View {
    let model: AppModel
    var compact: Bool = false
    @ViewState private var showZoomPopover = false

    var body: some View {
        DarkroomControlCluster {
            Button { model.zoomStep(in: false) } label: { Image(systemName: "minus") }
                .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
                .help("Zoom out (-)")
            Button {
                showZoomPopover.toggle()
            } label: {
                let pct = model.scale * 100
                let pctLabel = pct >= 10 ? "\(Int(pct.rounded()))%" : String(format: "%.1f%%", pct)
                HStack(spacing: 3) {
                    Text((model.isFitMode && !compact) ? "Fit (\(pctLabel))" : model.zoomBadge)
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                    Image(systemName: "chevron.down").font(.system(size: 10, weight: .bold)).foregroundStyle(Darkroom.tertiary)
                }
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, active: showZoomPopover, ghost: !showZoomPopover))
            .help("Click for Fit / 1:1 / zoom levels")
            .popover(isPresented: $showZoomPopover, arrowEdge: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Button { model.fit(); showZoomPopover = false } label: {
                        HStack { Text("Fit to Window"); Spacer(); Text("0").foregroundStyle(Darkroom.tertiary) }
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: model.isFitMode, fill: true, ghost: !model.isFitMode))
                    Button { model.actualSize(); showZoomPopover = false } label: {
                        HStack { Text("Actual Size (1:1)"); Spacer(); Text("⌘1").foregroundStyle(Darkroom.tertiary) }
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: !model.isFitMode && abs(model.scale - 1.0) < 0.001, fill: true, ghost: model.isFitMode || abs(model.scale - 1.0) >= 0.001))
                    Divider().overlay(Darkroom.hairline)
                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 4) {
                        ForEach([0.25, 0.5, 1.0, 2.0, 4.0, 8.0], id: \.self) { z in
                            Button("\(Int((z * 100).rounded()))%") {
                                model.focus(onImage: model.center, atScale: z)
                                showZoomPopover = false
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, fill: true))
                        }
                    }
                }
                .padding(8)
                .frame(width: 186)
                .background(Darkroom.card)
            }
            Button { model.zoomStep(in: true) } label: { Image(systemName: "plus") }
                .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
                .help("Zoom in (+)")
        }
    }
}

// MARK: - Banners & overlays

struct ErrorBanner: View {
    let message: String
    var actionTitle: String? = nil
    var onAction: (() -> Void)? = nil
    let onDismiss: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Darkroom.amber)
            Text(message)
                .font(.system(size: 12))
                .foregroundStyle(Darkroom.text)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let actionTitle, !actionTitle.isEmpty, let onAction {
                Button(actionTitle) {
                    onAction()
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
            }
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(Darkroom.secondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
            .help("Dismiss")
        }
        .padding(12)
        .frame(maxWidth: 620)
        .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).fill(Darkroom.card))
        .overlay(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).strokeBorder(Darkroom.amber.opacity(0.45)))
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
            .canvasHUDShell(cornerRadius: 10)
            .transition(.opacity)
            .allowsHitTesting(false)
    }
}

struct FolderStepLoadingPill: View {
    var state: AppModel.LoadingState? = nil
    var onCancel: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.mini)
            Text(verbatim: state?.title ?? "Loading next image…")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Darkroom.text)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 260, alignment: .leading)
            if let onCancel {
                Button("Cancel", action: onCancel)
                    .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 5)
        .canvasHUDShell(cornerRadius: 10)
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
                                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                .padding(.horizontal, 6.5).padding(.vertical, 2)
                                .foregroundStyle(st.isRemoteVolume ? Darkroom.amber : WorkbenchPalette.emerald)
                                .background(Capsule().fill((st.isRemoteVolume ? Darkroom.amber : WorkbenchPalette.emerald).opacity(0.14)))
                        }
                    }

                    ProgressView(value: state?.fraction ?? 0.25, total: 1.0)
                        .progressViewStyle(.linear)
                        .tint(state?.isRemoteVolume == true ? Darkroom.amber : WorkbenchPalette.emerald)

                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: state?.stage ?? "Decoding image…")
                                .font(.system(size: 11.5))
                                .foregroundStyle(Darkroom.secondary)
                                .lineLimit(1)
                            if let detail = state?.detail, !detail.isEmpty {
                                Text(verbatim: detail)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(Darkroom.tertiary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                        }
                        Spacer(minLength: 6)
                        if let sz = state?.formattedSize {
                            Text(verbatim: sz)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(Darkroom.tertiary)
                        }
                        Text(verbatim: String(format: "%.1fs", elapsed))
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(Darkroom.text)
                        if let onCancel {
                            Button("Cancel", action: onCancel)
                                .buttonStyle(DarkroomButtonStyle(compact: true))
                                .keyboardShortcut(.cancelAction)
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
                .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).fill(Darkroom.card))
                .overlay(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).strokeBorder(Darkroom.hairline))
                .shadow(color: .black.opacity(0.55), radius: 18, y: 6)
            }
        }
    }
}

// MARK: - Shared controls

struct DarkroomCompactLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 5) {
            configuration.icon
            configuration.title
        }
    }
}

struct DarkroomButtonStyle: ButtonStyle {
    var compact: Bool = false
    var prominent: Bool = false
    var active: Bool = false
    var fill: Bool = false
    var ghost: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        DarkroomButtonBody(
            configuration: configuration,
            compact: compact,
            prominent: prominent,
            active: active,
            fill: fill,
            ghost: ghost
        )
    }
}

private struct DarkroomButtonBody: View {
    let configuration: ButtonStyle.Configuration
    let compact: Bool
    let prominent: Bool
    let active: Bool
    let fill: Bool
    let ghost: Bool

    @Environment(\.isEnabled) private var isEnabled
    @ViewState private var isHovered = false

    var body: some View {
        let controlHeight: CGFloat = compact ? 24 : 28
        let fillColor: Color = {
            if prominent {
                let op = configuration.isPressed ? 0.82 : (isHovered && isEnabled ? 1.00 : 0.94)
                return Color.white.opacity(op)
            }
            if active {
                let op = configuration.isPressed ? 0.24 : (isHovered && isEnabled ? 0.20 : 0.16)
                return Color.white.opacity(op)
            }
            if ghost {
                if configuration.isPressed { return Color.white.opacity(0.13) }
                if isHovered && isEnabled { return Color.white.opacity(0.08) }
                return Color.clear
            }
            let op = configuration.isPressed ? 0.14 : (isHovered && isEnabled ? 0.10 : 0.06)
            return Color.white.opacity(op)
        }()

        let foregroundColor: Color = {
            if prominent {
                return Darkroom.canvas
            }
            if active {
                return Color.white.opacity(0.96)
            }
            return Darkroom.text
        }()

        configuration.label
            .labelStyle(DarkroomCompactLabelStyle())
            .font(.system(size: compact ? 11.5 : 12.5, weight: (prominent || active) ? .semibold : .medium))
            .lineLimit(1)
            .truncationMode(.tail)
            .padding(.horizontal, compact ? DarkroomMetrics.spaceSM : DarkroomMetrics.spaceMD)
            .frame(minWidth: controlHeight, maxWidth: fill ? .infinity : nil)
            .frame(height: controlHeight)
            .foregroundStyle(foregroundColor)
            .background(
                RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl)
                    .fill(fillColor)
            )
            .overlay {
                if active && !prominent {
                    RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl)
                        .strokeBorder(
                            LinearGradient(
                                colors: [Color.white.opacity(0.16), .clear],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 0.5
                        )
                }
            }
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
