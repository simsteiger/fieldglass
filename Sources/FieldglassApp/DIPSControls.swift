import SwiftUI
import FieldglassCore

// Shared DIPS v0.15 controls used by both the full darkroom window and the QuickView HUD.

// MARK: - Label colour (mirrors MSL labelColor)

enum LabelPalette {
    static func hue(_ id: UInt16) -> Double {
        (Double(id) * 0.6180339887).truncatingRemainder(dividingBy: 1)
    }

    static func color(_ id: UInt16) -> Color {
        let f = Double(id)
        let h = hue(id)
        let s = 0.62 + 0.30 * (f * 0.3819660113).truncatingRemainder(dividingBy: 1)
        let v = 0.88 + 0.12 * (f * 0.7548776662).truncatingRemainder(dividingBy: 1)
        return Color(hue: h, saturation: s, brightness: v)
    }

    /// High-contrast (> 8:1 WCAG on darkroom cards) luminous pastel tint matching the label hue.
    static func pillTextColor(_ id: UInt16) -> Color {
        Color(hue: hue(id), saturation: 0.26, brightness: 0.99)
    }

    /// Subtle darkroom tonal fill matching the label hue.
    static func pillFillColor(_ id: UInt16) -> Color {
        Color(hue: hue(id), saturation: 0.72, brightness: 0.76).opacity(0.28)
    }

    /// Crisp hairline stroke matching the label hue.
    static func pillBorderColor(_ id: UInt16) -> Color {
        Color(hue: hue(id), saturation: 0.68, brightness: 0.92).opacity(0.48)
    }
}

/// `Cell #142` (neutral tonal graphite badge with 5 pt label-color dot) or `bg` for label 0.
struct CellIDPill: View {
    let id: UInt16

    var body: some View {
        HStack(spacing: 4.5) {
            if id != 0 {
                Circle()
                    .fill(LabelPalette.color(id))
                    .frame(width: 5, height: 5)
            }
            Text(verbatim: id == 0 ? "bg" : "Cell #\(id)")
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(id == 0 ? Darkroom.secondary : Darkroom.text)
                .lineLimit(1)
        }
        .padding(.horizontal, 6.5).padding(.vertical, 2)
        .background(Capsule().fill(Color.white.opacity(id == 0 ? 0.06 : 0.08)))
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.7))
        .fixedSize()
    }
}

// MARK: - Masks toggle / label-mask badge

struct MasksToggleButton: View {
    let model: AppModel
    let bundle: ChannelBundle

    var body: some View {
        if bundle.hasMaskOverlay {
            DarkroomEyeToggle(
                isVisible: model.showMasks,
                label: "Masks (\(bundle.maskCellCount))",
                bordered: true,
                helpText: model.showMasks
                    ? "Cellpose segmentation outlines visible — click to hide (M)"
                    : "Cellpose segmentation outlines hidden — click to show (M)"
            ) {
                model.toggleMasks()
            }
        } else if !bundle.isLabelMask, bundle.maskURL != nil {
            Button { model.toggleMasks() } label: {
                HStack(spacing: 4) {
                    if model.isMaskLoading {
                        ProgressView().controlSize(.mini).scaleEffect(0.75)
                    } else {
                        Image(systemName: "circle.hexagongrid")
                    }
                    Text(model.isMaskLoading ? "Loading…" : "Masks (load)")
                }
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .disabled(model.isMaskLoading)
            .help("Load large segmentation mask on demand from network share (M)")
        }
    }
}

struct LabelMaskBadge: View {
    let cells: Int

    var body: some View {
        Label("Label Mask · \(Fmt.grouped(cells)) cells", systemImage: "circle.hexagongrid.fill")
            .font(.system(size: 10.5, weight: .semibold))
            .padding(.horizontal, 8).padding(.vertical, 3)
            .foregroundStyle(Darkroom.text)
            .background(Capsule().fill(Color.white.opacity(0.08)))
    }
}

// MARK: - DIPS stage switcher

struct DIPSStageBar: View {
    let model: AppModel
    let stages: [DIPSStageEntry]

    var body: some View {
        let currentToken = stages.first(where: \.isCurrent)?.token ?? ""
        HStack(spacing: 4) {
            DarkroomSegmentedSwitch(
                options: stages.map { (value: $0.token, title: $0.displayName) },
                selection: currentToken,
                compact: true,
                fill: true,
                helpText: "Switch pipeline stage with the exact same contrast and viewport (Space blinks)"
            ) { nextToken in
                guard let stage = stages.first(where: { $0.token == nextToken }),
                      !stage.isCurrent else { return }
                model.switchStage(to: stage)
            }
            .disabled(model.isStageLoading)

            if model.isStageLoading {
                ProgressView().controlSize(.mini).padding(.horizontal, 2)
            }
        }
    }
}

/// Top-centre pill shown briefly after a stage blink.
struct StageHUDPill: View {
    let text: String

    var body: some View {
        Text(verbatim: text)
            .font(.system(size: 12, weight: .heavy, design: .rounded))
            .tracking(1.6)
            .padding(.horizontal, 14).padding(.vertical, 6)
            .foregroundStyle(Darkroom.text)
            .background(Capsule().fill(Color.black.opacity(0.72)))
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.18)))
            .shadow(color: .black.opacity(0.5), radius: 10, y: 3)
            .allowsHitTesting(false)
            .transition(.opacity)
    }
}

// MARK: - Image Info popover

struct DIPSInfoButton: View {
    let model: AppModel
    let bundle: ChannelBundle
    let info: DIPSMetadataSummary?

    private var qcLevel: String? {
        guard let sev = info?.denoiseQCSeverity?.lowercased(), !sev.isEmpty else { return nil }
        if sev.contains("fail") || sev.contains("error") || sev.contains("red") { return "fail" }
        if sev.contains("warn") || sev.contains("amber") || sev.contains("yellow") { return "warn" }
        return nil
    }

    var body: some View {
        let isPresented = Binding(get: { model.showProvenancePopover }, set: { model.showProvenancePopover = $0 })
        HStack(spacing: 4) {
            Button { model.showProvenancePopover.toggle() } label: {
                Image(systemName: "info.circle")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Darkroom.secondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Image Info (I)")
            .popover(isPresented: isPresented, arrowEdge: .bottom) {
                DIPSInfoPopoverView(model: model, bundle: bundle, info: info)
            }
            if let level = qcLevel {
                Button { model.showProvenancePopover.toggle() } label: {
                    Text(verbatim: level == "fail" ? "QC FAIL" : "QC WARN")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 5).padding(.vertical, 2)
                        .foregroundStyle(level == "fail" ? Darkroom.clipRed : Darkroom.amber)
                        .background(Capsule().fill((level == "fail" ? Darkroom.clipRed : Darkroom.amber).opacity(0.16)))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(info?.denoiseQCDetail ?? "Denoise QC: \(info?.denoiseQCSeverity ?? "") — click for details")
            }
        }
    }
}

/// Quiet, contextual scientific quality indicator shown in the bottom Inspector bar ONLY when ≥1 `.warning` exists.
struct ScientificQualityPill: View {
    let model: AppModel
    @ViewState private var isHovered = false

    var body: some View {
        let activeWarnings = model.currentScientificQualityWarnings().filter { $0.severity == .warning }
        if activeWarnings.isEmpty {
            EmptyView()
        } else {
            Button {
                model.pendingOpenInfoQCTab = true
                model.showProvenancePopover = true
            } label: {
                HStack(spacing: 4.5) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 10.5, weight: .semibold))
                    Text(verbatim: "QC \(activeWarnings.count)")
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                }
                .foregroundStyle(Darkroom.amber)
                .padding(.horizontal, 8)
                .frame(height: 24)
                .background(
                    RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl)
                        .fill(Darkroom.amber.opacity(isHovered ? 0.20 : 0.13))
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .fixedSize()
            .onHover { isHovered = $0 }
            .help("\(activeWarnings.count) scientific quality warning\(activeWarnings.count == 1 ? "" : "s") — click to inspect in Image Info › QC")
        }
    }
}

private enum InfoPopoverTab: String, CaseIterable, Hashable {
    case overview = "Overview"
    case qc = "QC"
    case metadata = "Metadata"
}

struct DIPSInfoPopoverView: View {
    let model: AppModel
    let bundle: ChannelBundle
    let info: DIPSMetadataSummary?

    @ViewState private var selectedTab: InfoPopoverTab = .overview
    @ViewState private var xyDraftText = ""
    @ViewState private var zDraftText = ""
    @ViewState private var initialXYText = ""
    @ViewState private var initialZText = ""
    @ViewState private var knownRulerUmText = "10"
    @ViewState private var calibrationError: String? = nil
    @FocusState private var isXYFieldFocused: Bool

    // Single-Image Channel QC diagnostics state
    @ViewState private var qcReports: [ChannelQCReport]? = nil
    @ViewState private var isLoadingQC = false
    @ViewState private var qcLoadedKey = ""
    @ViewState private var qcTask: Task<Void, Never>? = nil

    // Searchable Raw Metadata Inspector state
    @ViewState private var rawMetadata: [RawMetadataEntry]? = nil
    @ViewState private var isLoadingMetadata = false
    @ViewState private var metadataLoadedKey = ""
    @ViewState private var metadataTask: Task<Void, Never>? = nil
    @ViewState private var metadataSearchText = ""
    @ViewState private var selectedMetadataSection = "All"

    private var qcKey: String {
        "\(model.loadToken)-\(model.imagePixelGeneration)-\(model.showRaw ? 1 : 0)-\(bundle.physicalSizeXUm ?? -1)"
    }

    private var metadataKey: String {
        "\(model.loadToken)-\(model.imagePixelGeneration)-\(bundle.physicalSizeXUm ?? -1)"
    }

    private var primaryURL: URL {
        if let spatialURL = model.spatialBundle?.bundleURL { return spatialURL }
        if bundle.sourceURLs.count == 1, let only = bundle.sourceURLs.first { return only }
        return bundle.sourceDirectory
    }

    private var revealURLs: [URL] {
        if let spatialURL = model.spatialBundle?.bundleURL { return [spatialURL] }
        let existing = bundle.sourceURLs.filter { FileManager.default.fileExists(atPath: $0.path) }
        if !existing.isEmpty { return existing }
        if FileManager.default.fileExists(atPath: bundle.sourceDirectory.path) { return [bundle.sourceDirectory] }
        return []
    }

    private var activeRulerPxLength: Double? {
        guard let r = model.ruler else { return nil }
        let len = hypot(Double(r.end.x - r.start.x), Double(r.end.y - r.start.y))
        return len > 0.5 ? len : nil
    }

    private var rows: [(String, String)] {
        var out: [(String, String)] = []
        func add(_ k: String, _ v: String?) { if let v, !v.isEmpty { out.append((k, v)) } }
        add("Dimensions", "\(bundle.width) × \(bundle.height) px · \(bundle.channels.count) ch")
        if bundle.sourceURLs.count > 1 {
            add("Files", "\(bundle.sourceURLs.count) files in \(bundle.sourceDirectory.lastPathComponent)")
        }
        if let d = bundle.stackDimensions, d.hasZ || d.hasT {
            var hyper = "Z \(d.sizeZ) · T \(d.sizeT) · C \(d.sizeC)"
            if d.isMIP, let r = d.zProjectionRange {
                hyper += " (Proj Z \(r.lowerBound + 1)–\(r.upperBound + 1))"
            }
            add("Hyperstack", hyper)
        }
        if let info {
            add("Stage", bundle.dipsStages.first(where: \.isCurrent)?.displayName ?? info.stageName)
            add("Projection", info.projectionMethod)
            add("Format", info.tiffFormat)
            add("Objective", info.objective)
            add("Camera", [info.camera, info.binning.map { "bin \($0)" }].compactMap { $0 }.joined(separator: " · "))
            add("Stitch", [info.stitchGrid, info.stitchStrategy, info.stitchQuality].compactMap { $0 }.joined(separator: " · "))
            add("Denoise QC", [info.denoiseQCSeverity, info.denoiseQCDetail].compactMap { $0 }.joined(separator: " — "))
        }
        if !model.maskLayers.isEmpty {
            let activeLayer = model.activeMaskLayer ?? model.maskLayers.first
            let activeCount = activeLayer?.activeObjectCount ?? 0
            if model.maskLayers.count > 1 {
                add("Masks", "\(Fmt.grouped(activeCount)) objects (active) · \(model.maskLayers.count) layers")
            } else if let only = activeLayer {
                let fileSuffix = only.url.map { " · \($0.lastPathComponent)" } ?? ""
                add("Masks", "\(Fmt.grouped(activeCount)) objects\(fileSuffix)")
            }
        } else if let mA = model.spatialMaskA {
            add("Masks", "\(Fmt.grouped(mA.uniqueCellCount)) objects · \(mA.url.lastPathComponent)")
        } else if bundle.hasMaskOverlay || bundle.isLabelMask {
            add("Masks", "\(Fmt.grouped(bundle.maskCellCount)) objects\(bundle.maskURL.map { " · \($0.lastPathComponent)" } ?? "")")
        }
        return out
    }

    private var isXYEdited: Bool {
        xyDraftText.trimmingCharacters(in: .whitespaces) != initialXYText
    }

    private var isZEdited: Bool {
        zDraftText.trimmingCharacters(in: .whitespaces) != initialZText
    }

    private var anisotropicYUm: Double? {
        guard let sx = bundle.physicalSizeXUm, sx.isFinite, sx > 0,
              let sy = bundle.effectivePhysicalSizeYUm, sy.isFinite, sy > 0,
              abs(sy - sx) > sx * 0.001 else {
            return nil
        }
        return sy
    }

    private func syncCalibrationDrafts() {
        let effectiveXY = model.hasManualCalibrationOverride
            ? bundle.physicalSizeXUm
            : (bundle.physicalSizeXUm ?? info?.resolutionXUm)
        let effectiveZ = model.effectivePhysicalSizeZUm
        let formattedXY = effectiveXY.map { String(format: "%.4g", $0) } ?? ""
        let formattedZ = effectiveZ.map { String(format: "%.4g", $0) } ?? ""
        xyDraftText = formattedXY
        zDraftText = formattedZ
        initialXYText = formattedXY
        initialZText = formattedZ
        calibrationError = nil
    }

    private func parseOptionalPositiveDouble(_ raw: String) -> (ok: Bool, value: Double?) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ",", with: ".")
        if trimmed.isEmpty { return (true, nil) }
        guard let v = Double(trimmed), v.isFinite, v > 0 else { return (false, nil) }
        return (true, v)
    }

    private func applyCalibrationDrafts() {
        let xyEdited = isXYEdited
        let zEdited = isZEdited
        guard xyEdited || zEdited else { return }

        let parsedZ = parseOptionalPositiveDouble(zDraftText)
        guard parsedZ.ok else {
            calibrationError = "Enter a positive Z-step spacing (µm) or leave empty."
            return
        }

        if !xyEdited {
            calibrationError = nil
            model.setPhysicalCalibration(
                xUm: bundle.physicalSizeXUm,
                yUm: bundle.effectivePhysicalSizeYUm,
                zSpacingUm: parsedZ.value
            )
            syncCalibrationDrafts()
            return
        }

        let parsedXY = parseOptionalPositiveDouble(xyDraftText)
        guard parsedXY.ok else {
            calibrationError = "Enter a positive XY pixel size (µm/px) or leave empty."
            return
        }
        calibrationError = nil
        model.setPhysicalCalibration(xyUm: parsedXY.value, zSpacingUm: parsedZ.value)
        syncCalibrationDrafts()
    }

    private func applyRulerCalibration() {
        let parsed = parseOptionalPositiveDouble(knownRulerUmText)
        guard parsed.ok, let um = parsed.value else {
            calibrationError = "Enter a positive known ruler length (µm)."
            return
        }
        calibrationError = nil
        model.calibrateFromRuler(knownLengthUm: um)
        syncCalibrationDrafts()
    }

    var body: some View {
        let canReveal = !revealURLs.isEmpty
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("Image Info")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Darkroom.text)
                Spacer()
                Button {
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setString(primaryURL.path, forType: .string)
                    model.flashStatus("Path copied")
                } label: {
                    Label("Copy Path", systemImage: "doc.on.doc")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))

                Button {
                    NSWorkspace.shared.activateFileViewerSelecting(revealURLs)
                } label: {
                    Label("Show in Finder", systemImage: "folder")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .disabled(!canReveal)
            }

            DarkroomSegmentedSwitch(
                options: InfoPopoverTab.allCases.map { (value: $0, title: $0.rawValue) },
                selection: $selectedTab,
                compact: true,
                fill: true
            )

            switch selectedTab {
            case .overview:
                overviewTabContent
            case .qc:
                qcTabContent
            case .metadata:
                metadataTabContent
            }
        }
        .padding(14)
        .frame(width: 410, alignment: .leading)
        .frame(maxHeight: 540, alignment: .top)
        .background(Darkroom.card)
        .onAppear {
            syncCalibrationDrafts()
            if model.pendingOpenInfoQCTab {
                selectedTab = .qc
                model.pendingOpenInfoQCTab = false
                loadQCIfNeeded(force: false)
            } else if model.showCalibrationPopover {
                selectedTab = .overview
                isXYFieldFocused = true
            }
        }
        .onDisappear {
            qcTask?.cancel()
            qcTask = nil
            metadataTask?.cancel()
            metadataTask = nil
        }
        .onChange(of: model.pendingOpenInfoQCTab) { _, openQC in
            if openQC {
                selectedTab = .qc
                model.pendingOpenInfoQCTab = false
                loadQCIfNeeded(force: false)
            }
        }
        .onChange(of: selectedTab) { _, tab in
            if tab == .qc {
                loadQCIfNeeded(force: false)
            } else if tab == .metadata {
                loadMetadataIfNeeded(force: false)
            }
        }
        .onChange(of: qcKey) { _, _ in
            if selectedTab == .qc {
                loadQCIfNeeded(force: true)
            } else {
                qcLoadedKey = ""
            }
            if selectedTab == .metadata {
                loadMetadataIfNeeded(force: true)
            } else {
                metadataLoadedKey = ""
            }
        }
        .onChange(of: model.showCalibrationPopover) { _, showCal in
            if showCal {
                selectedTab = .overview
                isXYFieldFocused = true
            }
        }
        .onChange(of: bundle.physicalSizeXUm) { _, _ in
            syncCalibrationDrafts()
        }
        .onChange(of: bundle.physicalSizeYUm) { _, _ in
            syncCalibrationDrafts()
        }
        .onChange(of: model.effectivePhysicalSizeZUm) { _, _ in
            syncCalibrationDrafts()
        }
        .onChange(of: model.hasManualCalibrationOverride) { _, _ in
            syncCalibrationDrafts()
        }
        .onChange(of: model.loadToken) { _, _ in
            syncCalibrationDrafts()
        }
    }

    // MARK: - Overview Tab

    private var overviewTabContent: some View {
        let selectionProv = model.currentSelectionProvenance()
        let xyEdited = isXYEdited
        let zEdited = isZEdited
        return ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if let prov = selectionProv {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            Text(verbatim: prov.kindBadge)
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .foregroundStyle(Darkroom.secondary)
                            Text(verbatim: prov.title)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(Darkroom.text)
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            Button {
                                ClipboardAndSaveHelper.copyText(
                                    prov.formattedClipboardReport,
                                    status: "Copied measurement provenance for \(prov.title)",
                                    model: model
                                )
                            } label: {
                                Label("Copy provenance", systemImage: "doc.on.doc")
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true))
                            .help("Copy full measurement provenance note to clipboard")
                        }

                        Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 3.5) {
                            ForEach(prov.rows) { row in
                                GridRow {
                                    Text(verbatim: row.label)
                                        .font(.system(size: 10, weight: .medium))
                                        .foregroundStyle(Darkroom.tertiary)
                                    Text(verbatim: row.value)
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(Darkroom.text)
                                        .textSelection(.enabled)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    Rectangle().fill(Darkroom.hairline).frame(height: 1)
                }

                // Full path readout
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.isUnsavedCropWorkspace ? "Source Location (Unsaved Crop)" : "Path")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(Darkroom.tertiary)
                    Text(verbatim: primaryURL.path)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(Darkroom.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Rectangle().fill(Darkroom.hairline).frame(height: 1)

                // Interactive Physical Calibration ("Set Scale…")
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Text("Physical Calibration")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(Darkroom.text)
                        if model.hasManualCalibrationOverride {
                            Text("Manual override")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(Darkroom.amber)
                                .padding(.horizontal, 6).padding(.vertical, 1.5)
                                .background(Capsule().fill(Darkroom.amber.opacity(0.16)))
                                .overlay(Capsule().strokeBorder(Darkroom.amber.opacity(0.38), lineWidth: 0.7))
                        } else if !bundle.hasValidCalibration {
                            Text("Uncalibrated")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(Darkroom.tertiary)
                                .padding(.horizontal, 6).padding(.vertical, 1.5)
                                .background(Capsule().fill(Color.white.opacity(0.06)))
                        }
                        Spacer(minLength: 0)
                        if model.hasManualCalibrationOverride {
                            Button("Reset") {
                                model.resetPhysicalCalibration()
                                syncCalibrationDrafts()
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true))
                            .help("Restore physical pixel size from original file metadata")
                        }
                    }

                    HStack(spacing: 6) {
                        HStack(spacing: 4) {
                            Text("XY (µm/px)")
                                .font(.system(size: 10))
                                .foregroundStyle(Darkroom.tertiary)
                                .fixedSize()
                            TextField("0.108", text: $xyDraftText)
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(Darkroom.text)
                                .darkroomField(height: 24)
                                .frame(width: 72)
                                .focused($isXYFieldFocused)
                                .onSubmit { applyCalibrationDrafts() }
                        }
                        HStack(spacing: 4) {
                            Text("Z (µm)")
                                .font(.system(size: 10))
                                .foregroundStyle(Darkroom.tertiary)
                                .fixedSize()
                            TextField("Z (µm)", text: $zDraftText)
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(Darkroom.text)
                                .darkroomField(height: 24)
                                .frame(width: 64)
                                .onSubmit { applyCalibrationDrafts() }
                        }
                        Spacer(minLength: 0)
                        Button("Apply") {
                            applyCalibrationDrafts()
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, prominent: false))
                        .disabled(!xyEdited && !zEdited)
                        .help("Apply physical XY / Z calibration immediately to scale bar, ROIs, masks, and profiles")
                    }

                    if let sy = anisotropicYUm {
                        Text(verbatim: String(format: "Anisotropic Y: %.4f µm/px (preserved unless XY changed)", sy))
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(Darkroom.tertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if let pxLen = activeRulerPxLength {
                        HStack(spacing: 6) {
                            Text(verbatim: String(format: "From Ruler (%.1f px)", pxLen))
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(Darkroom.secondary)
                                .fixedSize()
                            TextField("Known µm", text: $knownRulerUmText)
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(Darkroom.text)
                                .darkroomField(height: 24)
                                .frame(width: 72)
                                .onSubmit { applyRulerCalibration() }
                            Text("µm")
                                .font(.system(size: 10))
                                .foregroundStyle(Darkroom.tertiary)
                            Spacer(minLength: 0)
                            Button("Calibrate") {
                                applyRulerCalibration()
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true))
                            .help("Set XY pixel size from active ruler length and known physical distance")
                        }
                    }

                    if let err = calibrationError {
                        Text(verbatim: err)
                            .font(.system(size: 10))
                            .foregroundStyle(Darkroom.amber)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Rectangle().fill(Darkroom.hairline).frame(height: 1)

                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 5) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                        GridRow {
                            Text(verbatim: row.0)
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(Darkroom.tertiary)
                            Text(verbatim: row.1)
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(Darkroom.text)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
        }
        .scrollIndicators(.automatic)
    }

    // MARK: - QC Tab (Single-Image Channel Diagnostics)

    @ViewBuilder
    private var qcTabContent: some View {
        let auditWarnings = model.currentScientificQualityWarnings()
        ScrollView {
            VStack(alignment: .leading, spacing: 7) {
                if !auditWarnings.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(auditWarnings) { item in
                            let itemTint = item.severity == .warning ? Darkroom.amber : Darkroom.secondary
                            HStack(alignment: .top, spacing: 6) {
                                Image(systemName: item.severity == .warning ? "exclamationmark.triangle.fill" : "info.circle")
                                    .font(.system(size: 10))
                                    .foregroundStyle(itemTint)
                                    .padding(.top, 1.5)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(verbatim: item.title)
                                        .font(.system(size: 10.5, weight: .semibold))
                                        .foregroundStyle(Darkroom.text)
                                    Text(verbatim: item.detail)
                                        .font(.system(size: 10))
                                        .foregroundStyle(Darkroom.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                Spacer(minLength: 4)
                                if let action = item.action {
                                    Button(action.rawValue) {
                                        if action == .openCalibration {
                                            selectedTab = .overview
                                        }
                                        model.performScientificQualityAction(action)
                                    }
                                    .buttonStyle(DarkroomButtonStyle(compact: true))
                                }
                            }
                            .padding(6.5)
                            .background(RoundedRectangle(cornerRadius: 5).fill(itemTint.opacity(0.08)))
                            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(itemTint.opacity(0.24), lineWidth: 0.7))
                        }
                    }
                }

                if isLoadingQC && qcReports == nil {
                    VStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Analyzing channel SNR, saturation, flatness & chromatic shift…")
                            .font(.system(size: 10.5))
                            .foregroundStyle(Darkroom.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity, minHeight: 140)
                } else if let reports = qcReports, !reports.isEmpty {
                    VStack(alignment: .leading, spacing: 7) {
                        HStack(spacing: 6) {
                            Text(verbatim: "\(reports.count) channel\(reports.count == 1 ? "" : "s") · \(model.showRaw ? "Raw" : "Processed")")
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(Darkroom.secondary)
                            if isLoadingQC {
                                ProgressView().controlSize(.mini).scaleEffect(0.75)
                            }
                            Spacer()
                            Button {
                                copyQCTSV(reports)
                            } label: {
                                Label("Copy QC TSV", systemImage: "doc.on.clipboard")
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true))
                            .help("Copy per-channel QC diagnostics as TSV")
                        }

                        VStack(spacing: 0) {
                            // Header row
                            HStack(spacing: 5) {
                                Text("Channel")
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Text("SNR")
                                    .frame(width: 40, alignment: .trailing)
                                Text("Sat %")
                                    .frame(width: 44, alignment: .trailing)
                                Text("Flat")
                                    .frame(width: 36, alignment: .trailing)
                                Text("Shift")
                                    .frame(width: 56, alignment: .trailing)
                                Text("Status")
                                    .frame(width: 66, alignment: .trailing)
                            }
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Darkroom.tertiary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(Color.black.opacity(0.26))

                            Rectangle().fill(Darkroom.hairline).frame(height: 1)

                            LazyVStack(spacing: 0) {
                                ForEach(Array(reports.enumerated()), id: \.element.id) { idx, r in
                                    let dotColor = qcChannelColor(for: r)
                                    let isHealthy = (r.statusLabel == "Healthy")
                                    let statusTint: Color = isHealthy ? WorkbenchPalette.emerald : Darkroom.amber
                                    let shiftText: String = {
                                        guard let s = r.shiftFromRefPx else { return "Ref" }
                                        if let nm = r.shiftFromRefNm {
                                            return String(format: "%.0f nm", nm)
                                        }
                                        return String(format: "%.1f,%.1f", s.dx, s.dy)
                                    }()
                                    let shiftHelp: String = {
                                        guard let s = r.shiftFromRefPx else { return "Reference channel for lateral shift" }
                                        if let nm = r.shiftFromRefNm {
                                            return String(format: "2D FFT shift: dx %+.2f px, dy %+.2f px (%.0f nm)", s.dx, s.dy, nm)
                                        }
                                        return String(format: "2D FFT shift: dx %+.2f px, dy %+.2f px", s.dx, s.dy)
                                    }()

                                    HStack(spacing: 5) {
                                        HStack(spacing: 5) {
                                            Circle()
                                                .fill(dotColor)
                                                .frame(width: 6.5, height: 6.5)
                                            Text(verbatim: r.label)
                                                .font(.system(size: 10.5, weight: .medium))
                                                .foregroundStyle(Darkroom.text)
                                                .lineLimit(1)
                                                .truncationMode(.tail)
                                        }
                                        .frame(maxWidth: .infinity, alignment: .leading)

                                        Text(verbatim: String(format: "%.1f", r.estimatedSNR))
                                            .font(.system(size: 10.5, design: .monospaced))
                                            .monospacedDigit()
                                            .foregroundStyle(r.estimatedSNR < 3.0 ? Darkroom.amber : Darkroom.text)
                                            .frame(width: 40, alignment: .trailing)

                                        Text(verbatim: r.saturatedPercent < 0.005 ? "0%" : String(format: "%.2f%%", r.saturatedPercent))
                                            .font(.system(size: 10.5, design: .monospaced))
                                            .monospacedDigit()
                                            .foregroundStyle(r.saturatedPercent >= 0.1 ? Darkroom.amber : Darkroom.secondary)
                                            .frame(width: 44, alignment: .trailing)

                                        Text(verbatim: String(format: "%.2f", r.radialVignettingRatio))
                                            .font(.system(size: 10.5, design: .monospaced))
                                            .monospacedDigit()
                                            .foregroundStyle(r.radialVignettingRatio < 0.75 ? Darkroom.amber : Darkroom.secondary)
                                            .frame(width: 36, alignment: .trailing)

                                        Text(verbatim: shiftText)
                                            .font(.system(size: 10, design: .monospaced))
                                            .monospacedDigit()
                                            .foregroundStyle(r.shiftFromRefPx == nil ? Darkroom.tertiary : Darkroom.secondary)
                                            .lineLimit(1)
                                            .frame(width: 56, alignment: .trailing)
                                            .help(shiftHelp)

                                        Text(verbatim: r.statusLabel)
                                            .font(.system(size: 10, weight: .semibold))
                                            .foregroundStyle(statusTint)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 1.5)
                                            .background(Capsule().fill(statusTint.opacity(0.16)))
                                            .frame(width: 66, alignment: .trailing)
                                    }
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 6)

                                    if idx + 1 < reports.count {
                                        Rectangle().fill(Darkroom.hairline).frame(height: 1)
                                    }
                                }
                            }
                        }
                        .background(RoundedRectangle(cornerRadius: 6).fill(Darkroom.well))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Darkroom.hairline))

                        Text("Flat = corner/center 95th pct envelope · Shift measured via 2D FFT phase correlation")
                            .font(.system(size: 10))
                            .foregroundStyle(Darkroom.tertiary)
                    }
                } else {
                    Text("No channel diagnostics available for this dataset.")
                        .font(.system(size: 11))
                        .foregroundStyle(Darkroom.tertiary)
                        .frame(maxWidth: .infinity, minHeight: 120)
                }
            }
        }
        .scrollIndicators(.automatic)
    }

    // MARK: - Metadata Tab (Searchable Raw Tag Inspector)

    @ViewBuilder
    private var metadataTabContent: some View {
        if isLoadingMetadata && rawMetadata == nil {
            VStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Reading TIFF IFDs, OME-XML, ImageJ & HDF5 metadata…")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Darkroom.secondary)
            }
            .frame(maxWidth: .infinity, minHeight: 160)
        } else if let entries = rawMetadata {
            let discoveredSections: [String] = {
                var seen = Set<String>()
                var out: [String] = []
                for e in entries where seen.insert(e.section).inserted {
                    out.append(e.section)
                }
                return out
            }()
            let sectionOptions: [(value: String, title: String)] =
                [(value: "All", title: "All")] + discoveredSections.map { (value: $0, title: $0) }
            let activeSection = (selectedMetadataSection == "All" || discoveredSections.contains(selectedMetadataSection))
                ? selectedMetadataSection
                : "All"
            let q = metadataSearchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let filtered = entries.filter { entry in
                if activeSection != "All" && entry.section != activeSection { return false }
                guard !q.isEmpty else { return true }
                return entry.key.lowercased().contains(q)
                    || entry.value.lowercased().contains(q)
                    || entry.section.lowercased().contains(q)
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    HStack(spacing: 5) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 10))
                            .foregroundStyle(Darkroom.tertiary)
                        TextField("Filter tags, OME-XML, HDF5…", text: $metadataSearchText)
                            .textFieldStyle(.plain)
                            .font(.system(size: 11))
                            .foregroundStyle(Darkroom.text)
                        if !metadataSearchText.isEmpty {
                            Button {
                                metadataSearchText = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 10))
                                    .foregroundStyle(Darkroom.tertiary)
                                    .frame(width: 18, height: 18)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .darkroomField(height: 24)
                    .frame(maxWidth: .infinity)

                    DarkroomPopUp(
                        options: sectionOptions,
                        selection: Binding(
                            get: { activeSection },
                            set: { selectedMetadataSection = $0 }
                        ),
                        compact: true,
                        helpText: "Filter raw metadata by container section"
                    )
                    .fixedSize()

                    Button("Copy All") {
                        copyMetadataTSV(filtered)
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .disabled(filtered.isEmpty)
                    .fixedSize()
                    .help("Copy displayed metadata tags as TSV")
                }

                Text(verbatim: filtered.count == entries.count
                     ? "\(entries.count) metadata tag\(entries.count == 1 ? "" : "s")"
                     : "\(filtered.count) of \(entries.count) tags")
                    .font(.system(size: 10, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(Darkroom.tertiary)

                if filtered.isEmpty {
                    Text(verbatim: q.isEmpty
                         ? "No metadata tags in \(activeSection)."
                         : "No metadata tags match “\(metadataSearchText)”.")
                        .font(.system(size: 11))
                        .foregroundStyle(Darkroom.tertiary)
                        .frame(maxWidth: .infinity, minHeight: 140)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Darkroom.well))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Darkroom.hairline))
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(filtered) { entry in
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 5) {
                                        Text(verbatim: entry.key)
                                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                            .foregroundStyle(Darkroom.secondary)
                                            .textSelection(.enabled)
                                        Spacer(minLength: 4)
                                        if activeSection == "All" {
                                            Text(verbatim: entry.section)
                                                .font(.system(size: 10, weight: .medium))
                                                .foregroundStyle(Darkroom.tertiary)
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 1)
                                                .background(Capsule().fill(Color.white.opacity(0.06)))
                                        }
                                    }
                                    Text(verbatim: entry.value)
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundStyle(Darkroom.text)
                                        .textSelection(.enabled)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                Rectangle().fill(Darkroom.hairline).frame(height: 1)
                            }
                        }
                    }
                    .frame(height: 336)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Darkroom.well))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Darkroom.hairline))
                }
            }
        } else {
            Text("No raw metadata found.")
                .font(.system(size: 11))
                .foregroundStyle(Darkroom.tertiary)
                .frame(maxWidth: .infinity, minHeight: 120)
        }
    }

    // MARK: - Async Loaders & TSV Exports

    private func loadQCIfNeeded(force: Bool) {
        let key = qcKey
        if !force && qcLoadedKey == key && qcReports != nil { return }
        qcTask?.cancel()
        isLoadingQC = true
        let b = bundle
        let useRaw = model.showRaw
        qcTask = Task {
            let workTask = Task.detached(priority: .userInitiated) {
                ImageQCEngine.analyzeBundle(b, useRaw: useRaw)
            }
            let computed = await withTaskCancellationHandler {
                await workTask.value
            } onCancel: {
                workTask.cancel()
            }
            guard !Task.isCancelled else { return }
            qcReports = computed
            qcLoadedKey = key
            isLoadingQC = false
            qcTask = nil
        }
    }

    private func loadMetadataIfNeeded(force: Bool) {
        let key = metadataKey
        if !force && metadataLoadedKey == key && rawMetadata != nil { return }
        metadataTask?.cancel()
        isLoadingMetadata = true
        let b = bundle
        metadataTask = Task {
            let workTask = Task.detached(priority: .userInitiated) {
                ImageQCEngine.dumpRawMetadata(for: b)
            }
            let entries = await withTaskCancellationHandler {
                await workTask.value
            } onCancel: {
                workTask.cancel()
            }
            guard !Task.isCancelled else { return }
            rawMetadata = entries
            metadataLoadedKey = key
            isLoadingMetadata = false
            metadataTask = nil
        }
    }

    private func qcChannelColor(for report: ChannelQCReport) -> Color {
        if let ch = bundle.channels.first(where: { $0.index == report.id }) {
            let rgb = ch.display.representativeRGB()
            return Color(red: Double(rgb.r), green: Double(rgb.g), blue: Double(rgb.b))
        }
        return Darkroom.secondary
    }

    private func copyQCTSV(_ reports: [ChannelQCReport]) {
        var lines = ["Channel\tWavelength_nm\tSNR\tBg_Mode\tBg_Sigma\tSat_Pct\tDynRange_Pct\tFlatness\tShift_dx_px\tShift_dy_px\tShift_nm\tStatus"]
        for r in reports {
            let cols = [
                r.label.replacingOccurrences(of: "\t", with: " "),
                r.wavelengthNm.map(String.init) ?? "",
                String(format: "%.2f", r.estimatedSNR),
                String(format: "%.1f", r.bgMode),
                String(format: "%.2f", r.bgSigma),
                String(format: "%.4f", r.saturatedPercent),
                String(format: "%.2f", r.dynamicRangeUsedPct),
                String(format: "%.3f", r.radialVignettingRatio),
                r.shiftFromRefPx.map { String(format: "%.3f", $0.dx) } ?? "0.000",
                r.shiftFromRefPx.map { String(format: "%.3f", $0.dy) } ?? "0.000",
                r.shiftFromRefNm.map { String(format: "%.1f", $0) } ?? "",
                r.statusLabel,
            ]
            lines.append(cols.joined(separator: "\t"))
        }
        ClipboardAndSaveHelper.copyText(
            lines.joined(separator: "\n") + "\n",
            status: "Copied channel QC diagnostics (\(reports.count) ch, TSV)",
            model: model
        )
    }

    private func copyMetadataTSV(_ entries: [RawMetadataEntry]) {
        var lines = ["Section\tKey\tValue"]
        for e in entries {
            let s = e.section.replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: " ")
            let k = e.key.replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: " ")
            let v = e.value.replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: " ")
            lines.append("\(s)\t\(k)\t\(v)")
        }
        ClipboardAndSaveHelper.copyText(
            lines.joined(separator: "\n") + "\n",
            status: "Copied \(entries.count) metadata tag\(entries.count == 1 ? "" : "s") (TSV)",
            model: model
        )
    }
}

// MARK: - Hyperstack bar (Z / T scrubber + MIP)

struct HyperstackBar: View {
    let model: AppModel
    @ViewState private var showZProjPopover = false

    var body: some View {
        if let d = model.bundle?.stackDimensions, d.hasZ || d.hasT {
            GeometryReader { geo in
                let isBoth = d.hasZ && d.hasT
                let isTight = isBoth || geo.size.width < 760
                HStack(spacing: 8) {
                    CineControls(model: model)
                    if d.hasZ { zControls(d, isTight: isTight, isBoth: isBoth) }
                    if isBoth { Divider().frame(height: 14).overlay(Darkroom.hairline) }
                    if d.hasT { tControls(d, isBoth: isBoth) }
                    if model.isSliceLoading && !model.isMIPComputing {
                        ProgressView().controlSize(.mini)
                    }
                }
                .padding(.horizontal, 10)
                .frame(width: geo.size.width, height: 32, alignment: .leading)
            }
            .frame(height: 32)
            .background(Darkroom.sidebar)
            .overlay(alignment: .top) { Rectangle().fill(Darkroom.hairline).frame(height: 1) }
        }
    }

    @ViewBuilder
    private func zControls(_ d: StackDimensions, isTight: Bool, isBoth: Bool) -> some View {
        HStack(spacing: isBoth ? 4 : 6) {
            Text("Z").font(.system(size: 11, weight: .bold, design: .monospaced)).foregroundStyle(Darkroom.secondary)
            Button { model.stepZ(-1) } label: { Image(systemName: "chevron.left") }
                .disabled(model.isMIPComputing || (!model.isMIP && model.displayZ <= 0))
                .help(model.isMIP ? "Exit projection to previous Z slice ([)" : "Previous Z slice ([)")
            Slider(
                value: Binding(get: { Double(model.displayZ + 1) }, set: { model.setZ(Int($0.rounded()) - 1) }),
                in: 1...Double(max(d.sizeZ, 2)),
                step: 1
            )
            .controlSize(.mini)
            .frame(minWidth: isBoth ? 56 : 90, maxWidth: 240)
            .disabled(model.isMIPComputing)
            Button { model.stepZ(1) } label: { Image(systemName: "chevron.right") }
                .disabled(model.isMIPComputing || (!model.isMIP && model.displayZ >= d.sizeZ - 1))
                .help(model.isMIP ? "Exit projection to next Z slice (])" : "Next Z slice (])")
            Text(verbatim: zReadout(d, omitMicrons: isTight))
                .font(Darkroom.mono)
                .monospacedDigit()
                .foregroundStyle(Darkroom.text)
                .fixedSize()
            HStack(spacing: 2) {
                let slabTag: String = {
                    if let r = model.zProjectionRange {
                        return " Z\(r.lowerBound + 1)–\(r.upperBound + 1)"
                    }
                    return ""
                }()
                let pillTitle = model.isMIP
                    ? "\(model.zProjectionMode.shortLabel)\(slabTag)"
                    : (model.zProjectionRange != nil ? "MIP\(slabTag)" : "MIP")
                DarkroomTogglePill(
                    pillTitle,
                    isOn: model.isMIP,
                    isLoading: model.isMIPComputing,
                    helpText: model.supportsZProjectionModes
                        ? (model.zProjectionRange.map {
                            "\(model.zProjectionMode.rawValue) Z-Projection across Z \($0.lowerBound + 1)–\($0.upperBound + 1) of \(d.sizeZ) (P)"
                        } ?? "\(model.zProjectionMode.rawValue) Z-Projection across all \(d.sizeZ) Z slices (P)")
                        : "Z-Projections require a multi-plane Z-stack"
                ) {
                    model.toggleMIP()
                }
                .disabled(model.isMIPComputing || !model.supportsZProjectionModes)

                Button {
                    showZProjPopover.toggle()
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: showZProjPopover))
                .disabled(model.isMIPComputing || !model.supportsZProjectionModes)
                .help(model.supportsZProjectionModes
                      ? "Choose Z-Projection mode (Max, Mean, Median, Sum, StdDev, Depth Color) & optional substack Z-range"
                      : "Z-Projections require a multi-plane Z-stack")
                .popover(isPresented: $showZProjPopover, arrowEdge: .top) {
                    zProjectionPopoverContent(d)
                }
            }

            if d.sizeZ > 1 {
                Button {
                    model.computeFocusCurveAndJumpToBestZ(jumpToBest: true)
                } label: {
                    HStack(spacing: 4) {
                        if model.isComputingFocusCurve {
                            ProgressView()
                                .controlSize(.mini)
                                .scaleEffect(0.72)
                                .frame(width: 11, height: 11)
                        } else {
                            Image(systemName: "scope")
                                .font(.system(size: 10.5, weight: .medium))
                        }
                        Text("Best Z")
                            .font(.system(size: 10.5, weight: .medium))
                    }
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
                .fixedSize()
                .disabled(model.isComputingFocusCurve || model.isMIPComputing)
                .help("Find sharpest focal plane (Tenengrad focus curve)")

                if let curve = model.cachedFocusCurve, curve.scores.count == d.sizeZ {
                    FocusCurveSparklineView(
                        curve: curve,
                        currentZ: model.displayZ,
                        isMIP: model.isMIP,
                        width: isBoth ? 58 : 82
                    ) { targetZ in
                        model.setZ(targetZ)
                    }
                    .fixedSize()
                }
            }
        }
        .buttonStyle(DarkroomButtonStyle(compact: true))
    }

    @ViewBuilder
    private func zProjectionPopoverContent(_ d: StackDimensions) -> some View {
        let activeRange = model.zProjectionRange ?? 0...(max(0, d.sizeZ - 1))
        let fromZ1 = activeRange.lowerBound + 1
        let toZ1 = activeRange.upperBound + 1

        VStack(alignment: .leading, spacing: 4) {
            Text("Z-Projection Mode")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(Darkroom.tertiary)
                .padding(.bottom, 1)
            ForEach(ZProjectionKind.allCases) { kind in
                let selected = model.isMIP && model.zProjectionMode == kind
                Button {
                    model.setZProjectionMode(kind)
                    showZProjPopover = false
                } label: {
                    HStack {
                        Text(verbatim: kind.rawValue)
                            .font(.system(size: 11, weight: selected ? .semibold : .regular))
                        Spacer(minLength: 8)
                        if selected {
                            Image(systemName: "checkmark")
                                .font(.system(size: 10, weight: .bold))
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: selected))
            }

            if d.sizeZ > 2 {
                Rectangle().fill(Darkroom.hairline).frame(height: 1).padding(.vertical, 3)
                HStack(spacing: 6) {
                    Text("Z Slab")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Darkroom.tertiary)
                    Spacer()
                    Text(verbatim: model.zProjectionRange != nil ? "Z \(fromZ1)–\(toZ1)" : "All Z")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(model.zProjectionRange != nil ? Darkroom.amber : Darkroom.secondary)
                }

                HStack(spacing: 6) {
                    Text("From Z")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Darkroom.secondary)
                        .frame(width: 44, alignment: .leading)
                    Spacer(minLength: 0)
                    Button {
                        let nextLo = max(0, activeRange.lowerBound - 1)
                        model.setZProjectionRange(nextLo...max(nextLo, activeRange.upperBound))
                    } label: {
                        Image(systemName: "minus").font(.system(size: 10, weight: .semibold))
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .disabled(activeRange.lowerBound <= 0)
                    Text(verbatim: "\(fromZ1)")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(Darkroom.text)
                        .frame(minWidth: 26)
                    Button {
                        let nextLo = min(d.sizeZ - 1, activeRange.lowerBound + 1)
                        model.setZProjectionRange(nextLo...max(nextLo, activeRange.upperBound))
                    } label: {
                        Image(systemName: "plus").font(.system(size: 10, weight: .semibold))
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .disabled(activeRange.lowerBound >= d.sizeZ - 1)
                }

                HStack(spacing: 6) {
                    Text("To Z")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Darkroom.secondary)
                        .frame(width: 44, alignment: .leading)
                    Spacer(minLength: 0)
                    Button {
                        let nextHi = max(0, activeRange.upperBound - 1)
                        model.setZProjectionRange(min(activeRange.lowerBound, nextHi)...nextHi)
                    } label: {
                        Image(systemName: "minus").font(.system(size: 10, weight: .semibold))
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .disabled(activeRange.upperBound <= 0)
                    Text(verbatim: "\(toZ1)")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(Darkroom.text)
                        .frame(minWidth: 26)
                    Button {
                        let nextHi = min(d.sizeZ - 1, activeRange.upperBound + 1)
                        model.setZProjectionRange(min(activeRange.lowerBound, nextHi)...nextHi)
                    } label: {
                        Image(systemName: "plus").font(.system(size: 10, weight: .semibold))
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .disabled(activeRange.upperBound >= d.sizeZ - 1)
                }

                if model.zProjectionRange != nil {
                    Button {
                        model.resetZProjectionRange()
                    } label: {
                        Text("Full Z (1–\(d.sizeZ))")
                            .font(.system(size: 10.5, weight: .medium))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, fill: true))
                    .padding(.top, 2)
                }
            }
        }
        .padding(9)
        .frame(width: 196)
        .background(Darkroom.sidebar)
    }

    @ViewBuilder
    private func tControls(_ d: StackDimensions, isBoth: Bool) -> some View {
        HStack(spacing: isBoth ? 4 : 6) {
            Text("T").font(.system(size: 11, weight: .bold, design: .monospaced)).foregroundStyle(Darkroom.secondary)
            Button { model.stepT(-1) } label: { Image(systemName: "chevron.left") }
                .disabled(model.displayT <= 0)
                .help("Previous time frame ({)")
            Slider(
                value: Binding(get: { Double(model.displayT + 1) }, set: { model.setT(Int($0.rounded()) - 1) }),
                in: 1...Double(max(d.sizeT, 2)),
                step: 1
            )
            .controlSize(.mini)
            .frame(minWidth: isBoth ? 56 : 90, maxWidth: 200)
            Button { model.stepT(1) } label: { Image(systemName: "chevron.right") }
                .disabled(model.displayT >= d.sizeT - 1)
                .help("Next time frame (})")
            Text(verbatim: "\(model.displayT + 1) / \(d.sizeT)")
                .font(Darkroom.mono)
                .monospacedDigit()
                .foregroundStyle(Darkroom.text)
                .fixedSize()
        }
        .buttonStyle(DarkroomButtonStyle(compact: true))
    }

    private func zReadout(_ d: StackDimensions, omitMicrons: Bool) -> String {
        if model.isMIP {
            if let r = model.zProjectionRange {
                return "\(model.zProjectionMode.shortLabel) Z \(r.lowerBound + 1)–\(r.upperBound + 1)/\(d.sizeZ)"
            }
            return "\(model.zProjectionMode.shortLabel) of \(d.sizeZ)"
        }
        var s = "\(model.displayZ + 1) / \(d.sizeZ)"
        if !omitMicrons, let dz = model.effectivePhysicalSizeZUm ?? d.spacingZUm, dz.isFinite, dz > 0 {
            s += String(format: "  (%.2f µm)", Double(model.displayZ) * dz)
        }
        return s
    }
}

private struct FocusCurveSparklineView: View {
    let curve: FocusCurveResult
    let currentZ: Int
    let isMIP: Bool
    var width: CGFloat = 82
    let onSelectZ: (Int) -> Void

    var body: some View {
        let count = curve.scores.count
        GeometryReader { geo in
            Canvas { ctx, size in
                guard count >= 2 else { return }
                let padX: CGFloat = 3.0
                let padY: CGFloat = 2.5
                let usableW = max(1.0, size.width - padX * 2.0)
                let usableH = max(1.0, size.height - padY * 2.0)

                func xPos(_ z: Int) -> CGFloat {
                    padX + CGFloat(z) / CGFloat(count - 1) * usableW
                }
                func yPos(_ score: Double) -> CGFloat {
                    let clamped = min(1.0, max(0.0, score.isFinite ? score : 0.0))
                    return size.height - padY - CGFloat(clamped) * usableH
                }

                var strokePath = Path()
                var fillPath = Path()
                for z in 0..<count {
                    let pt = CGPoint(x: xPos(z), y: yPos(curve.scores[z]))
                    if z == 0 {
                        strokePath.move(to: pt)
                        fillPath.move(to: CGPoint(x: pt.x, y: size.height - padY))
                        fillPath.addLine(to: pt)
                    } else {
                        strokePath.addLine(to: pt)
                        fillPath.addLine(to: pt)
                    }
                }
                fillPath.addLine(to: CGPoint(x: xPos(count - 1), y: size.height - padY))
                fillPath.closeSubpath()

                ctx.fill(fillPath, with: .color(Color.white.opacity(0.10)))
                ctx.stroke(strokePath, with: .color(Color.white.opacity(0.65)), style: StrokeStyle(lineWidth: 1.2, lineCap: .round, lineJoin: .round))

                // Current Z slice marker
                if !isMIP && currentZ >= 0 && currentZ < count {
                    let cx = xPos(currentZ)
                    var vline = Path()
                    vline.move(to: CGPoint(x: cx, y: 1.0))
                    vline.addLine(to: CGPoint(x: cx, y: size.height - 1.0))
                    ctx.stroke(vline, with: .color(Color.white.opacity(0.45)), lineWidth: 0.9)
                    let cy = yPos(curve.scores[currentZ])
                    let cDot = CGRect(x: cx - 2.0, y: cy - 2.0, width: 4.0, height: 4.0)
                    ctx.fill(Path(ellipseIn: cDot), with: .color(.white))
                }

                // Best-focus emerald peak dot
                if curve.bestZIndex >= 0 && curve.bestZIndex < count {
                    let bx = xPos(curve.bestZIndex)
                    let by = yPos(curve.scores[curve.bestZIndex])
                    let bDot = CGRect(x: bx - 2.6, y: by - 2.6, width: 5.2, height: 5.2)
                    ctx.stroke(Path(ellipseIn: bDot), with: .color(Color.black.opacity(0.85)), lineWidth: 1.8)
                    ctx.fill(Path(ellipseIn: bDot), with: .color(WorkbenchPalette.emerald))
                }
            }
            .background(RoundedRectangle(cornerRadius: 4).fill(Darkroom.well))
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Darkroom.hairline, lineWidth: 0.6))
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onEnded { value in
                        guard count >= 2, geo.size.width > 1 else { return }
                        let padX: CGFloat = 3.0
                        let usableW = max(1.0, geo.size.width - padX * 2.0)
                        let frac = min(1.0, max(0.0, Double((value.location.x - padX) / usableW)))
                        let targetZ = Int((frac * Double(count - 1)).rounded())
                        onSelectZ(min(max(0, targetZ), count - 1))
                    }
            )
        }
        .frame(width: width, height: 18)
        .help(String(
            format: "Tenengrad focus curve · Best focus Z %d/%d (%.1f× median) · Click any slice to jump",
            curve.bestZIndex + 1,
            count,
            curve.peakToMedianRatio
        ))
    }
}

// MARK: - Cine playback (▶ / ⏸ + Axis + Bounce + fps popover)

struct CineControls: View {
    let model: AppModel
    @ViewState private var showFPSPopover = false

    var body: some View {
        let dims = model.bundle?.stackDimensions
        let hasBoth = (dims?.hasT == true && dims?.hasZ == true)
        let axisLabel = model.effectiveCineAxis.rawValue
        let readout = hasBoth ? "\(axisLabel) · \(model.cineFPS) fps" : "\(model.cineFPS) fps"

        HStack(spacing: 3) {
            Button { model.toggleCine() } label: {
                Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                    .frame(width: 14)
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, active: model.isPlaying))
            .disabled(!model.canPlayCine)
            .help(model.isPlaying
                  ? "Pause \(axisLabel) playback (\\)"
                  : "Play \(axisLabel) at \(model.cineFPS) fps\(model.cineBounce ? " (Bounce)" : "") (\\)")
            Button {
                showFPSPopover.toggle()
            } label: {
                HStack(spacing: 3) {
                    if model.cineBounce {
                        Image(systemName: "arrow.left.and.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Darkroom.amber)
                    }
                    Text(verbatim: readout)
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(Darkroom.secondary)
                }
                .padding(.horizontal, 4)
                .padding(.vertical, 3)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .fixedSize()
            .help("Playback axis, bounce mode, and frame rate")
            .popover(isPresented: $showFPSPopover, arrowEdge: .top) {
                VStack(alignment: .leading, spacing: 6) {
                    if hasBoth {
                        HStack(spacing: 6) {
                            Text("Axis")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(Darkroom.tertiary)
                            Spacer()
                            DarkroomSegmentedSwitch(
                                options: [(CineAxis.time, "T"), (CineAxis.z, "Z")],
                                selection: model.effectiveCineAxis,
                                compact: true,
                                helpText: "Choose whether Cine plays across Time (T) or Depth (Z)"
                            ) { axis in
                                model.setCineAxis(axis)
                            }
                        }
                    }

                    DarkroomSwitchToggle(
                        "Bounce",
                        isOn: Binding(
                            get: { model.cineBounce },
                            set: { model.setCineBounce($0) }
                        ),
                        compact: true,
                        helpText: "Ping-pong playback direction at stack boundaries",
                        fill: true
                    )

                    Rectangle().fill(Darkroom.hairline).frame(height: 1)

                    Text("Playback FPS")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Darkroom.tertiary)

                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 4), GridItem(.flexible(), spacing: 4)], spacing: 4) {
                        ForEach(AppModel.supportedCineFPS, id: \.self) { fps in
                            let selected = (fps == model.cineFPS)
                            Button {
                                model.setCineFPS(fps)
                                showFPSPopover = false
                            } label: {
                                Text(verbatim: "\(fps) fps")
                                    .font(.system(size: 10.5, weight: selected ? .semibold : .regular, design: .monospaced))
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: selected, fill: true))
                        }
                    }
                }
                .padding(9)
                .frame(width: 164)
                .background(Darkroom.sidebar)
            }
        }
    }
}
