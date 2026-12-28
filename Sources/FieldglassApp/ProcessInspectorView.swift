import AppKit
import SwiftUI
import UniformTypeIdentifiers
import FieldglassCore

// MARK: - DIPS Process Correction Investigator (FFC & Chromatic Aberration · Per-Tile + Final Stitch)

enum ProcessVectorMode: String, CaseIterable, Identifiable {
    case off = "Off"
    case chromatic = "CA"
    case stitching = "Stitch"
    var id: String { rawValue }
}

struct ProcessInspectorView: View {
    let model: AppModel
    var initialVectorMode: ProcessVectorMode? = nil

    @ViewState private var context: ProcessExperimentContext?
    @ViewState private var isDiscovering = false
    @ViewState private var selectedTileID: Int?
    @ViewState private var analysis: ProcessTileAnalysis?
    @ViewState private var tileCache: [Int: ProcessTileAnalysis] = [:]
    @ViewState private var isAnalyzing = false
    @ViewState private var isBatchRunning = false
    @ViewState private var batchProgress = ""
    @ViewState private var batchGen = 0
    @ViewState private var errorText: String?

    @ViewState private var viewMode: ProcessViewMode = .curtain
    @ViewState private var sliderValue: Double = 0.5
    @ViewState private var selectedWavelength: Int? = nil   // nil = All Colors (Composite)
    @ViewState private var vectorMode: ProcessVectorMode = .chromatic
    @ViewState private var userPickedVectorMode = false
    @ViewState private var previewImage: CGImage?
    @ViewState private var isBlinking = false
    @ViewState private var blinkToken = 0
    @ViewState private var renderToken = 0
    @ViewState private var renderTask: Task<Void, Never>? = nil

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Rectangle().fill(Darkroom.hairline).frame(height: 1)
            if let ctx = context {
                HStack(spacing: 0) {
                    leftInspector(ctx: ctx)
                        .frame(width: 368)
                        .clipped()
                    Rectangle().fill(Darkroom.hairline).frame(width: 1)
                    rightStage(ctx: ctx)
                        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
                        .clipped()
                }
            } else if isDiscovering {
                VStack(spacing: 12) {
                    ProgressView().controlSize(.regular)
                    Text("Scanning raw & corrected DIPS tiles…")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Darkroom.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                emptyState
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Darkroom.sidebar)
        .preferredColorScheme(.dark)
        .onAppear { bootstrap() }
        .onChange(of: model.loadToken) { _, _ in
            guard !model.isLoading else { return }
            bootstrap()
        }
        .onChange(of: model.isLoading) { _, loading in
            if !loading { bootstrap() }
        }
        .onChange(of: viewMode) { renderCurrent() }
        .onChange(of: sliderValue) {
            if !isBlinking { renderCurrent() }
        }
        .onChange(of: selectedWavelength) { renderCurrent() }
        .onDisappear {
            isBlinking = false
            batchGen += 1
            isBatchRunning = false
            batchProgress = ""
            renderTask?.cancel()
            renderTask = nil
            renderToken += 1
        }
    }

    // MARK: - Header

    private var exportableTileAnalyses: [ProcessTileAnalysis] {
        if !tileCache.isEmpty {
            return tileCache.values.sorted { $0.tile.id < $1.tile.id }
        }
        return analysis.map { [$0] } ?? []
    }

    private func formatTableCell(_ raw: String, separator sep: String) -> String {
        if sep == "," {
            if raw.contains(",") || raw.contains("\"") || raw.contains("\n") || raw.contains("\r") {
                return "\"" + raw.replacingOccurrences(of: "\"", with: "\"\"") + "\""
            }
            return raw
        }
        return raw
            .replacingOccurrences(of: "\t", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
    }

    private func buildProcessMetricsTable(separator sep: String) -> String {
        let header = [
            "tile", "wavelength_nm", "channel", "shift_x_px", "shift_y_px",
            "shift_mag_px", "max_corner_shift_px", "scale_change_pct",
            "center_gain", "corner_gain", "corner_to_center_ratio", "ffc_fit_r2", "dark_offset"
        ].joined(separator: sep)
        var lines = [header]
        for tileAnalysis in exportableTileAnalyses {
            for m in tileAnalysis.metrics {
                lines.append([
                    formatTableCell(tileAnalysis.tile.label, separator: sep),
                    "\(m.wavelengthNm)",
                    formatTableCell(m.label, separator: sep),
                    String(format: "%.4f", m.shiftX),
                    String(format: "%.4f", m.shiftY),
                    String(format: "%.4f", m.shiftMagnitudePx),
                    String(format: "%.4f", m.maxCornerShiftPx),
                    String(format: "%.4f", m.scaleChangePercent),
                    String(format: "%.4f", m.centerGain),
                    String(format: "%.4f", m.cornerGain),
                    String(format: "%.4f", m.cornerToCenterRatio),
                    String(format: "%.4f", m.ffcFitR2),
                    String(format: "%.2f", m.estimatedDarkOffset)
                ].joined(separator: sep))
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private func copyProcessMetricsTSV() {
        let analyses = exportableTileAnalyses
        guard !analyses.isEmpty else { return }
        let tsv = buildProcessMetricsTable(separator: "\t")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(tsv, forType: .string)
        model.flashStatus("Copied CA & FFC metrics for \(analyses.count) tile\(analyses.count == 1 ? "" : "s") (TSV)")
    }

    private func exportProcessMetricsCSV() {
        let analyses = exportableTileAnalyses
        guard !analyses.isEmpty else { return }
        let panel = NSSavePanel()
        panel.title = "Export DIPS Process CA & FFC Metrics CSV"
        panel.allowedContentTypes = [.commaSeparatedText]
        let stem = FilenameSlugifier.slug(from: context?.experimentName ?? model.bundle?.title ?? "fieldglass", fallback: "fieldglass")
        panel.nameFieldStringValue = "\(stem)_process_qc.csv"
        panel.directoryURL = model.bundle?.sourceDirectory
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let csv = buildProcessMetricsTable(separator: ",")
        do {
            try csv.write(to: url, atomically: true, encoding: .utf8)
            model.flashStatus("Exported CA & FFC metrics to \(url.lastPathComponent)")
        } catch {
            model.errorMessage = "Failed to export CSV: \(error.localizedDescription)"
        }
    }

    private var headerBar: some View {
        let hasExportData = !exportableTileAnalyses.isEmpty
        return HStack(spacing: 8) {
            Image(systemName: "wand.and.rays")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(WorkbenchPalette.emerald)
            VStack(alignment: .leading, spacing: 1) {
                Text("Process QC Investigator")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(Darkroom.text)
                    .lineLimit(1)
                if let ctx = context {
                    Text(verbatim: "\(ctx.experimentName) · FFC & CA · \(ctx.tiles.count) tile\(ctx.tiles.count == 1 ? "" : "s")\(ctx.stitchTile != nil ? " + Final Stitch" : "")")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(Darkroom.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .frame(minWidth: 0, alignment: .leading)
            Spacer(minLength: 6)
            if let ctx = context, ctx.tiles.count > 1 {
                if isBatchRunning {
                    HStack(spacing: 5) {
                        ProgressView().controlSize(.mini)
                        Text(verbatim: batchProgress.isEmpty ? "Analyzing…" : batchProgress)
                            .font(.system(size: 10.5, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(Darkroom.secondary)
                        Button("Cancel") {
                            batchGen += 1
                            isBatchRunning = false
                            batchProgress = ""
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
                        .help("Cancel batch analysis across remaining tiles")
                    }
                } else {
                    Button { runBatchAllTiles(ctx: ctx) } label: {
                        Label("Analyze All \(ctx.tiles.count)", systemImage: "square.grid.3x3.fill")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .help("Measure chromatic shift & FFC corner boost across every tile in the experiment")
                }
            }
            if model.isDIPSStudioInstalled {
                Button {
                    model.openInDIPSStudio(stage: .process, singleStageOnly: true)
                } label: {
                    Label("DIPS Studio", systemImage: "arrow.up.forward.app")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .help("Re-run Process in DIPS Studio (full calibration, batch & remote GPU)")
            }
            Button { copyProcessMetricsTSV() } label: {
                Label("Copy TSV", systemImage: "doc.on.doc")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .disabled(!hasExportData)
            .help("Copy analyzed tile CA & FFC metrics as TSV (Excel / Prism / R)")

            Button { exportProcessMetricsCSV() } label: {
                Label("Export CSV…", systemImage: "tablecells")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .disabled(!hasExportData)
            .help("Save analyzed tile CA & FFC metrics as CSV")

            WorkbenchWindowTrailingControls(model: model, kind: .processInspector, showPin: true, onClose: nil)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(Darkroom.sidebar)
    }

    // MARK: - Left Inspector (Tile Map + Per-Channel Metrics + Provenance)

    private func leftInspector(ctx: ProcessExperimentContext) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                tileSelectorCard(ctx: ctx)
                if let a = analysis, !a.stitchVectors.isEmpty {
                    stitchingShiftCard(analysis: a)
                }
                channelMetricsCard
                if tileCache.count >= 2 {
                    experimentSummaryCard(ctx: ctx)
                }
                provenanceCard(ctx: ctx)
            }
            .padding(12)
        }
        .scrollIndicators(.never)
    }

    private func stitchingShiftCard(analysis a: ProcessTileAnalysis) -> some View {
        let mags = a.stitchVectors.map(\.magnitudePx)
        let meanMag = mags.isEmpty ? 0 : mags.reduce(0, +) / Double(mags.count)
        let maxMag = mags.max() ?? 0
        let umSuffix = a.physicalSizeXUm.map { String(format: " (%.2f µm)", maxMag * $0) } ?? ""
        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Image(systemName: "square.grid.3x3.topleft.filled")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(WorkbenchPalette.emerald)
                Text("Stitching Shift (Huber IRLS)")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Darkroom.text)
                Spacer()
                DarkroomEyeToggle(
                    isVisible: vectorMode == .stitching,
                    label: "Vectors",
                    bordered: true,
                    helpText: vectorMode == .stitching
                        ? "Stitching displacement vectors visible — click to hide"
                        : "Display per-tile solved − nominal stitching displacement vectors separately from CA"
                ) {
                    userPickedVectorMode = true
                    vectorMode = (vectorMode == .stitching) ? .off : .stitching
                }
            }

            HStack(spacing: 6) {
                Text(verbatim: String(format: "mean %.1f px · max %.1f px%@", meanMag, maxMag, umSuffix))
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(WorkbenchPalette.emerald)
                Spacer()
                Text(verbatim: "\(a.stitchVectors.count) tiles")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Darkroom.tertiary)
            }

            let cols = [GridItem(.flexible(), spacing: 4), GridItem(.flexible(), spacing: 4), GridItem(.flexible(), spacing: 4)]
            LazyVGrid(columns: cols, spacing: 4) {
                ForEach(a.stitchVectors) { v in
                    let high = v.magnitudePx >= max(10.0, meanMag * 1.35)
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 3) {
                            Text(verbatim: "F\(v.id)")
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .foregroundStyle(Darkroom.text)
                            Spacer(minLength: 2)
                            Text(verbatim: String(format: "%.1fpx", v.magnitudePx))
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .foregroundStyle(high ? Darkroom.amber : WorkbenchPalette.emerald)
                        }
                        Text(verbatim: String(format: "%+.0f,%+.0f", v.dxPx, v.dyPx))
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(Darkroom.tertiary)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 6).padding(.vertical, 4)
                    .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl).fill(high ? Darkroom.amber.opacity(0.10) : Darkroom.well))
                }
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).fill(Darkroom.card))
    }

    private func tileSelectorCard(ctx: ProcessExperimentContext) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("Target Tile / Final Stitch")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Darkroom.secondary)
                Spacer()
                if let a = analysis {
                    Text(verbatim: "\(a.tile.rawSourceLabel) → \(a.tile.correctedSourceLabel)")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(Darkroom.tertiary)
                }
            }

            if let stitch = ctx.stitchTile {
                let on = selectedTileID == stitch.id
                Button { selectTile(stitch, ctx: ctx) } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "square.grid.3x3")
                            .font(.system(size: 11, weight: .semibold))
                        Text(verbatim: stitch.label)
                            .font(.system(size: 11, weight: .semibold))
                        Spacer()
                        Text("Full Mosaic")
                            .font(.system(size: 10, design: .monospaced))
                            .opacity(0.85)
                    }
                    .padding(.horizontal, 9).padding(.vertical, 6)
                    .foregroundStyle(on ? Color.black.opacity(0.9) : Darkroom.text)
                    .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl).fill(on ? WorkbenchPalette.emerald : Color.white.opacity(0.07)))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Compare all unprocessed raw tiles placed onto the stitched canvas vs the final stitched mosaic")
            }

            // Spatial stage grid of individual tiles (F0..F8)
            let cols = max(1, ctx.gridCols)
            let rows = max(1, ctx.gridRows)
            let byPos: [String: ProcessTileEntry] = Dictionary(
                ctx.tiles.map { ("\($0.gridCol),\($0.gridRow)", $0) },
                uniquingKeysWith: { first, _ in first }
            )
            let tileMinW: CGFloat = 54
            let spacing: CGFloat = 4
            let gridMinW = max(324, CGFloat(cols) * tileMinW + CGFloat(max(0, cols - 1)) * spacing)
            let naturalH = CGFloat(rows) * 44 + CGFloat(max(0, rows - 1)) * spacing
            let needsHScroll = CGFloat(cols) * tileMinW + CGFloat(max(0, cols - 1)) * spacing > 324
            let viewportH = min(naturalH + (needsHScroll ? 10 : 0), 260)

            ScrollView([.horizontal, .vertical]) {
                VStack(spacing: spacing) {
                    ForEach(0..<rows, id: \.self) { r in
                        HStack(spacing: spacing) {
                            ForEach(0..<cols, id: \.self) { c in
                                if let tile = byPos["\(c),\(r)"] {
                                    tileGridCell(tile: tile, ctx: ctx)
                                } else {
                                    RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl)
                                        .fill(Color.white.opacity(0.02))
                                        .frame(minWidth: tileMinW, maxWidth: .infinity)
                                        .frame(height: 44)
                                }
                            }
                        }
                    }
                }
                .frame(minWidth: gridMinW)
            }
            .frame(height: viewportH)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).fill(Darkroom.card))
    }

    private func tileGridCell(tile: ProcessTileEntry, ctx: ProcessExperimentContext) -> some View {
        let on = selectedTileID == tile.id
        let cached = tileCache[tile.id]
        let maxShift = cached?.metrics.map(\.shiftMagnitudePx).max()
        let maxFFC = cached?.metrics.map(\.cornerToCenterRatio).max()
        return Button { selectTile(tile, ctx: ctx) } label: {
            VStack(spacing: 2) {
                Text(verbatim: tile.label)
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundStyle(Darkroom.text)
                if let ms = maxShift, let mf = maxFFC {
                    Text(verbatim: String(format: "Δ%.1fpx · %.1f×", ms, mf))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(on ? Darkroom.text : WorkbenchPalette.emerald)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                } else {
                    Text(verbatim: tile.rawIMSURL != nil ? ".ims" : "raw")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(on ? Darkroom.secondary : Darkroom.tertiary)
                }
            }
            .frame(minWidth: 54, maxWidth: .infinity)
            .frame(height: 44)
            .background(
                RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl)
                    .fill(on ? Color.white.opacity(0.18) : (cached != nil ? WorkbenchPalette.emerald.opacity(0.09) : Darkroom.well))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Inspect FFC & chromatic shift on tile \(tile.label)")
    }

    private func caReferenceWavelength(for a: ProcessTileAnalysis) -> Int? {
        guard a.tile.isFinalStitch, a.metrics.count >= 2 else { return nil }
        return a.metrics.first(where: { $0.wavelengthNm == 488 })?.wavelengthNm
            ?? a.metrics[a.metrics.count / 2].wavelengthNm
    }

    private var channelMetricsCard: some View {
        let refNm = analysis.flatMap { caReferenceWavelength(for: $0) }
        return VStack(alignment: .leading, spacing: 7) {
            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    Text(refNm.map { "Chromatic Aberration (rel. \($0) nm) & FFC" } ?? "Per-Channel CA & FFC")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Darkroom.secondary)
                    if refNm != nil {
                        Text("Shared stitch drift decoupled — switch Vectors to Stitch for tile shifts")
                            .font(.system(size: 10))
                            .foregroundStyle(Darkroom.tertiary)
                            .lineLimit(1)
                    }
                }
                Spacer()
                Button("All Colors") { selectedWavelength = nil }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: selectedWavelength == nil))
                    .help("Show all fluorescence channels overlaid together")
            }

            if let a = analysis {
                ForEach(a.metrics) { m in
                    let on = selectedWavelength == m.wavelengthNm
                    Button {
                        selectedWavelength = (selectedWavelength == m.wavelengthNm) ? nil : m.wavelengthNm
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Circle().fill(m.tint.color).frame(width: 9, height: 9)
                                Text(verbatim: m.label)
                                    .font(.system(size: 11.5, weight: .bold, design: .monospaced))
                                    .foregroundStyle(Darkroom.text)
                                Spacer()
                                let nmStr = m.maxCornerShiftNm.map { String(format: " (%.0f nm)", $0) } ?? ""
                                Text(verbatim: String(format: "max %.1f px%@", m.maxCornerShiftPx, nmStr))
                                    .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                                    .foregroundStyle(m.maxCornerShiftPx >= 1.5 ? Darkroom.amber : WorkbenchPalette.emerald)
                            }
                            HStack(spacing: 6) {
                                Text(verbatim: String(format: "ctr %+.1f,%+.1f px · scale %+.2f%%", m.shiftX, m.shiftY, m.scaleChangePercent))
                                    .foregroundStyle(Darkroom.secondary)
                                    .lineLimit(1)
                                Spacer(minLength: 4)
                                Text(verbatim: String(format: "R² %.3f", m.ffcFitR2))
                                    .foregroundStyle(m.ffcFitR2 >= 0.95 ? WorkbenchPalette.emerald : Darkroom.tertiary)
                                    .fixedSize()
                            }
                            .font(.system(size: 10, design: .monospaced))

                            HStack(spacing: 5) {
                                Text(verbatim: String(format: "FFC %.2f→%.2f× · B₀ %.0f", m.centerGain, m.cornerGain, m.estimatedDarkOffset))
                                    .foregroundStyle(Darkroom.secondary)
                                    .lineLimit(1)
                                Spacer(minLength: 4)
                                Text(verbatim: String(format: "%.2f× dome", m.cornerToCenterRatio))
                                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                    .lineLimit(1)
                                    .fixedSize()
                                    .padding(.horizontal, 6).padding(.vertical, 1.5)
                                    .foregroundStyle(m.cornerToCenterRatio > 1.25 ? Darkroom.amber : Darkroom.secondary)
                                    .background(Capsule().fill((m.cornerToCenterRatio > 1.25 ? Darkroom.amber : Color.white).opacity(0.12)))
                            }
                            .font(.system(size: 10, design: .monospaced))
                        }
                        .padding(8)
                        .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl).fill(on ? m.tint.color.opacity(0.14) : Darkroom.well))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            } else if isAnalyzing {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Measuring subpixel CA shifts & 16×16 FFC gain…")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Darkroom.secondary)
                }
                .padding(.vertical, 12)
            } else if let err = errorText {
                Text(verbatim: err)
                    .font(.system(size: 10.5))
                    .foregroundStyle(Darkroom.clipRed)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).fill(Darkroom.card))
    }

    private func experimentSummaryCard(ctx: ProcessExperimentContext) -> some View {
        let analyzedTiles = ctx.tiles.compactMap { tileCache[$0.id] }
        let wavelengths = Array(Set(analyzedTiles.flatMap(\.wavelengths))).sorted()
        return VStack(alignment: .leading, spacing: 5) {
            Text(verbatim: "Across \(analyzedTiles.count)/\(ctx.tiles.count) Analyzed Tiles")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(Darkroom.secondary)
            ForEach(wavelengths, id: \.self) { nm in
                let ms = analyzedTiles.compactMap { $0.metrics.first(where: { $0.wavelengthNm == nm }) }
                if !ms.isEmpty {
                    let meanDX = ms.map(\.shiftX).reduce(0, +) / Double(ms.count)
                    let meanDY = ms.map(\.shiftY).reduce(0, +) / Double(ms.count)
                    let meanBoost = ms.map(\.cornerToCenterRatio).reduce(0, +) / Double(ms.count)
                    HStack(spacing: 6) {
                        Circle().fill(ms[0].tint.color).frame(width: 7, height: 7)
                        Text(verbatim: "\(nm) nm").font(.system(size: 10, weight: .semibold, design: .monospaced))
                        Spacer()
                        Text(verbatim: String(format: "dx %+.2f  dy %+.2f px · FFC %.2f×", meanDX, meanDY, meanBoost))
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(Darkroom.secondary)
                    }
                }
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).fill(Darkroom.card))
    }

    private func provenanceCard(ctx: ProcessExperimentContext) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Processing Info")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(Darkroom.secondary)
            if let proj = ctx.projectionMethod {
                provRow("Projection", proj)
            }
            if let g = ctx.gainPath {
                provRow("FFC Gain", URL(fileURLWithPath: g).lastPathComponent)
            }
            if let x = ctx.transformPath {
                provRow("CA Transform", URL(fileURLWithPath: x).lastPathComponent)
            }
            if ctx.gainPath == nil && ctx.transformPath == nil {
                Text("No _run_info.json found; metrics measured directly from raw vs processed pixels.")
                    .font(.system(size: 10))
                    .foregroundStyle(Darkroom.tertiary)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).fill(Darkroom.card))
    }

    private func provRow(_ k: String, _ v: String) -> some View {
        HStack(spacing: 6) {
            Text(verbatim: k).font(.system(size: 10)).foregroundStyle(Darkroom.tertiary).frame(width: 74, alignment: .leading)
            Text(verbatim: v).font(.system(size: 10, design: .monospaced)).foregroundStyle(Darkroom.secondary).lineLimit(1).truncationMode(.middle)
        }
    }

    // MARK: - Right Stage (Interactive Canvas + Vector Overlay + Slider Bar)

    private func rightStage(ctx: ProcessExperimentContext) -> some View {
        VStack(spacing: 0) {
            // Mode toolbar
            HStack(spacing: 8) {
                HStack(spacing: 3) {
                    ForEach(ProcessViewMode.allCases) { mode in
                        Button(mode.rawValue) {
                            viewMode = mode
                            if mode == .ffcGain && sliderValue < 0.2 { sliderValue = 0.65 }
                            if mode == .anaglyph { sliderValue = 0.5 }
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: viewMode == mode))
                        .help(mode.subtitle)
                    }
                }
                Spacer()
                if let a = analysis, a.tile.isFinalStitch, !a.stitchVectors.isEmpty {
                    HStack(spacing: 3) {
                        Text("Vectors")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(Darkroom.tertiary)
                            .padding(.trailing, 2)
                        ForEach(ProcessVectorMode.allCases) { mode in
                            Button(mode.rawValue) {
                                userPickedVectorMode = true
                                vectorMode = mode
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: vectorMode == mode))
                            .help(mode == .stitching
                                  ? "Show pure per-tile Huber IRLS stitching displacement vectors (solved − nominal)"
                                  : mode == .chromatic
                                  ? "Show pure differential chromatic aberration (CA) vectors with shared stitch drift removed"
                                  : "Hide vector overlay")
                        }
                    }
                } else {
                    DarkroomEyeToggle(
                        isVisible: vectorMode != .off,
                        label: "CA Vectors",
                        bordered: true,
                        helpText: vectorMode != .off
                            ? "Local chromatic aberration shift vectors visible — click to hide"
                            : "Overlay 22× magnified local chromatic aberration shift arrows"
                    ) {
                        userPickedVectorMode = true
                        vectorMode = (vectorMode == .off) ? .chromatic : .off
                    }
                }

                DarkroomTogglePill(
                    "Blink",
                    systemImage: isBlinking ? "pause.fill" : "play.fill",
                    isOn: isBlinking,
                    helpText: isBlinking
                        ? "Stop alternating between Raw and Corrected"
                        : "Alternate smoothly between 0% Raw and 100% Corrected"
                ) {
                    if viewMode == .ffcGain { viewMode = .blend }
                    toggleBlink()
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
            .background(Color.black.opacity(0.22))

            // Image stage
            ZStack {
                Darkroom.canvas
                if let img = previewImage, let a = analysis {
                    GeometryReader { geo in
                        let aspect = CGFloat(img.width) / max(1, CGFloat(img.height))
                        let availW = max(1, geo.size.width - 24)
                        let availH = max(1, geo.size.height - 24)
                        let drawW = (availW / availH > aspect) ? availH * aspect : availW
                        let drawH = drawW / aspect
                        let originX = (geo.size.width - drawW) / 2
                        let originY = (geo.size.height - drawH) / 2

                        ZStack(alignment: .topLeading) {
                            Image(decorative: img, scale: 1.0)
                                .resizable()
                                .interpolation(.high)
                                .frame(width: drawW, height: drawH)
                                .overlay(Rectangle().strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
                                .position(x: geo.size.width / 2, y: geo.size.height / 2)

                            if vectorMode != .off {
                                vectorCanvas(analysis: a, rect: CGRect(x: originX, y: originY, width: drawW, height: drawH))
                            }

                            // Corner context pills + bottom vector legend
                            VStack {
                                HStack {
                                    pill(leftLabel)
                                    Spacer()
                                    pill(rightLabel)
                                }
                                Spacer()
                                if let legend = vectorLegend(for: a) {
                                    HStack {
                                        pill(legend)
                                        Spacer()
                                    }
                                }
                            }
                            .padding(.horizontal, 18).padding(.vertical, 14)
                        }
                        .contentShape(Rectangle())
                        .gesture(
                            DragGesture(minimumDistance: 0)
                                .onChanged { g in
                                    let frac = (g.location.x - originX) / max(1, drawW)
                                    isBlinking = false
                                    sliderValue = min(max(frac, 0), 1)
                                }
                        )
                    }
                } else if isAnalyzing {
                    VStack(spacing: 10) {
                        ProgressView().controlSize(.regular)
                        Text("Loading Raw & Corrected channels and measuring FFC + CA shifts…")
                            .font(.system(size: 11.5))
                            .foregroundStyle(Darkroom.secondary)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Rectangle().fill(Darkroom.hairline).frame(height: 1)

            // Interactive bottom slider bar
            VStack(spacing: 6) {
                HStack(spacing: 10) {
                    Text(verbatim: sliderLeftCaption)
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Darkroom.secondary)
                        .frame(width: 92, alignment: .leading)
                    Slider(value: Binding(
                        get: { sliderValue },
                        set: { isBlinking = false; sliderValue = $0 }
                    ), in: 0...1)
                    .tint(WorkbenchPalette.emerald)
                    Text(verbatim: "\(Int((sliderValue * 100).rounded()))%")
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundStyle(Darkroom.text)
                        .frame(width: 40, alignment: .trailing)
                    Text(verbatim: sliderRightCaption)
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Darkroom.secondary)
                        .frame(width: 96, alignment: .trailing)
                }

                HStack(spacing: 6) {
                    Text(verbatim: viewMode.subtitle)
                        .font(.system(size: 10))
                        .foregroundStyle(Darkroom.tertiary)
                    Spacer()
                    Button(sliderLeftCaption) { stopBlink(); sliderValue = 0 }
                    Button("50%") { stopBlink(); sliderValue = 0.5 }
                    Button(sliderRightCaption) { stopBlink(); sliderValue = 1.0 }
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            .background(Darkroom.sidebar)
        }
    }

    private func stitchVectorScale(for analysis: ProcessTileAnalysis) -> CGFloat {
        let maxMag = max(1.0, analysis.stitchVectors.map(\.magnitudePx).max() ?? 1.0)
        return CGFloat(min(18.0, max(0.5, 56.0 / maxMag)))
    }

    private func vectorLegend(for analysis: ProcessTileAnalysis) -> String? {
        switch vectorMode {
        case .off:
            return nil
        case .stitching where !analysis.stitchVectors.isEmpty:
            let s = stitchVectorScale(for: analysis)
            return String(format: "STITCHING VECTORS (HUBER IRLS · %.1f× SCALE)", s)
        case .chromatic, .stitching:
            if let refNm = caReferenceWavelength(for: analysis) {
                return "CA VECTORS (REL. \(refNm) nm · 22× SCALE)"
            }
            return "CA VECTORS (22× SCALE)"
        }
    }

    private func vectorCanvas(analysis: ProcessTileAnalysis, rect: CGRect) -> some View {
        Canvas { ctx, _ in
            ctx.clip(to: Path(rect.insetBy(dx: -10, dy: -10)))
            if vectorMode == .stitching && !analysis.stitchVectors.isEmpty {
                let scale = stitchVectorScale(for: analysis)
                let mags = analysis.stitchVectors.map(\.magnitudePx)
                let meanMag = mags.isEmpty ? 0 : mags.reduce(0, +) / Double(mags.count)
                for v in analysis.stitchVectors {
                    let start = CGPoint(x: rect.minX + CGFloat(v.normX) * rect.width,
                                        y: rect.minY + CGFloat(v.normY) * rect.height)
                    let end = CGPoint(x: start.x + CGFloat(v.dxPx) * scale,
                                      y: start.y + CGFloat(v.dyPx) * scale)
                    let high = v.magnitudePx >= max(10.0, meanMag * 1.35)
                    let col = high ? Darkroom.amber : WorkbenchPalette.emerald
                    drawArrow(ctx: &ctx, from: start, to: end, color: col)

                    // Crisp dark-glass pill label at tile center
                    let labelStr = String(format: "F%d · %.1fpx", v.id, v.magnitudePx)
                    let resolved = ctx.resolve(
                        Text(verbatim: labelStr)
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundStyle(col)
                    )
                    let sz = resolved.measure(in: CGSize(width: 140, height: 24))
                    let pillOriginY = (v.dyPx >= 0) ? (start.y - sz.height - 10) : (start.y + 8)
                    let pillRect = CGRect(
                        x: start.x - sz.width * 0.5 - 5,
                        y: pillOriginY,
                        width: sz.width + 10,
                        height: sz.height + 4
                    )
                    ctx.fill(Path(roundedRect: pillRect, cornerRadius: 4), with: .color(Color.black.opacity(0.78)))
                    ctx.stroke(Path(roundedRect: pillRect, cornerRadius: 4), with: .color(col.opacity(0.55)), lineWidth: 0.75)
                    ctx.draw(resolved, at: CGPoint(x: pillRect.midX, y: pillRect.midY), anchor: .center)
                }
                return
            }

            let magnification: CGFloat = 22.0
            let chosenMetrics: [ProcessChannelMetrics]
            if let sel = selectedWavelength, let m = analysis.metrics.first(where: { $0.wavelengthNm == sel }) {
                chosenMetrics = [m]
            } else {
                chosenMetrics = analysis.metrics
            }

            if chosenMetrics.count == 1, let m = chosenMetrics.first {
                // Single channel: draw the full 3×3 local warp vector field across the FOV!
                let col = m.tint.color
                for v in m.localVectors {
                    let start = CGPoint(x: rect.minX + CGFloat(v.normX) * rect.width,
                                        y: rect.minY + CGFloat(v.normY) * rect.height)
                    let end = CGPoint(x: start.x + CGFloat(v.dx) * magnification,
                                      y: start.y + CGFloat(v.dy) * magnification)
                    drawArrow(ctx: &ctx, from: start, to: end, color: col)
                }
            } else {
                // Multi-channel Composite: draw each wavelength's 3×3 radial warp field (with tiny per-channel offset
                // so overlapping arrows stay distinct and radial corner chromatic aberration jumps right out!)
                for (idx, m) in chosenMetrics.enumerated() {
                    let angle = Double(idx) * (2.0 * .pi / Double(max(1, chosenMetrics.count)))
                    let jitterX = CGFloat(cos(angle) * 4.5)
                    let jitterY = CGFloat(sin(angle) * 4.5)
                    for v in m.localVectors {
                        let start = CGPoint(x: rect.minX + CGFloat(v.normX) * rect.width + jitterX,
                                            y: rect.minY + CGFloat(v.normY) * rect.height + jitterY)
                        let end = CGPoint(x: start.x + CGFloat(v.dx) * magnification,
                                          y: start.y + CGFloat(v.dy) * magnification)
                        drawArrow(ctx: &ctx, from: start, to: end, color: m.tint.color)
                    }
                }
            }
        }
        .allowsHitTesting(false)
    }

    private func drawArrow(ctx: inout GraphicsContext, from a: CGPoint, to b: CGPoint, color: Color) {
        let dot = CGRect(x: a.x - 2.5, y: a.y - 2.5, width: 5, height: 5)
        ctx.fill(Path(ellipseIn: dot), with: .color(Color.black.opacity(0.65)))
        ctx.fill(Path(ellipseIn: dot.insetBy(dx: 0.8, dy: 0.8)), with: .color(color))

        let dx = b.x - a.x, dy = b.y - a.y
        let len = hypot(dx, dy)
        guard len >= 2.0 else { return }

        var shaft = Path()
        shaft.move(to: a)
        shaft.addLine(to: b)
        ctx.stroke(shaft, with: .color(Color.black.opacity(0.75)), style: StrokeStyle(lineWidth: 4, lineCap: .round))
        ctx.stroke(shaft, with: .color(color), style: StrokeStyle(lineWidth: 2, lineCap: .round))

        let ux = dx / len, uy = dy / len
        let headLen: CGFloat = 7
        let headW: CGFloat = 4
        let p1 = CGPoint(x: b.x - ux * headLen - uy * headW, y: b.y - uy * headLen + ux * headW)
        let p2 = CGPoint(x: b.x - ux * headLen + uy * headW, y: b.y - uy * headLen - ux * headW)
        var head = Path()
        head.move(to: b)
        head.addLine(to: p1)
        head.addLine(to: p2)
        head.closeSubpath()
        ctx.fill(head, with: .color(color))
    }

    private func pill(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.system(size: 10, weight: .bold, design: .monospaced))
            .foregroundStyle(Darkroom.text)
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(Capsule().fill(Color.black.opacity(0.72)))
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.18)))
    }

    private var leftLabel: String {
        let ch = selectedWavelength.map { "\($0) nm" } ?? "All Colors"
        switch viewMode {
        case .curtain:  return "DIPS CORRECTED · \(ch)"
        case .blend:    return "MORPH \(Int((sliderValue * 100).rounded()))% · \(ch)"
        case .anaglyph: return "CYAN = RAW · MAGENTA = CORR"
        case .ffcGain:  return "FFC GAIN MAP · \(ch)"
        }
    }

    private var rightLabel: String {
        guard let a = analysis else { return "" }
        switch viewMode {
        case .curtain:  return "RAW BEFORE · \(a.tile.label)"
        case .blend:    return "\(a.tile.label)"
        case .anaglyph: return "WHITE = ALIGNED · \(a.tile.label)"
        case .ffcGain:  return "BLUE <1× · AMBER >1.5× BOOST"
        }
    }

    private var sliderLeftCaption: String {
        switch viewMode {
        case .curtain:  return "100% Raw"
        case .blend:    return "100% Raw"
        case .anaglyph: return "Raw Only"
        case .ffcGain:  return "Image Only"
        }
    }

    private var sliderRightCaption: String {
        switch viewMode {
        case .curtain:  return "100% Corr"
        case .blend:    return "100% Corr"
        case .anaglyph: return "Corr Only"
        case .ffcGain:  return "Gain Heatmap"
        }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "wand.and.rays")
                .font(.system(size: 32, weight: .light))
                .foregroundStyle(Darkroom.tertiary)
            Text("No matching raw + corrected DIPS pair found")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Darkroom.text)
            Text("Open any DIPS raw .ims tile, _corrected plane, or stitched Fused mosaic inside an experiment folder with both raw .ims/_uncorrected and _corrected outputs.")
                .font(.system(size: 11))
                .foregroundStyle(Darkroom.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 440)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Actions

    private func bootstrap() {
        stopBlink()
        if let initMode = initialVectorMode {
            vectorMode = initMode
            userPickedVectorMode = true
        }
        guard let bundle = model.bundle else {
            batchGen += 1
            renderTask?.cancel()
            renderTask = nil
            renderToken += 1
            context = nil
            tileCache = [:]
            analysis = nil
            previewImage = nil
            isBatchRunning = false
            batchProgress = ""
            isDiscovering = false
            isAnalyzing = false
            selectedTileID = nil
            selectedWavelength = nil
            errorText = nil
            return
        }
        if let cached = model.cachedProcessContext {
            applyContext(cached)
            return
        }
        batchGen += 1
        renderTask?.cancel()
        renderTask = nil
        renderToken += 1
        let gen = batchGen
        context = nil
        tileCache = [:]
        analysis = nil
        previewImage = nil
        isBatchRunning = false
        batchProgress = ""
        isAnalyzing = false
        selectedTileID = nil
        selectedWavelength = nil
        errorText = nil
        isDiscovering = true
        Task {
            let discovered = await Task.detached(priority: .userInitiated) {
                ProcessCorrectionAnalyzer.discoverContext(for: bundle)
            }.value
            await MainActor.run {
                guard gen == batchGen else { return }
                isDiscovering = false
                if let ctx = discovered {
                    model.cachedProcessContext = ctx
                    applyContext(ctx)
                }
            }
        }
    }

    private func applyContext(_ ctx: ProcessExperimentContext) {
        stopBlink()
        batchGen += 1
        renderTask?.cancel()
        renderTask = nil
        renderToken += 1
        isBatchRunning = false
        batchProgress = ""
        isDiscovering = false
        isAnalyzing = false
        selectedTileID = nil
        selectedWavelength = nil
        errorText = nil
        analysis = nil
        previewImage = nil
        context = ctx
        tileCache = model.processTileCache
        if let stitch = ctx.stitchTile, ctx.initialTileID == stitch.id {
            selectTile(stitch, ctx: ctx)
        } else if let tile = ctx.tiles.first(where: { $0.id == ctx.initialTileID }) ?? ctx.tiles.first {
            selectTile(tile, ctx: ctx)
        }
    }

    private func syncVectorMode(for a: ProcessTileAnalysis) {
        if a.tile.isFinalStitch && !a.stitchVectors.isEmpty {
            if !userPickedVectorMode {
                vectorMode = .stitching
            }
        } else if vectorMode == .stitching {
            vectorMode = .chromatic
        }
    }

    private func selectTile(_ tile: ProcessTileEntry, ctx: ProcessExperimentContext) {
        selectedTileID = tile.id
        errorText = nil
        if let cached = tileCache[tile.id] {
            isAnalyzing = false
            analysis = cached
            syncVectorMode(for: cached)
            renderCurrent()
            return
        }
        isAnalyzing = true
        analysis = nil
        renderTask?.cancel()
        renderTask = nil
        renderToken += 1
        previewImage = nil
        let targetID = tile.id
        let gen = batchGen
        Task {
            let result = await Task.detached(priority: .userInitiated) { () -> Result<ProcessTileAnalysis, Error> in
                Result { try ProcessCorrectionAnalyzer.analyzeTile(tile, context: ctx) }
            }.value
            await MainActor.run {
                guard gen == batchGen, selectedTileID == targetID else { return }
                isAnalyzing = false
                switch result {
                case .success(let a):
                    tileCache[targetID] = a
                    model.processTileCache[targetID] = a
                    analysis = a
                    syncVectorMode(for: a)
                    renderCurrent()
                case .failure(let err):
                    errorText = err.localizedDescription
                }
            }
        }
    }

    private func runBatchAllTiles(ctx: ProcessExperimentContext) {
        guard !isBatchRunning else { return }
        let gen = batchGen
        isBatchRunning = true
        let remaining = ctx.tiles.filter { tileCache[$0.id] == nil }
        let total = ctx.tiles.count
        let initialDone = total - remaining.count
        batchProgress = "\(initialDone)/\(total)"
        Task { @MainActor in
            var done = initialDone
            for tile in remaining {
                guard gen == batchGen else { return }
                let res = await Task.detached(priority: .utility) {
                    try? ProcessCorrectionAnalyzer.analyzeTile(tile, context: ctx)
                }.value
                guard gen == batchGen else { return }
                if let res {
                    tileCache[tile.id] = res
                    model.processTileCache[tile.id] = res
                }
                done += 1
                batchProgress = "\(done)/\(total)"
            }
            guard gen == batchGen else { return }
            isBatchRunning = false
            batchProgress = ""
        }
    }

    private func renderCurrent() {
        guard let a = analysis else { return }
        let mode = viewMode
        let slider = sliderValue
        let wave = selectedWavelength
        renderToken += 1
        let myToken = renderToken
        renderTask?.cancel()
        renderTask = Task {
            let worker = Task.detached(priority: .userInitiated) { () -> CGImage? in
                if Task.isCancelled { return nil }
                return ProcessCorrectionAnalyzer.renderPreview(
                    analysis: a,
                    mode: mode,
                    slider: slider,
                    selectedWavelength: wave,
                    maxEdge: 760
                )
            }
            let cg = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard !Task.isCancelled, myToken == renderToken else { return }
            previewImage = cg
        }
    }

    private func stopBlink() {
        blinkToken += 1
        isBlinking = false
    }

    private func toggleBlink() {
        if isBlinking {
            stopBlink()
            return
        }
        blinkToken += 1
        let token = blinkToken
        isBlinking = true
        Task { @MainActor in
            var phase = sliderValue >= 0.5
            while isBlinking && token == blinkToken {
                if let pending = renderTask {
                    await pending.value
                }
                guard isBlinking && token == blinkToken else { break }
                phase.toggle()
                sliderValue = phase ? 1.0 : 0.0
                renderCurrent()
                if let active = renderTask {
                    await active.value
                }
                guard isBlinking && token == blinkToken else { break }
                try? await Task.sleep(for: .milliseconds(650))
            }
        }
    }
}
