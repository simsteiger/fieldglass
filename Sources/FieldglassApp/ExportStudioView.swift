import AppKit
import SwiftUI
import UniformTypeIdentifiers
import FieldglassCore

// MARK: - Publication Export & Crop Studio

enum ExportCropScope: String, CaseIterable, Identifiable {
    case full = "Full"
    case viewport = "Current View"
    case cell = "Selected Cell"
    case custom = "Custom"
    var id: String { rawValue }
}

enum ExportAspectPreset: String, CaseIterable, Identifiable {
    case free = "Free"
    case square = "1:1"
    case fourThree = "4:3"
    case sixteenNine = "16:9"
    var id: String { rawValue }

    var ratio: Double? {
        switch self {
        case .free: return nil
        case .square: return 1.0
        case .fourThree: return 4.0 / 3.0
        case .sixteenNine: return 16.0 / 9.0
        }
    }
}

enum ExportStageTab: String, CaseIterable, Identifiable {
    case crop = "Crop Box"
    case preview = "Output Preview"
    var id: String { rawValue }
}

struct ExportStudioView: View {
    let model: AppModel
    var initialScope: ExportCropScope = .full

    @ViewState private var stageTab: ExportStageTab = .crop
    @ViewState private var scope: ExportCropScope = .full
    @ViewState private var aspectPreset: ExportAspectPreset = .free
    @ViewState private var cropX: Int = 0
    @ViewState private var cropY: Int = 0
    @ViewState private var cropW: Int = 100
    @ViewState private var cropH: Int = 100

    @ViewState private var layout: ExportLayout = .composite
    @ViewState private var format: ExportFormat = .png
    @ViewState private var showScaleBar = true
    @ViewState private var scaleBarCorner: ExportScaleBarCorner = .bottomRight
    @ViewState private var showScaleBarLabel = true
    @ViewState private var showChannelLegend = true
    @ViewState private var channelLegendCorner: ExportScaleBarCorner = .topLeft
    @ViewState private var customChannelNames: [Int: String] = [:]
    @ViewState private var showChannelLabels = true
    @ViewState private var showMasks = false
    @ViewState private var showSpotiflow = false
    @ViewState private var showStitchSeams = false
    @ViewState private var showClipOverlay = false
    @ViewState private var outputScale: Int = 1
    @ViewState private var maxOutputEdge: Int? = nil
    @ViewState private var dpi: Int = 300
    @ViewState private var saveRecipeSidecar = false

    @ViewState private var basePreviewImage: CGImage?
    @ViewState private var outputPreviewImage: CGImage?
    @ViewState private var isRenderingPreview = false
    @ViewState private var isExporting = false
    @ViewState private var statusBanner: String?
    @ViewState private var errorBanner: String?
    @ViewState private var previewToken = 0

    // Interactive drag state for the crop box on the stage
    private enum DragMode {
        case move
        case topLeft, topRight, bottomLeft, bottomRight
        case drawNew(anchorX: Double, anchorY: Double)
    }
    @ViewState private var activeDrag: DragMode?
    @ViewState private var dragStartCrop: ExportCropRect?

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Rectangle().fill(Darkroom.hairline).frame(height: 1)
            if let bundle = model.bundle {
                HStack(spacing: 0) {
                    leftStage(bundle: bundle)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    Rectangle().fill(Darkroom.hairline).frame(width: 1)
                    rightControls(bundle: bundle)
                        .frame(width: 346)
                }
            } else {
                Text("Open an image to export.")
                    .font(.system(size: 13))
                    .foregroundStyle(Darkroom.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 920, maxWidth: .infinity, minHeight: 640, maxHeight: .infinity)
        .background(Darkroom.sidebar)
        .preferredColorScheme(.dark)
        .onAppear { bootstrap() }
        .onChange(of: stageTab) { if stageTab == .preview { scheduleOutputPreview() } }
        .onChange(of: layout) { scheduleOutputPreview() }
        .onChange(of: format) { scheduleOutputPreview() }
        .onChange(of: showScaleBar) { scheduleOutputPreview() }
        .onChange(of: scaleBarCorner) { scheduleOutputPreview() }
        .onChange(of: showScaleBarLabel) { scheduleOutputPreview() }
        .onChange(of: showChannelLegend) { scheduleOutputPreview() }
        .onChange(of: channelLegendCorner) { scheduleOutputPreview() }
        .onChange(of: customChannelNames) { scheduleOutputPreview() }
        .onChange(of: showChannelLabels) { scheduleOutputPreview() }
        .onChange(of: showMasks) { scheduleOutputPreview() }
        .onChange(of: showSpotiflow) { scheduleOutputPreview() }
        .onChange(of: showStitchSeams) { scheduleOutputPreview() }
        .onChange(of: showClipOverlay) { scheduleOutputPreview() }
        .onChange(of: outputScale) { scheduleOutputPreview() }
        .onChange(of: maxOutputEdge) { scheduleOutputPreview() }
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "crop.rotate")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(WorkbenchPalette.emerald)
            VStack(alignment: .leading, spacing: 1) {
                Text("Export & Crop Studio")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(Darkroom.text)
                if let b = model.bundle {
                    Text(verbatim: "\(b.title) · \(b.width) × \(b.height) px\(b.hasValidCalibration ? String(format: " · %.3f µm/px", b.physicalSizeXUm ?? 0) : "")")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(Darkroom.tertiary)
                        .lineLimit(1)
                }
            }
            Spacer()
            if let msg = statusBanner {
                Text(verbatim: msg)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(WorkbenchPalette.emerald)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(Capsule().fill(WorkbenchPalette.emerald.opacity(0.14)))
            }
            if let err = errorBanner {
                Text(verbatim: err)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(Darkroom.clipRed)
                    .lineLimit(1)
            }
            Button { model.closeSubwindow(.exportStudio) } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
    }

    // MARK: - Left Interactive Stage

    private func leftStage(bundle: ChannelBundle) -> some View {
        VStack(spacing: 0) {
            // Top stage toolbar: Crop Scope + 3D Z shortcut + Stage Mode
            HStack(spacing: 8) {
                HStack(spacing: 3) {
                    ForEach(ExportCropScope.allCases) { s in
                        let enabled = isScopeEnabled(s, bundle: bundle)
                        Button(s.rawValue) {
                            applyScope(s, bundle: bundle)
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: scope == s))
                        .disabled(!enabled)
                    }
                }
                if model.canOpenZOrtho {
                    Button {
                        if isCropped(bundle: bundle) {
                            let crop = currentCropRect(for: bundle)
                            model.openZOrthoForCropRect(crop, title: "Cropped ROI (\(crop.width)×\(crop.height))")
                        } else {
                            let side = min(320, min(bundle.width, bundle.height))
                            let cx = max(0, (bundle.width - side) / 2)
                            let cy = max(0, (bundle.height - side) / 2)
                            let centerCrop = ExportCropRect(x: cx, y: cy, width: side, height: side)
                            model.openZOrthoForCropRect(centerCrop, title: "Center \(side)×\(side) px")
                        }
                    } label: {
                        Label("3D Z-View", systemImage: "cube")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .help("Inspect this exact cropped region (or image center) in 3D orthogonal XY/XZ/YZ")
                }
                Spacer()
                HStack(spacing: 3) {
                    ForEach(ExportStageTab.allCases) { tab in
                        Button(tab.rawValue) {
                            stageTab = tab
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: stageTab == tab))
                    }
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(Color.black.opacity(0.24))

            // Main Canvas
            ZStack {
                Darkroom.canvas
                if stageTab == .crop {
                    cropStageCanvas(bundle: bundle)
                } else {
                    outputPreviewCanvas(bundle: bundle)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Rectangle().fill(Darkroom.hairline).frame(height: 1)

            // Bottom quick crop bar (aspect ratio + physical dimensions readout)
            HStack(spacing: 10) {
                if stageTab == .crop {
                    Text("Aspect")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Darkroom.tertiary)
                    HStack(spacing: 3) {
                        ForEach(ExportAspectPreset.allCases) { preset in
                            Button(preset.rawValue) {
                                aspectPreset = preset
                                enforceAspect(preset, bundle: bundle)
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: aspectPreset == preset))
                        }
                    }
                    Button("Center") {
                        cropX = max(0, (bundle.width - cropW) / 2)
                        cropY = max(0, (bundle.height - cropH) / 2)
                        scope = currentCropRect(for: bundle).coversFullImage(width: bundle.width, height: bundle.height) ? .full : .custom
                        scheduleOutputPreview()
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .help("Center the current crop box on the image")
                } else {
                    Text(verbatim: outputSummaryLine(bundle: bundle))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(Darkroom.secondary)
                }
                Spacer()
                Text(verbatim: cropDimensionReadout(bundle: bundle))
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(isCropped(bundle: bundle) ? WorkbenchPalette.emerald : Darkroom.secondary)
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(Darkroom.sidebar)
        }
    }

    private func cropStageCanvas(bundle: ChannelBundle) -> some View {
        GeometryReader { geo in
            if let img = basePreviewImage {
                let aspect = CGFloat(bundle.width) / max(1, CGFloat(bundle.height))
                let availW = max(1, geo.size.width - 28)
                let availH = max(1, geo.size.height - 28)
                let drawW = (availW / availH > aspect) ? availH * aspect : availW
                let drawH = drawW / aspect
                let ox = (geo.size.width - drawW) / 2
                let oy = (geo.size.height - drawH) / 2
                let imgRect = CGRect(x: ox, y: oy, width: drawW, height: drawH)

                let crop = currentCropRect(for: bundle)
                let scaleX = drawW / CGFloat(max(1, bundle.width))
                let scaleY = drawH / CGFloat(max(1, bundle.height))
                let boxRect = CGRect(
                    x: ox + CGFloat(crop.x) * scaleX,
                    y: oy + CGFloat(crop.y) * scaleY,
                    width: CGFloat(crop.width) * scaleX,
                    height: CGFloat(crop.height) * scaleY
                )

                ZStack(alignment: .topLeading) {
                    Image(decorative: img, scale: 1.0)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: drawW, height: drawH)
                        .position(x: geo.size.width / 2, y: geo.size.height / 2)

                    // Dark scrim outside crop box + crisp emerald frame + rule-of-thirds + corner handles
                    Canvas { ctx, size in
                        var maskPath = Path()
                        maskPath.addRect(imgRect)
                        maskPath.addRect(boxRect)
                        ctx.fill(maskPath, with: .color(Color.black.opacity(0.56)), style: FillStyle(eoFill: true))

                        // Subtle rule-of-thirds inside crop box when cropped
                        if !crop.coversFullImage(width: bundle.width, height: bundle.height) {
                            var grid = Path()
                            for frac in [1.0 / 3.0, 2.0 / 3.0] {
                                let gx = boxRect.minX + boxRect.width * frac
                                let gy = boxRect.minY + boxRect.height * frac
                                grid.move(to: CGPoint(x: gx, y: boxRect.minY))
                                grid.addLine(to: CGPoint(x: gx, y: boxRect.maxY))
                                grid.move(to: CGPoint(x: boxRect.minX, y: gy))
                                grid.addLine(to: CGPoint(x: boxRect.maxX, y: gy))
                            }
                            ctx.stroke(grid, with: .color(Color.white.opacity(0.20)), lineWidth: 0.75)
                        }

                        // Border
                        ctx.stroke(Path(boxRect), with: .color(Color.black.opacity(0.8)), lineWidth: 3)
                        ctx.stroke(Path(boxRect), with: .color(WorkbenchPalette.emerald), lineWidth: 1.6)

                        // Corner handles
                        let r: CGFloat = 5
                        let corners = [
                            CGPoint(x: boxRect.minX, y: boxRect.minY),
                            CGPoint(x: boxRect.maxX, y: boxRect.minY),
                            CGPoint(x: boxRect.minX, y: boxRect.maxY),
                            CGPoint(x: boxRect.maxX, y: boxRect.maxY)
                        ]
                        for c in corners {
                            let hr = CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)
                            ctx.fill(Path(roundedRect: hr, cornerRadius: 2), with: .color(WorkbenchPalette.emerald))
                            ctx.stroke(Path(roundedRect: hr, cornerRadius: 2), with: .color(Color.black.opacity(0.85)), lineWidth: 1)
                        }
                    }
                    .allowsHitTesting(false)

                    // Helper instruction pill
                    Text("Drag corners to resize · drag inside to move · drag outside to draw new ROI")
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(Darkroom.text.opacity(0.85))
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(Capsule().fill(Color.black.opacity(0.68)))
                        .padding(.leading, 14).padding(.top, 10)
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 1)
                        .onChanged { g in
                            handleCropDrag(g, imgRect: imgRect, boxRect: boxRect, bundle: bundle)
                        }
                        .onEnded { _ in
                            activeDrag = nil
                            dragStartCrop = nil
                            if stageTab == .preview { scheduleOutputPreview() }
                        }
                )
            } else {
                VStack(spacing: 8) {
                    ProgressView().controlSize(.regular)
                    Text("Preparing preview…")
                        .font(.system(size: 11))
                        .foregroundStyle(Darkroom.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func outputPreviewCanvas(bundle: ChannelBundle) -> some View {
        ZStack {
            if let out = outputPreviewImage {
                GeometryReader { geo in
                    let aspect = CGFloat(out.width) / max(1, CGFloat(out.height))
                    let availW = max(1, geo.size.width - 28)
                    let availH = max(1, geo.size.height - 28)
                    let drawW = (availW / availH > aspect) ? availH * aspect : availW
                    let drawH = drawW / aspect
                    Image(decorative: out, scale: 1.0)
                        .resizable()
                        .interpolation(outputScale > 1 ? .none : .high)
                        .frame(width: drawW, height: drawH)
                        .overlay(Rectangle().strokeBorder(Color.white.opacity(0.16), lineWidth: 1))
                        .position(x: geo.size.width / 2, y: geo.size.height / 2)
                }
            }
            if isRenderingPreview {
                VStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Rendering publication preview…")
                        .font(.system(size: 11))
                        .foregroundStyle(Darkroom.secondary)
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.black.opacity(0.76)))
            }
        }
    }

    // MARK: - Right Controls Sidebar

    private func rightControls(bundle: ChannelBundle) -> some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 11) {
                    cropNumericCard(bundle: bundle)
                    layoutCard(bundle: bundle)
                    formatCard(bundle: bundle)
                    if format != .rawTIFF16 {
                        overlaysCard(bundle: bundle)
                    }
                    sidecarCard
                }
                .padding(12)
            }
            .scrollIndicators(.never)

            Rectangle().fill(Darkroom.hairline).frame(height: 1)

            // Action Footer
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: outputSummaryLine(bundle: bundle))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Darkroom.secondary)
                    .lineLimit(2)

                HStack(spacing: 8) {
                    Button {
                        copyConfiguredToClipboard(bundle: bundle)
                    } label: {
                        Label("Copy PNG", systemImage: "doc.on.doc")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: false))
                    .disabled(isExporting || format == .rawTIFF16)
                    .help("Copy the exact cropped & styled preview PNG to clipboard")

                    Button {
                        runExportSavePanel(bundle: bundle)
                    } label: {
                        if isExporting {
                            HStack(spacing: 5) {
                                ProgressView().controlSize(.mini)
                                Text("Exporting…")
                            }
                            .frame(maxWidth: .infinity)
                        } else {
                            Label(exportButtonTitle(bundle: bundle), systemImage: "square.and.arrow.up")
                                .frame(maxWidth: .infinity)
                        }
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: false, prominent: true))
                    .disabled(isExporting)
                }
            }
            .padding(12)
            .background(Darkroom.card.opacity(0.6))
        }
    }

    private func cropNumericCard(bundle: ChannelBundle) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("Crop Coordinates (px)")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Darkroom.secondary)
                Spacer()
                if isCropped(bundle: bundle) {
                    Button("Reset Full") { applyScope(.full, bundle: bundle) }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
                }
            }
            HStack(spacing: 6) {
                numField("X", value: $cropX, range: 0...max(0, bundle.width - 1), bundle: bundle)
                numField("Y", value: $cropY, range: 0...max(0, bundle.height - 1), bundle: bundle)
            }
            HStack(spacing: 6) {
                numField("W", value: $cropW, range: 8...max(8, bundle.width), bundle: bundle)
                numField("H", value: $cropH, range: 8...max(8, bundle.height), bundle: bundle)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Darkroom.card))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Darkroom.hairline))
    }

    private func numField(_ label: String, value: Binding<Int>, range: ClosedRange<Int>, bundle: ChannelBundle) -> some View {
        HStack(spacing: 4) {
            Text(verbatim: label)
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundStyle(Darkroom.tertiary)
                .frame(width: 14, alignment: .leading)
            TextField("", value: Binding(
                get: { value.wrappedValue },
                set: { newVal in
                    value.wrappedValue = min(max(newVal, range.lowerBound), range.upperBound)
                    clampCrop(bundle: bundle)
                    scope = currentCropRect(for: bundle).coversFullImage(width: bundle.width, height: bundle.height) ? .full : .custom
                    scheduleOutputPreview()
                }
            ), format: .number)
            .textFieldStyle(.plain)
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(Darkroom.text)
            .padding(.horizontal, 6).padding(.vertical, 3)
            .background(RoundedRectangle(cornerRadius: 4).fill(Color.black.opacity(0.32)))
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Darkroom.hairline))
        }
    }

    private func layoutCard(bundle: ChannelBundle) -> some View {
        let canSplit = bundle.channels.count >= 2 && !bundle.isLabelMask
        let hasDiff = model.activeCompare == .difference && (model.compareBundle != nil || bundle.hasAnyRawSibling)
        let croppedNow = isCropped(bundle: bundle)
        let layouts: [ExportLayout] = {
            var list: [ExportLayout] = [.composite]
            if canSplit { list.append(.splitGrid) }
            list.append(.figureInset)
            if canSplit { list.append(.individualChannels) }
            if hasDiff { list.append(.stageDifference) }
            return list
        }()

        return VStack(alignment: .leading, spacing: 7) {
            Text("Figure Layout")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Darkroom.secondary)

            LazyVGrid(columns: [GridItem(.flexible(), spacing: 5), GridItem(.flexible(), spacing: 5)], spacing: 5) {
                ForEach(layouts) { l in
                    let disabled = (l == .figureInset && !croppedNow)
                        || (format == .rawTIFF16 && (l == .splitGrid || l == .figureInset || l == .stageDifference))
                    Button(l.rawValue) {
                        layout = l
                        if stageTab == .crop && l != .composite { stageTab = .preview }
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: layout == l))
                    .frame(maxWidth: .infinity)
                    .disabled(disabled)
                    .help(l == .figureInset && !croppedNow ? "Draw a crop box or select a cell/view to enable Overview + Zoom Inset" : "")
                }
            }

            if layout == .individualChannels {
                let rawNote = format == .rawTIFF16
                    ? "Writes one lossless 16-bit TIFF per visible channel."
                    : "Writes one file per channel (\(bundle.channels.map(\.label).joined(separator: ", "))) plus a merged composite."
                Text(verbatim: rawNote)
                    .font(.system(size: 9.5))
                    .foregroundStyle(Darkroom.tertiary)
            } else if layout == .figureInset && !croppedNow {
                Text("Select a crop region (or Current View / Selected Cell) to create a side-by-side Overview + Zoom Inset figure.")
                    .font(.system(size: 9.5))
                    .foregroundStyle(Darkroom.tertiary)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Darkroom.card))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Darkroom.hairline))
    }

    private func formatCard(bundle: ChannelBundle) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Format & Resolution")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Darkroom.secondary)

            LazyVGrid(columns: [GridItem(.flexible(), spacing: 5), GridItem(.flexible(), spacing: 5)], spacing: 5) {
                ForEach(ExportFormat.allCases) { f in
                    Button(f.rawValue) {
                        format = f
                        if f == .rawTIFF16 && (layout == .splitGrid || layout == .figureInset || layout == .stageDifference) {
                            layout = .composite
                        }
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: format == f))
                    .frame(maxWidth: .infinity)
                }
            }
            Text(verbatim: format.subtitle)
                .font(.system(size: 9.5))
                .foregroundStyle(Darkroom.tertiary)

            if format != .rawTIFF16 {
                if layout != .figureInset {
                    HStack(spacing: 8) {
                        Text("Scale")
                            .font(.system(size: 10))
                            .foregroundStyle(Darkroom.secondary)
                        Spacer()
                        ForEach([1, 2, 3], id: \.self) { s in
                            Button("\(s)×") {
                                outputScale = s
                                if s > 1 { maxOutputEdge = nil }
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: outputScale == s))
                        }
                    }
                }

                HStack(spacing: 8) {
                    Text("Max Edge")
                        .font(.system(size: 10))
                        .foregroundStyle(Darkroom.secondary)
                    Spacer()
                    ForEach([(nil as Int?, "Native"), (2048, "2048"), (1024, "1024")], id: \.1) { opt in
                        Button(opt.1) {
                            maxOutputEdge = opt.0
                            if opt.0 != nil { outputScale = 1 }
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: maxOutputEdge == opt.0))
                    }
                }

                HStack(spacing: 8) {
                    Text("Print DPI")
                        .font(.system(size: 10))
                        .foregroundStyle(Darkroom.secondary)
                    Spacer()
                    ForEach([72, 300, 600], id: \.self) { d in
                        Button("\(d)") { dpi = d }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: dpi == d))
                    }
                }
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Darkroom.card))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Darkroom.hairline))
    }

    private func overlaysCard(bundle: ChannelBundle) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("Annotations & Overlays")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Darkroom.secondary)

            if bundle.hasValidCalibration {
                Toggle("Calibrated Scale Bar", isOn: $showScaleBar)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 11))
                if showScaleBar {
                    HStack(spacing: 4) {
                        ForEach(ExportScaleBarCorner.allCases) { c in
                            let short: String = switch c {
                            case .bottomRight: "BR"
                            case .bottomLeft: "BL"
                            case .topRight: "TR"
                            case .topLeft: "TL"
                            }
                            Button(short) { scaleBarCorner = c }
                                .buttonStyle(DarkroomButtonStyle(compact: true, active: scaleBarCorner == c))
                        }
                        Spacer()
                        Toggle("Label", isOn: $showScaleBarLabel)
                            .toggleStyle(.checkbox)
                            .font(.system(size: 10.5))
                    }
                    .padding(.leading, 18)
                }
            }

            if !bundle.isLabelMask && !bundle.isStandardRGB {
                Toggle("Channel Legend (Color + Name)", isOn: $showChannelLegend)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 11))
                if showChannelLegend {
                    HStack(spacing: 4) {
                        ForEach(ExportScaleBarCorner.allCases) { c in
                            let short: String = switch c {
                            case .bottomRight: "BR"
                            case .bottomLeft: "BL"
                            case .topRight: "TR"
                            case .topLeft: "TL"
                            }
                            Button(short) { channelLegendCorner = c }
                                .buttonStyle(DarkroomButtonStyle(compact: true, active: channelLegendCorner == c))
                        }
                        Spacer()
                        if !customChannelNames.isEmpty {
                            Button("Reset") { customChannelNames = [:] }
                                .buttonStyle(DarkroomButtonStyle(compact: true))
                        }
                    }
                    .padding(.leading, 18)

                    VStack(spacing: 4) {
                        ForEach(Array(bundle.channels.enumerated()), id: \.element.id) { idx, ch in
                            if ch.display.isVisible {
                                HStack(spacing: 6) {
                                    Circle().fill(ch.display.tint.color).frame(width: 7, height: 7)
                                    TextField(ch.label, text: Binding(
                                        get: { customChannelNames[idx] ?? "" },
                                        set: { val in
                                            if val.isEmpty { customChannelNames.removeValue(forKey: idx) }
                                            else { customChannelNames[idx] = val }
                                        }
                                    ))
                                    .textFieldStyle(.plain)
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(Darkroom.text)
                                    .padding(.horizontal, 6).padding(.vertical, 2.5)
                                    .background(RoundedRectangle(cornerRadius: 4).fill(Color.black.opacity(0.32)))
                                    .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Darkroom.hairline))
                                }
                            }
                        }
                    }
                    .padding(.leading, 18)
                }
            }

            if layout == .splitGrid || layout == .figureInset {
                Toggle("Panel / Channel Labels", isOn: $showChannelLabels)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 11))
            }

            if bundle.hasMaskOverlay && !bundle.isLabelMask {
                Toggle("Cellpose Masks (\(bundle.maskCellCount) cells)", isOn: $showMasks)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 11))
            }

            if let sf = model.effectiveSpotiflow, !sf.spots.isEmpty {
                let pText = model.hasCustomPerChannelSpotThresholds ? "per-ch p" : String(format: "p ≥ %.2f", model.spotProbThreshold)
                Toggle("Spotiflow Spots (\(pText))", isOn: $showSpotiflow)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 11))
            }

            if bundle.stitchOverlay != nil && !isCropped(bundle: bundle) {
                Toggle("Stitching Seams & QC", isOn: $showStitchSeams)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 11))
            }

            Toggle("HiLo Clipping Overlay", isOn: $showClipOverlay)
                .toggleStyle(.checkbox)
                .font(.system(size: 11))
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Darkroom.card))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Darkroom.hairline))
    }

    private var sidecarCard: some View {
        VStack(alignment: .leading, spacing: 5) {
            Toggle("Save Display Recipe (.fieldglass.json)", isOn: $saveRecipeSidecar)
                .toggleStyle(.checkbox)
                .font(.system(size: 11))
            Text("Saves exact B/W/γ/LUT settings alongside the exported image for reproducible figures.")
                .font(.system(size: 9.5))
                .foregroundStyle(Darkroom.tertiary)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Darkroom.card))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Darkroom.hairline))
    }

    // MARK: - Logic & Helpers

    private func bootstrap() {
        guard let b = model.bundle else { return }
        cropX = 0; cropY = 0; cropW = b.width; cropH = b.height
        showScaleBar = model.showScaleBar && b.hasValidCalibration
        showMasks = model.showMasks && (b.hasMaskOverlay || b.isLabelMask)
        showSpotiflow = model.showSpotiflowOverlay && (model.effectiveSpotiflow?.spots.isEmpty == false)
        showStitchSeams = model.showStitchSeams
        showClipOverlay = model.showClipOverlay
        if model.activeCompare == .difference && model.compareBundle != nil {
            layout = .stageDifference
        } else if model.splitGrid && b.channels.count >= 2 && !b.isLabelMask {
            layout = .splitGrid
        } else {
            layout = .composite
        }
        applyScope(initialScope, bundle: b)

        // Render fast base image once for the interactive crop canvas
        let raw = model.showRaw
        let masks = showMasks
        Task {
            let img = await Task.detached(priority: .userInitiated) {
                try? HeadlessExporter.renderConfiguredCGImage(
                    bundle: b,
                    config: ExportConfiguration(layout: .composite, format: .png, showRaw: raw,
                                                showMasks: masks, showScaleBar: false, maxOutputEdge: 1200)
                )
            }.value
            await MainActor.run {
                basePreviewImage = img
                if stageTab == .preview { scheduleOutputPreview() }
            }
        }
    }

    private func isScopeEnabled(_ s: ExportCropScope, bundle: ChannelBundle) -> Bool {
        switch s {
        case .full, .custom: return true
        case .viewport: return model.visibleImageRect() != nil
        case .cell: return model.selectedCellID != nil && (bundle.maskPlane != nil || bundle.isLabelMask)
        }
    }

    private func applyScope(_ s: ExportCropScope, bundle: ChannelBundle) {
        scope = s
        switch s {
        case .full:
            cropX = 0; cropY = 0; cropW = bundle.width; cropH = bundle.height
            if layout == .figureInset { layout = .composite }
        case .viewport:
            if let vr = model.visibleImageRect() {
                cropX = vr.x; cropY = vr.y; cropW = vr.width; cropH = vr.height
                clampCrop(bundle: bundle)
            }
        case .cell:
            let maskPlane = bundle.isLabelMask ? bundle.channels.first?.plane : bundle.maskPlane
            if let cid = model.selectedCellID, let mask = maskPlane,
               let r = ZOrthoExtractor.cellBoundingRect(in: mask, cellID: cid, padPx: 28) {
                cropX = Int(r.minX.rounded(.down))
                cropY = Int(r.minY.rounded(.down))
                cropW = max(16, Int(r.width.rounded(.up)))
                cropH = max(16, Int(r.height.rounded(.up)))
                clampCrop(bundle: bundle)
                if outputScale == 1 && max(cropW, cropH) <= 320 { outputScale = 2 }
            }
        case .custom:
            if let roi = model.spotROIRect, roi.width >= AppModel.minROISizePx, roi.height >= AppModel.minROISizePx {
                cropX = Int(roi.minX.rounded(.down))
                cropY = Int(roi.minY.rounded(.down))
                cropW = max(16, Int(roi.width.rounded(.up)))
                cropH = max(16, Int(roi.height.rounded(.up)))
                clampCrop(bundle: bundle)
            } else if !isCropped(bundle: bundle) {
                // Start with a clean centered 50% ROI box so user can immediately adjust
                cropW = max(16, bundle.width / 2)
                cropH = max(16, bundle.height / 2)
                cropX = (bundle.width - cropW) / 2
                cropY = (bundle.height - cropH) / 2
            }
        }
        if !isCropped(bundle: bundle) && layout == .figureInset { layout = .composite }
        scheduleOutputPreview()
    }

    private func enforceAspect(_ preset: ExportAspectPreset, bundle: ChannelBundle) {
        guard let r = preset.ratio else { return }
        let cx = Double(cropX) + Double(cropW) * 0.5
        let cy = Double(cropY) + Double(cropH) * 0.5
        var newW = Double(cropW)
        var newH = newW / r
        if newH > Double(bundle.height) {
            newH = Double(bundle.height)
            newW = newH * r
        }
        if newW > Double(bundle.width) {
            newW = Double(bundle.width)
            newH = newW / r
        }
        cropW = max(16, Int(newW.rounded()))
        cropH = max(16, Int(newH.rounded()))
        cropX = Int((cx - Double(cropW) * 0.5).rounded())
        cropY = Int((cy - Double(cropH) * 0.5).rounded())
        clampCrop(bundle: bundle)
        scope = currentCropRect(for: bundle).coversFullImage(width: bundle.width, height: bundle.height) ? .full : .custom
        scheduleOutputPreview()
    }

    private func clampCrop(bundle: ChannelBundle) {
        let c = ExportCropRect(x: cropX, y: cropY, width: cropW, height: cropH)
            .clamped(toWidth: bundle.width, height: bundle.height)
        cropX = c.x; cropY = c.y; cropW = c.width; cropH = c.height
    }

    private func currentCropRect(for bundle: ChannelBundle) -> ExportCropRect {
        ExportCropRect(x: cropX, y: cropY, width: cropW, height: cropH)
            .clamped(toWidth: bundle.width, height: bundle.height)
    }

    private func isCropped(bundle: ChannelBundle) -> Bool {
        !currentCropRect(for: bundle).coversFullImage(width: bundle.width, height: bundle.height)
    }

    private func handleCropDrag(_ g: DragGesture.Value, imgRect: CGRect, boxRect: CGRect, bundle: ChannelBundle) {
        let scaleX = CGFloat(bundle.width) / max(1, imgRect.width)
        let scaleY = CGFloat(bundle.height) / max(1, imgRect.height)

        if activeDrag == nil {
            let p = g.startLocation
            let hitR: CGFloat = 14
            if hypot(p.x - boxRect.minX, p.y - boxRect.minY) <= hitR { activeDrag = .topLeft }
            else if hypot(p.x - boxRect.maxX, p.y - boxRect.minY) <= hitR { activeDrag = .topRight }
            else if hypot(p.x - boxRect.minX, p.y - boxRect.maxY) <= hitR { activeDrag = .bottomLeft }
            else if hypot(p.x - boxRect.maxX, p.y - boxRect.maxY) <= hitR { activeDrag = .bottomRight }
            else if boxRect.contains(p) && isCropped(bundle: bundle) { activeDrag = .move }
            else {
                let ax = Double((p.x - imgRect.minX) * scaleX)
                let ay = Double((p.y - imgRect.minY) * scaleY)
                activeDrag = .drawNew(anchorX: min(max(0, ax), Double(bundle.width)),
                                      anchorY: min(max(0, ay), Double(bundle.height)))
            }
            dragStartCrop = currentCropRect(for: bundle)
        }
        guard let mode = activeDrag, let start = dragStartCrop else { return }

        let dxImg = Int((g.translation.width * scaleX).rounded())
        let dyImg = Int((g.translation.height * scaleY).rounded())
        let minEdge = 16

        switch mode {
        case .move:
            cropX = min(max(0, start.x + dxImg), bundle.width - start.width)
            cropY = min(max(0, start.y + dyImg), bundle.height - start.height)
            cropW = start.width; cropH = start.height
        case .topLeft:
            let right = start.x + start.width
            let bottom = start.y + start.height
            let nx = min(max(0, start.x + dxImg), right - minEdge)
            let ny = min(max(0, start.y + dyImg), bottom - minEdge)
            cropX = nx; cropY = ny; cropW = right - nx; cropH = bottom - ny
        case .topRight:
            let bottom = start.y + start.height
            let nw = min(max(minEdge, start.width + dxImg), bundle.width - start.x)
            let ny = min(max(0, start.y + dyImg), bottom - minEdge)
            cropX = start.x; cropY = ny; cropW = nw; cropH = bottom - ny
        case .bottomLeft:
            let right = start.x + start.width
            let nx = min(max(0, start.x + dxImg), right - minEdge)
            let nh = min(max(minEdge, start.height + dyImg), bundle.height - start.y)
            cropX = nx; cropY = start.y; cropW = right - nx; cropH = nh
        case .bottomRight:
            cropX = start.x; cropY = start.y
            cropW = min(max(minEdge, start.width + dxImg), bundle.width - start.x)
            cropH = min(max(minEdge, start.height + dyImg), bundle.height - start.y)
        case .drawNew(let ax, let ay):
            let curX = min(max(0, Double((g.location.x - imgRect.minX) * scaleX)), Double(bundle.width))
            let curY = min(max(0, Double((g.location.y - imgRect.minY) * scaleY)), Double(bundle.height))
            let x0 = Int(min(ax, curX).rounded(.down))
            let y0 = Int(min(ay, curY).rounded(.down))
            let x1 = Int(max(ax, curX).rounded(.up))
            let y1 = Int(max(ay, curY).rounded(.up))
            cropX = x0; cropY = y0
            cropW = max(minEdge, x1 - x0)
            cropH = max(minEdge, y1 - y0)
            clampCrop(bundle: bundle)
        }
        if let ratio = aspectPreset.ratio {
            switch mode {
            case .move:
                break
            case .topLeft:
                let right = start.x + start.width
                let bottom = start.y + start.height
                var nw = min(cropW, Int((Double(bottom) * ratio).rounded()))
                var nh = max(minEdge, Int((Double(nw) / ratio).rounded()))
                if nh > bottom { nh = bottom; nw = max(minEdge, Int((Double(nh) * ratio).rounded())) }
                cropX = max(0, right - nw); cropY = max(0, bottom - nh); cropW = nw; cropH = nh
            case .topRight:
                let bottom = start.y + start.height
                var nw = min(cropW, bundle.width - start.x)
                var nh = max(minEdge, Int((Double(nw) / ratio).rounded()))
                if nh > bottom { nh = bottom; nw = max(minEdge, Int((Double(nh) * ratio).rounded())) }
                cropX = start.x; cropY = max(0, bottom - nh); cropW = nw; cropH = nh
            case .bottomLeft:
                let right = start.x + start.width
                var nw = min(cropW, right)
                var nh = max(minEdge, Int((Double(nw) / ratio).rounded()))
                if start.y + nh > bundle.height { nh = bundle.height - start.y; nw = max(minEdge, Int((Double(nh) * ratio).rounded())) }
                cropX = max(0, right - nw); cropY = start.y; cropW = nw; cropH = nh
            case .bottomRight, .drawNew:
                var nw = min(cropW, bundle.width - cropX)
                var nh = max(minEdge, Int((Double(nw) / ratio).rounded()))
                if cropY + nh > bundle.height { nh = bundle.height - cropY; nw = max(minEdge, Int((Double(nh) * ratio).rounded())) }
                cropW = max(minEdge, nw); cropH = max(minEdge, nh)
            }
            clampCrop(bundle: bundle)
        }
        let nowFull = currentCropRect(for: bundle).coversFullImage(width: bundle.width, height: bundle.height)
        scope = nowFull ? .full : .custom
        if nowFull && layout == .figureInset { layout = .composite }
    }

    private func buildConfig(bundle: ChannelBundle) -> ExportConfiguration {
        let crop = isCropped(bundle: bundle) ? currentCropRect(for: bundle) : nil
        let cellFilterMode: Int = switch model.spotCellFilter {
        case .all: 0
        case .inCell: 1
        case .outsideCell: 2
        }
        let colocAllowed: Set<Int>? = (model.spotColocOnlyOverlay && !model.spotColocHighlightIDs.isEmpty)
            ? model.spotColocHighlightIDs : nil
        return ExportConfiguration(
            layout: layout,
            format: format,
            cropRect: crop,
            showRaw: model.showRaw,
            showClipOverlay: showClipOverlay,
            showMasks: showMasks && (bundle.hasMaskOverlay || bundle.isLabelMask),
            showScaleBar: showScaleBar && bundle.hasValidCalibration,
            scaleBarCorner: scaleBarCorner,
            showScaleBarLabel: showScaleBarLabel,
            showStitchSeams: showStitchSeams && (crop == nil || layout == .figureInset),
            showSpotiflow: showSpotiflow && (model.effectiveSpotiflow?.spots.isEmpty == false),
            spotProbThreshold: model.spotProbThreshold,
            spotChannelThresholds: model.spotChannelThresholds,
            hiddenSpotChannels: model.effectiveSpotiflow.map { model.effectiveHiddenSpotChannelLabels(for: $0) } ?? [],
            overrideSpotiflow: model.effectiveSpotiflow,
            spotCellFilterMode: cellFilterMode,
            spotColocAllowedIDs: colocAllowed,
            showChannelLabels: showChannelLabels,
            showChannelLegend: showChannelLegend && !bundle.isLabelMask && !bundle.isStandardRGB,
            channelLegendCorner: channelLegendCorner,
            customChannelNames: customChannelNames,
            outputScale: layout == .figureInset ? 1 : outputScale,
            maxOutputEdge: maxOutputEdge,
            dpi: dpi,
            saveRecipeSidecar: saveRecipeSidecar,
            diffGain: model.diffGain
        )
    }

    private func scheduleOutputPreview() {
        guard stageTab == .preview, let bundle = model.bundle else { return }
        previewToken += 1
        let token = previewToken
        var cfg = buildConfig(bundle: bundle)
        // Preview uses display rendering capped to 1200 px for instant feedback
        if cfg.format == .rawTIFF16 { cfg.format = .png }
        if cfg.layout == .individualChannels { cfg.layout = .composite }
        if cfg.maxOutputEdge == nil { cfg.maxOutputEdge = 1200 }
        let immutableCfg = cfg
        let partner = model.compareBundle
        isRenderingPreview = true
        Task {
            let img = await Task.detached(priority: .userInitiated) {
                try? HeadlessExporter.renderConfiguredCGImage(bundle: bundle, partner: partner, config: immutableCfg)
            }.value
            await MainActor.run {
                guard previewToken == token else { return }
                isRenderingPreview = false
                outputPreviewImage = img
            }
        }
    }

    private func cropDimensionReadout(bundle: ChannelBundle) -> String {
        let c = currentCropRect(for: bundle)
        if let um = bundle.physicalSizeXUm, um > 0 {
            return String(format: "%d × %d px (%.1f × %.1f µm)", c.width, c.height, Double(c.width) * um, Double(c.height) * um)
        }
        return "\(c.width) × \(c.height) px"
    }

    private func outputSummaryLine(bundle: ChannelBundle) -> String {
        let c = currentCropRect(for: bundle)
        if format == .rawTIFF16 {
            let chCount = max(1, bundle.channels.filter(\.display.isVisible).count)
            let files = layout == .individualChannels ? "\(chCount) files" : "1 multi-page file"
            return "Lossless 16-bit uint16 · \(c.width) × \(c.height) · \(chCount) ch · \(files)"
        }
        let w = c.width * outputScale
        let h = c.height * outputScale
        let dim = maxOutputEdge.map { "≤\($0) px" } ?? "\(w) × \(h) px"
        let multi = layout == .individualChannels ? " · \(bundle.channels.count + 1) files" : ""
        return "\(layout.rawValue) · \(format.rawValue) · \(dim) · \(dpi) DPI\(multi)"
    }

    private func exportButtonTitle(bundle: ChannelBundle) -> String {
        if layout == .individualChannels {
            let visible = bundle.channels.filter(\.display.isVisible)
            let rawCh = visible.isEmpty ? bundle.channels.count : visible.count
            let n = format == .rawTIFF16 ? rawCh : (bundle.channels.count + 1)
            return "Export \(n) Files…"
        }
        return "Export \(format.rawValue)…"
    }

    private func copyConfiguredToClipboard(bundle: ChannelBundle) {
        let cfg = buildConfig(bundle: bundle)
        let partner = model.compareBundle
        isExporting = true
        errorBanner = nil
        Task {
            do {
                let (pngData, w, h) = try await Task.detached(priority: .userInitiated) { () throws -> (Data, Int, Int) in
                    let img = try HeadlessExporter.renderConfiguredCGImage(bundle: bundle, partner: partner, config: cfg)
                    let data = NSMutableData()
                    guard let dest = CGImageDestinationCreateWithData(data as CFMutableData, UTType.png.identifier as CFString, 1, nil) else {
                        throw FieldglassError.exportFailed("PNG encoding failed.")
                    }
                    CGImageDestinationAddImage(dest, img, nil)
                    guard CGImageDestinationFinalize(dest) else {
                        throw FieldglassError.exportFailed("PNG encoding failed.")
                    }
                    return (data as Data, img.width, img.height)
                }.value
                await MainActor.run {
                    isExporting = false
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setData(pngData, forType: .png)
                    statusBanner = "Copied \(w) × \(h) PNG"
                    model.flashStatus("Copied \(w) × \(h) PNG to clipboard")
                }
            } catch {
                await MainActor.run {
                    isExporting = false
                    errorBanner = error.localizedDescription
                }
            }
        }
    }

    private func runExportSavePanel(bundle: ChannelBundle) {
        let cfg = buildConfig(bundle: bundle)
        let panel = NSSavePanel()
        panel.title = layout == .individualChannels ? "Export Per-Channel Files (Choose Base Name)" : "Export \(layout.rawValue) (\(format.rawValue))"
        panel.allowedContentTypes = [format.utType]
        panel.canCreateDirectories = true
        panel.directoryURL = bundle.sourceDirectory

        var suffixParts: [String] = []
        switch layout {
        case .composite: suffixParts.append(format == .rawTIFF16 ? "16bit" : (model.showRaw ? "raw" : "composite"))
        case .splitGrid: suffixParts.append("split_grid")
        case .figureInset: suffixParts.append("inset")
        case .individualChannels: suffixParts.append("channels")
        case .stageDifference: suffixParts.append("residual")
        }
        if let crop = cfg.cropRect {
            suffixParts.append("crop_\(crop.width)x\(crop.height)")
        }
        let stem = "\(bundle.title)_\(suffixParts.joined(separator: "_"))"
        panel.nameFieldStringValue = "\(stem).\(format.fileExtension)"
        guard panel.runModal() == .OK, let outURL = panel.url else { return }

        let partner = model.compareBundle
        isExporting = true
        errorBanner = nil
        Task {
            do {
                let written = try await Task.detached(priority: .userInitiated) {
                    try HeadlessExporter.exportConfigured(bundle: bundle, partner: partner, config: cfg, to: outURL)
                }.value
                await MainActor.run {
                    isExporting = false
                    let msg = written.count == 1
                        ? "Exported \(written[0].lastPathComponent)"
                        : "Exported \(written.count) files to \(outURL.deletingLastPathComponent().lastPathComponent)/"
                    statusBanner = msg
                    model.flashStatus(msg)
                }
            } catch {
                await MainActor.run {
                    isExporting = false
                    errorBanner = error.localizedDescription
                }
            }
        }
    }
}
