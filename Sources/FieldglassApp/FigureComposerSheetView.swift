import AppKit
import CoreGraphics
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import FieldglassCore

// MARK: - Lightweight Panel FOV Metadata & Sidecar ROI Probing

private struct PanelFOVMetadata: Equatable, Sendable {
    let width: Int
    let height: Int
    let physicalSizeXUm: Double?
    let physicalSizeYUm: Double?

    init(
        width: Int,
        height: Int,
        physicalSizeXUm: Double?,
        physicalSizeYUm: Double? = nil
    ) {
        self.width = width
        self.height = height
        self.physicalSizeXUm = physicalSizeXUm
        self.physicalSizeYUm = physicalSizeYUm
    }
}

private struct SelectedCellCropInfo: Equatable, Sendable {
    let cellID: UInt32
    let crop: ExportCropRect
}

private struct PanelCropMatchReference: Equatable, Sendable {
    let letter: String
    let crop: ExportCropRect
}

private enum PanelFOVProbe {
    static func probeImageMetadata(at url: URL) -> PanelFOVMetadata? {
        let ext = url.pathExtension.lowercased()
        if ext == "tif" || ext == "tiff" || ext == "btf" || ext == "tf8" || ext == "qptiff" || ext == "svs" {
            if let stack = try? TIFFReader.inspectStack(url: url), stack.width > 0, stack.height > 0 {
                return PanelFOVMetadata(
                    width: stack.width,
                    height: stack.height,
                    physicalSizeXUm: stack.physicalSizeXUm,
                    physicalSizeYUm: stack.physicalSizeYUm
                )
            }
        }
        if let src = CGImageSourceCreateWithURL(url as CFURL, nil),
           let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
           let w = props[kCGImagePropertyPixelWidth] as? Int,
           let h = props[kCGImagePropertyPixelHeight] as? Int,
           w > 0, h > 0 {
            return PanelFOVMetadata(width: w, height: h, physicalSizeXUm: nil)
        }
        return nil
    }

    static func loadSidecarAreaROIs(for url: URL) -> [ImageJROI] {
        let dir = url.deletingLastPathComponent()
        let stem = DIPSInspector.tiffStem(of: url)
        let candidates = [
            dir.appendingPathComponent("\(stem).fieldglass_rois.zip"),
            dir.appendingPathComponent("\(stem)_RoiSet.zip"),
            dir.appendingPathComponent("RoiSet.zip")
        ]
        let fm = FileManager.default
        for candidate in candidates where fm.fileExists(atPath: candidate.path) {
            if let loaded = try? ImageJROICodec.load(from: candidate) {
                let area = loaded.filter {
                    $0.type != .noRoi && $0.type != .point && $0.type != .line
                        && $0.bounds.width >= 4 && $0.bounds.height >= 4
                }
                if !area.isEmpty {
                    return area
                }
            }
        }
        return []
    }
}

// MARK: - Multi-FOV Publication Figure Composer Sheet

struct FigureComposerSheetView: View {
    let model: AppModel
    var seedURLs: [URL] = []
    var initialPrimaryCropRect: CGRect? = nil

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
    @ViewState private var panelMetadataByPath: [String: PanelFOVMetadata] = [:]
    @ViewState private var sidecarROIsByPath: [String: [ImageJROI]] = [:]
    @ViewState private var cachedSelectedCellInfo: SelectedCellCropInfo? = nil
    @ViewState private var metadataProbeTask: Task<Void, Never>? = nil

    private static let panelLetters = ["A", "B", "C", "D", "E", "F", "G", "H"]
    private static let previewTileEdgePx = 320

    private var activeRecipe: DisplayRecipe? {
        model.lockedRecipe ?? model.currentDisplayRecipe()
    }

    private var activeAreaROIs: [ImageJROI] {
        guard model.bundle != nil else { return [] }
        return model.managedROIs.filter {
            $0.type != .noRoi && $0.type != .point && $0.type != .line
                && $0.bounds.width >= 4 && $0.bounds.height >= 4
        }
    }

    private var activeSpotCropRect: ExportCropRect? {
        guard let bundle = model.bundle, let r = model.spotROIRect else { return nil }
        return Self.exportCropRect(from: r, maxWidth: bundle.width, maxHeight: bundle.height)
    }

    private var hasActiveROIOrCropSources: Bool {
        guard model.bundle != nil else { return false }
        return !activeAreaROIs.isEmpty || activeSpotCropRect != nil || cachedSelectedCellInfo != nil
    }

    private var hasCroppedPanels: Bool {
        panels.contains(where: { $0.cropRect != nil })
    }

    private var panelPathsKey: String {
        panels.map { $0.url.standardizedFileURL.resolvingSymlinksInPath().path }.joined(separator: "|")
    }

    private var headerPanelCountLabel: String {
        guard !panels.isEmpty else { return "0 FOVs" }
        let uniqueSources = Set(panels.map { canonicalSourceKey(for: $0) })
        let croppedCount = panels.filter { $0.cropRect != nil }.count
        if uniqueSources.count == 1 && croppedCount == panels.count {
            return "\(panels.count) ROI\(panels.count == 1 ? "" : "s")"
        }
        if uniqueSources.count < panels.count {
            return "\(panels.count) panel\(panels.count == 1 ? "" : "s")"
        }
        return "\(panels.count) FOV\(panels.count == 1 ? "" : "s")"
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
            let cropSig = panel.cropRect.map { "\($0.x),\($0.y),\($0.width),\($0.height)" } ?? "full"
            let cropLabelSig = panel.cropLabel ?? ""
            return "\(panel.id.uuidString)|\(urlsSig)|\(zSig)|\(cropSig)|\(cropLabelSig)|\(panel.panelLetter)|\(panel.title)"
        }.joined(separator: ";")
        let cSig = "\(config.layout.rawValue)|\(config.theme.rawValue)|\(config.lockContrast)|\(config.showPanelLetters)|\(config.showTitles)|\(config.showChannelLegend)|\(config.showScaleBar)|\(config.scaleBarOnAllPanels)|\(config.showCropCalloutBoxes)|\(config.gapPx)"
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
            refreshCachedSelectedCell()
            if !didBootstrap {
                didBootstrap = true
                bootstrapPanels()
            }
            loadMetadataAndSidecarROIsIfNeeded(for: panels)
            schedulePreview(debounceMs: 0)
        }
        .onDisappear {
            previewTask?.cancel()
            previewTask = nil
            metadataProbeTask?.cancel()
            metadataProbeTask = nil
            exportToken &+= 1
            exportTask?.cancel()
            exportTask = nil
            isExporting = false
            MultiFOVFigureEngine.clearDecodedFOVCache()
        }
        .onChange(of: panelPathsKey) { _, _ in
            guard didBootstrap else { return }
            loadMetadataAndSidecarROIsIfNeeded(for: panels)
        }
        .onChange(of: model.selectedCellID32) { _, _ in
            refreshCachedSelectedCell()
        }
        .onChange(of: model.selectedCellID) { _, _ in
            refreshCachedSelectedCell()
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
                Text(verbatim: "\(headerPanelCountLabel) · \(config.layout.rawValue) · \(config.lockContrast ? "Locked B/W/γ" : "Per-FOV Auto")")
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
                if panels.count >= 2 && hasCroppedPanels {
                    Button("Match Crop Size") {
                        matchAllPanelsToFirstCropSize()
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
                    .help("Center every panel's crop to match the first cropped panel's exact W × H for identical magnification")
                }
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

            if let bundle = model.bundle, hasActiveROIOrCropSources {
                let roiAddOptions = buildActiveROIAddOptions(for: bundle)
                let canReplaceWithOverviewAndROIs = (1...(MultiFOVFigureEngine.maxPanels - 1)).contains(activeAreaROIs.count)
                DarkroomPopUp(
                    options: roiAddOptions,
                    selection: "",
                    compact: true,
                    fill: true,
                    helpText: "Add cropped ROI panels, active crop box, or selected cell from the current image"
                ) { actionID in
                    guard !actionID.isEmpty else { return }
                    handleActiveROIAddAction(actionID, bundle: bundle)
                }
                .disabled(!canAddMore && !canReplaceWithOverviewAndROIs)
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
        let canonicalPath = panel.url.standardizedFileURL.resolvingSymlinksInPath().path
        let isActivePanel = isActiveImagePanel(panel)
        let meta = panelMetadata(for: panel)
        let matchRef = matchCropReference(excluding: panel.id)

        return VStack(alignment: .leading, spacing: 4) {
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

            HStack(spacing: 4) {
                PanelCropPopoverButton(
                    badgeText: cropBadgeText(for: panel, meta: meta),
                    isCropped: panel.cropRect != nil,
                    helpText: cropBadgeHelpText(for: panel, meta: meta),
                    activeAreaROIs: isActivePanel ? activeAreaROIs : [],
                    sidecarAreaROIs: isActivePanel ? [] : (sidecarROIsByPath[canonicalPath] ?? []),
                    activeSpotCrop: isActivePanel ? activeSpotCropRect : nil,
                    selectedCell: isActivePanel ? cachedSelectedCellInfo : nil,
                    matchReference: matchRef,
                    metadata: meta,
                    resolveMetadata: { resolvePanelMetadataSync(for: panel) },
                    onSelectFull: {
                        setPanelCrop(at: idx, cropRect: nil, cropLabel: nil)
                    },
                    onSelectCenterFraction: { fraction, label in
                        applyCenterSquareCrop(at: idx, fraction: fraction, label: label)
                    },
                    onSelectCrop: { crop, label in
                        setPanelCrop(at: idx, cropRect: crop, cropLabel: label)
                    },
                    onMatchReference: { ref in
                        applyMatchedSizeCrop(at: idx, width: ref.crop.width, height: ref.crop.height, refLetter: ref.letter)
                    }
                )

                PanelCustomCropPopoverButton(
                    panelLetter: panel.panelLetter,
                    currentCrop: panel.cropRect,
                    currentLabel: panel.cropLabel,
                    metadata: meta,
                    matchReference: matchRef,
                    resolveMetadata: { resolvePanelMetadataSync(for: panel) },
                    onApply: { crop, label in
                        setPanelCrop(at: idx, cropRect: crop, cropLabel: label)
                    }
                )

                if panel.cropRect != nil {
                    Button {
                        setPanelCrop(at: idx, cropRect: nil, cropLabel: nil)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Darkroom.tertiary)
                            .frame(width: 20, height: 22)
                            .background(
                                RoundedRectangle(cornerRadius: DarkroomMetrics.radiusBadge)
                                    .fill(Color.white.opacity(0.05))
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Clear crop and restore Full Image")
                }
            }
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

            DarkroomSwitchToggle(
                "Overview Crop Callout Boxes",
                isOn: $config.showCropCalloutBoxes,
                compact: true,
                helpText: "Draw labeled crop callout boxes on uncropped overview panels when cropped ROIs from the same FOV are included",
                fill: true
            )
            .disabled(!hasCroppedPanels)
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

    private func makePanelItem(
        url: URL,
        sourceURLs: [URL],
        panelLetter: String,
        titleOverride: String? = nil,
        cropRect: ExportCropRect? = nil,
        cropLabel: String? = nil
    ) -> MultiFOVPanelItem {
        let primaryURL = sourceURLs.first ?? url
        let title = titleOverride ?? resolvedInitialTitle(for: url, fallbackURL: primaryURL)
        return MultiFOVPanelItem(
            url: primaryURL,
            title: title,
            panelLetter: panelLetter,
            sourceURLs: sourceURLs,
            sliceZ: activeSliceZ,
            sliceT: activeSliceT,
            zProjectionMode: activeZProjectionKind,
            zProjectionRange: activeZProjectionRange,
            cropRect: cropRect,
            cropLabel: cropLabel
        )
    }

    private func bootstrapPanels() {
        let hasExplicitSeeds = !seedURLs.isEmpty || !model.figureComposerSeedURLs.isEmpty
        let initialPrimaryCrop: ExportCropRect? = {
            guard let rect = initialPrimaryCropRect, let bundle = model.bundle else { return nil }
            return Self.exportCropRect(from: rect, maxWidth: bundle.width, maxHeight: bundle.height)
        }()
        let otherFolderFOVs = model.folderTIFFs.filter {
            !activeBundleSourcePathSet.contains($0.standardizedFileURL.resolvingSymlinksInPath().path)
        }
        if !hasExplicitSeeds,
           initialPrimaryCrop == nil,
           (model.folderTIFFs.count <= 1 || otherFolderFOVs.isEmpty),
           let bundle = model.bundle,
           let primaryURL = currentOpenFOVURL {
            let sources = activeBundleSourceURLs.isEmpty ? [primaryURL] : activeBundleSourceURLs
            let areaROIs = activeAreaROIs
            if !areaROIs.isEmpty {
                var built: [MultiFOVPanelItem] = [
                    makePanelItem(
                        url: primaryURL,
                        sourceURLs: sources,
                        panelLetter: Self.panelLetters[0],
                        titleOverride: "Overview",
                        cropRect: nil,
                        cropLabel: nil
                    )
                ]
                for roi in areaROIs {
                    guard built.count < MultiFOVFigureEngine.maxPanels else { break }
                    guard let crop = Self.exportCropRect(from: roi.bounds, maxWidth: bundle.width, maxHeight: bundle.height) else {
                        continue
                    }
                    let letter = Self.panelLetters[built.count % Self.panelLetters.count]
                    let cleanName = roi.name.trimmingCharacters(in: .whitespacesAndNewlines)
                    let label = cleanName.isEmpty ? "ROI \(built.count)" : cleanName
                    built.append(makePanelItem(
                        url: primaryURL,
                        sourceURLs: sources,
                        panelLetter: letter,
                        titleOverride: label,
                        cropRect: crop,
                        cropLabel: label
                    ))
                }
                if built.count >= 2 {
                    panels = built
                    config.showCropCalloutBoxes = true
                    if config.tileEdgePx != 512 && config.tileEdgePx != 768 && config.tileEdgePx != 1024 {
                        config.tileEdgePx = 768
                    }
                    return
                }
            } else if let spotCrop = activeSpotCropRect {
                panels = [
                    makePanelItem(
                        url: primaryURL,
                        sourceURLs: sources,
                        panelLetter: Self.panelLetters[0],
                        titleOverride: "Overview",
                        cropRect: nil,
                        cropLabel: nil
                    ),
                    makePanelItem(
                        url: primaryURL,
                        sourceURLs: sources,
                        panelLetter: Self.panelLetters[1],
                        titleOverride: "Crop",
                        cropRect: spotCrop,
                        cropLabel: "Crop Box"
                    )
                ]
                config.showCropCalloutBoxes = true
                if config.tileEdgePx != 512 && config.tileEdgePx != 768 && config.tileEdgePx != 1024 {
                    config.tileEdgePx = 768
                }
                return
            }
        }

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
            let applyInitialCrop = built.isEmpty && initialPrimaryCrop != nil
            built.append(makePanelItem(
                url: url,
                sourceURLs: resolved,
                panelLetter: letter,
                cropRect: applyInitialCrop ? initialPrimaryCrop : nil,
                cropLabel: applyInitialCrop ? "Export Crop" : nil
            ))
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

    private func addCroppedPanel(
        url: URL,
        sourceURLs: [URL],
        title: String,
        cropRect: ExportCropRect?,
        cropLabel: String?
    ) {
        guard panels.count < MultiFOVFigureEngine.maxPanels else { return }
        let resolved = sourceURLs.isEmpty ? resolvedSourceURLs(for: url) : sourceURLs
        let letter = Self.panelLetters[panels.count % Self.panelLetters.count]
        panels.append(makePanelItem(
            url: url,
            sourceURLs: resolved,
            panelLetter: letter,
            titleOverride: title,
            cropRect: cropRect,
            cropLabel: cropLabel
        ))
        reassignPanelLetters()
    }

    // MARK: Crop, ROI & Metadata Helpers

    private static func exportCropRect(from rect: CGRect, maxWidth: Int, maxHeight: Int) -> ExportCropRect? {
        let std = rect.standardized
        guard std.width >= 4, std.height >= 4, maxWidth > 0, maxHeight > 0 else { return nil }
        let crop = ExportCropRect(
            x: Int(std.minX.rounded(.down)),
            y: Int(std.minY.rounded(.down)),
            width: max(1, Int(std.width.rounded(.up))),
            height: max(1, Int(std.height.rounded(.up)))
        ).clamped(toWidth: maxWidth, height: maxHeight)
        guard !crop.coversFullImage(width: maxWidth, height: maxHeight) else { return nil }
        return crop
    }

    private func canonicalSourceKey(for panel: MultiFOVPanelItem) -> String {
        let effectiveURLs = panel.sourceURLs.isEmpty ? [panel.url] : panel.sourceURLs
        return effectiveURLs
            .map { $0.standardizedFileURL.resolvingSymlinksInPath().path }
            .joined(separator: "|")
    }

    private func isActiveImagePanel(_ panel: MultiFOVPanelItem) -> Bool {
        let activePaths = activeBundleSourcePathSet
        guard !activePaths.isEmpty else { return false }
        let std = panel.url.standardizedFileURL.resolvingSymlinksInPath().path
        if activePaths.contains(std) { return true }
        return panel.sourceURLs.contains {
            activePaths.contains($0.standardizedFileURL.resolvingSymlinksInPath().path)
        }
    }

    private func panelMetadata(for panel: MultiFOVPanelItem) -> PanelFOVMetadata? {
        if isActiveImagePanel(panel), let bundle = model.bundle {
            return PanelFOVMetadata(
                width: bundle.width,
                height: bundle.height,
                physicalSizeXUm: bundle.physicalSizeXUm,
                physicalSizeYUm: bundle.effectivePhysicalSizeYUm
            )
        }
        let path = panel.url.standardizedFileURL.resolvingSymlinksInPath().path
        return panelMetadataByPath[path]
    }

    private func resolvePanelMetadataSync(for panel: MultiFOVPanelItem) -> PanelFOVMetadata? {
        if let cached = panelMetadata(for: panel) {
            return cached
        }
        let path = panel.url.standardizedFileURL.resolvingSymlinksInPath().path
        if let probed = PanelFOVProbe.probeImageMetadata(at: panel.url) {
            panelMetadataByPath[path] = probed
            return probed
        }
        return nil
    }

    private func refreshCachedSelectedCell() {
        guard let bundle = model.bundle,
              let cid32 = model.selectedCellID32 ?? model.selectedCellID.map(UInt32.init),
              cid32 > 0 else {
            cachedSelectedCellInfo = nil
            return
        }
        let cellRect: CGRect? = {
            if let mask32 = model.activeMask32Plane(for: bundle) {
                return mask32.boundingRect(of: cid32, padPx: 24)
            }
            if cid32 <= UInt32(UInt16.max) {
                let maskPlane = model.activeMaskLayer?.effectivePlane()
                    ?? (bundle.isLabelMask ? bundle.channels.first?.plane : bundle.maskPlane)
                if let mask = maskPlane {
                    return ZOrthoExtractor.cellBoundingRect(in: mask, cellID: UInt16(cid32), padPx: 24)
                }
            }
            return nil
        }()
        guard let cellRect,
              let crop = Self.exportCropRect(from: cellRect, maxWidth: bundle.width, maxHeight: bundle.height) else {
            cachedSelectedCellInfo = nil
            return
        }
        cachedSelectedCellInfo = SelectedCellCropInfo(cellID: cid32, crop: crop)
    }

    private func loadMetadataAndSidecarROIsIfNeeded(for currentPanels: [MultiFOVPanelItem]) {
        let activePaths = activeBundleSourcePathSet
        let activeDims: PanelFOVMetadata? = model.bundle.map {
            PanelFOVMetadata(
                width: $0.width,
                height: $0.height,
                physicalSizeXUm: $0.physicalSizeXUm,
                physicalSizeYUm: $0.effectivePhysicalSizeYUm
            )
        }

        var toProbe: [(path: String, url: URL)] = []
        var seen = Set<String>()
        for panel in currentPanels {
            let path = panel.url.standardizedFileURL.resolvingSymlinksInPath().path
            guard seen.insert(path).inserted else { continue }
            if activePaths.contains(path), let activeDims {
                panelMetadataByPath[path] = activeDims
                continue
            }
            if panelMetadataByPath[path] == nil || sidecarROIsByPath[path] == nil {
                toProbe.append((path, panel.url))
            }
        }
        guard !toProbe.isEmpty else { return }

        metadataProbeTask?.cancel()
        let probeList = toProbe
        metadataProbeTask = Task {
            let probedResults = await Task.detached(priority: .utility) { () -> [(String, PanelFOVMetadata?, [ImageJROI])] in
                var out: [(String, PanelFOVMetadata?, [ImageJROI])] = []
                out.reserveCapacity(probeList.count)
                for entry in probeList {
                    if Task.isCancelled { break }
                    let meta = PanelFOVProbe.probeImageMetadata(at: entry.url)
                    let rois = PanelFOVProbe.loadSidecarAreaROIs(for: entry.url)
                    out.append((entry.path, meta, rois))
                }
                return out
            }.value
            guard !Task.isCancelled else { return }
            await MainActor.run {
                for (path, meta, rois) in probedResults {
                    if let meta {
                        self.panelMetadataByPath[path] = meta
                    }
                    self.sidecarROIsByPath[path] = rois
                }
            }
        }
    }

    private func buildActiveROIAddOptions(for bundle: ChannelBundle) -> [(value: String, title: String)] {
        var opts: [(value: String, title: String)] = [("", "+ Add ROI / Crop")]
        let areaROIs = activeAreaROIs
        if (1...(MultiFOVFigureEngine.maxPanels - 1)).contains(areaROIs.count) {
            opts.append(("overview_all_rois", "Overview + All ROIs (\(areaROIs.count))"))
        }
        if !areaROIs.isEmpty {
            opts.append(("add_all_rois", "Add All Managed ROIs (\(areaROIs.count))"))
        }
        if let spotCrop = activeSpotCropRect {
            opts.append(("add_spot_crop", "Add Active Crop Box (\(spotCrop.width)×\(spotCrop.height) px)"))
        }
        if let cell = cachedSelectedCellInfo {
            opts.append(("add_selected_cell", "Add Selected Cell #\(cell.cellID) (\(cell.crop.width)×\(cell.crop.height) px)"))
        }
        for (idx, roi) in areaROIs.enumerated() {
            let r = roi.bounds.standardized
            let w = min(bundle.width, max(1, Int(r.width.rounded(.up))))
            let h = min(bundle.height, max(1, Int(r.height.rounded(.up))))
            let name = roi.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let displayName = name.isEmpty ? "ROI \(idx + 1)" : name
            opts.append(("roi:\(idx)", "ROI: \(displayName) (\(w)×\(h) px)"))
        }
        return opts
    }

    private func handleActiveROIAddAction(_ actionID: String, bundle: ChannelBundle) {
        guard let primaryURL = currentOpenFOVURL else { return }
        let sources = activeBundleSourceURLs.isEmpty ? [primaryURL] : activeBundleSourceURLs
        let areaROIs = activeAreaROIs

        if actionID == "overview_all_rois" {
            var built: [MultiFOVPanelItem] = [
                makePanelItem(
                    url: primaryURL,
                    sourceURLs: sources,
                    panelLetter: Self.panelLetters[0],
                    titleOverride: "Overview",
                    cropRect: nil,
                    cropLabel: nil
                )
            ]
            for (idx, roi) in areaROIs.enumerated() {
                guard built.count < MultiFOVFigureEngine.maxPanels else { break }
                guard let crop = Self.exportCropRect(from: roi.bounds, maxWidth: bundle.width, maxHeight: bundle.height) else {
                    continue
                }
                let clean = roi.name.trimmingCharacters(in: .whitespacesAndNewlines)
                let label = clean.isEmpty ? "ROI \(idx + 1)" : clean
                let letter = Self.panelLetters[built.count % Self.panelLetters.count]
                built.append(makePanelItem(
                    url: primaryURL,
                    sourceURLs: sources,
                    panelLetter: letter,
                    titleOverride: label,
                    cropRect: crop,
                    cropLabel: label
                ))
            }
            panels = built
            reassignPanelLetters()
            config.showCropCalloutBoxes = true
            return
        }

        if actionID == "add_all_rois" {
            for (idx, roi) in areaROIs.enumerated() {
                guard panels.count < MultiFOVFigureEngine.maxPanels else { break }
                guard let crop = Self.exportCropRect(from: roi.bounds, maxWidth: bundle.width, maxHeight: bundle.height) else {
                    continue
                }
                let clean = roi.name.trimmingCharacters(in: .whitespacesAndNewlines)
                let label = clean.isEmpty ? "ROI \(idx + 1)" : clean
                addCroppedPanel(
                    url: primaryURL,
                    sourceURLs: sources,
                    title: label,
                    cropRect: crop,
                    cropLabel: label
                )
            }
            return
        }

        if actionID == "add_spot_crop", let spotCrop = activeSpotCropRect {
            addCroppedPanel(
                url: primaryURL,
                sourceURLs: sources,
                title: "Crop",
                cropRect: spotCrop,
                cropLabel: "Crop Box"
            )
            return
        }

        if actionID == "add_selected_cell", let cell = cachedSelectedCellInfo {
            let label = "Cell #\(cell.cellID)"
            addCroppedPanel(
                url: primaryURL,
                sourceURLs: sources,
                title: label,
                cropRect: cell.crop,
                cropLabel: label
            )
            return
        }

        if actionID.hasPrefix("roi:"),
           let roiIdx = Int(actionID.dropFirst(4)),
           areaROIs.indices.contains(roiIdx) {
            let roi = areaROIs[roiIdx]
            let r = roi.bounds.standardized
            let crop = ExportCropRect(
                x: Int(r.minX.rounded(.down)),
                y: Int(r.minY.rounded(.down)),
                width: max(1, Int(r.width.rounded(.up))),
                height: max(1, Int(r.height.rounded(.up)))
            ).clamped(toWidth: bundle.width, height: bundle.height)
            let clean = roi.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let label = clean.isEmpty ? "ROI \(roiIdx + 1)" : clean
            addCroppedPanel(
                url: primaryURL,
                sourceURLs: sources,
                title: label,
                cropRect: crop.coversFullImage(width: bundle.width, height: bundle.height) ? nil : crop,
                cropLabel: crop.coversFullImage(width: bundle.width, height: bundle.height) ? nil : label
            )
        }
    }

    private func cropBadgeText(for panel: MultiFOVPanelItem, meta: PanelFOVMetadata?) -> String {
        guard let crop = panel.cropRect else { return "Full Image" }
        var parts: [String] = []
        if let lbl = panel.cropLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !lbl.isEmpty {
            parts.append(lbl)
        }
        parts.append("\(crop.width)×\(crop.height) px")
        if let um = meta?.physicalSizeXUm, um.isFinite, um > 0 {
            let widthUm = Double(crop.width) * um
            let formattedUm = widthUm >= 1000.0
                ? String(format: "%.0f µm", widthUm)
                : String(format: "%.1f µm", widthUm)
            parts.append(formattedUm)
        }
        return parts.joined(separator: " · ")
    }

    private func cropBadgeHelpText(for panel: MultiFOVPanelItem, meta: PanelFOVMetadata?) -> String {
        guard let crop = panel.cropRect else {
            return "Full image — click to crop to an ROI, center square, or matched size"
        }
        let summary = cropBadgeText(for: panel, meta: meta)
        return "\(summary) (origin \(crop.x), \(crop.y)) — click to change crop or ROI"
    }

    private func matchCropReference(excluding panelID: UUID) -> PanelCropMatchReference? {
        if let first = panels.first, first.id != panelID, let crop = first.cropRect {
            return PanelCropMatchReference(letter: first.panelLetter, crop: crop)
        }
        if let other = panels.first(where: { $0.id != panelID && $0.cropRect != nil }),
           let crop = other.cropRect {
            return PanelCropMatchReference(letter: other.panelLetter, crop: crop)
        }
        return nil
    }

    private func setPanelCrop(at index: Int, cropRect: ExportCropRect?, cropLabel: String?) {
        guard panels.indices.contains(index) else { return }
        if let cropRect, let meta = resolvePanelMetadataSync(for: panels[index]) {
            let clamped = cropRect.clamped(toWidth: meta.width, height: meta.height)
            if clamped.coversFullImage(width: meta.width, height: meta.height) {
                panels[index].cropRect = nil
                panels[index].cropLabel = nil
            } else {
                panels[index].cropRect = clamped
                panels[index].cropLabel = cropLabel
            }
        } else {
            panels[index].cropRect = cropRect
            panels[index].cropLabel = cropRect == nil ? nil : cropLabel
        }
    }

    private func applyCenterSquareCrop(at index: Int, fraction: Double, label: String) {
        guard panels.indices.contains(index),
              let meta = resolvePanelMetadataSync(for: panels[index]) else { return }
        let side = max(4, min(meta.width, meta.height, Int((Double(min(meta.width, meta.height)) * fraction).rounded())))
        let crop = ExportCropRect(
            x: max(0, (meta.width - side) / 2),
            y: max(0, (meta.height - side) / 2),
            width: side,
            height: side
        )
        setPanelCrop(at: index, cropRect: crop, cropLabel: label)
    }

    private func applyMatchedSizeCrop(at index: Int, width targetW: Int, height targetH: Int, refLetter: String) {
        guard panels.indices.contains(index),
              let meta = resolvePanelMetadataSync(for: panels[index]) else { return }
        let clampedW = max(1, min(meta.width, targetW))
        let clampedH = max(1, min(meta.height, targetH))
        let centerX: Int
        let centerY: Int
        if let existing = panels[index].cropRect {
            centerX = existing.x + existing.width / 2
            centerY = existing.y + existing.height / 2
        } else {
            centerX = meta.width / 2
            centerY = meta.height / 2
        }
        let originX = max(0, min(meta.width - clampedW, centerX - clampedW / 2))
        let originY = max(0, min(meta.height - clampedH, centerY - clampedH / 2))
        let crop = ExportCropRect(x: originX, y: originY, width: clampedW, height: clampedH)
        let label = panels[index].cropLabel ?? "Match \(refLetter)"
        setPanelCrop(at: index, cropRect: crop, cropLabel: label)
    }

    private func matchAllPanelsToFirstCropSize() {
        guard let refPanel = panels.first(where: { $0.cropRect != nil }),
              let refCrop = refPanel.cropRect else { return }
        for i in panels.indices {
            if panels[i].id == refPanel.id { continue }
            applyMatchedSizeCrop(
                at: i,
                width: refCrop.width,
                height: refCrop.height,
                refLetter: refPanel.panelLetter
            )
        }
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
        metadataProbeTask?.cancel()
        metadataProbeTask = nil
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
        let uniqueSources = Set(panels.map { canonicalSourceKey(for: $0) })
        let croppedPanels = panels.filter { $0.cropRect != nil }
        if uniqueSources.count == 1, !croppedPanels.isEmpty {
            let imageBase = model.bundle?.title
                ?? panels.first?.url.deletingPathExtension().lastPathComponent
                ?? "fieldglass"
            let cleanBase = FilenameSlugifier.slug(from: imageBase, fallback: "fieldglass", maxLength: 44)
            let hasNamedROI = croppedPanels.contains { panel in
                guard let lbl = panel.cropLabel?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !lbl.isEmpty else { return false }
                let lower = lbl.lowercased()
                return lower != "crop" && lower != "crop box" && lower != "custom"
                    && !lower.hasPrefix("center ") && !lower.hasPrefix("match ")
            }
            let suffix = hasNamedROI ? "roi" : "crop"
            return "\(cleanBase)_figure_\(panels.count)\(suffix)"
        }
        let base = model.activeFolderURL?.lastPathComponent
            ?? model.bundle?.title
            ?? "fieldglass"
        let cleanBase = FilenameSlugifier.slug(from: base, fallback: "fieldglass", maxLength: 44)
        return "\(cleanBase)_figure_\(panels.count)fov"
    }
}

// MARK: - Per-Panel Crop & ROI Popover Menu

private struct PanelCropPopoverButton: View {
    let badgeText: String
    let isCropped: Bool
    let helpText: String
    let activeAreaROIs: [ImageJROI]
    let sidecarAreaROIs: [ImageJROI]
    let activeSpotCrop: ExportCropRect?
    let selectedCell: SelectedCellCropInfo?
    let matchReference: PanelCropMatchReference?
    let metadata: PanelFOVMetadata?
    let resolveMetadata: () -> PanelFOVMetadata?
    let onSelectFull: () -> Void
    let onSelectCenterFraction: (Double, String) -> Void
    let onSelectCrop: (ExportCropRect, String) -> Void
    let onMatchReference: (PanelCropMatchReference) -> Void

    @ViewState private var isOpen = false
    @ViewState private var isHovered = false

    var body: some View {
        let bgFill: Color = {
            if isCropped {
                return WorkbenchPalette.emerald.opacity(isOpen ? 0.22 : (isHovered ? 0.18 : 0.13))
            }
            return Color.white.opacity(isOpen ? 0.13 : (isHovered ? 0.09 : 0.05))
        }()

        Button {
            isOpen.toggle()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "crop")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(isCropped ? WorkbenchPalette.emerald : Darkroom.tertiary)
                Text(verbatim: badgeText)
                    .font(.system(size: 10, weight: isCropped ? .medium : .regular, design: .monospaced))
                    .foregroundStyle(isCropped ? Darkroom.text : Darkroom.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 2)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Darkroom.tertiary)
            }
            .padding(.horizontal, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: 22)
            .background(
                RoundedRectangle(cornerRadius: DarkroomMetrics.radiusBadge)
                    .fill(bgFill)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(Text(verbatim: helpText))
        .popover(isPresented: $isOpen, arrowEdge: .bottom) {
            popoverBody
        }
    }

    @ViewBuilder
    private var popoverBody: some View {
        let roiSource = activeAreaROIs.isEmpty ? sidecarAreaROIs : activeAreaROIs
        let totalRows = 3
            + (activeSpotCrop != nil ? 1 : 0)
            + (selectedCell != nil ? 1 : 0)
            + (matchReference != nil ? 1 : 0)
            + roiSource.count

        let list = VStack(alignment: .leading, spacing: 2) {
            PanelCropMenuRow(title: "Full Image", isSelected: !isCropped) {
                isOpen = false
                onSelectFull()
            }
            PanelCropMenuRow(title: "Center Square (50%)", isSelected: false) {
                isOpen = false
                onSelectCenterFraction(0.50, "Center 50%")
            }
            PanelCropMenuRow(title: "Center Square (25%)", isSelected: false) {
                isOpen = false
                onSelectCenterFraction(0.25, "Center 25%")
            }

            if let ref = matchReference {
                PanelCropMenuRow(
                    title: "Match Panel \(ref.letter) Size (\(ref.crop.width)×\(ref.crop.height))",
                    isSelected: false
                ) {
                    isOpen = false
                    onMatchReference(ref)
                }
            }

            if activeSpotCrop != nil || selectedCell != nil || !roiSource.isEmpty {
                Rectangle()
                    .fill(Darkroom.hairlineStrong)
                    .frame(height: 1)
                    .padding(.vertical, 3)
            }

            if let spot = activeSpotCrop {
                PanelCropMenuRow(
                    title: "Active Crop Box (\(spot.width)×\(spot.height) px)",
                    isSelected: false
                ) {
                    isOpen = false
                    onSelectCrop(spot, "Crop Box")
                }
            }

            if let cell = selectedCell {
                PanelCropMenuRow(
                    title: "Selected Cell #\(cell.cellID) (\(cell.crop.width)×\(cell.crop.height) px)",
                    isSelected: false
                ) {
                    isOpen = false
                    onSelectCrop(cell.crop, "Cell #\(cell.cellID)")
                }
            }

            if !roiSource.isEmpty {
                Text(activeAreaROIs.isEmpty ? "Saved Sidecar ROIs" : "Managed ROIs")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Darkroom.tertiary)
                    .padding(.horizontal, 8)
                    .padding(.top, 2)

                ForEach(Array(roiSource.enumerated()), id: \.element.id) { rIdx, roi in
                    let r = roi.bounds.standardized
                    let w = max(1, Int(r.width.rounded(.up)))
                    let h = max(1, Int(r.height.rounded(.up)))
                    let cleanName = roi.name.trimmingCharacters(in: .whitespacesAndNewlines)
                    let displayName = cleanName.isEmpty ? "ROI \(rIdx + 1)" : cleanName
                    PanelCropMenuRow(
                        title: "\(displayName) (\(w)×\(h) px)",
                        isSelected: false
                    ) {
                        isOpen = false
                        let rawCrop = ExportCropRect(
                            x: max(0, Int(r.minX.rounded(.down))),
                            y: max(0, Int(r.minY.rounded(.down))),
                            width: w,
                            height: h
                        )
                        if let dims = metadata ?? resolveMetadata() {
                            onSelectCrop(rawCrop.clamped(toWidth: dims.width, height: dims.height), displayName)
                        } else {
                            onSelectCrop(rawCrop, displayName)
                        }
                    }
                }
            }
        }
        .padding(6)

        Group {
            if totalRows > 11 {
                ScrollView {
                    list
                }
                .frame(maxHeight: 300)
            } else {
                list
            }
        }
        .frame(minWidth: 210, maxWidth: 290)
        .background(Darkroom.card)
        .preferredColorScheme(.dark)
    }
}

private struct PanelCropMenuRow: View {
    let title: String
    let isSelected: Bool
    let action: () -> Void

    @ViewState private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: "checkmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(isSelected ? WorkbenchPalette.emerald : .clear)
                    .frame(width: 12)
                Text(verbatim: title)
                    .font(.system(size: 11, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? Color.white.opacity(0.96) : Darkroom.text)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 5)
                    .fill(
                        isSelected
                            ? Darkroom.raised
                            : (isHovered ? Color.white.opacity(0.08) : Color.clear)
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

// MARK: - Per-Panel Custom Crop Coordinates Popover

private struct PanelCustomCropPopoverButton: View {
    let panelLetter: String
    let currentCrop: ExportCropRect?
    let currentLabel: String?
    let metadata: PanelFOVMetadata?
    let matchReference: PanelCropMatchReference?
    let resolveMetadata: () -> PanelFOVMetadata?
    let onApply: (ExportCropRect?, String?) -> Void

    @ViewState private var isOpen = false
    @ViewState private var isHovered = false
    @ViewState private var resolvedMeta: PanelFOVMetadata? = nil
    @ViewState private var xText: String = "0"
    @ViewState private var yText: String = "0"
    @ViewState private var wText: String = "256"
    @ViewState private var hText: String = "256"
    @ViewState private var draftLabel: String? = nil

    private var effectiveMeta: PanelFOVMetadata? {
        resolvedMeta ?? metadata
    }

    private var liveSummaryText: String {
        let w = max(1, Int(wText.trimmingCharacters(in: .whitespaces)) ?? 0)
        let h = max(1, Int(hText.trimmingCharacters(in: .whitespaces)) ?? 0)
        if let umX = effectiveMeta?.physicalSizeXUm, umX.isFinite, umX > 0 {
            let effectiveY = effectiveMeta?.physicalSizeYUm.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil } ?? umX
            let wUm = Double(w) * umX
            let hUm = Double(h) * effectiveY
            return String(format: "%d × %d px · %.1f × %.1f µm", w, h, wUm, hUm)
        }
        return "\(w) × \(h) px"
    }

    var body: some View {
        Button {
            loadDraftValues()
            isOpen.toggle()
        } label: {
            Text("Custom…")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(isOpen ? Darkroom.text : Darkroom.secondary)
                .padding(.horizontal, 6)
                .frame(height: 22)
                .background(
                    RoundedRectangle(cornerRadius: DarkroomMetrics.radiusBadge)
                        .fill(Color.white.opacity(isOpen ? 0.14 : (isHovered ? 0.10 : 0.05)))
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .onHover { isHovered = $0 }
        .help("Edit exact X, Y, W, H pixel crop coordinates")
        .popover(isPresented: $isOpen, arrowEdge: .bottom) {
            popoverContent
        }
    }

    private var popoverContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text(verbatim: "Crop Panel \(panelLetter)")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Darkroom.text)
                Spacer(minLength: 6)
                if let meta = effectiveMeta {
                    Text(verbatim: "FOV \(meta.width)×\(meta.height)")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(Darkroom.tertiary)
                }
            }

            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
                GridRow {
                    coordField(label: "X", text: $xText)
                    coordField(label: "Y", text: $yText)
                }
                GridRow {
                    coordField(label: "W", text: $wText)
                    coordField(label: "H", text: $hText)
                }
            }

            Text(verbatim: liveSummaryText)
                .font(.system(size: 10.5, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(Darkroom.secondary)

            VStack(spacing: 5) {
                HStack(spacing: 5) {
                    Button("Center 50%") {
                        applyQuickCenter(fraction: 0.50)
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, fill: true))

                    Button("Center 256") {
                        applyQuickCenterPixels(256)
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, fill: true))
                }

                HStack(spacing: 5) {
                    Button("Pad +15%") {
                        applyPadPercent(0.15)
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, fill: true))

                    Button(matchReference.map { "Match Panel \($0.letter)" } ?? "Match Panel A") {
                        if let ref = matchReference {
                            applyMatchReference(ref)
                        }
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, fill: true))
                    .disabled(matchReference == nil)
                }
            }

            HStack(spacing: 6) {
                Button("Full Image") {
                    isOpen = false
                    onApply(nil, nil)
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))

                Spacer(minLength: 4)

                Button("Cancel") {
                    isOpen = false
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))

                Button("Apply") {
                    commitAndClose()
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
            }
        }
        .padding(12)
        .frame(width: 248)
        .background(Darkroom.card)
        .preferredColorScheme(.dark)
    }

    private func coordField(label: String, text: Binding<String>) -> some View {
        HStack(spacing: 5) {
            Text(verbatim: label)
                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(Darkroom.tertiary)
                .frame(width: 14, alignment: .trailing)
            TextField("0", text: text)
                .darkroomField(height: 24)
                .font(.system(size: 11, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(Darkroom.text)
                .onSubmit {
                    commitAndClose()
                }
        }
    }

    private func loadDraftValues() {
        let meta = metadata ?? resolveMetadata()
        resolvedMeta = meta
        if let crop = currentCrop {
            xText = "\(crop.x)"
            yText = "\(crop.y)"
            wText = "\(crop.width)"
            hText = "\(crop.height)"
            draftLabel = currentLabel
        } else if let meta {
            xText = "0"
            yText = "0"
            wText = "\(meta.width)"
            hText = "\(meta.height)"
            draftLabel = "Custom"
        } else {
            xText = "0"
            yText = "0"
            wText = "256"
            hText = "256"
            draftLabel = "Custom"
        }
    }

    private func currentDraftNumbers() -> (x: Int, y: Int, w: Int, h: Int) {
        let x = max(0, Int(xText.trimmingCharacters(in: .whitespaces)) ?? 0)
        let y = max(0, Int(yText.trimmingCharacters(in: .whitespaces)) ?? 0)
        let w = max(1, Int(wText.trimmingCharacters(in: .whitespaces)) ?? 1)
        let h = max(1, Int(hText.trimmingCharacters(in: .whitespaces)) ?? 1)
        return (x, y, w, h)
    }

    private func setDraft(x: Int, y: Int, w: Int, h: Int, label: String?) {
        xText = "\(max(0, x))"
        yText = "\(max(0, y))"
        wText = "\(max(1, w))"
        hText = "\(max(1, h))"
        draftLabel = label
    }

    private func applyQuickCenter(fraction: Double) {
        guard let meta = effectiveMeta ?? resolveMetadata() else { return }
        resolvedMeta = meta
        let side = max(4, min(meta.width, meta.height, Int((Double(min(meta.width, meta.height)) * fraction).rounded())))
        setDraft(
            x: max(0, (meta.width - side) / 2),
            y: max(0, (meta.height - side) / 2),
            w: side,
            h: side,
            label: "Center \(Int((fraction * 100).rounded()))%"
        )
    }

    private func applyQuickCenterPixels(_ sideTarget: Int) {
        guard let meta = effectiveMeta ?? resolveMetadata() else {
            setDraft(x: 0, y: 0, w: sideTarget, h: sideTarget, label: "Center \(sideTarget)")
            return
        }
        resolvedMeta = meta
        let side = max(4, min(sideTarget, meta.width, meta.height))
        setDraft(
            x: max(0, (meta.width - side) / 2),
            y: max(0, (meta.height - side) / 2),
            w: side,
            h: side,
            label: "Center \(side)"
        )
    }

    private func applyPadPercent(_ fraction: Double) {
        let cur = currentDraftNumbers()
        let padX = max(2, Int((Double(cur.w) * fraction).rounded()))
        let padY = max(2, Int((Double(cur.h) * fraction).rounded()))
        if let meta = effectiveMeta ?? resolveMetadata() {
            resolvedMeta = meta
            let nextW = min(meta.width, cur.w + padX * 2)
            let nextH = min(meta.height, cur.h + padY * 2)
            let nextX = max(0, min(meta.width - nextW, cur.x - padX))
            let nextY = max(0, min(meta.height - nextH, cur.y - padY))
            setDraft(x: nextX, y: nextY, w: nextW, h: nextH, label: draftLabel ?? "Custom")
        } else {
            setDraft(
                x: max(0, cur.x - padX),
                y: max(0, cur.y - padY),
                w: cur.w + padX * 2,
                h: cur.h + padY * 2,
                label: draftLabel ?? "Custom"
            )
        }
    }

    private func applyMatchReference(_ ref: PanelCropMatchReference) {
        let cur = currentDraftNumbers()
        if let meta = effectiveMeta ?? resolveMetadata() {
            resolvedMeta = meta
            let nextW = max(1, min(meta.width, ref.crop.width))
            let nextH = max(1, min(meta.height, ref.crop.height))
            let cx = cur.x + cur.w / 2
            let cy = cur.y + cur.h / 2
            let nextX = max(0, min(meta.width - nextW, cx - nextW / 2))
            let nextY = max(0, min(meta.height - nextH, cy - nextH / 2))
            setDraft(x: nextX, y: nextY, w: nextW, h: nextH, label: currentLabel ?? "Match \(ref.letter)")
        } else {
            setDraft(x: cur.x, y: cur.y, w: ref.crop.width, h: ref.crop.height, label: currentLabel ?? "Match \(ref.letter)")
        }
    }

    private func commitAndClose() {
        let raw = currentDraftNumbers()
        let rect = ExportCropRect(x: raw.x, y: raw.y, width: raw.w, height: raw.h)
        isOpen = false
        if let meta = effectiveMeta ?? resolveMetadata() {
            let clamped = rect.clamped(toWidth: meta.width, height: meta.height)
            if clamped.coversFullImage(width: meta.width, height: meta.height) {
                onApply(nil, nil)
                return
            }
            let unchanged = (currentCrop == clamped)
            let finalLabel = unchanged ? currentLabel : (draftLabel ?? "Custom")
            onApply(clamped, finalLabel)
        } else {
            onApply(rect, draftLabel ?? "Custom")
        }
    }
}
