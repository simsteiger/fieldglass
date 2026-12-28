import AppKit
import CoreGraphics
import SwiftUI
import UniformTypeIdentifiers
import FieldglassCore

// MARK: - Multi-FOV Publication Figure Composer Sheet

struct FigureComposerSheetView: View {
    let model: AppModel
    var seedURLs: [URL] = []

    @Environment(\.dismiss) private var dismiss
    @FocusState private var focusedTitlePanelID: UUID?

    @ViewState private var panels: [MultiFOVPanelItem] = []
    @ViewState private var config: MultiFOVFigureConfig = MultiFOVFigureConfig()
    @ViewState private var previewImage: CGImage? = nil
    @ViewState private var previewZoom: CGFloat = 1.0
    @ViewState private var isFitZoom: Bool = true

    @ViewState private var isRenderingPreview: Bool = false
    @ViewState private var progressCompleted: Int = 0
    @ViewState private var progressTotal: Int = 1
    @ViewState private var progressMessage: String = ""
    @ViewState private var previewError: String? = nil

    @ViewState private var isExporting: Bool = false
    @ViewState private var exportProgressCompleted: Int = 0
    @ViewState private var exportProgressTotal: Int = 1
    @ViewState private var exportProgressMessage: String = ""
    @ViewState private var statusBanner: String? = nil
    @ViewState private var previewTask: Task<Void, Never>? = nil
    @ViewState private var exportTask: Task<Void, Never>? = nil
    @ViewState private var previewToken: Int = 0
    @ViewState private var exportToken: Int = 0
    @ViewState private var didBootstrap: Bool = false

    private static let panelLetters = ["A", "B", "C", "D", "E", "F", "G", "H"]
    private static let previewTileEdgePx = 320

    private var activeRecipe: DisplayRecipe? {
        model.lockedRecipe ?? model.currentDisplayRecipe()
    }

    private var availableFolderFOVs: [URL] {
        var added = Set<String>()
        for p in panels {
            added.insert(p.url.standardizedFileURL.resolvingSymlinksInPath().path)
            for u in p.sourceURLs {
                added.insert(u.standardizedFileURL.resolvingSymlinksInPath().path)
            }
        }
        return model.folderTIFFs.filter {
            !added.contains($0.standardizedFileURL.resolvingSymlinksInPath().path)
        }
    }

    private var previewTrigger: String {
        let pSig = panels.map { panel in
            let urlsSig = panel.sourceURLs.isEmpty
                ? panel.url.path
                : panel.sourceURLs.map(\.path).joined(separator: ",")
            let rangeSig = panel.zProjectionRange.map { "\($0.lowerBound)-\($0.upperBound)" } ?? "-"
            let zSig = "\(panel.sliceZ.map(String.init) ?? "-")|\(panel.sliceT.map(String.init) ?? "-")|\(panel.zProjectionMode?.rawValue ?? "-")|\(rangeSig)"
            return "\(panel.id.uuidString)|\(urlsSig)|\(zSig)|\(panel.panelLetter)|\(panel.title)"
        }.joined(separator: ";")
        let cSig = "\(config.layout.rawValue)|\(config.theme.rawValue)|\(config.lockContrast)|\(config.showPanelLetters)|\(config.showTitles)|\(config.showChannelLegend)|\(config.showScaleBar)|\(config.scaleBarOnAllPanels)|\(config.gapPx)"
        let contrastSig = config.lockContrast
            ? "\(model.displayRevision)|\(LightboxThumbnailEngine.cacheKey(for: activeRecipe))"
            : "auto"
        return "\(pSig)||\(cSig)||\(contrastSig)"
    }

    private var estimatedExportDimensionsText: String? {
        guard let img = previewImage, img.width > 0, img.height > 0 else { return nil }
        let ratio = Double(config.tileEdgePx) / Double(Self.previewTileEdgePx)
        let estW = Int((Double(img.width) * ratio).rounded())
        let estH = Int((Double(img.height) * ratio).rounded())
        let mmW = Double(estW) / Double(max(72, config.dpi)) * 25.4
        let mmH = Double(estH) / Double(max(72, config.dpi)) * 25.4
        return String(format: "~%d × %d px · ~%.0f × %.0f mm @ %d DPI", estW, estH, mmW, mmH, config.dpi)
    }

    // MARK: Body

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Rectangle().fill(Darkroom.hairline).frame(height: 1)

            HStack(spacing: 0) {
                previewStage
                    .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()

                Rectangle().fill(Darkroom.hairline).frame(width: 1)

                controlRail
                    .frame(width: 310)
                    .clipped()
            }
        }
        .frame(minWidth: 960, idealWidth: 1080, minHeight: 640, idealHeight: 740)
        .background(Darkroom.canvas)
        .preferredColorScheme(.dark)
        .interactiveDismissDisabled(isExporting)
        .onAppear {
            if !didBootstrap {
                didBootstrap = true
                bootstrapPanels()
            }
            schedulePreview(debounceMs: 0)
        }
        .onDisappear {
            previewTask?.cancel()
            previewTask = nil
            exportToken &+= 1
            exportTask?.cancel()
            exportTask = nil
            isExporting = false
            MultiFOVFigureEngine.clearDecodedFOVCache()
        }
        .onChange(of: previewTrigger) { _, _ in
            guard didBootstrap else { return }
            schedulePreview(debounceMs: 180)
        }
    }

    // MARK: Header Bar

    private var headerBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "rectangle.3.group")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(Darkroom.secondary)

            VStack(alignment: .leading, spacing: 1) {
                Text("Multi-FOV Figure Composer")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Darkroom.text)
                Text(verbatim: "\(panels.count) FOV\(panels.count == 1 ? "" : "s") · \(config.layout.rawValue) · \(config.lockContrast ? "Locked B/W/γ" : "Per-FOV Auto")")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(Darkroom.tertiary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            if let msg = statusBanner {
                Text(verbatim: msg)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(WorkbenchPalette.emerald)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(WorkbenchPalette.emerald.opacity(0.14)))
                    .lineLimit(1)
            }

            DarkroomControlCluster {
                Button {
                    isFitZoom = false
                    previewZoom = max(0.5, previewZoom - 0.25)
                } label: {
                    Image(systemName: "minus.magnifyingglass")
                        .font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
                .disabled(previewImage == nil)
                .help("Zoom out preview")

                Button(isFitZoom ? "Fit" : "\(Int((previewZoom * 100).rounded()))%") {
                    isFitZoom = true
                    previewZoom = 1.0
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: isFitZoom, ghost: !isFitZoom))
                .disabled(previewImage == nil)
                .help("Fit composed figure to preview canvas")

                Button {
                    isFitZoom = false
                    previewZoom = min(2.5, previewZoom + 0.25)
                } label: {
                    Image(systemName: "plus.magnifyingglass")
                        .font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
                .disabled(previewImage == nil)
                .help("Zoom in preview")
            }

            Button {
                schedulePreview(debounceMs: 0)
            } label: {
                Label("Refresh", systemImage: "arrow.clockwise")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .disabled(panels.isEmpty || isRenderingPreview)
            .help("Re-render live figure preview")

            Button("Done") {
                closeComposer()
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .fixedSize()
            .disabled(isExporting)
            .keyboardShortcut(.cancelAction)
            .help(isExporting ? "Wait for export to finish or click Cancel before closing" : "Close Figure Composer (Esc)")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(Darkroom.sidebar)
    }

    // MARK: Left / Main Preview Stage

    private var previewStage: some View {
        ZStack {
            Darkroom.canvas

            if panels.isEmpty {
                emptyStagePlaceholder
            } else if let img = previewImage {
                GeometryReader { geo in
                    let pad: CGFloat = 24
                    let availW = max(120.0, geo.size.width - pad * 2)
                    let availH = max(120.0, geo.size.height - pad * 2)
                    let imgW = CGFloat(max(1, img.width))
                    let imgH = CGFloat(max(1, img.height))
                    let fitScale = min(availW / imgW, availH / imgH, 1.0)
                    let displayW = isFitZoom ? (imgW * fitScale) : (imgW * fitScale * previewZoom)
                    let displayH = isFitZoom ? (imgH * fitScale) : (imgH * fitScale * previewZoom)

                    ScrollView([.horizontal, .vertical], showsIndicators: !isFitZoom) {
                        ZStack {
                            Image(decorative: img, scale: 1.0)
                                .resizable()
                                .interpolation(.high)
                                .frame(width: displayW, height: displayH)
                                .clipShape(RoundedRectangle(cornerRadius: 4))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 4)
                                        .strokeBorder(
                                            config.theme == .white
                                                ? Color.black.opacity(0.18)
                                                : Color.white.opacity(0.14),
                                            lineWidth: 1
                                        )
                                )
                                .shadow(color: Color.black.opacity(0.55), radius: 18, y: 6)
                        }
                        .frame(
                            minWidth: max(geo.size.width, displayW + pad * 2),
                            minHeight: max(geo.size.height, displayH + pad * 2)
                        )
                    }
                }
            } else if isRenderingPreview {
                loadingCard
            } else if let err = previewError {
                errorCard(err)
            }

            // Top overlay: always-visible inline error banner (even when previewImage != nil) + non-blocking preview progress HUD
            VStack(spacing: 8) {
                if let err = previewError, (previewImage != nil || panels.isEmpty || isRenderingPreview) {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Darkroom.clipRed)
                        Text(verbatim: err)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Darkroom.text)
                            .lineLimit(2)
                            .truncationMode(.tail)
                            .help(err)
                        Spacer(minLength: 4)
                        Button {
                            previewError = nil
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(Darkroom.secondary)
                                .frame(width: 18, height: 18)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("Dismiss error")
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .frame(maxWidth: 520)
                    .background(
                        RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard)
                            .fill(Darkroom.sidebar.opacity(0.96))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard)
                            .strokeBorder(Darkroom.clipRed.opacity(0.55), lineWidth: 1)
                    )
                    .shadow(color: .black.opacity(0.45), radius: 10, y: 3)
                }

                if isRenderingPreview && previewImage != nil {
                    HStack(spacing: 10) {
                        ProgressView()
                            .controlSize(.small)
                            .tint(WorkbenchPalette.emerald)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: progressMessage.isEmpty ? "Updating figure preview…" : progressMessage)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(Darkroom.text)
                                .lineLimit(1)
                            ProgressView(
                                value: Double(min(progressCompleted, max(1, progressTotal))),
                                total: Double(max(1, progressTotal))
                            )
                            .progressViewStyle(.linear)
                            .tint(WorkbenchPalette.emerald)
                            .frame(width: 180)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .canvasHUDShell(cornerRadius: DarkroomMetrics.radiusCard)
                }

                Spacer()
            }
            .padding(.top, 14)
            .padding(.horizontal, 16)

            // Bottom HUD summary badge (Contrast policy + estimated journal print size)
            if !panels.isEmpty {
                VStack {
                    Spacer()
                    HStack(spacing: 10) {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(config.lockContrast ? WorkbenchPalette.emerald : Darkroom.amber)
                                .frame(width: 6, height: 6)
                            Text(config.lockContrast ? "Locked B/W/γ across all FOVs" : "Per-FOV Auto 1–99%")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(Darkroom.text)
                        }

                        if let dims = estimatedExportDimensionsText {
                            Rectangle().fill(Darkroom.hairlineStrong).frame(width: 1, height: 12)
                            Text(verbatim: dims)
                                .font(.system(size: 10.5, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(Darkroom.secondary)
                        }
                    }
                    .padding(.horizontal, 11)
                    .padding(.vertical, 6)
                    .canvasHUDShell(cornerRadius: 8)
                    .padding(.bottom, 12)
                }
            }
        }
    }

    private var emptyStagePlaceholder: some View {
        VStack(spacing: 12) {
            Image(systemName: "rectangle.3.group")
                .font(.system(size: 32, weight: .light))
                .foregroundStyle(Darkroom.tertiary)
            Text("Add 2–8 FOVs to Compose a Publication Figure")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(Darkroom.text)
            Text("Arrange Control vs Treated panels with guaranteed identical B/W/γ contrast, clean A/B/C labels, calibrated scale bars, and vector PDF export.")
                .font(.system(size: 11.5))
                .foregroundStyle(Darkroom.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
            HStack(spacing: 8) {
                if let curURL = currentOpenFOVURL {
                    Button {
                        addPanel(url: curURL)
                    } label: {
                        Label("Add Current FOV", systemImage: "plus.square")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: false, prominent: true))
                }
                Button {
                    browseAndAddFOVs()
                } label: {
                    Label("Browse Files…", systemImage: "folder.badge.plus")
                }
                .buttonStyle(DarkroomButtonStyle(compact: false))
            }
        }
        .padding(24)
    }

    private var loadingCard: some View {
        VStack(spacing: 10) {
            ProgressView()
                .controlSize(.regular)
                .tint(WorkbenchPalette.emerald)
            Text(verbatim: progressMessage.isEmpty ? "Decoding & compositing panels…" : progressMessage)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Darkroom.text)
            ProgressView(
                value: Double(min(progressCompleted, max(1, progressTotal))),
                total: Double(max(1, progressTotal))
            )
            .progressViewStyle(.linear)
            .tint(WorkbenchPalette.emerald)
            .frame(width: 220)
        }
        .padding(18)
        .canvasHUDShell(cornerRadius: DarkroomMetrics.radiusCard)
    }

    private func errorCard(_ message: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 22, weight: .medium))
                .foregroundStyle(Darkroom.amber)
            Text("Preview Failed")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Darkroom.text)
            Text(verbatim: message)
                .font(.system(size: 11.5))
                .foregroundStyle(Darkroom.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
            Button("Retry Preview") {
                schedulePreview(debounceMs: 0)
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
        }
        .padding(18)
        .canvasHUDShell(cornerRadius: DarkroomMetrics.radiusCard)
    }

    // MARK: Right Control Rail (width: 310)

    private var controlRail: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    panelsSection
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)

                    Rectangle().fill(Darkroom.hairline).frame(height: 1)

                    compositionSection
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)

                    Rectangle().fill(Darkroom.hairline).frame(height: 1)

                    annotationsSection
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                }
            }
            .scrollIndicators(.automatic)

            Rectangle().fill(Darkroom.hairline).frame(height: 1)

            footerCTAs
        }
        .background(Darkroom.sidebar)
    }

    private var panelsSection: some View {
        let canAddMore = panels.count < MultiFOVFigureEngine.maxPanels
        let remainingFolder = availableFolderFOVs
        let addOptions: [(value: String, title: String)] =
            [("", "+ Add FOV")] + remainingFolder.map { ($0.path, $0.lastPathComponent) }

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(verbatim: "Panels (\(panels.count) / \(MultiFOVFigureEngine.maxPanels))")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Darkroom.tertiary)
                Spacer(minLength: 4)
                if panels.count > 1 {
                    Button("Clear") {
                        panels.removeAll()
                        previewImage = nil
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
                    .help("Remove all panels")
                }
            }

            HStack(spacing: 6) {
                if !remainingFolder.isEmpty {
                    DarkroomPopUp(
                        options: addOptions,
                        selection: "",
                        compact: true,
                        fill: true,
                        helpText: "Add another FOV from the active folder"
                    ) { path in
                        guard !path.isEmpty else { return }
                        addPanel(url: URL(fileURLWithPath: path))
                    }
                    .disabled(!canAddMore)
                }

                Button {
                    browseAndAddFOVs()
                } label: {
                    Label("Browse…", systemImage: "folder.badge.plus")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, fill: remainingFolder.isEmpty))
                .disabled(!canAddMore)
                .help("Browse for microscopy files to add as panels (up to 8 FOVs)")
            }

            if panels.isEmpty {
                Text("No FOVs added yet. Pick from this folder or browse disk.")
                    .font(.system(size: 11))
                    .foregroundStyle(Darkroom.tertiary)
                    .padding(.vertical, 6)
            } else {
                VStack(spacing: 6) {
                    ForEach(Array(panels.enumerated()), id: \.element.id) { idx, panel in
                        panelRowCard(index: idx, panel: panel)
                    }
                }
            }
        }
    }

    private func panelRowCard(index idx: Int, panel: MultiFOVPanelItem) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(verbatim: panel.panelLetter)
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundStyle(Darkroom.canvas)
                    .frame(width: 20, height: 20)
                    .background(
                        RoundedRectangle(cornerRadius: DarkroomMetrics.radiusBadge)
                            .fill(Color.white.opacity(0.88))
                    )

                TextField(
                    "Condition title…",
                    text: Binding(
                        get: { panels.indices.contains(idx) ? panels[idx].title : panel.title },
                        set: { next in
                            guard panels.indices.contains(idx) else { return }
                            panels[idx].title = next
                        }
                    )
                )
                .darkroomField(height: 24)
                .font(.system(size: 11.5))
                .foregroundStyle(Darkroom.text)
                .focused($focusedTitlePanelID, equals: panel.id)
                .onSubmit {
                    focusedTitlePanelID = nil
                    NSApp.keyWindow?.makeFirstResponder(nil)
                }
                .onExitCommand {
                    focusedTitlePanelID = nil
                    NSApp.keyWindow?.makeFirstResponder(nil)
                }

                HStack(spacing: 2) {
                    Button {
                        movePanel(from: idx, delta: -1)
                    } label: {
                        Image(systemName: "chevron.up")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(idx > 0 ? Darkroom.secondary : Darkroom.tertiary.opacity(0.35))
                            .frame(width: 18, height: 20)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(idx == 0)
                    .help("Move panel earlier")

                    Button {
                        movePanel(from: idx, delta: 1)
                    } label: {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(idx + 1 < panels.count ? Darkroom.secondary : Darkroom.tertiary.opacity(0.35))
                            .frame(width: 18, height: 20)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(idx + 1 >= panels.count)
                    .help("Move panel later")

                    Button {
                        removePanel(at: idx)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Darkroom.tertiary)
                            .frame(width: 18, height: 20)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Remove panel from figure")
                }
            }

            let fileSummary = panel.sourceURLs.count > 1
                ? "\(panel.url.lastPathComponent) (+\(panel.sourceURLs.count - 1) ch)"
                : panel.url.lastPathComponent
            Text(verbatim: fileSummary)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(Darkroom.tertiary)
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.leading, 26)
        }
        .padding(7)
        .background(
            RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl)
                .fill(Darkroom.card)
        )
    }

    private var compositionSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Composition")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(Darkroom.tertiary)

            VStack(alignment: .leading, spacing: 4) {
                Text("Layout")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Darkroom.secondary)
                DarkroomSegmentedSwitch(
                    options: [
                        (MultiFOVLayoutMode.horizontalStrip, "1×N"),
                        (MultiFOVLayoutMode.grid, "Grid"),
                        (MultiFOVLayoutMode.conditionByChannels, "Ch × FOV")
                    ],
                    selection: $config.layout,
                    compact: true,
                    fill: true,
                    helpText: "Arrange FOVs as a horizontal strip, 2×N grid, or Conditions × Channels + Merge matrix"
                )
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Background")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Darkroom.secondary)
                DarkroomSegmentedSwitch(
                    options: [
                        (FigureBackgroundTheme.white, "White (Print)"),
                        (FigureBackgroundTheme.dark, "Dark (Slides)")
                    ],
                    selection: $config.theme,
                    compact: true,
                    fill: true,
                    helpText: "White paper background for journals, or dark obsidian background for talks & slides"
                )
            }

            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Tile Resolution")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Darkroom.secondary)
                    DarkroomSegmentedSwitch(
                        options: [(512, "512"), (768, "768"), (1024, "1024")],
                        selection: $config.tileEdgePx,
                        compact: true,
                        fill: true,
                        helpText: "Export pixels per panel edge (higher = sharper zoom & print)"
                    )
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("Print DPI")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Darkroom.secondary)
                    DarkroomSegmentedSwitch(
                        options: [(300, "300"), (600, "600")],
                        selection: $config.dpi,
                        compact: true,
                        fill: true,
                        helpText: "Embedded journal print DPI for PNG & Vector PDF physical sizing"
                    )
                }
                .frame(width: 84)
            }
        }
    }

    private var annotationsSection: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("Contrast & Annotations")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(Darkroom.tertiary)
                .padding(.bottom, 2)

            DarkroomSwitchToggle(
                "Locked B/W/γ (Identical Contrast)",
                isOn: $config.lockContrast,
                compact: true,
                accent: WorkbenchPalette.emerald,
                helpText: "Apply the exact same Black, White, Gamma & LUT recipe across every FOV for valid quantitative visual comparison",
                fill: true
            )

            DarkroomSwitchToggle(
                "Panel Letters (A, B, C)",
                isOn: $config.showPanelLetters,
                compact: true,
                helpText: "Display bold publication panel letters",
                fill: true
            )

            DarkroomSwitchToggle(
                "Condition Titles",
                isOn: $config.showTitles,
                compact: true,
                helpText: "Display editable condition titles above each panel (or left rail in Ch × FOV)",
                fill: true
            )

            DarkroomSwitchToggle(
                "Channel Legend",
                isOn: $config.showChannelLegend,
                compact: true,
                helpText: "Include color-coded unified channel legend strip at figure footer",
                fill: true
            )

            DarkroomSwitchToggle(
                "Scale Bar",
                isOn: $config.showScaleBar,
                compact: true,
                helpText: "Draw calibrated vector scale bar(s) using image physical µm/px metadata",
                fill: true
            )

            DarkroomSwitchToggle(
                "Scale Bar on Every Panel",
                isOn: $config.scaleBarOnAllPanels,
                compact: true,
                helpText: "Show calibrated scale bar on every panel instead of only the final panel",
                fill: true
            )
            .padding(.leading, 12)
            .disabled(!config.showScaleBar)
        }
    }

    private var footerCTAs: some View {
        VStack(alignment: .leading, spacing: 8) {
            if isExporting {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini).tint(WorkbenchPalette.emerald)
                        Text(verbatim: exportProgressMessage.isEmpty ? "Exporting publication figure…" : exportProgressMessage)
                            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(Darkroom.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 4)
                        Button("Cancel") {
                            cancelExport()
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
                        .help("Cancel in-progress figure export")
                    }
                    ProgressView(
                        value: Double(min(exportProgressCompleted, max(1, exportProgressTotal))),
                        total: Double(max(1, exportProgressTotal))
                    )
                    .progressViewStyle(.linear)
                    .tint(WorkbenchPalette.emerald)
                }
            }

            HStack(spacing: 8) {
                Button {
                    copyPNGToClipboard()
                } label: {
                    Label("Copy PNG", systemImage: "doc.on.doc")
                }
                .buttonStyle(DarkroomButtonStyle(compact: false, fill: true))
                .disabled(panels.isEmpty || isExporting)
                .help("Render at \(config.tileEdgePx) px/tile (\(config.dpi) DPI) and copy PNG to clipboard")

                Button {
                    exportPNG()
                } label: {
                    Label("Export PNG…", systemImage: "photo")
                }
                .buttonStyle(DarkroomButtonStyle(compact: false, prominent: true, fill: true))
                .disabled(panels.isEmpty || isExporting)
                .help("Save lossless \(config.dpi) DPI publication PNG")
            }

            Button {
                exportVectorPDF()
            } label: {
                Label("Export Vector PDF…", systemImage: "doc.richtext")
            }
            .buttonStyle(DarkroomButtonStyle(compact: false, prominent: false, fill: true))
            .disabled(panels.isEmpty || isExporting)
            .help("Export vector-crisp PDF with editable CoreText typography, vector scale bars, and lossless imagery at \(config.dpi) DPI")
        }
        .padding(12)
        .background(Darkroom.card.opacity(0.65))
    }

    // MARK: Panel Seeding & Mutation Helpers

    private var activeBundleSourceURLs: [URL] {
        guard let b = model.bundle else { return [] }
        let raw = b.sourceURLs.isEmpty ? b.channels.map(\.plane.url) : b.sourceURLs
        var seen = Set<String>()
        var result: [URL] = []
        for u in raw {
            let std = u.standardizedFileURL.resolvingSymlinksInPath().path
            if seen.insert(std).inserted {
                result.append(u)
            }
        }
        return result
    }

    private var activeBundleSourcePathSet: Set<String> {
        Set(activeBundleSourceURLs.map { $0.standardizedFileURL.resolvingSymlinksInPath().path })
    }

    private var currentOpenFOVURL: URL? {
        activeBundleSourceURLs.first
    }

    private var activeSliceZ: Int? {
        guard let dims = model.bundle?.stackDimensions, dims.sizeZ > 1 else { return nil }
        return model.displayZ
    }

    private var activeSliceT: Int? {
        guard let dims = model.bundle?.stackDimensions, dims.sizeT > 1 else { return nil }
        return model.displayT
    }

    private var activeZProjectionKind: ZProjectionKind? {
        guard let dims = model.bundle?.stackDimensions, dims.sizeZ > 1, dims.isMIP else { return nil }
        return model.zProjectionMode
    }

    private var activeZProjectionRange: ClosedRange<Int>? {
        guard let dims = model.bundle?.stackDimensions, dims.sizeZ > 1, dims.isMIP else { return nil }
        return model.zProjectionRange ?? dims.zProjectionRange
    }

    private func resolvedSourceURLs(for url: URL) -> [URL] {
        let std = url.standardizedFileURL.resolvingSymlinksInPath().path
        if activeBundleSourcePathSet.contains(std), !activeBundleSourceURLs.isEmpty {
            return activeBundleSourceURLs
        }
        let ext = url.pathExtension.lowercased()
        if ext == "tif" || ext == "tiff" || ext == "btf" || ext == "tf8" {
            let siblings = ChannelLoader.findSiblingChannelURLs(for: url)
            if !siblings.isEmpty {
                return siblings
            }
        }
        return [url]
    }

    private func makePanelItem(url: URL, sourceURLs: [URL], panelLetter: String) -> MultiFOVPanelItem {
        let primaryURL = sourceURLs.first ?? url
        let title = resolvedInitialTitle(for: url, fallbackURL: primaryURL)
        return MultiFOVPanelItem(
            url: primaryURL,
            title: title,
            panelLetter: panelLetter,
            sourceURLs: sourceURLs,
            sliceZ: activeSliceZ,
            sliceT: activeSliceT,
            zProjectionMode: activeZProjectionKind,
            zProjectionRange: activeZProjectionRange
        )
    }

    private func bootstrapPanels() {
        let initialURLs: [URL] = {
            if !seedURLs.isEmpty {
                return seedURLs
            }
            if !model.figureComposerSeedURLs.isEmpty {
                return model.figureComposerSeedURLs
            }
            return defaultSmartSeedURLs()
        }()

        var seen = Set<String>()
        var built: [MultiFOVPanelItem] = []
        for url in initialURLs {
            guard built.count < MultiFOVFigureEngine.maxPanels else { break }
            let std = url.standardizedFileURL.resolvingSymlinksInPath().path
            guard !seen.contains(std) else { continue }
            let resolved = resolvedSourceURLs(for: url)
            for u in resolved {
                seen.insert(u.standardizedFileURL.resolvingSymlinksInPath().path)
            }
            seen.insert(std)
            let letter = Self.panelLetters[built.count % Self.panelLetters.count]
            built.append(makePanelItem(url: url, sourceURLs: resolved, panelLetter: letter))
        }
        panels = built
        if config.tileEdgePx != 512 && config.tileEdgePx != 768 && config.tileEdgePx != 1024 {
            config.tileEdgePx = 768
        }
    }

    private func defaultSmartSeedURLs() -> [URL] {
        var result: [URL] = []
        var seen = Set<String>()

        func appendIfNew(_ url: URL) {
            let std = url.standardizedFileURL.resolvingSymlinksInPath().path
            guard !seen.contains(std) else { return }
            let resolved = resolvedSourceURLs(for: url)
            for u in resolved {
                seen.insert(u.standardizedFileURL.resolvingSymlinksInPath().path)
            }
            seen.insert(std)
            result.append(resolved.first ?? url)
        }

        if let cur = currentOpenFOVURL {
            appendIfNew(cur)
        }
        // Prefer picked FOVs from triage first
        let manifest = model.folderTriageManifest
        for url in model.folderTIFFs where result.count < 4 {
            if manifest.entry(for: url).flag == .picked {
                appendIfNew(url)
            }
        }
        // Fill remaining up to 4 from immediate neighbors in the folder
        if result.count < 4, !model.folderTIFFs.isEmpty {
            let startIdx = model.folderIndex ?? 0
            for offset in 1..<model.folderTIFFs.count where result.count < 4 {
                let candidate = model.folderTIFFs[(startIdx + offset) % model.folderTIFFs.count]
                appendIfNew(candidate)
            }
        }
        return result
    }

    private func resolvedInitialTitle(for url: URL, fallbackURL: URL? = nil) -> String {
        let candidates = fallbackURL.map { [url, $0] } ?? [url]
        for candidate in candidates {
            let saved = model.folderTriageManifest.entry(for: candidate).condition?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let saved, !saved.isEmpty {
                return saved
            }
        }
        let target = fallbackURL ?? url
        let inferred = FolderTriageStore.inferCondition(for: target, relativeTo: model.activeFolderURL)
        if inferred != "Default" && !inferred.isEmpty {
            return inferred
        }
        return target.deletingPathExtension().lastPathComponent
    }

    private func addPanel(url: URL) {
        guard panels.count < MultiFOVFigureEngine.maxPanels else { return }
        let std = url.standardizedFileURL.resolvingSymlinksInPath().path
        let existingPaths: Set<String> = {
            var set = Set<String>()
            for p in panels {
                set.insert(p.url.standardizedFileURL.resolvingSymlinksInPath().path)
                for u in p.sourceURLs {
                    set.insert(u.standardizedFileURL.resolvingSymlinksInPath().path)
                }
            }
            return set
        }()
        guard !existingPaths.contains(std) else { return }
        let resolved = resolvedSourceURLs(for: url)
        guard !resolved.contains(where: { existingPaths.contains($0.standardizedFileURL.resolvingSymlinksInPath().path) }) else {
            return
        }
        let letter = Self.panelLetters[panels.count % Self.panelLetters.count]
        panels.append(makePanelItem(url: url, sourceURLs: resolved, panelLetter: letter))
        reassignPanelLetters()
    }

    private func movePanel(from index: Int, delta: Int) {
        let target = index + delta
        guard panels.indices.contains(index), panels.indices.contains(target) else { return }
        panels.swapAt(index, target)
        reassignPanelLetters()
    }

    private func removePanel(at index: Int) {
        guard panels.indices.contains(index) else { return }
        panels.remove(at: index)
        reassignPanelLetters()
    }

    private func reassignPanelLetters() {
        for i in panels.indices {
            panels[i].panelLetter = Self.panelLetters[i % Self.panelLetters.count]
        }
    }

    private func browseAndAddFOVs() {
        let remaining = MultiFOVFigureEngine.maxPanels - panels.count
        guard remaining > 0 else { return }
        let panel = NSOpenPanel()
        panel.title = "Add FOVs to Figure Composer"
        panel.prompt = "Add Panels"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        let extraExts = ["ims", "btf", "tf8", "qptiff", "svs", "npy", "nrrd", "zarr", "czi", "nd2", "lif", "lsm", "oib", "oif", "vsi", "bmp", "jp2", "heif"]
        let extraTypes = extraExts.compactMap { UTType(filenameExtension: $0) }
        panel.allowedContentTypes = [UTType.tiff, UTType.png, UTType.jpeg, UTType.webP, UTType.heic, UTType.bmp] + extraTypes
        panel.directoryURL = model.activeFolderURL ?? model.bundle?.sourceDirectory
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            guard panels.count < MultiFOVFigureEngine.maxPanels else { break }
            addPanel(url: url)
        }
    }

    private func cancelExport() {
        exportToken &+= 1
        exportTask?.cancel()
        exportTask = nil
        isExporting = false
        exportProgressMessage = ""
        statusBanner = "Export cancelled"
    }

    private func closeComposer() {
        previewTask?.cancel()
        previewTask = nil
        exportToken &+= 1
        exportTask?.cancel()
        exportTask = nil
        isExporting = false
        model.showFigureComposer = false
        dismiss()
    }

    // MARK: Live Preview & Export Actions

    private func schedulePreview(debounceMs: Int) {
        previewTask?.cancel()
        previewError = nil
        guard !panels.isEmpty else {
            previewImage = nil
            isRenderingPreview = false
            return
        }

        previewToken &+= 1
        let token = previewToken
        let snapshotPanels = panels
        var previewCfg = config
        previewCfg.tileEdgePx = Self.previewTileEdgePx
        previewCfg.gapPx = max(8, Int((Double(config.gapPx) * 0.65).rounded()))
        let recipe = activeRecipe

        previewTask = Task {
            if debounceMs > 0 {
                try? await Task.sleep(for: .milliseconds(debounceMs))
            }
            guard !Task.isCancelled else { return }

            await MainActor.run {
                guard self.previewToken == token else { return }
                self.isRenderingPreview = true
                self.previewError = nil
                self.progressCompleted = 0
                self.progressTotal = max(1, snapshotPanels.count)
                self.progressMessage = "Loading panels…"
            }

            do {
                let img = try await MultiFOVFigureEngine.renderFigureCGImage(
                    items: snapshotPanels,
                    referenceRecipe: recipe,
                    config: previewCfg
                ) { done, total, msg in
                    Task { @MainActor in
                        guard self.previewToken == token else { return }
                        self.progressCompleted = done
                        self.progressTotal = max(1, total)
                        self.progressMessage = msg
                    }
                }
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard self.previewToken == token else { return }
                    self.previewImage = img
                    self.isRenderingPreview = false
                    self.previewError = nil
                }
            } catch is CancellationError {
                // Superseded by newer edit
            } catch {
                await MainActor.run {
                    guard self.previewToken == token else { return }
                    self.isRenderingPreview = false
                    self.previewError = error.localizedDescription
                }
            }
        }
    }

    private func copyPNGToClipboard() {
        guard !panels.isEmpty, !isExporting else { return }
        let snapshotPanels = panels
        let exportCfg = config
        let recipe = activeRecipe
        let targetDPI = Double(exportCfg.dpi)

        exportToken &+= 1
        let token = exportToken
        isExporting = true
        previewError = nil
        statusBanner = nil
        exportProgressCompleted = 0
        exportProgressTotal = max(1, snapshotPanels.count)
        exportProgressMessage = "Rendering PNG for clipboard…"

        exportTask?.cancel()
        exportTask = Task {
            do {
                let img = try await MultiFOVFigureEngine.renderFigureCGImage(
                    items: snapshotPanels,
                    referenceRecipe: recipe,
                    config: exportCfg
                ) { done, total, msg in
                    Task { @MainActor in
                        guard self.exportToken == token, self.isExporting else { return }
                        self.exportProgressCompleted = done
                        self.exportProgressTotal = max(1, total)
                        self.exportProgressMessage = msg
                    }
                }
                try Task.checkCancellation()
                guard let pngData = HeadlessExporter.encodePNGData(img, dpi: targetDPI) else {
                    throw FieldglassError.exportFailed("PNG encoding failed.")
                }
                try Task.checkCancellation()
                await MainActor.run {
                    guard self.exportToken == token else { return }
                    self.exportTask = nil
                    self.isExporting = false
                    self.exportProgressMessage = ""
                    let msg = "Copied \(img.width) × \(img.height) PNG (\(exportCfg.dpi) DPI)"
                    self.statusBanner = msg
                    ClipboardAndSaveHelper.copyData(pngData, type: .png, status: msg, model: self.model)
                }
            } catch is CancellationError {
                await MainActor.run {
                    guard self.exportToken == token else { return }
                    self.exportTask = nil
                    self.isExporting = false
                    self.exportProgressMessage = ""
                }
            } catch {
                await MainActor.run {
                    guard self.exportToken == token else { return }
                    self.exportTask = nil
                    self.isExporting = false
                    self.exportProgressMessage = ""
                    self.previewError = error.localizedDescription
                    self.model.flashStatus("Copy failed: \(error.localizedDescription)")
                }
            }
        }
    }

    private func exportPNG() {
        guard !panels.isEmpty, !isExporting else { return }
        let panel = NSSavePanel()
        panel.title = "Export Multi-FOV Publication Figure (PNG)"
        panel.allowedContentTypes = [.png]
        panel.canCreateDirectories = true
        panel.directoryURL = model.activeFolderURL ?? model.bundle?.sourceDirectory
        panel.nameFieldStringValue = "\(defaultFigureSlug()).png"
        guard panel.runModal() == .OK, let outURL = panel.url else { return }

        let snapshotPanels = panels
        let exportCfg = config
        let recipe = activeRecipe
        let targetDPI = Double(exportCfg.dpi)

        exportToken &+= 1
        let token = exportToken
        isExporting = true
        previewError = nil
        statusBanner = nil
        exportProgressCompleted = 0
        exportProgressTotal = max(1, snapshotPanels.count)
        exportProgressMessage = "Rendering \(exportCfg.dpi) DPI PNG…"

        exportTask?.cancel()
        exportTask = Task {
            do {
                let img = try await MultiFOVFigureEngine.renderFigureCGImage(
                    items: snapshotPanels,
                    referenceRecipe: recipe,
                    config: exportCfg
                ) { done, total, msg in
                    Task { @MainActor in
                        guard self.exportToken == token, self.isExporting else { return }
                        self.exportProgressCompleted = done
                        self.exportProgressTotal = max(1, total)
                        self.exportProgressMessage = msg
                    }
                }
                try Task.checkCancellation()
                guard let pngData = HeadlessExporter.encodePNGData(img, dpi: targetDPI) else {
                    throw FieldglassError.exportFailed("PNG encoding failed.")
                }
                try Task.checkCancellation()
                try await Task.detached(priority: .userInitiated) {
                    try pngData.write(to: outURL, options: .atomic)
                }.value
                await MainActor.run {
                    guard self.exportToken == token else { return }
                    self.exportTask = nil
                    self.isExporting = false
                    self.exportProgressMessage = ""
                    let msg = "Saved \(outURL.lastPathComponent) (\(img.width)×\(img.height) · \(exportCfg.dpi) DPI)"
                    self.statusBanner = msg
                    self.model.flashStatus(msg)
                }
            } catch is CancellationError {
                await MainActor.run {
                    guard self.exportToken == token else { return }
                    self.exportTask = nil
                    self.isExporting = false
                    self.exportProgressMessage = ""
                }
            } catch {
                await MainActor.run {
                    guard self.exportToken == token else { return }
                    self.exportTask = nil
                    self.isExporting = false
                    self.exportProgressMessage = ""
                    self.previewError = error.localizedDescription
                    self.model.flashStatus("PNG export failed: \(error.localizedDescription)")
                }
            }
        }
    }

    private func exportVectorPDF() {
        guard !panels.isEmpty, !isExporting else { return }
        let panel = NSSavePanel()
        panel.title = "Export Multi-FOV Publication Figure (Vector PDF)"
        panel.allowedContentTypes = [.pdf]
        panel.canCreateDirectories = true
        panel.directoryURL = model.activeFolderURL ?? model.bundle?.sourceDirectory
        panel.nameFieldStringValue = "\(defaultFigureSlug()).pdf"
        guard panel.runModal() == .OK, let outURL = panel.url else { return }

        let snapshotPanels = panels
        let exportCfg = config
        let recipe = activeRecipe

        exportToken &+= 1
        let token = exportToken
        isExporting = true
        previewError = nil
        statusBanner = nil
        exportProgressCompleted = 0
        exportProgressTotal = max(1, snapshotPanels.count)
        exportProgressMessage = "Generating vector PDF (\(exportCfg.dpi) DPI)…"

        exportTask?.cancel()
        exportTask = Task {
            do {
                let pdfData = try await MultiFOVFigureEngine.renderFigurePDFData(
                    items: snapshotPanels,
                    referenceRecipe: recipe,
                    config: exportCfg
                ) { done, total, msg in
                    Task { @MainActor in
                        guard self.exportToken == token, self.isExporting else { return }
                        self.exportProgressCompleted = done
                        self.exportProgressTotal = max(1, total)
                        self.exportProgressMessage = msg
                    }
                }
                try Task.checkCancellation()
                try await Task.detached(priority: .userInitiated) {
                    try pdfData.write(to: outURL, options: .atomic)
                }.value
                await MainActor.run {
                    guard self.exportToken == token else { return }
                    self.exportTask = nil
                    self.isExporting = false
                    self.exportProgressMessage = ""
                    let msg = "Saved Vector PDF → \(outURL.lastPathComponent) (\(exportCfg.dpi) DPI)"
                    self.statusBanner = msg
                    self.model.flashStatus(msg)
                }
            } catch is CancellationError {
                await MainActor.run {
                    guard self.exportToken == token else { return }
                    self.exportTask = nil
                    self.isExporting = false
                    self.exportProgressMessage = ""
                }
            } catch {
                await MainActor.run {
                    guard self.exportToken == token else { return }
                    self.exportTask = nil
                    self.isExporting = false
                    self.exportProgressMessage = ""
                    self.previewError = error.localizedDescription
                    self.model.flashStatus("PDF export failed: \(error.localizedDescription)")
                }
            }
        }
    }

    private func defaultFigureSlug() -> String {
        let base = model.activeFolderURL?.lastPathComponent
            ?? model.bundle?.title
            ?? "fieldglass"
        let cleanBase = FilenameSlugifier.slug(from: base, fallback: "fieldglass", maxLength: 44)
        return "\(cleanBase)_figure_\(panels.count)fov"
    }
}
