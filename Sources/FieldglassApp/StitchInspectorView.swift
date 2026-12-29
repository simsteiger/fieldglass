import AppKit
import SwiftUI
import UniformTypeIdentifiers
import FieldglassCore

// MARK: - DIPS Stitch Graph Optimization & Interactive Pre-Stitch Seam Alignment Inspector

struct StitchInspectorView: View {
    let model: AppModel

    @ViewState private var selectedSeamID: Int?
    @ViewState private var selectedWavelength: Int?
    @ViewState private var viewMode: PreStitchViewMode = .anaglyph
    @ViewState private var highlightOverlap = true
    @ViewState private var curtain: Double = 0.5
    @ViewState private var deltaX: Double = 0
    @ViewState private var deltaY: Double = 0

    @ViewState private var loadedPair: PreStitchSeamPair?
    @ViewState private var resolvedOverlay: DIPSStitchOverlay?
    @ViewState private var loadError: String?
    @ViewState private var isLoadingPair = false
    @ViewState private var previewImage: NSImage?
    @ViewState private var liveMetrics: PreStitchAlignmentMetrics?
    @ViewState private var nominalMetrics: PreStitchAlignmentMetrics?
    @ViewState private var solvedMetrics: PreStitchAlignmentMetrics?
    @ViewState private var loadToken = 0
    @ViewState private var renderToken = 0
    @ViewState private var renderTask: Task<Void, Never>? = nil

    private var overlay: DIPSStitchOverlay? { resolvedOverlay ?? model.bundle?.stitchOverlay }

    private var selectedSeam: DIPSStitchSeam? {
        guard let overlay else { return nil }
        if let id = selectedSeamID, let match = overlay.seams.first(where: { $0.id == id }) {
            return match
        }
        return overlay.worstResidualSeam ?? overlay.worstSeam ?? overlay.seams.first
    }

    private var activeStepX: Double { (selectedSeam?.solvedStepX ?? 0) + deltaX }
    private var activeStepY: Double { (selectedSeam?.solvedStepY ?? 0) + deltaY }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Rectangle().fill(Darkroom.hairline).frame(height: 1)

            if let overlay {
                HStack(spacing: 0) {
                    graphColumn(overlay)
                        .frame(width: 392)
                        .clipped()
                        .background(Darkroom.sidebar)
                    Rectangle().fill(Darkroom.hairline).frame(width: 1)
                    preStitchColumn(overlay)
                        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
                        .clipped()
                        .background(Darkroom.canvas)
                }
            } else {
                Text("No stitching metadata loaded.")
                    .foregroundStyle(Darkroom.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Darkroom.canvas)
        .preferredColorScheme(.dark)
        .onAppear {
            if let overlay {
                let initial = model.inspectedSeamID ?? overlay.worstResidualSeam?.id ?? overlay.worstSeam?.id ?? overlay.seams.first?.id
                selectedSeamID = initial
                if let seam = overlay.seams.first(where: { $0.id == initial }) ?? overlay.seams.first {
                    let waves = PreStitchSeamLoader.availableWavelengths(overlay: overlay, seam: seam)
                    selectedWavelength = waves.first
                    triggerPairLoad(overlay: overlay, seam: seam, wavelength: waves.first)
                }
            }
        }
        .onChange(of: model.inspectedSeamID) { _, newID in
            guard let newID, newID != selectedSeamID, let ov = overlay,
                  let seam = ov.seams.first(where: { $0.id == newID }) else { return }
            selectSeam(seam, in: ov)
        }
        .onChange(of: model.loadToken) { _, _ in
            guard !model.isLoading else { return }
            reloadForActiveBundle()
        }
        .onChange(of: model.isLoading) { _, loading in
            if !loading { reloadForActiveBundle() }
        }
        .onDisappear {
            renderTask?.cancel()
            renderTask = nil
            renderToken += 1
            loadToken += 1
        }
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "point.3.connected.trianglepath.dotted")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(WorkbenchPalette.emerald)
            VStack(alignment: .leading, spacing: 1) {
                Text("DIPS Stitch Graph & Pre-Stitch Inspector")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(Darkroom.text)
                    .lineLimit(1)
                if let ov = overlay {
                    Text(verbatim: String(
                        format: "%d×%d Grid (%d tiles · %d seams) · %@ · %.0f%% overlap · blend %d px · Huber IRLS (%d iter)",
                        ov.gridCols, ov.gridRows, ov.tileCount, ov.seams.count,
                        ov.strategy.uppercased(), ov.overlapPercent, ov.blendWidthPx, ov.irlsIterations
                    ))
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(Darkroom.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help("Huber IRLS (Iteratively Reweighted Least Squares): robust global tile-position solver that down-weights outlier or low-texture seams so one weak overlap cannot distort the stitched mosaic.")
                }
            }
            .frame(minWidth: 0, alignment: .leading)
            .layoutPriority(1)

            Spacer(minLength: 4)

            ViewThatFits(in: .horizontal) {
                headerActions(compact: false, iconOnly: false)
                headerActions(compact: true, iconOnly: false)
                headerActions(compact: true, iconOnly: true)
            }

            WorkbenchWindowTrailingControls(model: model, kind: .stitchInspector, showPin: true, onClose: nil)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(Darkroom.sidebar)
    }

    private func headerActions(compact: Bool, iconOnly: Bool) -> some View {
        HStack(spacing: 6) {
            if let ov = overlay, !ov.seams.isEmpty {
                Button { copySeamsTSV(ov) } label: {
                    if compact || iconOnly {
                        Image(systemName: "doc.on.doc")
                    } else {
                        Label("Copy TSV", systemImage: "doc.on.doc")
                    }
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .fixedSize()
                .help("Copy all seam graph metrics as TSV (Excel / Prism / R)")

                Button { exportSeamsCSV(ov) } label: {
                    if compact || iconOnly {
                        Image(systemName: "tablecells")
                    } else {
                        Label("Export CSV…", systemImage: "tablecells")
                    }
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .fixedSize()
                .help("Export all seam graph metrics as CSV")
            }
            if model.isDIPSStudioInstalled {
                Button {
                    model.openInDIPSStudio(stage: .stitch, singleStageOnly: true)
                } label: {
                    if iconOnly {
                        Image(systemName: "arrow.up.forward.app")
                    } else if compact {
                        Label("Studio", systemImage: "arrow.up.forward.app")
                    } else {
                        Label("DIPS Studio", systemImage: "arrow.up.forward.app")
                    }
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .fixedSize()
                .help("Re-run Stitch in DIPS Studio (full CLI options, batch & remote GPU)")
            }
            if let seam = selectedSeam {
                Button { model.jumpToSeam(seam) } label: {
                    if iconOnly {
                        Image(systemName: "scope")
                    } else if compact {
                        Label("Jump", systemImage: "scope")
                    } else {
                        Label("Jump on Mosaic", systemImage: "scope")
                    }
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .fixedSize()
                .help("Close inspector and zoom to F\(seam.tileA) ↔ F\(seam.tileB) at 200%")
            }
        }
    }

    private func buildSeamsTable(overlay ov: DIPSStitchOverlay, separator sep: String) -> String {
        let header = ["seam_id", "tile_a", "tile_b", "orientation", "confidence", "quality", "measured_step_x", "measured_step_y", "solved_step_x", "solved_step_y", "residual_px"].joined(separator: sep)
        var lines = [header]
        lines.reserveCapacity(ov.seams.count + 1)
        for s in ov.seams {
            lines.append([
                "\(s.id)", "F\(s.tileA)", "F\(s.tileB)", s.orientation,
                String(format: "%.4f", s.confidence), s.qualityBucket,
                String(format: "%.3f", s.measuredStepX), String(format: "%.3f", s.measuredStepY),
                String(format: "%.3f", s.solvedStepX), String(format: "%.3f", s.solvedStepY),
                String(format: "%.4f", s.residualPx)
            ].joined(separator: sep))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private func copySeamsTSV(_ ov: DIPSStitchOverlay) {
        let tsv = buildSeamsTable(overlay: ov, separator: "\t")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(tsv, forType: .string)
        model.flashStatus("Copied \(ov.seams.count) stitch seams (TSV) to clipboard")
    }

    private func exportSeamsCSV(_ ov: DIPSStitchOverlay) {
        let panel = NSSavePanel()
        panel.title = "Export Stitch Seam Metrics CSV"
        panel.allowedContentTypes = [.commaSeparatedText]
        let stem = FilenameSlugifier.slug(from: model.bundle?.title ?? "fieldglass", fallback: "fieldglass")
        panel.nameFieldStringValue = "\(stem)_stitch_seams.csv"
        panel.directoryURL = model.bundle?.sourceDirectory
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let csv = buildSeamsTable(overlay: ov, separator: ",")
        do {
            try csv.write(to: url, atomically: true, encoding: .utf8)
            model.flashStatus("Exported \(ov.seams.count) stitch seams to \(url.lastPathComponent)")
        } catch {
            model.errorMessage = "Failed to export CSV: \(error.localizedDescription)"
        }
    }

    // MARK: - Left Column: Overall Grid & Huber IRLS Graph Optimization

    private func graphColumn(_ ov: DIPSStitchOverlay) -> some View {
        let meanConfAccent: Color = (ov.meanConfidence ?? 1.0) < 0.70 ? WorkbenchPalette.amber : Darkroom.text
        let minConfAccent: Color = {
            guard let c = ov.minConfidence else { return Darkroom.text }
            if c < 0.50 { return WorkbenchPalette.red }
            if c < 0.75 { return WorkbenchPalette.amber }
            return Darkroom.text
        }()
        let meanResidAccent: Color = ov.meanResidualPx >= 2.0 ? WorkbenchPalette.amber : Darkroom.text
        let maxResidAccent: Color = ov.maxResidualPx >= 5.0 ? WorkbenchPalette.red : (ov.maxResidualPx >= 3.0 ? WorkbenchPalette.amber : Darkroom.text)

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Global Grid & Graph Optimization")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Darkroom.secondary)
                Spacer()
                Text("Drift vectors 4×")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(WorkbenchPalette.amber.opacity(0.9))
            }

            StitchGraphCanvas(
                overlay: ov,
                selectedSeamID: selectedSeam?.id,
                onSelectSeam: { selectSeam($0, in: ov) }
            )
            .frame(height: 268)
            .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).fill(Darkroom.canvas))
            .overlay(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).strokeBorder(Darkroom.hairline))

            // Global solver summary metrics
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                metricCard("Mean Conf", ov.meanConfidence.map { String(format: "%.3f", $0) } ?? "—", accent: meanConfAccent)
                metricCard("Min Conf", ov.minConfidence.map { String(format: "%.3f", $0) } ?? "—", accent: minConfAccent)
                metricCard("Solver Mean Δ", String(format: "%.2f px", ov.meanResidualPx), accent: meanResidAccent)
                metricCard("Solver Max Δ", String(format: "%.2f px", ov.maxResidualPx), accent: maxResidAccent)
                metricCard("Tile Size", "\(ov.tileWidthPx)×\(ov.tileHeightPx)", accent: Darkroom.text)
                metricCard("Mosaic Size", "\(Int(ov.mosaicWidthPx.rounded()))×\(Int(ov.mosaicHeightPx.rounded()))", accent: Darkroom.text)
            }

            HStack {
                Text(verbatim: "Seam Graph Edges (\(ov.seams.count))")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Darkroom.secondary)
                Spacer()
                Text("Click a seam to inspect pre-stitch")
                    .font(.system(size: 10))
                    .foregroundStyle(Darkroom.tertiary)
            }

            ScrollView {
                LazyVStack(spacing: 3) {
                    ForEach(ov.seams) { seam in
                        seamRow(seam, isSelected: seam.id == selectedSeam?.id, isWorstConf: seam.id == ov.worstSeam?.id, isWorstResid: seam.id == ov.worstResidualSeam?.id) {
                            selectSeam(seam, in: ov)
                        }
                    }
                }
            }
            .frame(maxHeight: .infinity)
        }
        .padding(12)
    }

    private func metricCard(_ title: String, _ value: String, accent: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: title)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(Darkroom.tertiary)
            Text(verbatim: value)
                .font(.system(size: 11.5, weight: .bold, design: .monospaced))
                .foregroundStyle(accent)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 8).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl).fill(Darkroom.card))
    }

    private func seamRow(_ seam: DIPSStitchSeam, isSelected: Bool, isWorstConf: Bool, isWorstResid: Bool, action: @escaping () -> Void) -> some View {
        let color = WorkbenchPalette.seam(seam.qualityBucket)
        return Button(action: action) {
            HStack(spacing: 7) {
                Circle().fill(color).frame(width: 7, height: 7)
                Text(verbatim: "F\(seam.tileA)↔F\(seam.tileB)")
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundStyle(Darkroom.text)
                    .frame(width: 56, alignment: .leading)
                Text(verbatim: seam.orientation == "vertical" ? "V" : "H")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(Darkroom.secondary)
                    .padding(.horizontal, 4).padding(.vertical, 1)
                    .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusBadge).fill(Color.white.opacity(0.08)))
                    .help(seam.orientation == "vertical"
                          ? "Vertical seam: overlap between left and right neighbor tiles"
                          : "Horizontal seam: overlap between top and bottom neighbor tiles")
                Text(verbatim: String(format: "r %.2f", seam.confidence))
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(color)
                    .help("Normalized cross-correlation (ZNCC r) across the overlap strip (1.00 = identical structure; < 0.70 indicates low texture or drift)")
                Text(verbatim: String(format: "Δ%.2fpx", seam.residualPx))
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(seam.residualPx > 2.5 ? WorkbenchPalette.amber : Darkroom.secondary)
                Spacer(minLength: 0)
                if isWorstConf {
                    badge("min r", WorkbenchPalette.amber)
                } else if isWorstResid {
                    badge("max Δ", WorkbenchPalette.orange)
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl).fill(isSelected ? Color.white.opacity(0.12) : Darkroom.card.opacity(0.55)))
            .overlay(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl).strokeBorder(isSelected ? WorkbenchPalette.emerald.opacity(0.65) : Color.clear, lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func badge(_ text: String, _ color: Color) -> some View {
        Text(verbatim: text)
            .font(.system(size: 10, weight: .bold, design: .monospaced))
            .foregroundStyle(Color.black.opacity(0.88))
            .padding(.horizontal, 5).padding(.vertical, 1.5)
            .background(Capsule().fill(color))
    }

    // MARK: - Right Column: Interactive Pre-Stitch Seam Viewer

    private func preStitchColumn(_ ov: DIPSStitchOverlay) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if let seam = selectedSeam {
                // Toolbar: view mode + wavelength + overlap guides toggle
                HStack(spacing: 8) {
                    Text(verbatim: "Pre-Stitch Overlap · F\(seam.tileA) ↔ F\(seam.tileB)")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Darkroom.secondary)

                    Spacer(minLength: 4)

                    // Mode switcher
                    DarkroomSegmentedSwitch(
                        options: PreStitchViewMode.allCases.map { (value: $0, title: $0.label) },
                        selection: viewMode,
                        compact: true,
                        helpText: "Switch pre-stitch overlap inspection mode (Anaglyph / Curtain / Residual)"
                    ) { next in
                        viewMode = next
                        rerenderPreview()
                    }
                    .fixedSize()

                    // Overlap border highlight toggle
                    DarkroomEyeToggle(
                        isVisible: highlightOverlap,
                        label: "Guides",
                        bordered: true,
                        helpText: highlightOverlap
                            ? "Overlap corridor & feather guides visible — click to hide"
                            : "Show exact overlap corridor border (green) & feather blend zone (amber dashed)"
                    ) {
                        highlightOverlap.toggle()
                        rerenderPreview()
                    }
                }

                // Channel selector pills (when pre-stitch multi-channel tiles exist)
                let waves = PreStitchSeamLoader.availableWavelengths(overlay: ov, seam: seam)
                if !waves.isEmpty {
                    HStack(spacing: 6) {
                        Text("Channel:")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(Darkroom.tertiary)
                        ForEach(waves, id: \.self) { nm in
                            Button {
                                selectedWavelength = nm
                                triggerPairLoad(overlay: ov, seam: seam, wavelength: nm)
                            } label: {
                                HStack(spacing: 4) {
                                    Circle().fill(ChannelLoader.defaultTint(forWavelengthNm: nm, fallbackIndex: 0).color).frame(width: 6, height: 6)
                                    Text(verbatim: "\(nm) nm")
                                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                }
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: selectedWavelength == nm))
                        }
                        Spacer(minLength: 0)
                        if let pair = loadedPair {
                            Text(verbatim: "\(pair.planeA.width)×\(pair.planeA.height) raw pre-stitch tiles")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(Darkroom.tertiary)
                        }
                    }
                }

                // Live Preview Stage
                ZStack {
                    RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard)
                        .fill(Darkroom.canvas)
                        .overlay(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).strokeBorder(Darkroom.hairline))

                    if let img = previewImage {
                        Image(nsImage: img)
                            .resizable()
                            .interpolation(.none)
                            .aspectRatio(contentMode: .fit)
                            .padding(8)
                    } else if isLoadingPair {
                        VStack(spacing: 8) {
                            ProgressView().controlSize(.regular)
                            Text(verbatim: "Loading pre-stitch source tiles F\(seam.tileA) & F\(seam.tileB)…")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(Darkroom.secondary)
                        }
                    } else {
                        VStack(spacing: 8) {
                            Image(systemName: "square.on.square.dashed")
                                .font(.system(size: 28, weight: .light))
                                .foregroundStyle(Darkroom.tertiary)
                            Text(loadError ?? "Pre-stitch source tiles not found next to this mosaic")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(Darkroom.secondary)
                                .multilineTextAlignment(.center)
                            Text("Keep the DIPS _denoised/ or _corrected/ folder alongside _stitched/ to inspect raw tile alignment interactively.")
                                .font(.system(size: 10.5))
                                .foregroundStyle(Darkroom.tertiary)
                                .multilineTextAlignment(.center)
                                .frame(maxWidth: 420)
                            Button {
                                triggerPairLoad(overlay: ov, seam: seam, wavelength: selectedWavelength)
                            } label: {
                                Label("Retry", systemImage: "arrow.clockwise")
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true))
                            .padding(.top, 4)
                            .help("Retry loading pre-stitch source tiles F\(seam.tileA) & F\(seam.tileB)")
                        }
                        .padding(24)
                    }

                    // Top-left mode legend pill
                    if previewImage != nil {
                        VStack {
                            HStack {
                                legendPill(seam: seam)
                                Spacer()
                                if let m = liveMetrics {
                                    telemetryPill(m)
                                }
                            }
                            .padding(10)
                            Spacer()
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                // Interactive Presets + Sliders Panel
                controlsPanel(ov: ov, seam: seam)
            }
        }
        .padding(12)
    }

    private func legendPill(seam: DIPSStitchSeam) -> some View {
        let curtainText: String = seam.orientation == "horizontal"
            ? "▲ F\(seam.tileA) (Tile A)  ━  F\(seam.tileB) (Tile B) ▼"
            : "◀ F\(seam.tileA) (Tile A)  ┃  F\(seam.tileB) (Tile B) ▶"
        let content: String = switch viewMode {
        case .anaglyph: "Cyan = F\(seam.tileA)  ·  Magenta = F\(seam.tileB)  ·  White = Aligned"
        case .curtain:  curtainText
        case .residual: "Blue = F\(seam.tileA) > F\(seam.tileB)  ·  Black = Match  ·  Orange = F\(seam.tileB) > F\(seam.tileA)"
        }
        return Text(verbatim: content)
            .font(.system(size: 10, weight: .semibold, design: .monospaced))
            .foregroundStyle(Darkroom.text)
            .padding(.horizontal, 9).padding(.vertical, 4)
            .background(Capsule().fill(Color.black.opacity(0.76)))
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.16)))
    }

    private func telemetryPill(_ m: PreStitchAlignmentMetrics) -> some View {
        let color: Color = m.zncc >= 0.85 ? WorkbenchPalette.emerald : (m.zncc >= 0.65 ? WorkbenchPalette.amber : WorkbenchPalette.red)
        return HStack(spacing: 8) {
            Text(verbatim: String(format: "ZNCC r = %.3f", m.zncc))
                .foregroundStyle(color)
                .help("Zero-mean normalized cross-correlation (ZNCC r) in the tile overlap region: 1.000 = perfect structural alignment, 0 = uncorrelated")
            Text(verbatim: String(format: "MAE %.3f", m.meanAbsError))
                .foregroundStyle(Darkroom.secondary)
                .help("Mean Absolute Error (MAE) of normalized pixel intensities across the overlap corridor: lower values indicate tighter tile agreement")
            Text(verbatim: "\(m.overlapWidth)×\(m.overlapHeight) px")
                .foregroundStyle(Darkroom.tertiary)
        }
        .font(.system(size: 10, weight: .bold, design: .monospaced))
        .padding(.horizontal, 9).padding(.vertical, 4)
        .background(Capsule().fill(Color.black.opacity(0.80)))
        .overlay(Capsule().strokeBorder(color.opacity(0.45)))
    }

    private func controlsPanel(ov: DIPSStitchOverlay, seam: DIPSStitchSeam) -> some View {
        let pair = loadedPair
        let nomDx = (pair?.nominalStepX ?? seam.solvedStepX) - seam.solvedStepX
        let nomDy = (pair?.nominalStepY ?? seam.solvedStepY) - seam.solvedStepY
        let measDx = seam.measuredStepX - seam.solvedStepX
        let measDy = seam.measuredStepY - seam.solvedStepY
        let deltaLimit = Self.computeDeltaLimit(nomDx: nomDx, nomDy: nomDy, measDx: measDx, measDy: measDy)

        let isNominal = abs(deltaX - nomDx) <= 0.26 && abs(deltaY - nomDy) <= 0.26
        let isMeasured = abs(deltaX - measDx) <= 0.26 && abs(deltaY - measDy) <= 0.26
        let isSolved = abs(deltaX) < 0.25 && abs(deltaY) < 0.25
        let hasCustomShift = abs(deltaX) > 0.05 || abs(deltaY) > 0.05

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("Alignment Sandbox (Preview Only)")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Darkroom.secondary)
                Spacer(minLength: 4)
                if hasCustomShift {
                    Button("Reset (0, 0)") {
                        deltaX = 0
                        deltaY = 0
                        rerenderPreview()
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
                    .fixedSize()
                    .disabled(pair == nil)
                    .help("Reset preview shift offsets back to (0, 0) solved alignment")
                }
            }

            // 1-click alignment preset buttons (compact labels — zero overflow at 940w!)
            HStack(spacing: 6) {
                Text("Preset:")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Darkroom.secondary)

                Button {
                    deltaX = clampDelta(nomDx, limit: deltaLimit)
                    deltaY = clampDelta(nomDy, limit: deltaLimit)
                    rerenderPreview()
                } label: {
                    Text("Nominal")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: isNominal && !isSolved))
                .disabled(pair == nil)
                .help("Set Tile B to its un-registered nominal microscope grid position")

                Button {
                    deltaX = clampDelta(measDx, limit: deltaLimit)
                    deltaY = clampDelta(measDy, limit: deltaLimit)
                    rerenderPreview()
                } label: {
                    Text("Pairwise")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: isMeasured && !isSolved))
                .disabled(pair == nil)
                .help("Set Tile B to the raw pairwise correlation offset before graph optimization")

                Button {
                    deltaX = 0
                    deltaY = 0
                    rerenderPreview()
                } label: {
                    Text("Graph (DIPS)")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: isSolved))
                .disabled(pair == nil)
                .help("Snap Tile B to the globally consistent Huber IRLS solution")

                Spacer(minLength: 4)

                if let nm = nominalMetrics, let sm = solvedMetrics {
                    Text(verbatim: String(format: "r %.2f → %.2f", nm.zncc, sm.zncc))
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(sm.zncc >= nm.zncc ? WorkbenchPalette.emerald : WorkbenchPalette.amber)
                        .lineLimit(1)
                        .help(String(format: "Nominal ZNCC r = %.3f → Graph-Solved ZNCC r = %.3f", nm.zncc, sm.zncc))
                }
            }

            // ΔX / ΔY interactive alignment sliders
            HStack(spacing: 14) {
                shiftSlider(
                    axis: "ΔX",
                    stepValue: activeStepX,
                    delta: Binding(
                        get: { deltaX },
                        set: { deltaX = $0; rerenderPreview() }
                    ),
                    limit: deltaLimit,
                    disabled: pair == nil
                )
                shiftSlider(
                    axis: "ΔY",
                    stepValue: activeStepY,
                    delta: Binding(
                        get: { deltaY },
                        set: { deltaY = $0; rerenderPreview() }
                    ),
                    limit: deltaLimit,
                    disabled: pair == nil
                )
            }

            if viewMode == .curtain {
                HStack(spacing: 8) {
                    Text("Curtain")
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(WorkbenchPalette.gold)
                        .frame(width: 52, alignment: .leading)
                    Slider(
                        value: Binding(get: { curtain }, set: { curtain = $0; rerenderPreview() }),
                        in: 0.05...0.95
                    )
                    .controlSize(.small)
                    Text(verbatim: "\(Int((curtain * 100).rounded()))%")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(Darkroom.secondary)
                        .frame(width: 38, alignment: .trailing)
                }
            }

            // Compact step vector comparison footer
            HStack(spacing: 10) {
                Text(verbatim: String(format: "Meas: (%+.1f, %+.1f) px", seam.measuredStepX, seam.measuredStepY))
                    .lineLimit(1).minimumScaleFactor(0.85)
                Text(verbatim: String(format: "Solved: (%+.1f, %+.1f) px", seam.solvedStepX, seam.solvedStepY))
                    .lineLimit(1).minimumScaleFactor(0.85)
                Text(verbatim: String(format: "Resid: %.2f px", seam.residualPx))
                    .foregroundStyle(seam.residualPx < 2 ? WorkbenchPalette.emerald : WorkbenchPalette.amber)
                    .lineLimit(1).minimumScaleFactor(0.85)
                Spacer(minLength: 0)
            }
            .font(.system(size: 10, design: .monospaced))
            .foregroundStyle(Darkroom.tertiary)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).fill(Darkroom.card))
        .overlay(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).strokeBorder(Darkroom.hairline))
    }

    private func shiftSlider(axis: String, stepValue: Double, delta: Binding<Double>, limit: Double, disabled: Bool) -> some View {
        let step: Double = 0.5
        let snappedDelta = Binding<Double>(
            get: { delta.wrappedValue },
            set: { val in
                let rounded = (val / step).rounded() * step
                delta.wrappedValue = min(limit, max(-limit, rounded))
            }
        )
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                Text(verbatim: axis)
                    .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(Darkroom.text)
                Text(verbatim: String(format: "%+.1f px  (step %.1f)", delta.wrappedValue, stepValue))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(abs(delta.wrappedValue) < 0.05 ? WorkbenchPalette.emerald : WorkbenchPalette.amber)
                Spacer(minLength: 0)
                Button("−1") { delta.wrappedValue = clampDelta(delta.wrappedValue - 1, limit: limit) }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .disabled(disabled)
                Button("+1") { delta.wrappedValue = clampDelta(delta.wrappedValue + 1, limit: limit) }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .disabled(disabled)
            }
            Slider(value: snappedDelta, in: -limit...limit)
                .controlSize(.small)
                .disabled(disabled)
        }
        .frame(maxWidth: .infinity)
    }

    private static func computeDeltaLimit(nomDx: Double, nomDy: Double, measDx: Double, measDy: Double) -> Double {
        let peak = max(abs(nomDx), abs(nomDy), abs(measDx), abs(measDy))
        return max(45.0, ceil(peak / 5.0) * 5.0 + 10.0)
    }

    private func clampDelta(_ v: Double, limit: Double) -> Double {
        min(limit, max(-limit, (v * 2).rounded() / 2))
    }

    private func reloadForActiveBundle() {
        renderTask?.cancel()
        renderTask = nil
        renderToken += 1
        loadToken += 1
        resolvedOverlay = nil
        loadedPair = nil
        previewImage = nil
        liveMetrics = nil
        nominalMetrics = nil
        solvedMetrics = nil
        isLoadingPair = false
        loadError = nil
        selectedSeamID = nil
        if let ov = model.bundle?.stitchOverlay {
            let target = ov.worstResidualSeam ?? ov.worstSeam ?? ov.seams.first
            if let target {
                selectSeam(target, in: ov)
            }
        }
    }

    // MARK: - Selection & Async Tile Loading

    private func selectSeam(_ seam: DIPSStitchSeam, in ov: DIPSStitchOverlay) {
        selectedSeamID = seam.id
        model.inspectedSeamID = seam.id
        deltaX = 0
        deltaY = 0
        let waves = PreStitchSeamLoader.availableWavelengths(overlay: ov, seam: seam)
        let nm = (selectedWavelength.flatMap { waves.contains($0) ? $0 : nil }) ?? waves.first
        selectedWavelength = nm
        triggerPairLoad(overlay: ov, seam: seam, wavelength: nm)
    }

    private func triggerPairLoad(overlay: DIPSStitchOverlay, seam: DIPSStitchSeam, wavelength: Int?) {
        renderTask?.cancel()
        renderTask = nil
        renderToken += 1
        loadToken += 1
        let token = loadToken
        isLoadingPair = true
        loadError = nil
        loadedPair = nil
        previewImage = nil
        liveMetrics = nil
        nominalMetrics = nil
        solvedMetrics = nil

        let firstURL = model.bundle?.sourceURLs.first
        Task {
            let result = await Task.detached(priority: .userInitiated) { () -> (DIPSStitchOverlay, Result<(PreStitchSeamPair, PreStitchAlignmentMetrics, PreStitchAlignmentMetrics), any Error>) in
                var activeOverlay = overlay
                var activeWavelength = wavelength
                if activeOverlay.tiles.allSatisfy({ $0.sourceURLs.isEmpty }), let firstURL {
                    activeOverlay = DIPSPipeline.populatePreStitchSources(for: activeOverlay, near: firstURL)
                    if activeWavelength == nil {
                        activeWavelength = PreStitchSeamLoader.availableWavelengths(overlay: activeOverlay, seam: seam).first
                    }
                }
                let loaded = Result {
                    let pair = try PreStitchSeamLoader.loadPair(overlay: activeOverlay, seam: seam, wavelengthNm: activeWavelength)
                    let nom = PreStitchSeamLoader.evaluateAlignment(pair: pair, stepX: pair.nominalStepX, stepY: pair.nominalStepY)
                    let sol = PreStitchSeamLoader.evaluateAlignment(pair: pair, stepX: seam.solvedStepX, stepY: seam.solvedStepY)
                    return (pair, nom, sol)
                }
                return (activeOverlay, loaded)
            }.value
            guard token == loadToken else { return }
            if result.0.tiles.contains(where: { !$0.sourceURLs.isEmpty }) {
                resolvedOverlay = result.0
                if selectedWavelength == nil {
                    selectedWavelength = PreStitchSeamLoader.availableWavelengths(overlay: result.0, seam: seam).first
                }
            }
            isLoadingPair = false
            switch result.1 {
            case .success(let loaded):
                let (pair, nom, sol) = loaded
                loadedPair = pair
                nominalMetrics = nom
                solvedMetrics = sol
                rerenderPreview()
            case .failure:
                loadError = "Pre-stitch source files for F\(seam.tileA) & F\(seam.tileB) were not found next to this mosaic."
            }
        }
    }

    private func rerenderPreview() {
        guard let pair = loadedPair, let ov = overlay else { return }
        let sx = activeStepX
        let sy = activeStepY
        let mode = viewMode
        let curt = curtain
        let hl = highlightOverlap
        let blendW = ov.blendWidthPx
        renderToken += 1
        let myToken = renderToken
        renderTask?.cancel()
        renderTask = Task {
            let worker = Task.detached(priority: .userInitiated) { () -> (PreStitchAlignmentMetrics, CGImage?)? in
                if Task.isCancelled { return nil }
                let metrics = PreStitchSeamLoader.evaluateAlignment(pair: pair, stepX: sx, stepY: sy)
                if Task.isCancelled { return nil }
                let cg = PreStitchSeamLoader.renderPreview(
                    pair: pair,
                    stepX: sx,
                    stepY: sy,
                    mode: mode,
                    curtain: curt,
                    highlightOverlap: hl,
                    blendWidthPx: blendW,
                    maxEdge: 680
                )
                if Task.isCancelled { return nil }
                return (metrics, cg)
            }
            let rendered = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard !Task.isCancelled, myToken == renderToken, let (metrics, cg) = rendered else { return }
            liveMetrics = metrics
            if let cg {
                previewImage = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            }
        }
    }
}

// MARK: - Interactive Global Grid & Huber IRLS Graph Optimization Canvas

private struct StitchGraphCanvas: View {
    let overlay: DIPSStitchOverlay
    let selectedSeamID: Int?
    let onSelectSeam: (DIPSStitchSeam) -> Void

    var body: some View {
        GeometryReader { geo in
            let pad: CGFloat = 20
            let availW = max(1, geo.size.width - pad * 2)
            let availH = max(1, geo.size.height - pad * 2)
            let mosaicW = max(1, overlay.mosaicWidthPx)
            let mosaicH = max(1, overlay.mosaicHeightPx)
            let scale = min(availW / mosaicW, availH / mosaicH)
            let originX = pad + (availW - mosaicW * scale) * 0.5
            let originY = pad + (availH - mosaicH * scale) * 0.5

            let mapPt: (Double, Double) -> CGPoint = { x, y in
                CGPoint(x: originX + x * scale, y: originY + y * scale)
            }

            let tileByID = Dictionary(uniqueKeysWithValues: overlay.tiles.map { ($0.id, $0) })
            let driftExaggeration = 4.0

            ZStack(alignment: .topLeading) {
                Canvas { ctx, _ in
                    // 1. Nominal tile footprints (dashed) + Graph-Optimized solved tile footprints
                    for tile in overlay.tiles {
                        let nomRect = CGRect(
                            x: originX + tile.nominalX * scale,
                            y: originY + tile.nominalY * scale,
                            width: Double(overlay.tileWidthPx) * scale,
                            height: Double(overlay.tileHeightPx) * scale
                        )
                        ctx.stroke(
                            Path(nomRect),
                            with: .color(.white.opacity(0.14)),
                            style: StrokeStyle(lineWidth: 0.8, dash: [3, 3])
                        )

                        let solvedRect = CGRect(
                            x: originX + tile.solvedX * scale,
                            y: originY + tile.solvedY * scale,
                            width: Double(overlay.tileWidthPx) * scale,
                            height: Double(overlay.tileHeightPx) * scale
                        )
                        ctx.fill(Path(solvedRect), with: .color(Darkroom.card.opacity(0.75)))
                        ctx.stroke(Path(solvedRect), with: .color(.white.opacity(0.32)), lineWidth: 1)
                    }

                    // 2. Overlap corridors highlighted subtly inside the graph view
                    for seam in overlay.seams where seam.hasOverlapRect {
                        let isSel = seam.id == selectedSeamID
                        let ovRect = CGRect(
                            x: originX + seam.overlapX * mosaicW * scale,
                            y: originY + seam.overlapY * mosaicH * scale,
                            width: seam.overlapW * mosaicW * scale,
                            height: seam.overlapH * mosaicH * scale
                        )
                        let c = WorkbenchPalette.seam(seam.qualityBucket)
                        ctx.fill(Path(ovRect), with: .color(c.opacity(isSel ? 0.36 : 0.14)))
                    }

                    // 3. Graph edges between tile centers
                    for seam in overlay.seams {
                        guard let tA = tileByID[seam.tileA], let tB = tileByID[seam.tileB] else { continue }
                        let cA = mapPt(tA.solvedX + Double(overlay.tileWidthPx) * 0.5, tA.solvedY + Double(overlay.tileHeightPx) * 0.5)
                        let cB = mapPt(tB.solvedX + Double(overlay.tileWidthPx) * 0.5, tB.solvedY + Double(overlay.tileHeightPx) * 0.5)
                        let isSel = seam.id == selectedSeamID
                        let edgeColor = WorkbenchPalette.seam(seam.qualityBucket)

                        var path = Path()
                        path.move(to: cA)
                        path.addLine(to: cB)
                        if isSel {
                            ctx.stroke(path, with: .color(.white.opacity(0.95)), style: StrokeStyle(lineWidth: 5, lineCap: .round))
                        }
                        ctx.stroke(path, with: .color(edgeColor), style: StrokeStyle(lineWidth: isSel ? 2.6 : 1.8, lineCap: .round))
                    }

                    // 4. Exaggerated drift arrows (Nominal center → Graph-Solved center)
                    for tile in overlay.tiles {
                        let nomC = mapPt(tile.nominalX + Double(overlay.tileWidthPx) * 0.5, tile.nominalY + Double(overlay.tileHeightPx) * 0.5)
                        let dx = tile.shiftFromNominalX * driftExaggeration * scale
                        let dy = tile.shiftFromNominalY * driftExaggeration * scale
                        let tip = CGPoint(x: nomC.x + dx, y: nomC.y + dy)
                        if hypot(dx, dy) > 1.5 {
                            var arrow = Path()
                            arrow.move(to: nomC)
                            arrow.addLine(to: tip)
                            ctx.stroke(arrow, with: .color(WorkbenchPalette.amber.opacity(0.92)), style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                            let dot = CGRect(x: tip.x - 2.5, y: tip.y - 2.5, width: 5, height: 5)
                            ctx.fill(Path(ellipseIn: dot), with: .color(WorkbenchPalette.amber))
                        }
                    }
                }

                // 5. Tile labels (F0..F8) + net shift readout
                ForEach(overlay.tiles) { tile in
                    let center = mapPt(tile.solvedX + Double(overlay.tileWidthPx) * 0.5, tile.solvedY + Double(overlay.tileHeightPx) * 0.5)
                    VStack(spacing: 0) {
                        Text(verbatim: "F\(tile.id)")
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                            .foregroundStyle(Darkroom.text)
                        Text(verbatim: String(format: "%+.0f,%+.0f", tile.shiftFromNominalX, tile.shiftFromNominalY))
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(Darkroom.tertiary)
                    }
                    .padding(.horizontal, 4).padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusBadge).fill(Color.black.opacity(0.65)))
                    .position(x: center.x, y: center.y)
                    .allowsHitTesting(false)
                }

                // 6. Clickable edge midpoint hit-targets
                ForEach(overlay.seams) { seam in
                    if let tA = tileByID[seam.tileA], let tB = tileByID[seam.tileB] {
                        let cA = mapPt(tA.solvedX + Double(overlay.tileWidthPx) * 0.5, tA.solvedY + Double(overlay.tileHeightPx) * 0.5)
                        let cB = mapPt(tB.solvedX + Double(overlay.tileWidthPx) * 0.5, tB.solvedY + Double(overlay.tileHeightPx) * 0.5)
                        let mid = CGPoint(x: (cA.x + cB.x) * 0.5, y: (cA.y + cB.y) * 0.5)
                        let isSel = seam.id == selectedSeamID
                        Button { onSelectSeam(seam) } label: {
                            Text(verbatim: String(format: "%.2f", seam.confidence))
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .foregroundStyle(isSel ? Color.black : Darkroom.text)
                                .padding(.horizontal, 4).padding(.vertical, 1.5)
                                .background(Capsule().fill(isSel ? WorkbenchPalette.emerald : Color.black.opacity(0.82)))
                                .overlay(Capsule().strokeBorder(WorkbenchPalette.seam(seam.qualityBucket), lineWidth: 1))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .position(x: mid.x, y: mid.y)
                        .help("Select seam F\(seam.tileA) ↔ F\(seam.tileB) (Δ\(String(format: "%.2f", seam.residualPx)) px)")
                    }
                }
            }
        }
    }
}
