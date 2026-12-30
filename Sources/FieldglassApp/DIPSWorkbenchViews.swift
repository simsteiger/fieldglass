import AppKit
import SwiftUI
import UniformTypeIdentifiers
import FieldglassCore

// DIPS workbench UI: pipeline stepper, stage-compare overlays, cell inspector, population strip, seam QC, runner sheet.

enum WorkbenchPalette {
    static let emerald = Color(hex: 0x2FA878)
    static let amber = Color(red: 1.0, green: 0.71, blue: 0.20)
    static let orange = Color(red: 1.0, green: 0.45, blue: 0.10)
    static let red = Color(red: 1.0, green: 0.24, blue: 0.20)
    static let gold = Color(red: 1.0, green: 0.78, blue: 0.20)
    static let removed = Color(red: 0.12, green: 0.56, blue: 1.0)
    static let amplified = Color(red: 1.0, green: 0.34, blue: 0.14)

    static func seam(_ bucket: String) -> Color {
        switch bucket {
        case "excellent": return emerald
        case "good": return amber
        case "fair": return orange
        default: return red
        }
    }
}

private func fmt(_ v: Double?, _ digits: Int = 2) -> String {
    guard let v, v.isFinite else { return "—" }
    return String(format: "%.\(digits)f", v)
}

// MARK: - Pipeline stepper (IMS → Process → Denoise → Stitch → Segment → Stats)

struct DIPSPipelineStepper: View {
    let model: AppModel
    let overview: DIPSDatasetOverview
    @ViewState private var stepperWidth: CGFloat = 320

    private var allComplete: Bool {
        overview.steps.allSatisfy(\.isPresent)
    }

    private func stageLabel(for step: DIPSStepID, narrow: Bool) -> String {
        guard narrow else { return step.label }
        switch step {
        case .rawIMS: return "IMS"
        case .process: return "Proc"
        case .denoise: return "Den"
        case .stitch: return "Stitch"
        case .segment: return "Seg"
        case .stats: return "Stats"
        }
    }

    private func stageCaption(for step: DIPSPipelineStep) -> (text: String, color: Color) {
        if step.step != .rawIMS,
           model.runner.isRunning,
           AppModel.commandKind(for: step.step) == model.runner.kind {
            return ("running", Darkroom.amber)
        }
        if let badge = step.badge?.trimmingCharacters(in: .whitespacesAndNewlines), !badge.isEmpty {
            return (badge, step.isPresent ? WorkbenchPalette.emerald.opacity(0.92) : Darkroom.secondary)
        }
        if step.isPresent {
            return ("done", WorkbenchPalette.emerald.opacity(0.92))
        }
        return ("", .clear)
    }

    var body: some View {
        let nextMissing = model.nextMissingStep(in: overview)
        let isNarrow = stepperWidth < 295
        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .top) {
                // Continuous precision connecting track spanning dot-center to dot-center
                Canvas { ctx, size in
                    let n = overview.steps.count
                    guard n >= 2 else { return }
                    let stepW = size.width / CGFloat(n)
                    let y: CGFloat = 7.0
                    for i in 0..<(n - 1) {
                        let x0 = (CGFloat(i) + 0.5) * stepW
                        let x1 = (CGFloat(i + 1) + 0.5) * stepW
                        let bothDone = overview.steps[i].isPresent && overview.steps[i + 1].isPresent
                        var seg = Path()
                        seg.move(to: CGPoint(x: x0, y: y))
                        seg.addLine(to: CGPoint(x: x1, y: y))
                        ctx.stroke(
                            seg,
                            with: .color(bothDone ? WorkbenchPalette.emerald.opacity(0.55) : Color.white.opacity(0.14)),
                            lineWidth: bothDone ? 1.5 : 1.0
                        )
                    }
                }
                .frame(height: 14)
                .allowsHitTesting(false)

                HStack(alignment: .top, spacing: 0) {
                    ForEach(Array(overview.steps.enumerated()), id: \.element.id) { _, step in
                        Button { model.activate(step: step) } label: {
                            cell(step, narrow: isNarrow)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(help(for: step))
                        .contextMenu {
                            if step.isPresent {
                                Button("Inspect / Open \(step.step.label)") { model.activate(step: step) }
                                if let reveal = step.detailPath ?? step.openURLs.first {
                                    Button("Reveal in Finder") { model.revealInFinder(reveal) }
                                }
                                if step.step == .segment, !step.openURLs.isEmpty {
                                    Button("Open Standalone Mask File") {
                                        let appModel = model
                                        let urls = step.openURLs
                                        model.confirmDiscardUnsavedWorkIfNeeded {
                                            appModel.reload(urls: urls)
                                        }
                                    }
                                }
                                if step.step == .process, model.canInspectProcessCorrection {
                                    Button("Inspect Process Corrections (FFC & CA)…") { model.openProcessInspector() }
                                }
                                if step.step == .stitch, model.canShowSeams {
                                    Button("Open Stitch Graph & Pre-Stitch…") { model.openStitchInspector() }
                                }
                                Divider()
                            }
                            if step.step != .rawIMS {
                                Button(step.isPresent ? "Re-run dips \(step.step.label.lowercased())…" : "Run dips \(step.step.label.lowercased())…") {
                                    model.openRunner(AppModel.commandKind(for: step.step))
                                }
                            }
                        }
                    }
                }
            }
            HStack(spacing: 5) {
                if allComplete {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(WorkbenchPalette.emerald)
                }
                Text(verbatim: overview.experimentName)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(allComplete ? Darkroom.secondary : Darkroom.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                if allComplete {
                    Button { model.revealInFinder(overview.experimentRoot) } label: {
                        Label("Folder", systemImage: "folder")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .help("Reveal DIPS experiment folder in Finder")

                    Button { model.openRunner() } label: {
                        Label("Re-run…", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .help("All DIPS steps are complete — open runner only if you want to re-run a step (⇧⌘D)")
                } else if let missing = nextMissing {
                    Button { model.openRunner(AppModel.commandKind(for: missing.step)) } label: {
                        Label(isNarrow ? "\(missing.step.label)…" : "Run \(missing.step.label)…", systemImage: "play.fill")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: true))
                    .fixedSize()
                    .help("Run the next missing DIPS step: dips \(missing.step.label.lowercased())")

                    Button { model.openRunner() } label: {
                        Image(systemName: "slider.horizontal.3")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .help("Choose any DIPS step to run or re-run (⇧⌘D)")
                } else {
                    Button { model.openRunner() } label: {
                        Label("Runner…", systemImage: "terminal")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .help("Open Pipeline & AI Runner (⇧⌘D)")
                }
            }
        }
        .padding(.vertical, 8).padding(.horizontal, 8)
        .background(
            GeometryReader { proxy in
                Color.clear
                    .onAppear { stepperWidth = proxy.size.width }
                    .onChange(of: proxy.size.width) { _, w in stepperWidth = w }
            }
        )
        .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).fill(Darkroom.card))
    }

    private func cell(_ step: DIPSPipelineStep, narrow: Bool) -> some View {
        let lit = step.isPresent
        let dotColor = step.isCurrent ? Color.white : (lit ? WorkbenchPalette.emerald : Color.white.opacity(0.28))
        let caption = stageCaption(for: step)
        return VStack(spacing: 2) {
            ZStack {
                // Solid optical graphite backdrop cleanly masks the continuous track right at the dot rim
                Circle()
                    .fill(Darkroom.card)
                    .frame(width: step.isCurrent ? 14 : 11, height: step.isCurrent ? 14 : 11)
                if lit {
                    Circle().fill(dotColor).frame(width: 8, height: 8)
                        .shadow(color: dotColor.opacity(step.isCurrent ? 0.75 : 0.40), radius: step.isCurrent ? 3 : 2)
                    if step.isCurrent {
                        Circle().strokeBorder(WorkbenchPalette.emerald, lineWidth: 1.5).frame(width: 12, height: 12)
                    }
                } else {
                    Circle()
                        .strokeBorder(Color.white.opacity(0.30), lineWidth: 1.2)
                        .frame(width: 8, height: 8)
                }
            }
            .frame(width: 14, height: 14)

            Text(verbatim: stageLabel(for: step.step, narrow: narrow))
                .font(.system(size: 10, weight: step.isCurrent ? .semibold : .medium))
                .foregroundStyle(step.isCurrent ? Darkroom.text : (lit ? Darkroom.secondary : Darkroom.tertiary))
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .frame(height: 13)

            Text(verbatim: caption.text)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(caption.color)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .frame(height: 14)
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
    }

    private func help(for step: DIPSPipelineStep) -> String {
        if step.step == .rawIMS, step.openURLs.count >= 2 {
            return "Preview all \(step.openURLs.count) stitchable raw .ims tiles in their stage grid before stitching"
        }
        if step.isPresent {
            switch step.step {
            case .stats:
                return "Inspect per-cell statistics (\(step.badge ?? "CSV")) · right-click to reveal CSV or re-run"
            case .segment:
                return model.bundle?.hasMaskOverlay == true
                    ? "Toggle Cellpose segmentation masks · right-click to open mask file or re-run"
                    : "Open segmentation mask · right-click to re-run"
            case .stitch:
                return step.isCurrent && model.canShowSeams
                    ? "Toggle stitching seam overlap corridors (S) · right-click to inspect graph or re-run"
                    : "Open stitched mosaic · right-click to re-run"
            default:
                return "View \(step.step.label) output in Fieldglass · right-click to re-run"
            }
        }
        if step.step == .rawIMS { return "Raw .ims source not found in experiment folder" }
        return "\(step.step.label) not run yet — click to run dips \(step.step.label.lowercased())"
    }
}

// MARK: - Population summary strip + quick-jump list

struct CellPopulationStrip: View {
    let model: AppModel
    let table: DIPSCellTable

    var body: some View {
        let popoverBinding = Binding(get: { model.showPopulationPopover }, set: { model.showPopulationPopover = $0 })
        HStack(spacing: 6) {
            Button { model.showPopulationPopover.toggle() } label: {
                Label("Stats · \(Fmt.grouped(table.cellCount)) cells", systemImage: "chart.bar.doc.horizontal")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showPopulationPopover))
            .help("Per-cell DIPS statistics · \(table.csvURL.lastPathComponent)")
            .popover(isPresented: popoverBinding, arrowEdge: .bottom) { PopulationPopover(model: model, table: table) }
            if let f = model.activeSignalProfileFilter {
                Button { model.setSignalProfileFilter(nil) } label: {
                    Text(verbatim: "\(f) ✕")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .foregroundStyle(WorkbenchPalette.gold)
                        .background(Capsule().fill(WorkbenchPalette.gold.opacity(0.16)))
                        .overlay(Capsule().strokeBorder(WorkbenchPalette.gold.opacity(0.5)))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help("Clear the signal-profile filter")
            }
            Spacer(minLength: 0)
        }
    }
}

private struct PopulationPopover: View {
    let model: AppModel
    let table: DIPSCellTable

    var body: some View {
        let profiles = table.signalProfileCounts.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
        let ids = model.populationCellIDs
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Population")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Darkroom.text)
                Spacer()
                Text(verbatim: "\(Fmt.grouped(ids.count)) / \(Fmt.grouped(table.cellCount)) cells")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Darkroom.tertiary)
            }
            ScrollView(.horizontal) {
                HStack(spacing: 5) {
                    ForEach(profiles, id: \.key) { entry in
                        let on = model.activeSignalProfileFilter == entry.key
                        Button { model.setSignalProfileFilter(entry.key) } label: {
                            Text(verbatim: "\(entry.key) (\(entry.value))")
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .padding(.horizontal, 7).padding(.vertical, 3)
                                .foregroundStyle(on ? Color.black.opacity(0.85) : Darkroom.text)
                                .background(Capsule().fill(on ? WorkbenchPalette.gold : Color.white.opacity(0.08)))
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .scrollIndicators(.never)
            Rectangle().fill(Darkroom.hairline).frame(height: 1)
            ScrollView {
                LazyVStack(spacing: 1) {
                    ForEach(ids, id: \.self) { id in
                        let stats = table.cellsByID[id]
                        Button { model.selectAndCenter(cell: id) } label: {
                            HStack(spacing: 8) {
                                CellIDPill(id: id)
                                Text(verbatim: stats?.signalProfile ?? "—")
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(Darkroom.secondary)
                                Spacer(minLength: 0)
                                Text(verbatim: stats?.areaUm2.map { String(format: "%.0f µm²", $0) } ?? "")
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(Darkroom.tertiary)
                            }
                            .padding(.horizontal, 6).padding(.vertical, 3)
                            .background(RoundedRectangle(cornerRadius: 5)
                                .fill(model.selectedCellID == id ? Color.white.opacity(0.12) : Color.clear))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .frame(height: 230)
        }
        .padding(12)
        .frame(width: 330)
        .background(Darkroom.card)
    }
}

// MARK: - Floating cell inspector card

struct CellInspectorCard: View {
    let model: AppModel
    let bundle: ChannelBundle
    let id32: UInt32

    var id: UInt16 { id32 <= UInt32(UInt16.max) ? UInt16(id32) : 0 }

    init(model: AppModel, bundle: ChannelBundle, id32: UInt32) {
        self.model = model
        self.bundle = bundle
        self.id32 = id32
    }

    init(model: AppModel, bundle: ChannelBundle, id: UInt16) {
        self.model = model
        self.bundle = bundle
        self.id32 = UInt32(id)
    }

    private var activeSpotSourceTitle: String {
        let run = model.activeSpotiflowRun
        let rawModel = (run?.modelName ?? model.effectiveSpotiflow?.modelName ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let rawName = (run.map { model.spotLayerDisplayName($0) } ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let lowerModel = rawModel.lowercased()
        let lowerName = rawName.lowercased()

        if lowerModel.contains("rs-fish") || lowerModel.contains("rsfish")
            || lowerName.contains("rs-fish") || (run?.id.hasPrefix("rsfish-") == true) {
            return "RS-FISH"
        }
        if lowerModel.contains("dog") || lowerModel.contains("radial") {
            return "Spots (DoG + RS)"
        }
        if lowerModel.contains("spotiflow") || SpotiflowRunConfig.builtinModels.contains(lowerModel) {
            return "Spotiflow"
        }
        if !rawModel.isEmpty {
            return "Spots (\(rawModel))"
        }
        if !rawName.isEmpty {
            return "Spots (\(rawName))"
        }
        return "Spots"
    }

    private func formattedSpotCountHeadline(_ count: Int) -> String {
        let source = activeSpotSourceTitle
        if source.hasPrefix("Spots") {
            return "\(source): \(Fmt.grouped(count))"
        }
        return "\(source): \(Fmt.grouped(count)) spot\(count == 1 ? "" : "s")"
    }

    var body: some View {
        let id16: UInt16? = id32 <= UInt32(UInt16.max) ? UInt16(id32) : nil
        let activeLayer = model.activeMaskLayer
        let isDIPSMask = (activeLayer == nil || activeLayer?.source == .dips)
        let stats: DIPSCellStats? = isDIPSMask
            ? (bundle.cellTable?.cellsByID32[id32] ?? id16.flatMap { bundle.cellTable?.cellsByID[$0] })
            : nil
        let matchingMaskStats: MaskStatsSummary? = {
            guard !isDIPSMask, let layer = activeLayer,
                  let s = model.lastMaskStats,
                  s.layerName == layer.name else { return nil }
            return s
        }()
        let maskObject: MaskObjectStat? = matchingMaskStats?.objects.first(where: { $0.id == id32 })
        let hasLiveSpots = (model.effectiveSpotiflow != nil && id32 > 0)
        let cid32 = id32
        let isFlagged = model.isMaskCellFlagged(cid32)

        VStack(alignment: .leading, spacing: 8) {
            // Header: clean 13 pt semibold title + optional metadata badge + ghost close ×
            HStack(spacing: 6) {
                Text(verbatim: id32 == 0 ? "Background" : "Cell #\(id32)")
                    .font(.system(size: 13, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(Darkroom.text)
                    .lineLimit(1)
                if let profile = stats?.signalProfile {
                    Text(verbatim: profile)
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .foregroundStyle(WorkbenchPalette.gold)
                        .background(Capsule().fill(WorkbenchPalette.gold.opacity(0.14)))
                        .lineLimit(1)
                } else if !isDIPSMask, let layer = activeLayer {
                    Text(verbatim: layer.source.rawValue)
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .foregroundStyle(Darkroom.secondary)
                        .background(Capsule().fill(Color.white.opacity(0.08)))
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Button { model.setSelectedCell(id32: nil) } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Darkroom.secondary)
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
                .help("Clear selection (Esc)")
            }

            // Priority 1: Live detected spot counts promoted ABOVE optional cell statistics
            if hasLiveSpots {
                let filtered = model.filteredSpotCounts(forCell: id32)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Image(systemName: "dot.scope")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Darkroom.secondary)
                        Text(verbatim: formattedSpotCountHeadline(filtered.total))
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(Darkroom.text)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    if !filtered.perWavelength.isEmpty {
                        Text(verbatim: filtered.perWavelength.sorted(by: { $0.key < $1.key }).map { $0.key > 0 ? "\($0.key)nm: \($0.value)" : "\($0.value)" }.joined(separator: " · "))
                            .font(.system(size: 10, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(Darkroom.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
            }

            // Priority 2: Cell morphology & per-channel statistics (calm 1-line hint when absent)
            if isDIPSMask {
                if bundle.cellTable == nil {
                    HStack(spacing: 6) {
                        Text("No cell statistics yet")
                            .font(.system(size: 10.5))
                            .foregroundStyle(Darkroom.secondary)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Button("Run Stats…") { model.openRunner(.stats) }
                            .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
                            .fixedSize()
                            .help("Run dips stats to generate per-cell morphology and channel statistics")
                    }
                } else if let stats {
                    morphology(stats)
                    if !stats.channels.isEmpty { channelTable(stats) }
                } else {
                    Text(verbatim: "Cell #\(id32) is not in \(bundle.cellTable?.csvURL.lastPathComponent ?? "the stats CSV")")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Darkroom.tertiary)
                }
            } else if let obj = maskObject {
                maskObjectMorphology(obj)
                if !obj.channels.isEmpty { maskObjectChannelTable(obj) }
            } else {
                HStack(spacing: 6) {
                    Text(verbatim: matchingMaskStats.map { "Outside measured scope (\($0.scopeLabel))" }
                         ?? (model.isExtractingMaskStats ? "Measuring mask objects…" : "Layer not measured yet"))
                        .font(.system(size: 10.5))
                        .foregroundStyle(Darkroom.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 4)
                    Button {
                        if matchingMaskStats != nil {
                            model.extractActiveMaskStats(scope: .fullImage)
                        } else {
                            model.extractActiveMaskStats()
                        }
                    } label: {
                        if model.isExtractingMaskStats {
                            HStack(spacing: 4) {
                                ProgressView().controlSize(.mini)
                                Text("Measuring…")
                            }
                        } else {
                            Text("Measure…")
                        }
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
                    .fixedSize()
                    .disabled(model.isExtractingMaskStats)
                    .help("Measure area, circularity, and per-channel intensities for the active mask layer")
                }
            }

            // Compact inspection & export row
            HStack(spacing: 6) {
                if hasLiveSpots {
                    Button {
                        model.openSpotiflowInvestigator(scope: .cell(id32))
                    } label: {
                        Label("Spot Inspector", systemImage: "scope")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .fixedSize()
                    .help("Open Spot Inspector scoped to Cell #\(id32)")
                }
                if model.canOpenZOrtho, id32 > 0 {
                    Button {
                        model.openZOrthoForSelectedCell(cellID: id32)
                    } label: {
                        Label("3D Z", systemImage: "cube")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .fixedSize()
                    .help("View Cell #\(id32) in 3D orthogonal XY/XZ/YZ from the original .ims or Z-stack")
                }
                Button {
                    model.presentExportPanel(scope: .cell)
                } label: {
                    Label("Export", systemImage: "crop")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .fixedSize()
                .help("Crop & Export Cell #\(id32) (PNG, Overview+Inset, or Raw 16-bit TIFF)")
                Spacer(minLength: 0)
            }

            // Consolidated borderless ghost curation row (Flag, Spotlight Flagged, Hide, → ROI | red Erase)
            Rectangle().fill(Darkroom.hairline).frame(height: 1)
            HStack(spacing: 3) {
                Button {
                    model.toggleFlagMaskCell(cid32)
                } label: {
                    Label(isFlagged ? "Flagged" : "Flag", systemImage: isFlagged ? "flag.fill" : "flag")
                        .foregroundStyle(isFlagged ? Darkroom.amber : Darkroom.secondary)
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: isFlagged, ghost: !isFlagged))
                .fixedSize()
                .help("Mark Cell #\(id32) for review or batch hiding")

                if model.activeMaskFlaggedCount > 0 {
                    let flaggedTotal = model.activeMaskFlaggedCount
                    DarkroomTogglePill(
                        nil,
                        systemImage: "flag.circle.fill",
                        isOn: model.isHighlightingFlaggedCells,
                        activeTint: Darkroom.amber,
                        compact: true,
                        helpText: "Spotlight all \(flaggedTotal) flagged cell\(flaggedTotal == 1 ? "" : "s") on the canvas"
                    ) {
                        model.toggleFlaggedCellHighlight()
                    }
                    .fixedSize()
                }

                Button {
                    model.toggleExcludeMaskCell(cid32)
                } label: {
                    Label("Hide", systemImage: "eye.slash")
                        .foregroundStyle(Darkroom.secondary)
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
                .fixedSize()
                .help("Hide & exclude Cell #\(id32) from overlay, stats, and exports (reversible in Masks Manager)")

                Button {
                    model.promoteMaskCellToROI(cellID: cid32)
                } label: {
                    Label("→ ROI", systemImage: "selection.pin.in.out")
                        .foregroundStyle(Darkroom.secondary)
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
                .fixedSize()
                .help("Trace exact contour of Cell #\(id32) into ROI Manager")

                Spacer(minLength: 2)

                Button {
                    model.eraseMaskCellPermanently(cid32)
                } label: {
                    Label("Erase", systemImage: "trash")
                        .foregroundStyle(Darkroom.clipRed.opacity(0.92))
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
                .fixedSize()
                .disabled(id32 == 0)
                .help("Erase cell from this mask layer (⌘Z to undo)")
            }
        }
        .padding(11)
        .frame(width: 332, alignment: .leading)
        .canvasHUDShell(cornerRadius: 10)
    }

    private func maskObjectMorphology(_ obj: MaskObjectStat) -> some View {
        HStack(alignment: .top, spacing: 0) {
            if let um2 = obj.areaUm2 {
                metric("Area (µm²)", fmt(um2, 1))
            } else {
                metric("Area (px)", Fmt.grouped(obj.areaPx))
            }
            metric("Pixels", Fmt.grouped(obj.areaPx))
            metric("Circ.", fmt(obj.circularity, 2))
            metric("Perim (px)", fmt(obj.perimeterPx, 1))
        }
    }

    private func maskObjectChannelTable(_ obj: MaskObjectStat) -> some View {
        Grid(alignment: .trailing, horizontalSpacing: 8, verticalSpacing: 3) {
            GridRow {
                Text(verbatim: "Channel").gridColumnAlignment(.leading)
                Text(verbatim: "Mean")
                Text(verbatim: "Median")
                Text(verbatim: "Max")
            }
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(Darkroom.tertiary)
            ForEach(obj.channels) { c in
                GridRow {
                    HStack(spacing: 4) {
                        Circle().fill(maskChannelTint(for: c)).frame(width: 7, height: 7)
                        Text(verbatim: c.channelLabel)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .gridColumnAlignment(.leading)
                    Text(verbatim: fmt(c.mean, 0))
                    Text(verbatim: fmt(c.median, 0))
                    Text(verbatim: "\(c.maxValue)")
                }
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(Darkroom.text)
            }
        }
    }

    private func maskChannelTint(for ch: MaskObjectChannelStat) -> Color {
        if bundle.channels.indices.contains(ch.channelIndex) {
            return bundle.channels[ch.channelIndex].display.tint.color
        }
        if let match = bundle.channels.first(where: { $0.label == ch.channelLabel }) {
            return match.display.tint.color
        }
        return Color.white.opacity(0.5)
    }

    private func morphology(_ s: DIPSCellStats) -> some View {
        HStack(alignment: .top, spacing: 0) {
            metric("Area (µm²)", fmt(s.areaUm2, 1))
            metric("Solidity", fmt(s.solidity, 2))
            metric("Eccentr.", fmt(s.eccentricity, 2))
            metric("Border (µm)", fmt(s.distanceToBorderUm, 1))
        }
    }

    private func metric(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(verbatim: title).font(.system(size: 10, weight: .medium)).foregroundStyle(Darkroom.tertiary)
            Text(verbatim: value).font(.system(size: 11.5, weight: .semibold, design: .monospaced)).foregroundStyle(Darkroom.text)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func channelTable(_ s: DIPSCellStats) -> some View {
        Grid(alignment: .trailing, horizontalSpacing: 8, verticalSpacing: 3) {
            GridRow {
                Text(verbatim: "λ").gridColumnAlignment(.leading)
                Text(verbatim: "Mean")
                Text(verbatim: "Bg-Corr")
                Text(verbatim: "SNR σ")
                Text(verbatim: "Bleed")
                Text(verbatim: "±")
            }
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(Darkroom.tertiary)
            ForEach(s.channels) { c in
                GridRow {
                    HStack(spacing: 4) {
                        Circle().fill(tint(for: c.wavelengthNm)).frame(width: 7, height: 7)
                        Text(verbatim: "\(c.wavelengthNm)")
                    }
                    .gridColumnAlignment(.leading)
                    Text(verbatim: fmt(c.meanIntensity, 0))
                    Text(verbatim: fmt(c.correctedMean, 0))
                    Text(verbatim: fmt(c.snr, 1))
                    Text(verbatim: fmt(c.localBleed, 2))
                    signChip(c.signalPositive)
                }
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(Darkroom.text)
            }
        }
    }

    private func signChip(_ positive: Bool?) -> some View {
        let on = positive == true
        return Text(verbatim: positive == nil ? "?" : (on ? "+" : "−"))
            .font(.system(size: 10, weight: .heavy, design: .monospaced))
            .frame(width: 16, height: 14)
            .foregroundStyle(on ? Color.black.opacity(0.85) : Darkroom.secondary)
            .background(RoundedRectangle(cornerRadius: 4).fill(on ? WorkbenchPalette.emerald : Color.white.opacity(0.08)))
    }

    private func tint(for nm: Int) -> Color {
        bundle.channels.first { $0.wavelengthNm == nm }?.display.tint.color ?? Color.white.opacity(0.5)
    }
}

// MARK: - Canvas overlays: stage wipe, residual legend, stitching seams

struct StageWipeOverlay: View {
    let model: AppModel
    @ViewState private var isHoveringHandle = false
    @ViewState private var isDraggingHandle = false

    private var drawToolActive: Bool {
        model.roiDrawTool != .none || model.rulerMode || model.spotROIMode || model.isPlacingLandmark
    }

    var body: some View {
        GeometryReader { geo in
            let width = max(geo.size.width, 1)
            let height = max(geo.size.height, 1)
            let x = model.wipePosition * width
            let handleX = min(max(12, x), max(12, width - 12))
            let labels = model.compareLabels
            let passThrough = drawToolActive || model.isSpacePanning
            ZStack(alignment: .topLeading) {
                HStack(spacing: 8) {
                    pill(labels.partner)
                    Text(verbatim: "◀┃▶")
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundStyle(Darkroom.text)
                    pill(labels.current)
                }
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(Capsule().fill(Color.black.opacity(0.62)))
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.16)))
                .shadow(color: .black.opacity(0.45), radius: 8, y: 3)
                .fixedSize()
                .frame(width: width, alignment: .center)
                .padding(.top, 34)
                .allowsHitTesting(false)

                // Full-height 16-pt draggable corridor along the wipe divider (pass-through when a draw tool is active).
                ZStack {
                    Color.clear
                        .frame(width: 16, height: height)
                    ZStack {
                        Capsule()
                            .fill(Color(hex: 0x1A1A1C).opacity(0.93))
                            .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5))
                            .frame(width: 24, height: 44)
                            .shadow(color: .black.opacity(0.5), radius: 6, y: 2)
                        Text(verbatim: "◀▶")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(Color.white.opacity(passThrough ? 0.45 : 0.95))
                    }
                    .opacity(passThrough ? 0.55 : 1.0)
                }
                .frame(width: 24, height: height)
                .contentShape(Rectangle())
                .position(x: handleX, y: height / 2)
                .allowsHitTesting(!passThrough)
                .gesture(
                    DragGesture(minimumDistance: 0, coordinateSpace: .named("wipeSpace"))
                        .onChanged { val in
                            if NSEvent.modifierFlags.contains(.option) || passThrough {
                                if isDraggingHandle {
                                    isDraggingHandle = false
                                    if !isHoveringHandle { NSCursor.arrow.set() }
                                }
                                return
                            }
                            if !isDraggingHandle {
                                isDraggingHandle = true
                                NSCursor.resizeLeftRight.set()
                            }
                            model.setWipe(fraction: val.location.x / width)
                        }
                        .onEnded { _ in
                            isDraggingHandle = false
                            if !isHoveringHandle || passThrough {
                                NSCursor.arrow.set()
                            }
                        }
                )
                .onHover { inside in
                    isHoveringHandle = inside
                    if inside && !passThrough {
                        NSCursor.resizeLeftRight.set()
                    } else if !isDraggingHandle {
                        NSCursor.arrow.set()
                    }
                }
                .onChange(of: passThrough) { _, isPassThrough in
                    if isPassThrough && (isHoveringHandle || isDraggingHandle) {
                        isHoveringHandle = false
                        isDraggingHandle = false
                        NSCursor.arrow.set()
                    }
                }
                .onDisappear {
                    if isHoveringHandle || isDraggingHandle {
                        isHoveringHandle = false
                        isDraggingHandle = false
                        NSCursor.arrow.set()
                    }
                }
                .help("Drag anywhere along the divider to wipe between \(labels.partner.capitalized) and \(labels.current.capitalized)")
            }
            .coordinateSpace(name: "wipeSpace")
            .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
        }
    }

    private func pill(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.system(size: 10.5, weight: .heavy, design: .rounded))
            .tracking(1.2)
            .foregroundStyle(Darkroom.text)
    }
}

struct DiffLegendOverlay: View {
    let model: AppModel

    private var legendPill: some View {
        let labels = model.compareLabels
        return HStack(spacing: 8) {
            Text(verbatim: "Δ \(labels.current) − \(labels.partner)")
                .font(.system(size: 10, weight: .bold, design: .rounded))
                .tracking(0.8)
                .foregroundStyle(Darkroom.secondary)
            Divider().frame(height: 12)
            Text(verbatim: "− Removed").foregroundStyle(WorkbenchPalette.removed)
            ZStack {
                LinearGradient(colors: [WorkbenchPalette.removed, Darkroom.canvas, WorkbenchPalette.amplified],
                               startPoint: .leading, endPoint: .trailing)
                    .frame(width: 84, height: 6)
                    .clipShape(Capsule())
                    .overlay(Capsule().strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5))
                Rectangle().fill(Color.white.opacity(0.5)).frame(width: 1, height: 8)
            }
            Text(verbatim: "+ Amplified").foregroundStyle(WorkbenchPalette.amplified)
            Text(verbatim: "·").foregroundStyle(Darkroom.tertiary)
            Text(verbatim: "Gain \(Int(model.diffGain))×")
                .foregroundStyle(Darkroom.text)
                .monospacedDigit()
            HStack(spacing: 2) {
                Button { model.setDiffGain(model.diffGain - 1) } label: { Image(systemName: "minus") }
                    .disabled(model.diffGain <= 1)
                    .help("Lower residual gain")
                Button { model.setDiffGain(model.diffGain + 1) } label: { Image(systemName: "plus") }
                    .disabled(model.diffGain >= 10)
                    .help("Raise residual gain (up to 10×)")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            Button { model.setCompare(.off) } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(Darkroom.secondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Exit residual view (D / Esc)")
        }
        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(Capsule().fill(Color.black.opacity(0.7)))
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.16)))
        .shadow(color: .black.opacity(0.45), radius: 8, y: 3)
        .fixedSize()
    }

    var body: some View {
        VStack {
            Spacer(minLength: 0)
            ViewThatFits(in: .horizontal) {
                legendPill
                ScrollView(.horizontal, showsIndicators: false) {
                    legendPill
                        .padding(.horizontal, 2)
                }
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 14)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct StitchSeamOverlay: View {
    let model: AppModel
    let overlay: DIPSStitchOverlay

    var body: some View {
        let s = max(model.backingScale, 0.5)
        let tiles = model.renderTiles
        let targetTileIndex = model.gridLayout != nil ? max(0, tiles.count - 1) : 0
        let tileRectPx = tiles.indices.contains(targetTileIndex)
            ? tiles[targetTileIndex].rect
            : CGRect(origin: .zero, size: model.viewportPixelSize)
        let tileRectPt = CGRect(
            x: tileRectPx.minX / s, y: tileRectPx.minY / s,
            width: max(1, tileRectPx.width / s), height: max(1, tileRectPx.height / s)
        )

        // Single viewport/tile-clipped Canvas with `.allowsHitTesting(false)` and ZERO dependency on `model.cursor`
        // (eliminates 120 Hz full-text redraws on mouse move AND prevents Split-Grid border bleed!).
        Canvas { ctx, _ in
            ctx.drawLayer { layerCtx in
                layerCtx.clip(to: Path(tileRectPt))
                let bounds = tileRectPt
                let padBounds = bounds.insetBy(dx: -8, dy: -8)

                // 1. Subtle tile footprint edges
                for tile in overlay.tiles {
                    guard let ir = model.tileImageRect(tile) else { continue }
                    let rect = viewRect(for: ir, tileIndex: targetTileIndex)
                    guard rect.intersects(padBounds) else { continue }
                    strokeClippedRectEdges(ctx: layerCtx, rect: rect, bounds: padBounds,
                                           color: Color.white.opacity(0.24),
                                           style: StrokeStyle(lineWidth: 1))
                }

                // 2. Exact pixel-overlap corridors (tileA ∩ tileB)
                for seam in overlay.seams {
                    guard let ov = model.seamOverlapImageRect(seam) else { continue }
                    let rect = viewRect(for: ov, tileIndex: targetTileIndex)
                    let visFill = rect.intersection(bounds)
                    guard !visFill.isNull, visFill.width > 0.5, visFill.height > 0.5 else { continue }
                    let color = WorkbenchPalette.seam(seam.qualityBucket)
                    layerCtx.fill(Path(visFill), with: .color(color.opacity(0.14)))
                    strokeClippedRectEdges(ctx: layerCtx, rect: rect, bounds: padBounds,
                                           color: color.opacity(0.72),
                                           style: StrokeStyle(lineWidth: 1.2, dash: [6, 4]))
                }

                // 3. Exact blend centerlines
                for seam in overlay.seams {
                    guard let (ia, ib) = model.seamImagePoints(seam) else { continue }
                    let a = model.viewPoint(fromImage: ia, tile: targetTileIndex)
                    let b = model.viewPoint(fromImage: ib, tile: targetTileIndex)
                    guard let (ca, cb) = Self.clipSegment(a, b, to: padBounds) else { continue }
                    let color = WorkbenchPalette.seam(seam.qualityBucket)
                    var path = Path()
                    path.move(to: ca)
                    path.addLine(to: cb)
                    layerCtx.stroke(path, with: .color(Color.black.opacity(0.65)),
                                    style: StrokeStyle(lineWidth: 4, lineCap: .round))
                    layerCtx.stroke(path, with: .color(color),
                                    style: StrokeStyle(lineWidth: 2, lineCap: .round))
                }

                // 4. Tile badges (F0..F99)
                for tile in overlay.tiles {
                    guard let ir = model.tileImageRect(tile) else { continue }
                    let rect = viewRect(for: ir, tileIndex: targetTileIndex)
                    guard rect.width >= 42, rect.height >= 34 else { continue }
                    let insetX: CGFloat = tile.gridCol > 0 ? min(rect.width * 0.14, 38) : 10
                    let insetY: CGFloat = tile.gridRow > 0 ? min(rect.height * 0.14, 38) : 10
                    let bx = rect.minX + insetX
                    let by = rect.minY + insetY
                    guard bx >= bounds.minX + 4, by >= bounds.minY + 4,
                          bx <= bounds.maxX - 36, by <= bounds.maxY - 22 else { continue }
                    let badgeText = Text(verbatim: "F\(tile.id)")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(Color.white.opacity(0.92))
                    let resolved = layerCtx.resolve(badgeText)
                    let ts = resolved.measure(in: CGSize(width: 60, height: 20))
                    let pillRect = CGRect(x: bx, y: by, width: ts.width + 10, height: ts.height + 4)
                    let rPath = Path(roundedRect: pillRect, cornerRadius: 4)
                    layerCtx.fill(rPath, with: .color(Color.black.opacity(0.72)))
                    layerCtx.stroke(rPath, with: .color(Color.white.opacity(0.24)), lineWidth: 0.6)
                    layerCtx.draw(resolved, at: CGPoint(x: pillRect.midX, y: pillRect.midY), anchor: .center)
                }

                // 5. Smart seam pills — shared visibility filter with `handleSeamPillClick` so rendering and hit-testing match 100%!
                let pillInsetX = min(76, bounds.width * 0.2)
                let pillInsetY = min(52, bounds.height * 0.2)
                let pillBounds = bounds.insetBy(dx: pillInsetX, dy: pillInsetY)
                let visibleSeams = model.visibleSeamPills(in: overlay)

                for seam in visibleSeams {
                    guard let (ia, ib) = model.seamImagePoints(seam) else { continue }
                    let a = model.viewPoint(fromImage: ia, tile: targetTileIndex)
                    let b = model.viewPoint(fromImage: ib, tile: targetTileIndex)
                    guard let (ca, cb) = Self.clipSegment(a, b, to: pillBounds) else { continue }
                    let segLen = hypot(cb.x - ca.x, cb.y - ca.y)
                    let mid = CGPoint(x: (ca.x + cb.x) * 0.5, y: (ca.y + cb.y) * 0.5)
                    let compact = segLen < 135
                    let label = compact
                        ? String(format: "F%d↔F%d · %.2f", seam.tileA, seam.tileB, seam.confidence)
                        : String(format: "F%d↔F%d · %.2f · Δ%.1fpx", seam.tileA, seam.tileB, seam.confidence, seam.residualPx)
                    let accent = WorkbenchPalette.seam(seam.qualityBucket)
                    let fillSolid = seam.confidence < 0.85
                    let textColor = fillSolid ? Color.black.opacity(0.92) : Color.white.opacity(0.92)
                    let text = Text(label)
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(textColor)
                    let resolved = layerCtx.resolve(text)
                    let ts = resolved.measure(in: CGSize(width: 210, height: 20))
                    let dotPad: CGFloat = fillSolid ? 0 : 10
                    let pillW = ts.width + 14 + dotPad
                    let pillH = ts.height + 5
                    let pillRect = CGRect(x: mid.x - pillW * 0.5, y: mid.y - pillH * 0.5,
                                          width: pillW, height: pillH)
                    let rPath = Path(roundedRect: pillRect, cornerRadius: pillH * 0.5)
                    if fillSolid {
                        layerCtx.fill(rPath, with: .color(accent.opacity(0.92)))
                        layerCtx.stroke(rPath, with: .color(Color.black.opacity(0.5)), lineWidth: 0.7)
                        layerCtx.draw(resolved, at: mid, anchor: .center)
                    } else {
                        layerCtx.fill(rPath, with: .color(Color.black.opacity(0.70)))
                        layerCtx.stroke(rPath, with: .color(accent.opacity(0.62)), lineWidth: 0.8)
                        let dotRect = CGRect(x: pillRect.minX + 6, y: pillRect.midY - 3, width: 6, height: 6)
                        layerCtx.fill(Path(ellipseIn: dotRect), with: .color(accent))
                        layerCtx.draw(resolved, at: CGPoint(x: mid.x + dotPad * 0.45, y: mid.y), anchor: .center)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
    }

    private func viewRect(for imageRect: CGRect, tileIndex: Int) -> CGRect {
        let tl = model.viewPoint(fromImage: CGPoint(x: imageRect.minX, y: imageRect.minY), tile: tileIndex)
        let br = model.viewPoint(fromImage: CGPoint(x: imageRect.maxX, y: imageRect.maxY), tile: tileIndex)
        return CGRect(x: min(tl.x, br.x), y: min(tl.y, br.y),
                      width: abs(br.x - tl.x), height: abs(br.y - tl.y))
    }

    /// Draws only the actual segments of a rectangle's 4 edges that fall inside `bounds`.
    private func strokeClippedRectEdges(ctx: GraphicsContext, rect: CGRect, bounds: CGRect, color: Color, style: StrokeStyle) {
        let edges: [(CGPoint, CGPoint)] = [
            (CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY)),
            (CGPoint(x: rect.maxX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.maxY)),
            (CGPoint(x: rect.maxX, y: rect.maxY), CGPoint(x: rect.minX, y: rect.maxY)),
            (CGPoint(x: rect.minX, y: rect.maxY), CGPoint(x: rect.minX, y: rect.minY)),
        ]
        var path = Path()
        var any = false
        for (p1, p2) in edges {
            if let (c1, c2) = Self.clipSegment(p1, p2, to: bounds) {
                path.move(to: c1)
                path.addLine(to: c2)
                any = true
            }
        }
        if any { ctx.stroke(path, with: .color(color), style: style) }
    }

    /// Liang-Barsky exact line-segment clipping to a viewport rectangle (prevents huge coordinates at 3200% zoom).
    static func clipSegment(_ p0: CGPoint, _ p1: CGPoint, to rect: CGRect) -> (CGPoint, CGPoint)? {
        guard rect.width > 0, rect.height > 0 else { return nil }
        let dx = p1.x - p0.x
        let dy = p1.y - p0.y
        var t0: CGFloat = 0
        var t1: CGFloat = 1
        let checks: [(CGFloat, CGFloat)] = [
            (-dx, p0.x - rect.minX),
            ( dx, rect.maxX - p0.x),
            (-dy, p0.y - rect.minY),
            ( dy, rect.maxY - p0.y),
        ]
        for (p, q) in checks {
            if abs(p) < 1e-9 {
                if q < 0 { return nil }
            } else {
                let r = q / p
                if p < 0 {
                    if r > t1 { return nil }
                    if r > t0 { t0 = r }
                } else {
                    if r < t0 { return nil }
                    if r < t1 { t1 = r }
                }
            }
        }
        return (
            CGPoint(x: p0.x + t0 * dx, y: p0.y + t0 * dy),
            CGPoint(x: p0.x + t1 * dx, y: p0.y + t1 * dy)
        )
    }
}

/// Top-center Stitch Seam summary ribbon (rendered inside `CanvasOverlays`'s unified non-overlapping stack).
struct StitchSeamTopRibbon: View {
    let model: AppModel
    let overlay: DIPSStitchOverlay

    var body: some View {
        let maxRibbonWidth = max(260, model.viewportPixelSize.width / max(model.backingScale, 0.5) - 24)
        HStack(spacing: 8) {
            Image(systemName: "square.grid.3x3")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(WorkbenchPalette.emerald)
            Text(verbatim: String(
                format: "%d×%d · %d seams · mean %.2f · IRLS Δ%.2f px · %.0f%% overlap",
                overlay.gridCols, overlay.gridRows, overlay.seams.count,
                overlay.meanConfidence ?? 0, overlay.meanResidualPx, overlay.overlapPercent
            ))
            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
            .foregroundStyle(Darkroom.text)
            .lineLimit(1)
            .truncationMode(.middle)
            Button { model.openStitchInspector() } label: {
                Label("Graph & Pre-Stitch…", systemImage: "slider.horizontal.below.square.filled.and.square")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
            Button { model.toggleSeams() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(Darkroom.secondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Hide stitching seams overlay (S)")
        }
        .padding(.horizontal, 10).padding(.vertical, 5)
        .frame(maxWidth: maxRibbonWidth)
        .background(Capsule().fill(Color.black.opacity(0.78)))
        .overlay(Capsule().strokeBorder(WorkbenchPalette.emerald.opacity(0.35)))
        .shadow(color: .black.opacity(0.5), radius: 8, y: 3)
    }
}

// MARK: - DIPS runner sheet (⇧⌘D)

struct DIPSRunnerSheet: View {
    let model: AppModel
    @ViewState private var copied = false
    @ViewState private var isConsoleManuallyCollapsed = false

    private static let processProjectionOptions: [String] = ["maximum", "sum", "mean", "stack"]
    private static let processTiffFormatOptions: [String] = ["imagej", "ome"]

    private var session: DIPSRunnerSession { model.runner }

    private var isConsoleExpanded: Bool {
        session.isRunning || !session.console.isEmpty || !isConsoleManuallyCollapsed
    }

    static func friendlyPathLabel(_ rawPath: String) -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return trimmed }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if trimmed == home { return "~" }
        if trimmed.hasPrefix(home + "/") {
            return "~" + String(trimmed.dropFirst(home.count))
        }
        let tmpRoot = FileManager.default.temporaryDirectory.standardizedFileURL.path
        let isTemp = trimmed.hasPrefix(tmpRoot)
            || trimmed.hasPrefix("/var/folders/")
            || trimmed.hasPrefix("/private/var/folders/")
            || trimmed.hasPrefix("/tmp/")
            || trimmed.hasPrefix("/private/tmp/")
        if isTemp {
            let url = URL(fileURLWithPath: trimmed)
            let name = url.lastPathComponent
            let parent = url.deletingLastPathComponent().lastPathComponent
            if !parent.isEmpty && parent != "T" && parent != "tmp" && parent != "/" {
                return "\(name)  (\(parent))"
            }
            return name
        }
        return trimmed
    }

    private static func abbreviatedPath(_ rawPath: String) -> String {
        friendlyPathLabel(rawPath)
    }

    private static func normalizedCommandPreview(_ raw: String) -> String {
        raw.replacingOccurrences(of: "  # ", with: " # ")
    }

    private static func displayCommandPreview(_ normalized: String) -> String {
        var out = normalized
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if !home.isEmpty {
            out = out.replacingOccurrences(of: home, with: "~")
        }
        let tmp = FileManager.default.temporaryDirectory.standardizedFileURL.path
        let tmpWithSlash = tmp.hasSuffix("/") ? tmp : tmp + "/"
        out = out.replacingOccurrences(of: tmpWithSlash, with: "<tmp>/")
        if let regex = try? NSRegularExpression(pattern: "(?:/private)?/var/folders/[^/\\s\"']+/[^/\\s\"']+/T/") {
            let range = NSRange(out.startIndex..<out.endIndex, in: out)
            out = regex.stringByReplacingMatches(in: out, options: [], range: range, withTemplate: "<tmp>/")
        }
        return out
    }

    private func cellposeExecutionSummary(cellposeROIs: [ROIScopeGeometry]) -> (display: String, copyable: String) {
        guard let b = model.bundle else {
            let msg = "Open any image in Fieldglass (.ims, OME-TIFF, BigTIFF, PNG, .npy) to run Cellpose segmentation."
            return (msg, msg)
        }
        let c = session.cellposeConfig
        let chLabel = b.channels.indices.contains(c.primaryChannelIndex)
            ? b.channels[c.primaryChannelIndex].label
            : "C\(c.primaryChannelIndex + 1)"
        let diamStr = c.diameterPx > 0 ? String(format: "%.0f px", c.diameterPx) : "auto"
        let flowStr = String(format: "%.2f", c.flowThreshold)
        let probStr = String(format: "%.1f", c.cellprobThreshold)
        let scopeStr: String = {
            if cellposeROIs.count > 1 { return "\(cellposeROIs.count) ROIs" }
            if let r = cellposeROIs.first {
                let w = max(1, r.width)
                let h = max(1, r.height)
                return "\(r.name) (\(w)×\(h))"
            }
            if let crop = model.activeRegionContext?.rect, c.roiScope != .fullImage {
                return "ROI \(Int(crop.width.rounded()))×\(Int(crop.height.rounded()))"
            }
            return "full \(b.width)×\(b.height)"
        }()
        let modelName = URL(fileURLWithPath: c.modelNameOrPath).lastPathComponent
        let scaleTag = c.intensityScaling == .linear ? "" : " · scale=\(c.intensityScaling.rawValue)"
        let outName: String = {
            let trimmed = session.cellposeOutputMaskPath.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return URL(fileURLWithPath: trimmed).lastPathComponent }
            return "\(b.title)_mask.tif"
        }()
        let summary = "model=\(modelName) · gpu=\(c.device) · ch=\(chLabel) · diam=\(diamStr) · flow=\(flowStr) · cellprob=\(probStr) · min=\(c.minSizePx) px\(scaleTag) · \(scopeStr) → \(outName)"
        return (summary, summary)
    }

    var body: some View {
        GeometryReader { geo in
            let expanded = isConsoleExpanded
            let maxConfigHeight = expanded
                ? max(220.0, floor(geo.size.height - 220.0))
                : max(240.0, floor(geo.size.height - 170.0))
            let configStack = VStack(alignment: .leading, spacing: 10) {
                if session.kind == .spots {
                    spotiflowBatchCard
                } else if session.kind == .cellpose {
                    cellposeAnyImageCard
                } else {
                    optionsCard
                }
                environmentAndCommandCard
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 8) {
                    header
                    stepPicker
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(Darkroom.sidebar)

                Rectangle().fill(Darkroom.hairline).frame(height: 1)

                ViewThatFits(in: .vertical) {
                    configStack
                        .fixedSize(horizontal: false, vertical: true)

                    ScrollView {
                        configStack
                    }
                    .frame(maxHeight: maxConfigHeight)
                }

                if expanded {
                    Rectangle().fill(Darkroom.hairline).frame(height: 1)
                    console
                        .frame(minHeight: 96, maxHeight: .infinity)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                } else {
                    Spacer(minLength: 0)
                    Rectangle().fill(Darkroom.hairline).frame(height: 1)
                    collapsedConsoleStrip
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                }

                Rectangle().fill(Darkroom.hairline).frame(height: 1)

                footer
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .animation(.easeOut(duration: 0.16), value: expanded)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Darkroom.sidebar)
        .preferredColorScheme(.dark)
        .onAppear {
            configureAutoAttachCallbacks()
        }
        .onChange(of: session.cellposeConfig.modelNameOrPath) { _, _ in
            session.refreshSuggestedCellposeOutputMaskPath(bundle: model.bundle)
        }
        .onChange(of: session.cellposeConfig.layerName) { _, _ in
            session.refreshSuggestedCellposeOutputMaskPath(bundle: model.bundle)
        }
        .onChange(of: session.cellposeConfig.roiScope) { _, _ in
            session.refreshSuggestedCellposeOutputMaskPath(bundle: model.bundle)
        }
    }

    private func configureAutoAttachCallbacks() {
        let appModel = model
        session.onCellposeSucceeded = { [weak appModel] maskURL, mode, layerName, scopeLabel, modelLabel, capturedToken in
            guard let appModel else { return }
            if let capturedToken, capturedToken != appModel.loadToken { return }
            appModel.attachMaskOverlay(
                from: maskURL,
                mode: mode,
                layerName: layerName,
                source: .cellposeSAM,
                roiScopeLabel: scopeLabel,
                modelLabel: modelLabel,
                expectedLoadToken: capturedToken,
                onResult: { [weak appModel] attached in
                    if attached {
                        appModel?.runner.lastCellposeDidAutoAttach = true
                    }
                }
            )
        }
        session.onSpotiflowSucceeded = { [weak appModel] outURL, capturedToken in
            guard let appModel else { return }
            if capturedToken >= 0 && capturedToken != appModel.loadToken { return }
            appModel.loadSpotiflowFromDirectory(outURL) { [weak appModel] attached in
                if attached {
                    appModel?.runner.lastSpotiflowDidAutoAttach = true
                }
            }
        }
    }

    private var header: some View {
        let isDIPSCLIStage = (session.kind != .cellpose && session.kind != .spots)
        return HStack(spacing: 8) {
            Image(systemName: "play.rectangle")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Darkroom.secondary)
            Text("Pipeline & AI Runner")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Darkroom.text)
            Spacer()
            if session.kind == .spots && model.bundle != nil {
                Button {
                    model.openSpotManager(tab: .layers)
                } label: {
                    Label("Open Spots…", systemImage: "dot.scope")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showSpotManager))
                .help("Open unified Spots & RS-FISH workspace — DoG + RS, Fiji RS-FISH, layers, PSF & Overlap (⇧⌘O)")
            }
            if isDIPSCLIStage && model.isDIPSStudioInstalled {
                Button {
                    let customDir: URL? = session.inputPath.trimmingCharacters(in: .whitespaces).isEmpty ? nil : session.inputURL
                    var studioOpts = session.options
                    if session.kind == .zproject {
                        studioOpts.projection = session.zprojectMethod
                    }
                    model.openInDIPSStudio(
                        stage: session.kind,
                        singleStageOnly: true,
                        customPath: customDir,
                        options: studioOpts
                    )
                } label: {
                    Label("Open in DIPS Studio", systemImage: "arrow.up.forward.app")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .help("Open this dataset and stage in DIPS Studio for full CLI options, multi-folder batching, and Remote SSH/Slurm GPU")
            }
            WorkbenchWindowTrailingControls(model: model, kind: .runner, showPin: true, onClose: nil)
        }
    }

    private var stepPicker: some View {
        DarkroomSegmentedSwitch(
            options: DIPSCommandKind.allCases.map { (value: $0, title: Self.shortTitle($0)) },
            selection: session.kind,
            compact: true,
            fill: true
        ) { next in
            copied = false
            model.openRunner(next)
        }
        .disabled(session.isRunning)
    }

    static func shortTitle(_ kind: DIPSCommandKind) -> String {
        switch kind {
        case .process: return "Process"
        case .denoise: return "Denoise"
        case .stitch: return "Stitch"
        case .segment: return "DIPS Seg"
        case .cellpose: return "Cellpose"
        case .stats: return "Stats"
        case .spots: return "Spots"
        case .zproject: return "Z-Project"
        }
    }

    private func formRow<Content: View>(
        _ label: String,
        labelWidth: CGFloat = 100,
        @ViewBuilder content: () -> Content
    ) -> some View {
        HStack(spacing: 8) {
            Text(verbatim: label)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Darkroom.secondary)
                .frame(width: labelWidth, alignment: .trailing)
                .lineLimit(1)
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var cellposeAnyImageCard: some View {
        let channels = model.bundle?.channels ?? []
        let resolvedROIs = model.resolveROIGeometries(for: session.cellposeConfig.roiScope)
        let cfgBinding = Binding(get: { session.cellposeConfig }, set: { session.cellposeConfig = $0 })
        let isCustomModel = !CellposeRunConfig.builtinModels.contains(session.cellposeConfig.modelNameOrPath)
        let isFociPreset = session.cellposeConfig.modelNameOrPath == "cpsam"
            && (session.cellposeConfig.layerName == "Foci"
                || (session.cellposeConfig.diameterPx > 0 && session.cellposeConfig.diameterPx <= 15 && session.cellposeConfig.cellprobThreshold <= -0.5))

        let primaryChannelOptions: [(value: Int, title: String)] = channels.isEmpty
            ? [(value: 0, title: "C1")]
            : channels.map { (value: $0.index, title: "C\($0.index + 1) · \($0.label)") }
        let nuclearChannelOptions: [(value: Int, title: String)] =
            [(value: -1, title: "None (1-ch)")] + channels.map { (value: $0.index, title: "C\($0.index + 1) · \($0.label)") }
        let formColumns = [
            GridItem(.flexible(), spacing: 14),
            GridItem(.flexible(), spacing: 14),
        ]

        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                Image(systemName: "brain.head.profile")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Darkroom.secondary)
                Text("Cellpose Segmentation")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Darkroom.text)
                if let b = model.bundle {
                    Text(verbatim: "· \(b.title) (\(b.width)×\(b.height))")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(Darkroom.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 4)
            }

            HStack(spacing: 5) {
                Text("Presets")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(Darkroom.tertiary)
                Button("CellposeSAM") { session.applyCellposePreset("cpsam", bundle: model.bundle) }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: session.cellposeConfig.modelNameOrPath == "cpsam" && !isFociPreset))
                    .help("Cellpose v4 CellposeSAM foundation model (auto MPS/CUDA GPU)")
                Button("Nuclei (DAPI)") { session.applyCellposePreset("nuclei", bundle: model.bundle) }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: session.cellposeConfig.modelNameOrPath == "nuclei"))
                Button("Cyto3") { session.applyCellposePreset("cyto3", bundle: model.bundle) }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: session.cellposeConfig.modelNameOrPath == "cyto3"))
                    .help("Cellpose v3 Cyto3 (Membrane + Nuclear channels)")
                Button("Foci / Small") { session.applyCellposePreset("foci", bundle: model.bundle) }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: isFociPreset))
                    .help("CellposeSAM tuned for small foci / puncta: Diam = 8 px (3.75× upscale), Flow = 0.80, Cellprob = -1.5, Min = 5 px, clipped Log (log1p) scaling")
                Spacer(minLength: 4)
                Button { chooseCustomCellposeModel() } label: {
                    Label("Custom Model…", systemImage: "folder.badge.plus")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
            }

            LazyVGrid(columns: formColumns, alignment: .leading, spacing: 8) {
                formRow("Model") {
                    if isCustomModel {
                        HStack(spacing: 6) {
                            Text(verbatim: URL(fileURLWithPath: session.cellposeConfig.modelNameOrPath).lastPathComponent)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(Darkroom.text)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .padding(.horizontal, 8)
                                .frame(maxWidth: .infinity, minHeight: 24, maxHeight: 24, alignment: .leading)
                                .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl).fill(Darkroom.well))
                            Button {
                                session.cellposeConfig.modelNameOrPath = "cpsam"
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 10, weight: .semibold))
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
                            .help("Revert to built-in Cellpose model")
                        }
                    } else {
                        DarkroomPopUp(
                            options: CellposeRunConfig.builtinModels.map { (value: $0, title: $0) },
                            selection: cfgBinding.modelNameOrPath,
                            compact: true,
                            fill: true
                        )
                    }
                }

                formRow("Primary Channel") {
                    DarkroomPopUp(
                        options: primaryChannelOptions,
                        selection: cfgBinding.primaryChannelIndex,
                        compact: true,
                        fill: true
                    )
                    .disabled(channels.isEmpty)
                }

                formRow("Nuclear Channel") {
                    DarkroomPopUp(
                        options: nuclearChannelOptions,
                        selection: Binding<Int>(
                            get: { session.cellposeConfig.secondaryChannelIndex ?? -1 },
                            set: { session.cellposeConfig.secondaryChannelIndex = ($0 < 0 ? nil : $0) }
                        ),
                        compact: true,
                        fill: true
                    )
                    .disabled(channels.count < 2)
                }

                formRow("Scaling") {
                    DarkroomPopUp(
                        options: CellposeIntensityScaling.allCases.map { (value: $0, title: $0.displayName) },
                        selection: cfgBinding.intensityScaling,
                        compact: true,
                        fill: true,
                        helpText: "Linear: standard 1–99% scaling. Log (log1p): compresses extreme bright spikes so dim foci/puncta segment cleanly. Display (B/W/γ): matches your active sidebar windowing."
                    )
                }

                formRow("Diameter (px)") {
                    HStack(spacing: 6) {
                        LocaleSafeDoubleField(
                            placeholder: "0 = auto",
                            value: cfgBinding.diameterPx,
                            fractionDigits: 0,
                            minValue: 0.0
                        )
                        Text("0 = auto")
                            .font(.system(size: 10))
                            .foregroundStyle(Darkroom.tertiary)
                            .fixedSize()
                    }
                }
                .help("Expected object diameter in pixels (0 lets Cellpose estimate diameter automatically)")

                formRow("Flow") {
                    HStack(spacing: 6) {
                        LocaleSafeDoubleField(
                            placeholder: "0.40",
                            value: cfgBinding.flowThreshold,
                            fractionDigits: 2,
                            minValue: 0.0
                        )
                        Text("Flow error threshold")
                            .font(.system(size: 10))
                            .foregroundStyle(Darkroom.tertiary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .help("Flow error threshold — maximum allowed gradient flow error (default 0.40; raise to 0.80 to keep more small foci)")

                formRow("Cellprob") {
                    HStack(spacing: 6) {
                        LocaleSafeDoubleField(
                            placeholder: "0.0",
                            value: cfgBinding.cellprobThreshold,
                            fractionDigits: 1
                        )
                        Text("Cell probability threshold")
                            .font(.system(size: 10))
                            .foregroundStyle(Darkroom.tertiary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .help("Cell probability threshold — lower negative values (e.g. -1.0) capture dimmer or smaller objects; higher values are stricter")

                formRow("Min size (px)") {
                    LocaleSafeIntField(
                        placeholder: "15",
                        value: cfgBinding.minSizePx,
                        minValue: 0
                    )
                }
                .help("Minimum segmented object area in pixels (smaller regions are filtered out)")

                formRow("Scope") {
                    HStack(spacing: 6) {
                        DarkroomPopUp(
                            options: ROIRunScope.allCases.map { (value: $0, title: $0.rawValue) },
                            selection: cfgBinding.roiScope,
                            compact: true,
                            fill: true
                        )
                        if session.cellposeConfig.roiScope != .fullImage {
                            Text(verbatim: resolvedROIs.isEmpty ? "0 ROIs" : "\(resolvedROIs.count) ROI\(resolvedROIs.count == 1 ? "" : "s")")
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .foregroundStyle(resolvedROIs.isEmpty ? Darkroom.amber : WorkbenchPalette.emerald)
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(Capsule().fill((resolvedROIs.isEmpty ? Darkroom.amber : WorkbenchPalette.emerald).opacity(0.14)))
                                .fixedSize()
                        }
                    }
                }

                formRow("Output") {
                    DarkroomPopUp(
                        options: CellposeOutputMode.allCases.map { (value: $0, title: $0.rawValue) },
                        selection: cfgBinding.outputMode,
                        compact: true,
                        fill: true
                    )
                }

                formRow("Layer") {
                    TextField("CellposeSAM", text: cfgBinding.layerName)
                        .font(.system(size: 11, design: .monospaced))
                        .darkroomField(height: 24)
                }

                formRow("Attach") {
                    DarkroomSwitchToggle(
                        "Auto-attach mask layer",
                        isOn: Binding(
                            get: { session.autoAttachCellposeMask },
                            set: { session.autoAttachCellposeMask = $0 }
                        ),
                        compact: true,
                        helpText: "Automatically attach the produced mask layer to the active canvas when Cellpose finishes",
                        fill: true
                    )
                }
            }

            if session.cellposeConfig.roiScope != .fullImage && resolvedROIs.isEmpty {
                Text("Draw a crop box (X) or select an ROI first — or switch Scope to Full Image.")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Darkroom.amber)
            }

            formRow("Mask") {
                HStack(spacing: 6) {
                    MiddleTruncatingPathField(
                        placeholder: "Output *_mask.tif path",
                        text: Binding(
                            get: { session.cellposeOutputMaskPath },
                            set: { session.setCustomCellposeOutputMaskPath($0) }
                        ),
                        fontSize: 10.5
                    )
                    Button("Choose…") { chooseCellposeOutputMask() }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
                        .fixedSize()
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).fill(Darkroom.card))
        .disabled(session.isRunning)
    }

    private var availableSpotChannelOptions: [(token: Int, label: String, color: Color)] {
        guard let b = model.bundle, !b.channels.isEmpty else {
            return [
                (488, "488", ChannelTint.green.color),
                (561, "561", ChannelTint.magenta.color),
                (637, "637", ChannelTint.cyan.color),
            ]
        }
        var seen = Set<Int>()
        var options: [(token: Int, label: String, color: Color)] = []
        for (idx, ch) in b.channels.enumerated() {
            let token = ch.wavelengthNm ?? (idx + 1)
            guard seen.insert(token).inserted else { continue }
            let label: String
            if let nm = ch.wavelengthNm {
                label = "\(nm)"
            } else {
                let trimmed = ch.label.trimmingCharacters(in: .whitespacesAndNewlines)
                label = (!trimmed.isEmpty && trimmed.count <= 8) ? trimmed : "C\(idx + 1)"
            }
            let rgb = ch.display.representativeRGB()
            let color = Color(red: Double(rgb.r), green: Double(rgb.g), blue: Double(rgb.b))
            options.append((token, label, color))
        }
        return options
    }

    private var hasEmptyEnabledSpotiflowRun: Bool {
        session.spotiflowRuns.contains { $0.enabled && $0.channels.isEmpty }
    }

    private var spotiflowBatchCard: some View {
        let resolvedSpotROIs = model.resolveROIGeometries(for: session.spotiflowROIScope)

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "dot.scope")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Darkroom.secondary)
                Text("Spotiflow Batch")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Darkroom.text)
                if let b = model.bundle {
                    let dimSuffix: String = {
                        guard let d = b.stackDimensions else { return "" }
                        if d.isMIP { return " (MIP)" }
                        if d.sizeZ > 1 { return " (Z \(d.currentZ + 1)/\(d.sizeZ))" }
                        return ""
                    }()
                    Text(verbatim: "· \(b.title)\(dimSuffix)")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(Darkroom.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 4)
                HStack(spacing: 6) {
                    DarkroomPopUp(
                        options: ROIRunScope.allCases.map { (value: $0, title: $0.rawValue) },
                        selection: Binding(get: { session.spotiflowROIScope }, set: { session.spotiflowROIScope = $0 }),
                        prefix: "Scope:",
                        compact: true
                    )
                    if session.spotiflowROIScope != .fullImage {
                        Text(verbatim: resolvedSpotROIs.isEmpty ? "0 ROIs" : "\(resolvedSpotROIs.count) ROI\(resolvedSpotROIs.count == 1 ? "" : "s")")
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundStyle(resolvedSpotROIs.isEmpty ? Darkroom.amber : WorkbenchPalette.emerald)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Capsule().fill((resolvedSpotROIs.isEmpty ? Darkroom.amber : WorkbenchPalette.emerald).opacity(0.14)))
                    }
                }
            }

            if session.spotiflowROIScope != .fullImage && resolvedSpotROIs.isEmpty {
                Text("Draw a crop box (X) or select an ROI first — or switch Scope to Full Image.")
                    .font(.system(size: 10))
                    .foregroundStyle(Darkroom.amber)
            }

            HStack(spacing: 5) {
                Text("Presets").font(.system(size: 10)).foregroundStyle(Darkroom.tertiary)
                Button("Single (general)") { session.applySingleSpotiflowPreset(for: model.bundle) }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .help("Single general model on non-DAPI fluorescence channels")
                Button("Compare 3 Models") { session.applyCompareModelsPreset(for: model.bundle) }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .help("Queue general + hybiss + synth_complex into side-by-side named runs for instant F1/consensus comparison")
                Button("Per-Channel") { session.applyPerChannelPreset(for: model.bundle) }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .help("Create an independent Spotiflow run per non-DAPI channel")
                Spacer(minLength: 4)
                Button { session.addSpotiflowRun(model: "hybiss", bundle: model.bundle) } label: {
                    Label("Add Run", systemImage: "plus")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                Button { chooseCustomSpotiflowModel() } label: {
                    Label("Local Model…", systemImage: "folder.badge.plus")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .help("Add a custom locally trained Spotiflow model folder")
            }

            ScrollView {
                VStack(spacing: 5) {
                    ForEach(Array(session.spotiflowRuns.enumerated()), id: \.element.id) { idx, run in
                        spotiflowRunRow(index: idx, run: run)
                    }
                    if session.spotiflowRuns.isEmpty {
                        Text("No Spotiflow runs queued — pick a preset above or click + Add Run.")
                            .font(.system(size: 10.5))
                            .foregroundStyle(Darkroom.tertiary)
                            .padding(.vertical, 12)
                    }
                }
            }
            .frame(minHeight: 104, maxHeight: 184)

            if hasEmptyEnabledSpotiflowRun {
                Text("Select at least one channel for each enabled Spotiflow run.")
                    .font(.system(size: 10))
                    .foregroundStyle(Darkroom.amber)
            }

            HStack(spacing: 6) {
                Text("Output").font(.system(size: 10.5)).foregroundStyle(Darkroom.tertiary).frame(width: 44, alignment: .leading)
                MiddleTruncatingPathField(
                    placeholder: "Path to _spots directory",
                    text: Binding(get: { session.spotiflowOutputPath }, set: { session.spotiflowOutputPath = $0 }),
                    fontSize: 10.5
                )
                Button("Choose…") { chooseSpotiflowOutput() }.buttonStyle(DarkroomButtonStyle(compact: true))
                DarkroomSwitchToggle(
                    "Auto-attach",
                    isOn: Binding(
                        get: { session.autoAttachSpotiflowResults },
                        set: { session.autoAttachSpotiflowResults = $0 }
                    ),
                    compact: true,
                    helpText: "Automatically load & overlay Spotiflow detections onto the active canvas when finished"
                )
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).fill(Darkroom.card))
        .disabled(session.isRunning)
    }

    @ViewBuilder
    private func spotiflowRunRow(index: Int, run: SpotiflowRunConfig) -> some View {
        let isCustom = !SpotiflowRunConfig.builtinModels.contains(run.modelNameOrPath)
        HStack(spacing: 6) {
            let isRunEnabled = session.spotiflowRuns.indices.contains(index) ? session.spotiflowRuns[index].enabled : false
            DarkroomTogglePill(
                nil,
                systemImage: "checkmark",
                isOn: isRunEnabled,
                compact: true,
                helpText: isRunEnabled ? "Run enabled — click to skip" : "Run skipped — click to enable"
            ) {
                if session.spotiflowRuns.indices.contains(index) {
                    session.spotiflowRuns[index].enabled.toggle()
                }
            }

            TextField("Run label", text: Binding(
                get: { session.spotiflowRuns.indices.contains(index) ? session.spotiflowRuns[index].label : "" },
                set: { if session.spotiflowRuns.indices.contains(index) { session.spotiflowRuns[index].label = $0 } }
            ))
            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
            .darkroomField(height: 24)
            .frame(width: 118)

            if isCustom {
                Text(verbatim: "local: \(URL(fileURLWithPath: run.modelNameOrPath).lastPathComponent)")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(WorkbenchPalette.emerald)
                    .padding(.horizontal, 6).padding(.vertical, 3)
                    .background(RoundedRectangle(cornerRadius: 4).fill(WorkbenchPalette.emerald.opacity(0.14)))
                    .frame(width: 122, alignment: .leading)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(run.modelNameOrPath)
            } else {
                DarkroomPopUp(
                    options: SpotiflowRunConfig.builtinModels.map { (value: $0, title: $0) },
                    selection: Binding(
                        get: { session.spotiflowRuns.indices.contains(index) ? session.spotiflowRuns[index].modelNameOrPath : "general" },
                        set: { newVal in
                            guard session.spotiflowRuns.indices.contains(index) else { return }
                            let old = session.spotiflowRuns[index].modelNameOrPath
                            session.spotiflowRuns[index].modelNameOrPath = newVal
                            if session.spotiflowRuns[index].label == old {
                                session.spotiflowRuns[index].label = newVal
                            }
                        }
                    ),
                    compact: true,
                    fill: true
                )
                .frame(width: 124)
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 3) {
                    ForEach(availableSpotChannelOptions, id: \.token) { opt in
                        let on = run.channels.contains(opt.token)
                        Button {
                            guard session.spotiflowRuns.indices.contains(index) else { return }
                            if on {
                                session.spotiflowRuns[index].channels.removeAll { $0 == opt.token }
                            } else {
                                session.spotiflowRuns[index].channels.append(opt.token)
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Circle()
                                    .fill(opt.color)
                                    .opacity(on ? 1.0 : 0.45)
                                    .frame(width: 5.5, height: 5.5)
                                Text(verbatim: opt.label)
                                    .font(.system(size: 10, weight: on ? .semibold : .medium, design: .monospaced))
                            }
                            .padding(.horizontal, 6).padding(.vertical, 3)
                            .foregroundStyle(on ? Darkroom.text : Darkroom.secondary)
                            .background(
                                RoundedRectangle(cornerRadius: DarkroomMetrics.radiusBadge)
                                    .fill(on ? Color.white.opacity(0.16) : Color.white.opacity(0.06))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: DarkroomMetrics.radiusBadge)
                                    .strokeBorder(Color.white.opacity(on ? 0.16 : 0.0), lineWidth: 0.5)
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            let probBinding = Binding<Double>(
                get: { session.spotiflowRuns.indices.contains(index) ? session.spotiflowRuns[index].probThreshold : 0.3 },
                set: { newVal in
                    guard session.spotiflowRuns.indices.contains(index) else { return }
                    session.spotiflowRuns[index].probThreshold = min(max(newVal, 0.05), 0.99)
                }
            )
            HStack(spacing: 3) {
                Text("p≥").font(.system(size: 10, design: .monospaced)).foregroundStyle(Darkroom.tertiary)
                LocaleSafeDoubleField(
                    placeholder: "0.30",
                    value: probBinding,
                    fractionDigits: 2,
                    minValue: 0.05,
                    maxValue: 0.99,
                    fontSize: 10.5
                )
                .frame(width: 52)
            }

            DarkroomSwitchToggle(
                "Heatmap",
                isOn: Binding(
                    get: { session.spotiflowRuns.indices.contains(index) ? session.spotiflowRuns[index].saveHeatmap : true },
                    set: { if session.spotiflowRuns.indices.contains(index) { session.spotiflowRuns[index].saveHeatmap = $0 } }
                ),
                compact: true,
                helpText: "Save Spotiflow probability heatmap (*_spots_heatmap.tif)"
            )

            Button { session.removeSpotiflowRun(id: run.id) } label: {
                Image(systemName: "trash")
                    .font(.system(size: 10))
                    .foregroundStyle(Darkroom.tertiary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Remove this run")
        }
        .padding(.horizontal, 7).padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 6).fill(Darkroom.well.opacity(run.enabled ? 0.65 : 0.35)))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(run.enabled && run.channels.isEmpty ? Darkroom.amber.opacity(0.65) : Color.clear))
        .opacity(run.enabled ? 1 : 0.55)
    }

    private var optionsCard: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(verbatim: session.kind.title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Darkroom.text)
            HStack(spacing: 8) {
                Text("Input")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Darkroom.secondary)
                    .frame(width: 72, alignment: .trailing)
                MiddleTruncatingPathField(
                    placeholder: "Folder or file",
                    text: Binding(get: { session.inputPath }, set: { session.inputPath = $0 }),
                    fontSize: 11
                )
                Button("Choose…") { chooseInput() }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .fixedSize()
            }
            optionFields
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).fill(Darkroom.card))
        .disabled(session.isRunning)
    }

    @ViewBuilder
    private var optionFields: some View {
        let o = Binding(get: { session.options }, set: { session.options = $0 })
        switch session.kind {
        case .process:
            let projectionChoices: [(value: String, title: String)] = {
                var list = Self.processProjectionOptions
                let cur = session.options.projection.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cur.isEmpty && !list.contains(cur) { list.insert(cur, at: 0) }
                return list.map { (value: $0, title: $0) }
            }()
            let tiffChoices: [(value: String, title: String)] = {
                var list = Self.processTiffFormatOptions
                let cur = session.options.tiffFormat.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cur.isEmpty && !list.contains(cur) { list.insert(cur, at: 0) }
                return list.map { (value: $0, title: $0) }
            }()
            let toggleGridColumns = [
                GridItem(.flexible(), spacing: 10),
                GridItem(.flexible(), spacing: 10),
            ]
            HStack(spacing: 12) {
                formRow("Projection", labelWidth: 72) {
                    DarkroomPopUp(
                        options: projectionChoices,
                        selection: o.projection,
                        compact: true,
                        fill: true,
                        helpText: "CLI flag: --projection"
                    )
                }
                formRow("TIFF format", labelWidth: 76) {
                    DarkroomPopUp(
                        options: tiffChoices,
                        selection: o.tiffFormat,
                        compact: true,
                        fill: true,
                        helpText: "CLI flag: --tiff-format"
                    )
                }
            }
            let applyFFCBinding = Binding<Bool>(
                get: { !session.options.skipFFC },
                set: { session.options.skipFFC = !$0 }
            )
            let applyCABinding = Binding<Bool>(
                get: { !session.options.skipCA },
                set: { session.options.skipCA = !$0 }
            )
            LazyVGrid(columns: toggleGridColumns, alignment: .leading, spacing: 6) {
                toggle("Flat-field correction (FFC)", applyFFCBinding, fill: true, helpText: "Apply flat-field illumination correction (turn off for --skip-ffc)")
                toggle("Chromatic aberration (CA)", applyCABinding, fill: true, helpText: "Apply chromatic aberration correction (turn off for --skip-ca)")
                toggle("Save raw planes", o.storeRaw, fill: true, helpText: "CLI flag: --store-raw")
                toggle("Save multichannel TIFF", o.storeMultichannel, fill: true, helpText: "CLI flag: --store-multichannel")
                toggle("Overwrite existing", o.force, fill: true, helpText: "CLI flag: --force")
            }
        case .denoise:
            HStack(spacing: 12) {
                HStack(spacing: 6) {
                    Text("Epochs")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Darkroom.secondary)
                    HStack(spacing: 0) {
                        Button {
                            session.options.denoiseEpochs = max(1, session.options.denoiseEpochs - 1)
                        } label: {
                            Image(systemName: "minus")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
                        .disabled(session.options.denoiseEpochs <= 1)
                        .accessibilityLabel("Decrease denoise epochs")

                        Rectangle()
                            .fill(Darkroom.hairline)
                            .frame(width: 1, height: 14)

                        Text(verbatim: "\(session.options.denoiseEpochs)")
                            .font(.system(size: 11, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(Darkroom.text)
                            .frame(minWidth: 34, alignment: .center)
                            .padding(.horizontal, 4)

                        Rectangle()
                            .fill(Darkroom.hairline)
                            .frame(width: 1, height: 14)

                        Button {
                            session.options.denoiseEpochs = min(200, session.options.denoiseEpochs + 1)
                        } label: {
                            Image(systemName: "plus")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
                        .disabled(session.options.denoiseEpochs >= 200)
                        .accessibilityLabel("Increase denoise epochs")
                    }
                    .frame(height: 24)
                    .background(
                        RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl)
                            .fill(Darkroom.well)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl))
                    .overlay(
                        RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl)
                            .strokeBorder(Darkroom.hairline, lineWidth: 1)
                    )
                }
                .help("CLI flag: --epochs")
                field("Mode", o.denoiseMode, helpText: "CLI flag: --mode")
            }
        case .stitch:
            HStack(spacing: 12) {
                field("Registration", o.stitchRegistration, helpText: "CLI flag: --registration")
                toggle("Use GPU", o.stitchUseGPU, helpText: "CLI flag: --gpu")
                toggle("Diagnostics", o.stitchDiagnostics, helpText: "CLI flag: --diagnostics")
                if session.supportsStitchBorderCrop {
                    toggle("Crop black borders", o.stitchCropBlackBorders, helpText: "CLI flag: --crop-black-borders")
                }
            }
        case .segment:
            HStack(spacing: 12) {
                HStack(spacing: 6) {
                    Text("Mode").font(.system(size: 11, weight: .medium)).foregroundStyle(Darkroom.secondary)
                    DarkroomPopUp(
                        options: [(value: "auto", title: "auto"), (value: "stitched", title: "stitched"), (value: "tiles", title: "tiles")],
                        selection: o.segmentMode,
                        compact: true,
                        helpText: "CLI flag: --mode"
                    )
                }
                field("Channel", o.segmentChannel, helpText: "CLI flag: --channel")
                field("Model", o.segmentModel, helpText: "CLI flag: --model")
                toggle("Use GPU", o.segmentUseGPU, helpText: "CLI flag: --gpu")
            }
        case .stats:
            HStack(spacing: 12) {
                field("Background", o.statsBackgroundMode, helpText: "CLI flag: --background-mode")
                HStack(spacing: 6) {
                    Text("SNR threshold").font(.system(size: 11, weight: .medium)).foregroundStyle(Darkroom.secondary)
                    LocaleSafeDoubleField(
                        placeholder: "3.0",
                        value: o.statsSNRThreshold,
                        fractionDigits: 2,
                        trimTrailingZeros: true,
                        minValue: 0.0
                    )
                    .frame(width: 60)
                }
                .help("CLI flag: --snr-threshold")
                toggle("Save QC plots", o.statsVisualize, helpText: "CLI flag: --visualize")
            }
        case .spots, .cellpose:
            EmptyView()
        case .zproject:
            HStack(spacing: 12) {
                formRow("Method", labelWidth: 72) {
                    DarkroomPopUp(
                        options: DIPSRunnerSession.zprojectMethods.map { (value: $0, title: $0) },
                        selection: Binding(get: { session.zprojectMethod }, set: { session.zprojectMethod = $0 }),
                        compact: true,
                        helpText: "CLI flag: --method"
                    )
                }
                Spacer()
            }
        }
    }

    private func field(_ title: String, _ binding: Binding<String>, helpText: String? = nil) -> some View {
        HStack(spacing: 6) {
            Text(verbatim: title).font(.system(size: 11, weight: .medium)).foregroundStyle(Darkroom.secondary)
            TextField("", text: binding)
                .font(.system(size: 11, design: .monospaced))
                .darkroomField(height: 24)
        }
        .help(helpText ?? title)
    }

    private func toggle(_ title: String, _ binding: Binding<Bool>, fill: Bool = false, helpText: String? = nil) -> some View {
        DarkroomSwitchToggle(
            title,
            isOn: binding,
            compact: true,
            helpText: helpText ?? title,
            fill: fill
        )
    }

    private var environmentAndCommandCard: some View {
        let label: String
        let resolvedURL: URL?
        let missingText: String
        switch session.kind {
        case .spots:
            label = "Python (Spotiflow)"
            resolvedURL = session.spotiflowPython
            missingText = "Not found — install or configure in Settings › Python & GPU"
        case .cellpose:
            label = "Python (Cellpose)"
            resolvedURL = session.cellposePython
            missingText = "Not found — install or configure in Settings › Python & GPU"
        default:
            label = "DIPS CLI"
            resolvedURL = session.executable
            missingText = "Not found — install or configure in Settings › Python & GPU"
        }

        let cellposeROIs = model.resolveROIGeometries(for: session.cellposeConfig.roiScope)
        let isCellposeSummary = (session.kind == .cellpose)
        let normalizedPreview: String
        let shownPreview: String
        if isCellposeSummary {
            let summary = cellposeExecutionSummary(cellposeROIs: cellposeROIs)
            normalizedPreview = summary.copyable
            shownPreview = summary.display
        } else {
            let rawPreview = session.commandPreview(
                bundle: model.bundle,
                currentZ: model.bundle?.stackDimensions?.currentZ,
                isMIP: model.bundle?.stackDimensions?.isMIP ?? false,
                activeROIRect: model.activeRegionContext?.rect,
                cellposeROIs: cellposeROIs,
                spotiflowROIs: model.resolveROIGeometries(for: session.spotiflowROIScope),
                currentT: model.bundle?.stackDimensions?.currentT
            )
            normalizedPreview = Self.normalizedCommandPreview(rawPreview)
            shownPreview = Self.displayCommandPreview(normalizedPreview)
        }
        let shownExecutablePath = resolvedURL.map { Self.abbreviatedPath($0.path) } ?? missingText

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: resolvedURL == nil ? "xmark.circle.fill" : "checkmark.circle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(resolvedURL == nil ? Darkroom.clipRed : WorkbenchPalette.emerald)
                Text(verbatim: label)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Darkroom.secondary)
                    .fixedSize()
                Text(verbatim: shownExecutablePath)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(resolvedURL == nil ? Darkroom.amber : Darkroom.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                    .help(resolvedURL?.path ?? missingText)
                Button {
                    model.openPreferences(tab: .pythonGPU)
                } label: {
                    Label("Settings…", systemImage: "gearshape")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
                .fixedSize()
                .help("Open Settings › Python & GPU to manage executable paths and the unified ~/.fieldglass/env suite")
            }

            Rectangle().fill(Darkroom.hairline).frame(height: 1)

            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    if isCellposeSummary {
                        Text("Execution Summary")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Darkroom.tertiary)
                    }
                    Text(verbatim: shownPreview)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(Darkroom.text)
                        .textSelection(.enabled)
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .help(normalizedPreview)
                }
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(normalizedPreview, forType: .string)
                    copied = true
                } label: {
                    Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
                .fixedSize()
                .help(isCellposeSummary ? "Copy execution summary to clipboard" : "Copy full command to clipboard")
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).fill(Darkroom.card))
        .disabled(session.isRunning)
        .onChange(of: normalizedPreview) { _, _ in
            if copied { copied = false }
        }
    }

    private var collapsedConsoleStrip: some View {
        Button {
            isConsoleManuallyCollapsed = false
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "terminal")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Darkroom.tertiary)
                Text("Output console ready")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Darkroom.tertiary)
                Spacer(minLength: 4)
                Image(systemName: "chevron.up")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Darkroom.tertiary)
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity)
            .frame(height: 32)
            .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).fill(Darkroom.well))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Expand output console")
    }

    private var console: some View {
        let canCollapse = !session.isRunning && session.console.isEmpty
        return VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "terminal")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Darkroom.tertiary)
                Text("Output Console")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(Darkroom.secondary)
                if session.console.isEmpty && !session.isRunning {
                    Text("· Ready")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(Darkroom.tertiary)
                }
                Spacer()
                if canCollapse {
                    Button {
                        isConsoleManuallyCollapsed = true
                    } label: {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Darkroom.secondary)
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
                    .help("Collapse empty console")
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            Rectangle().fill(Darkroom.hairline).frame(height: 1)
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(verbatim: session.console.isEmpty ? "Console output streams here when you press ⌘↩…" : session.console)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(session.console.isEmpty ? Darkroom.tertiary : Darkroom.text)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Color.clear.frame(height: 1).id("console-end")
                    }
                    .padding(10)
                }
                .onChange(of: session.console.count) {
                    proxy.scrollTo("console-end", anchor: .bottom)
                }
            }
        }
        .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).fill(Darkroom.well))
        .frame(minHeight: 72, maxHeight: .infinity)
    }

    private var footer: some View {
        let cellposeROIs = model.resolveROIGeometries(for: session.cellposeConfig.roiScope)
        let spotiflowROIs = model.resolveROIGeometries(for: session.spotiflowROIScope)
        let cellposeMissingROI = session.kind == .cellpose && session.cellposeConfig.roiScope != .fullImage && cellposeROIs.isEmpty
        let spotsMissingROI = session.kind == .spots && session.spotiflowROIScope != .fullImage && spotiflowROIs.isEmpty
        let missingBinary: Bool = {
            switch session.kind {
            case .spots: return session.spotiflowPython == nil
            case .cellpose: return session.cellposePython == nil
            default: return session.executable == nil
            }
        }()
        let missingInputPath = (session.kind != .cellpose && session.kind != .spots)
            && session.inputPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let cellposeRunDisabled = session.kind == .cellpose && (model.bundle == nil || cellposeMissingROI)
        let spotsRunDisabled = session.kind == .spots && (model.bundle == nil || session.enabledSpotiflowCount == 0 || hasEmptyEnabledSpotiflowRun || spotsMissingROI)
        let runDisabled = missingBinary || missingInputPath || spotsRunDisabled || cellposeRunDisabled
        let runMatchesDataset = session.lastRunSourceLoadToken == nil || session.lastRunSourceLoadToken == model.loadToken
        return HStack(spacing: 10) {
            statusView
            Spacer()
            if session.succeeded && session.lastCompletedKind == session.kind {
                if !runMatchesDataset {
                    Text("Output belongs to previous image")
                        .font(.system(size: 10))
                        .foregroundStyle(Darkroom.amber)
                } else if session.kind == .cellpose && session.lastCellposeObjectCount == 0 {
                    HStack(spacing: 5) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(Darkroom.amber)
                        Text("0 objects segmented — try Diam 8–15 px, Flow 0.8, Cellprob -1.0, or Linear/Display scaling")
                            .font(.system(size: 10))
                            .foregroundStyle(Darkroom.amber)
                            .lineLimit(2)
                    }
                } else if session.kind == .cellpose && session.lastCellposeDidAutoAttach {
                    Button {
                        model.showRunnerSheet = false
                        model.openMaskManager()
                    } label: {
                        Label("Open Masks Manager", systemImage: "circle.hexagongrid")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: true))
                } else if session.kind == .spots && session.lastSpotiflowDidAutoAttach {
                    Button {
                        model.showRunnerSheet = false
                        model.openSpotManager(tab: .layers)
                    } label: {
                        Label("Open Spots Manager", systemImage: "dot.scope")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: true))
                } else {
                    Button { loadOutput() } label: {
                        Label(session.kind == .cellpose ? "Attach Mask Overlay Now" : "Load Output in Fieldglass",
                              systemImage: session.kind == .cellpose ? "hexagon.fill" : "arrow.down.doc")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: true))
                }
            }
            if session.isRunning {
                Button { session.cancel() } label: { Label("Stop", systemImage: "stop.fill") }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .keyboardShortcut(".", modifiers: .command)
            } else {
                let runLabel: String = {
                    switch session.kind {
                    case .spots:
                        let n = session.enabledSpotiflowCount
                        let scopeTag = spotiflowROIs.count > 1 ? " (\(spotiflowROIs.count) ROIs)" : (spotiflowROIs.count == 1 ? " (ROI)" : "")
                        return n > 1 ? "Run Batch (\(n))\(scopeTag)" : "Run Spotiflow\(scopeTag)"
                    case .cellpose:
                        if cellposeROIs.count > 1 { return "Run Cellpose (\(cellposeROIs.count) ROIs)" }
                        if cellposeROIs.count == 1 { return "Run Cellpose (ROI)" }
                        return "Run Cellpose"
                    case .process:
                        return "Run Process"
                    case .denoise:
                        return "Run Denoise"
                    case .stitch:
                        return "Run Stitch"
                    case .segment:
                        return "Run Segment"
                    case .stats:
                        return "Run Stats"
                    case .zproject:
                        return "Run Z-Project"
                    }
                }()
                let runHelp: String = {
                    if missingBinary {
                        switch session.kind {
                        case .spots: return "Spotiflow Python binary not found — configure in Settings › Python & GPU"
                        case .cellpose: return "Cellpose Python binary not found — configure in Settings › Python & GPU"
                        default: return "DIPS CLI executable not found — configure in Settings › Python & GPU"
                        }
                    }
                    if missingInputPath {
                        return "Choose an input folder or file first"
                    }
                    if cellposeMissingROI || spotsMissingROI {
                        return "Draw a crop box (X) or select an ROI first — or switch Scope to Full Image"
                    }
                    if hasEmptyEnabledSpotiflowRun && session.kind == .spots {
                        return "Select at least one channel for each enabled Spotiflow run"
                    }
                    return "Start run (⌘↩)"
                }()
                Button {
                    NSApp.keyWindow?.makeFirstResponder(nil)
                    copied = false
                    configureAutoAttachCallbacks()
                    session.start(
                        bundle: model.bundle,
                        showRaw: model.showRaw,
                        currentZ: model.bundle?.stackDimensions?.currentZ,
                        isMIP: model.bundle?.stackDimensions?.isMIP ?? false,
                        activeROIRect: model.activeRegionContext?.rect,
                        cellposeROIs: cellposeROIs,
                        spotiflowROIs: spotiflowROIs,
                        loadToken: model.loadToken,
                        currentT: model.bundle?.stackDimensions?.currentT
                    )
                } label: { Label(runLabel, systemImage: "play.fill") }
                    .buttonStyle(DarkroomButtonStyle(compact: false, prominent: true))
                    .disabled(runDisabled)
                    .help(runHelp)
                    .keyboardShortcut(.return, modifiers: .command)
            }
        }
    }

    @ViewBuilder
    private var statusView: some View {
        if let error = session.launchError {
            Text(verbatim: error).font(.system(size: 10.5)).foregroundStyle(Darkroom.clipRed).lineLimit(2)
        } else if let start = session.startedAt,
                  session.isRunning || session.lastCompletedKind == session.kind {
            TimelineView(.periodic(from: .now, by: 0.25)) { ctx in
                let end = session.finishedAt ?? ctx.date
                HStack(spacing: 6) {
                    if session.isRunning { ProgressView().controlSize(.mini) }
                    Text(verbatim: Self.elapsed(end.timeIntervalSince(start)))
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Darkroom.text)
                    if let code = session.exitCode {
                        Text(verbatim: session.wasCancelled ? "cancelled" : (code == 0 ? "done" : "exit \(code)"))
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(code == 0 && !session.wasCancelled ? WorkbenchPalette.emerald : Darkroom.clipRed)
                    }
                }
            }
        } else {
            Text("⌘↩ to run").font(.system(size: 10.5)).foregroundStyle(Darkroom.tertiary)
        }
    }

    static func elapsed(_ t: TimeInterval) -> String {
        let s = Int(max(t, 0))
        return String(format: "%02d:%02d", s / 60, s % 60)
    }

    private func reloadOutputGuarded(_ urls: [URL]) {
        let appModel = model
        model.confirmDiscardUnsavedWorkIfNeeded {
            appModel.showRunnerSheet = false
            appModel.reload(urls: urls)
        }
    }

    private func loadOutput() {
        guard session.lastRunSourceLoadToken == nil || session.lastRunSourceLoadToken == model.loadToken else {
            model.flashStatus("Skipped loading runner output — active image changed while job was running")
            return
        }
        if session.kind == .cellpose, let maskURL = session.lastCellposeOutputMaskURL,
           FileManager.default.fileExists(atPath: maskURL.path) {
            model.showRunnerSheet = false
            let expectedToken = session.lastCellposeLoadToken ?? model.loadToken
            let appModel = model
            model.attachMaskOverlay(
                from: maskURL,
                mode: session.lastCellposeOutputMode,
                layerName: session.lastCellposeLayerName,
                source: .cellposeSAM,
                roiScopeLabel: session.lastCellposeScopeLabel,
                modelLabel: session.lastCellposeModelName ?? session.cellposeConfig.modelNameOrPath,
                expectedLoadToken: expectedToken,
                onResult: { [weak appModel] attached in
                    if attached {
                        appModel?.runner.lastCellposeDidAutoAttach = true
                    }
                }
            )
            return
        }
        if session.kind == .spots {
            model.showRunnerSheet = false
            let outDir: URL
            if let captured = session.lastSpotiflowOutputURL {
                outDir = captured
            } else if !session.spotiflowOutputPath.trimmingCharacters(in: .whitespaces).isEmpty {
                outDir = session.spotiflowOutputURL
            } else if let b = model.bundle {
                outDir = SpotiflowRunner.defaultSpotsDirectory(for: b, fallbackDirectory: b.sourceDirectory)
            } else {
                return
            }
            let appModel = model
            model.loadSpotiflowFromDirectory(outDir) { [weak appModel] attached in
                if attached {
                    appModel?.runner.lastSpotiflowDidAutoAttach = true
                }
            }
            return
        }
        if session.kind == .zproject {
            let inputURL: URL? = {
                if !session.inputPath.trimmingCharacters(in: .whitespaces).isEmpty {
                    return session.inputURL
                }
                return model.bundle?.sourceURLs.first ?? model.bundle?.sourceDirectory
            }()
            if let inputURL {
                let fm = FileManager.default
                let trimmedMethod = session.zprojectMethod.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let method = DIPSRunnerSession.zprojectMethods.contains(trimmedMethod) ? trimmedMethod : "maximum"
                var isDir: ObjCBool = false
                fm.fileExists(atPath: inputURL.path, isDirectory: &isDir)
                let outURL: URL = isDir.boolValue
                    ? inputURL.deletingLastPathComponent().appendingPathComponent("\(inputURL.lastPathComponent)_\(method)", isDirectory: true)
                    : inputURL.deletingLastPathComponent().appendingPathComponent("\(inputURL.deletingPathExtension().lastPathComponent)_\(method).tif")
                if fm.fileExists(atPath: outURL.path) {
                    if isDir.boolValue {
                        let topTiffs = ((try? fm.contentsOfDirectory(at: outURL, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? [])
                            .filter { ["tif", "tiff"].contains($0.pathExtension.lowercased()) }
                            .sorted { $0.lastPathComponent < $1.lastPathComponent }
                        if !topTiffs.isEmpty {
                            reloadOutputGuarded([outURL])
                            return
                        }
                        if let enumerator = fm.enumerator(at: outURL, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) {
                            var found: [URL] = []
                            for case let fileURL as URL in enumerator where ["tif", "tiff"].contains(fileURL.pathExtension.lowercased()) {
                                found.append(fileURL)
                            }
                            if let first = found.sorted(by: { $0.path < $1.path }).first {
                                reloadOutputGuarded([first])
                                return
                            }
                        }
                    }
                    reloadOutputGuarded([outURL])
                    return
                }
            }
        }
        // For DIPS CLI steps (Process, Denoise, Stitch, Segment, Stats), re-inspect the experiment on disk
        // and advance straight to the newly produced stage output (especially when starting from raw .ims tiles!).
        let probeURL: URL? = {
            if !session.inputPath.trimmingCharacters(in: .whitespaces).isEmpty {
                return session.inputURL
            }
            return model.bundle?.sourceURLs.first ?? model.bundle?.sourceDirectory
        }()
        if let probeURL,
           let liveOverview = DIPSPipeline.inspectOverview(
                for: [probeURL],
                currentMaskURL: model.bundle?.maskURL,
                currentMaskCellCount: model.bundle?.maskCellCount ?? 0
           ) {
            let targetStep: DIPSStepID? = switch session.kind {
            case .process: .process
            case .denoise: .denoise
            case .stitch: .stitch
            case .segment:
                // Prefer opening the stitched mosaic (auto-attaches its new _masks/*_mask.tif) if currently on raw .ims
                (model.bundle?.sourceURLs.first?.pathExtension.lowercased() == "ims"
                    && liveOverview.steps.first(where: { $0.step == .stitch })?.isPresent == true)
                    ? .stitch : nil
            default: nil
            }
            if let targetStep,
               let step = liveOverview.steps.first(where: { $0.step == targetStep }),
               !step.openURLs.isEmpty {
                reloadOutputGuarded(step.openURLs)
                return
            }
        }
        if let b = model.bundle {
            reloadOutputGuarded(b.sourceURLs.isEmpty ? [b.sourceDirectory] : b.sourceURLs)
        } else if !session.inputPath.isEmpty {
            reloadOutputGuarded([session.inputURL])
        } else {
            model.showRunnerSheet = false
        }
    }

    private func chooseCustomCellposeModel() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.title = "Choose Custom Cellpose Model Weights File"
        if panel.runModal() == .OK, let url = panel.url {
            session.cellposeConfig.modelNameOrPath = url.path
        }
    }

    private func chooseCellposeOutputMask() {
        let panel = NSSavePanel()
        panel.title = "Choose Output Cellpose Mask TIFF"
        panel.allowedContentTypes = [.tiff]
        let existingPath = session.cellposeOutputMaskPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !existingPath.isEmpty {
            let existingURL = URL(fileURLWithPath: existingPath)
            panel.directoryURL = existingURL.deletingLastPathComponent()
            panel.nameFieldStringValue = existingURL.lastPathComponent
        } else {
            panel.directoryURL = model.bundle?.sourceDirectory
            panel.nameFieldStringValue = "cellpose_mask.tif"
        }
        if panel.runModal() == .OK, let url = panel.url {
            session.setCustomCellposeOutputMaskPath(url.path)
        }
    }

    private func chooseInput() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.title = "Choose DIPS input"
        if panel.runModal() == .OK, let url = panel.url { session.inputPath = url.path }
    }

    private func chooseSpotiflowOutput() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.title = "Choose _spots output folder"
        if panel.runModal() == .OK, let url = panel.url { session.spotiflowOutputPath = url.path }
    }

    private func chooseCustomSpotiflowModel() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.title = "Choose local Spotiflow model directory"
        if panel.runModal() == .OK, let url = panel.url {
            session.addSpotiflowRun(model: url.path, label: url.lastPathComponent, bundle: model.bundle)
        }
    }
}

/// Editable path field that displays filename-first for temporary paths and `~/…` for home paths
/// at rest (with the full exact path in the tooltip) and switches to a native scrollable `TextField` on click.
private struct MiddleTruncatingPathField: View {
    let placeholder: String
    @Binding var text: String
    var fontSize: CGFloat = 10.5

    @ViewState private var isEditing = false
    @FocusState private var isFocused: Bool

    private var displayPath: String {
        guard !text.isEmpty else { return placeholder }
        return DIPSRunnerSheet.friendlyPathLabel(text)
    }

    var body: some View {
        Group {
            if isEditing {
                TextField(placeholder, text: $text)
                    .font(.system(size: fontSize, design: .monospaced))
                    .darkroomField(height: 24)
                    .focused($isFocused)
                    .onAppear { isFocused = true }
                    .onSubmit { isEditing = false }
                    .onExitCommand { isEditing = false }
                    .onChange(of: isFocused) { _, focused in
                        if !focused { isEditing = false }
                    }
            } else {
                Text(verbatim: displayPath)
                    .font(.system(size: fontSize, design: .monospaced))
                    .foregroundStyle(text.isEmpty ? Darkroom.tertiary : Darkroom.text)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 8)
                    .frame(height: 24)
                    .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl).fill(Darkroom.well))
                    .overlay(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl).strokeBorder(Color.white.opacity(0.08), lineWidth: 0.5))
                    .contentShape(Rectangle())
                    .onTapGesture {
                        isEditing = true
                    }
                    .help(text.isEmpty ? placeholder : "\(text)\nClick to edit path")
            }
        }
    }
}

/// Locale-safe numeric Double field parsing both `.` and `,` decimals via `LocaleSafeNumberParser.parseDouble`
/// without POSIX `NumberFormatter` truncation on European decimal commas (`"0,40"`, `"0,007"`, `"1,5"`, `"-1,5"`).
private struct LocaleSafeDoubleField: View {
    let placeholder: String
    @Binding var value: Double
    var fractionDigits: Int = 2
    var trimTrailingZeros: Bool = false
    var minValue: Double? = nil
    var maxValue: Double? = nil
    var fontSize: CGFloat = 11

    @ViewState private var draftText: String = ""
    @ViewState private var isInitialized = false
    @FocusState private var isFocused: Bool

    private func formatted(_ v: Double) -> String {
        let base = String(format: "%.\(max(0, fractionDigits))f", v)
        guard trimTrailingZeros, fractionDigits > 0, base.contains(".") else { return base }
        var out = base
        while out.hasSuffix("0") { out.removeLast() }
        if out.hasSuffix(".") { out.removeLast() }
        return out
    }

    private func clamped(_ v: Double) -> Double {
        var r = v
        if let minValue { r = max(r, minValue) }
        if let maxValue { r = min(r, maxValue) }
        return r
    }

    private func applyDraft(reformat: Bool) {
        if let parsed = LocaleSafeNumberParser.parseDouble(draftText), parsed.isFinite {
            let next = clamped(parsed)
            if abs(next - value) > 1e-12 {
                value = next
            }
            if reformat {
                draftText = formatted(next)
            }
        } else if reformat {
            draftText = formatted(value)
        }
    }

    var body: some View {
        TextField(placeholder, text: $draftText)
            .font(.system(size: fontSize, design: .monospaced))
            .monospacedDigit()
            .darkroomField(height: 24)
            .focused($isFocused)
            .onAppear {
                if !isInitialized {
                    draftText = formatted(value)
                    isInitialized = true
                }
            }
            .onChange(of: draftText) { _, _ in
                guard isFocused else { return }
                applyDraft(reformat: false)
            }
            .onChange(of: value) { _, newValue in
                guard !isFocused else { return }
                let target = formatted(newValue)
                if draftText != target {
                    draftText = target
                }
            }
            .onSubmit {
                applyDraft(reformat: true)
                isFocused = false
            }
            .onExitCommand {
                draftText = formatted(value)
                isFocused = false
            }
            .onChange(of: isFocused) { _, focused in
                if !focused {
                    applyDraft(reformat: true)
                }
            }
            .onDisappear {
                applyDraft(reformat: false)
            }
    }
}

/// Locale-safe integer field accepting decimal/grouped input cleanly via `LocaleSafeNumberParser.parseDouble`.
private struct LocaleSafeIntField: View {
    let placeholder: String
    @Binding var value: Int
    var minValue: Int? = nil
    var maxValue: Int? = nil
    var fontSize: CGFloat = 11

    @ViewState private var draftText: String = ""
    @ViewState private var isInitialized = false
    @FocusState private var isFocused: Bool

    private func clamped(_ v: Int) -> Int {
        var r = v
        if let minValue { r = max(r, minValue) }
        if let maxValue { r = min(r, maxValue) }
        return r
    }

    private func applyDraft(reformat: Bool) {
        if let parsed = LocaleSafeNumberParser.parseDouble(draftText), parsed.isFinite {
            let next = clamped(Int(parsed.rounded()))
            if next != value {
                value = next
            }
            if reformat {
                draftText = String(next)
            }
        } else if reformat {
            draftText = String(value)
        }
    }

    var body: some View {
        TextField(placeholder, text: $draftText)
            .font(.system(size: fontSize, design: .monospaced))
            .monospacedDigit()
            .darkroomField(height: 24)
            .focused($isFocused)
            .onAppear {
                if !isInitialized {
                    draftText = String(value)
                    isInitialized = true
                }
            }
            .onChange(of: draftText) { _, _ in
                guard isFocused else { return }
                applyDraft(reformat: false)
            }
            .onChange(of: value) { _, newValue in
                guard !isFocused else { return }
                let target = String(newValue)
                if draftText != target {
                    draftText = target
                }
            }
            .onSubmit {
                applyDraft(reformat: true)
                isFocused = false
            }
            .onExitCommand {
                draftText = String(value)
                isFocused = false
            }
            .onChange(of: isFocused) { _, focused in
                if !focused {
                    applyDraft(reformat: true)
                }
            }
            .onDisappear {
                applyDraft(reformat: false)
            }
    }
}
