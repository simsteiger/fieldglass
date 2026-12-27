import AppKit
import SwiftUI
import UniformTypeIdentifiers
import FieldglassCore

// DIPS workbench UI: pipeline stepper, stage-compare overlays, cell inspector, population strip, seam QC, runner sheet.

enum WorkbenchPalette {
    static let emerald = Color(red: 0.20, green: 0.86, blue: 0.56)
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

    private var allComplete: Bool {
        overview.steps.allSatisfy(\.isPresent)
    }

    var body: some View {
        let nextMissing = model.nextMissingStep(in: overview)
        VStack(alignment: .leading, spacing: 5) {
            ZStack(alignment: .top) {
                // Continuous precision connecting track spanning dot-center to dot-center (zero broken gaps or mid-segment color splits!)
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

                HStack(spacing: 0) {
                    ForEach(Array(overview.steps.enumerated()), id: \.element.id) { _, step in
                        Button { model.activate(step: step) } label: {
                            cell(step)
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
                                    Button("Open Standalone Mask File") { model.reload(urls: step.openURLs) }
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
                        Label("Run \(missing.step.label)…", systemImage: "play.fill")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                    .help("Run the next missing DIPS step: dips \(missing.step.label.lowercased())")

                    Button { model.openRunner() } label: {
                        Image(systemName: "slider.horizontal.3")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .help("Choose any DIPS step to run or re-run (⇧⌘D)")
                } else {
                    Button { model.openRunner() } label: {
                        Label("DIPS Runner…", systemImage: "terminal")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .help("Open the DIPS Pipeline Runner (⇧⌘D)")
                }
            }
        }
        .padding(.vertical, 7).padding(.horizontal, 7)
        .background(RoundedRectangle(cornerRadius: 7).fill(Color.black.opacity(0.22)))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Darkroom.hairline))
    }

    private func cell(_ step: DIPSPipelineStep) -> some View {
        let lit = step.isPresent
        let dotColor = step.isCurrent ? Color.white : (lit ? WorkbenchPalette.emerald : Color.white.opacity(0.28))
        return VStack(spacing: 2) {
            ZStack {
                // Solid darkroom backdrop cleanly masks the continuous track right at the dot rim
                Circle()
                    .fill(Color(hex: 0x0E121A))
                    .frame(width: step.isCurrent ? 14 : 11, height: step.isCurrent ? 14 : 11)
                if lit {
                    Circle().fill(dotColor).frame(width: 8, height: 8)
                        .shadow(color: dotColor.opacity(step.isCurrent ? 0.85 : 0.45), radius: step.isCurrent ? 3.5 : 2.5)
                    if step.isCurrent {
                        Circle().strokeBorder(WorkbenchPalette.emerald, lineWidth: 1.5).frame(width: 12, height: 12)
                    }
                } else {
                    Circle()
                        .strokeBorder(Color.white.opacity(0.32), lineWidth: 1.2)
                        .frame(width: 8, height: 8)
                }
            }
            .frame(width: 14, height: 14)
            Text(verbatim: step.step.label)
                .font(.system(size: 10, weight: step.isCurrent ? .bold : .medium))
                .foregroundStyle(step.isCurrent ? Darkroom.text : (lit ? Darkroom.secondary : Darkroom.tertiary))
                .lineLimit(1)
                .minimumScaleFactor(0.72)
            Text(verbatim: step.badge ?? (lit ? "done" : "run"))
                .font(.system(size: 8, design: .monospaced))
                .foregroundStyle(lit ? WorkbenchPalette.emerald.opacity(0.9) : Darkroom.tertiary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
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
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                if let id16 {
                    CellIDPill(id: id16)
                } else {
                    let lbl16 = UInt16(truncatingIfNeeded: id32)
                    Text(verbatim: id32 == 0 ? "bg" : "Cell #\(id32)")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .foregroundStyle(id32 == 0 ? Darkroom.secondary : LabelPalette.pillTextColor(lbl16))
                        .background(Capsule().fill(id32 == 0 ? Color.white.opacity(0.08) : LabelPalette.pillFillColor(lbl16)))
                        .overlay(Capsule().strokeBorder(id32 == 0 ? Color.white.opacity(0.14) : LabelPalette.pillBorderColor(lbl16), lineWidth: 0.8))
                }
                if let profile = stats?.signalProfile {
                    Text(verbatim: profile)
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .foregroundStyle(WorkbenchPalette.gold)
                        .background(Capsule().fill(WorkbenchPalette.gold.opacity(0.14)))
                        .overlay(Capsule().strokeBorder(WorkbenchPalette.gold.opacity(0.4)))
                        .lineLimit(1)
                } else if !isDIPSMask, let layer = activeLayer {
                    Text(verbatim: layer.source.rawValue)
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .foregroundStyle(Darkroom.secondary)
                        .background(Capsule().fill(Color.white.opacity(0.08)))
                        .overlay(Capsule().strokeBorder(Darkroom.hairline))
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                Button { model.setSelectedCell(id32: nil) } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(Darkroom.secondary)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Clear selection (Esc)")
            }
            if isDIPSMask {
                if bundle.cellTable == nil {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("No DIPS stats CSV found — run dips stats")
                            .font(.system(size: 10.5))
                            .foregroundStyle(Darkroom.secondary)
                        Button { model.openRunner(.stats) } label: {
                            Label("Run dips stats…", systemImage: "play.rectangle")
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
                    }
                } else if let stats {
                    morphology(stats)
                    if !stats.channels.isEmpty { channelTable(stats) }
                } else {
                    Text("Cell #\(id32) is not in \(bundle.cellTable?.csvURL.lastPathComponent ?? "the stats CSV")")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Darkroom.tertiary)
                }
            } else if let obj = maskObject {
                maskObjectMorphology(obj)
                if !obj.channels.isEmpty { maskObjectChannelTable(obj) }
            } else {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: activeLayer?.name ?? "Active Mask Layer")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(Darkroom.text)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(verbatim: matchingMaskStats.map { "Outside measured scope (\($0.scopeLabel))" }
                             ?? (model.isExtractingMaskStats ? "Measuring mask objects…" : "Layer not measured yet"))
                            .font(.system(size: 9.5))
                            .foregroundStyle(Darkroom.tertiary)
                            .lineLimit(1)
                    }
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
                            Label("Measure Layer", systemImage: "ruler")
                        }
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .fixedSize()
                    .disabled(model.isExtractingMaskStats)
                    .help("Measure area, circularity, and per-channel intensities for the active mask layer")
                }
            }
            if model.effectiveSpotiflow != nil, let id16 {
                let filtered = model.filteredSpotCounts(forCell: id16)
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Image(systemName: "sparkles")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(WorkbenchPalette.emerald)
                        Text(verbatim: "Spotiflow: \(filtered.total) spots")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundStyle(Darkroom.text)
                        if !filtered.perWavelength.isEmpty {
                            Text(verbatim: filtered.perWavelength.sorted(by: { $0.key < $1.key }).map { $0.key > 0 ? "\($0.key)nm:\($0.value)" : "\($0.value)" }.joined(separator: " · "))
                                .font(.system(size: 9.5, design: .monospaced))
                                .foregroundStyle(Darkroom.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }
                    HStack(spacing: 6) {
                        Button {
                            model.openSpotiflowInvestigator(scope: .cell(id16))
                        } label: {
                            Label("Spot Inspector", systemImage: "scope")
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
                        .help("Open Spot Inspector scoped to Cell #\(id32)")
                        if model.canOpenZOrtho {
                            Button {
                                model.openZOrthoForSelectedCell(cellID: id16)
                            } label: {
                                Label("3D Z", systemImage: "cube")
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true))
                            .help("View Cell #\(id32) in 3D orthogonal XY/XZ/YZ from the original .ims or Z-stack")
                        }
                        Button {
                            model.presentExportPanel(scope: .cell)
                        } label: {
                            Label("Export", systemImage: "crop")
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
                        .help("Crop & Export Cell #\(id32) (PNG, Overview+Inset, or Raw 16-bit TIFF)")
                        Spacer(minLength: 0)
                    }
                }
                .padding(.top, 2)
            } else {
                HStack(spacing: 6) {
                    if model.canOpenZOrtho, let id16 {
                        Button {
                            model.openZOrthoForSelectedCell(cellID: id16)
                        } label: {
                            Label("3D Z · Cell #\(id32)", systemImage: "cube")
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
                        .help("View Cell #\(id32) in 3D orthogonal XY/XZ/YZ from the original .ims or Z-stack")
                    }
                    Button {
                        model.presentExportPanel(scope: .cell)
                    } label: {
                        Label("Export", systemImage: "crop")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .help("Crop & Export Cell #\(id32) (PNG, Overview+Inset, or Raw 16-bit TIFF)")
                    Spacer(minLength: 0)
                }
                .padding(.top, 2)
            }

            // Smart 1-click QC curation strip for this segmented cell
            let cid32 = id32
            let isFlagged = model.isMaskCellFlagged(cid32)
            Divider().overlay(Darkroom.hairline.opacity(0.6))
            HStack(spacing: 5) {
                Button {
                    model.toggleFlagMaskCell(cid32)
                } label: {
                    Label(isFlagged ? "Flagged" : "Flag", systemImage: isFlagged ? "flag.fill" : "flag")
                        .foregroundStyle(isFlagged ? Darkroom.amber : Darkroom.secondary)
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: isFlagged))
                .help("Mark Cell #\(id32) for review or batch hiding")

                Button {
                    model.toggleExcludeMaskCell(cid32)
                } label: {
                    Label("Hide", systemImage: "eye.slash")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .help("Hide & exclude Cell #\(id32) from overlay, stats, and exports (reversible in Masks Manager)")

                Button {
                    model.eraseMaskCellPermanently(cid32)
                } label: {
                    Label("Erase", systemImage: "trash")
                        .foregroundStyle(Darkroom.clipRed.opacity(0.92))
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .fixedSize()
                .disabled(id32 == 0)
                .help("Erase cell from this mask layer (⌘Z to undo)")

                Spacer(minLength: 2)

                Button {
                    model.promoteMaskCellToROI(cellID: cid32)
                } label: {
                    Label("→ ROI", systemImage: "selection.pin.in.out")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .fixedSize()
                .help("Trace exact contour of Cell #\(id32) into ROI Manager")
            }
        }
        .padding(10)
        .frame(width: 316, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Darkroom.card.opacity(0.95)))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(WorkbenchPalette.gold.opacity(0.35)))
        .shadow(color: .black.opacity(0.5), radius: 12, y: 4)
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
            .font(.system(size: 8.5, weight: .medium))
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
            Text(verbatim: title).font(.system(size: 8.5, weight: .medium)).foregroundStyle(Darkroom.tertiary)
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
            .font(.system(size: 8.5, weight: .medium))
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
            let passThrough = drawToolActive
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
                            .fill(.ultraThinMaterial)
                            .overlay(Capsule().strokeBorder(Color.white.opacity(passThrough ? 0.25 : 0.55), lineWidth: 1))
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
                            if !isDraggingHandle {
                                isDraggingHandle = true
                                NSCursor.resizeLeftRight.set()
                            }
                            model.setWipe(fraction: val.location.x / width)
                        }
                        .onEnded { _ in
                            isDraggingHandle = false
                            if !isHoveringHandle {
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
                LinearGradient(colors: [WorkbenchPalette.removed, Color(hex: 0x0B0E13), WorkbenchPalette.amplified],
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
                    let badgeText = Text("F\(tile.id)")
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

    private static let posixLocale = Locale(identifier: "en_US_POSIX")
    private var session: DIPSRunnerSession { model.runner }

    var body: some View {
        GeometryReader { geo in
            let maxConfigHeight = max(200.0, floor(geo.size.height * 0.56))
            let configStack = VStack(alignment: .leading, spacing: 10) {
                if session.kind == .spots {
                    spotiflowBatchCard
                } else if session.kind == .cellpose {
                    cellposeAnyImageCard
                } else {
                    optionsCard
                }
                executableRow
                commandPreview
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

                Rectangle().fill(Darkroom.hairline).frame(height: 1)

                console
                    .frame(minHeight: 160, maxHeight: .infinity)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)

                Rectangle().fill(Darkroom.hairline).frame(height: 1)

                footer
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Darkroom.sidebar)
        .preferredColorScheme(.dark)
        .onAppear {
            configureCellposeAutoAttachCallback()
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

    private func configureCellposeAutoAttachCallback() {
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
    }

    private var header: some View {
        let isDIPSCLIStage = (session.kind != .cellpose && session.kind != .spots)
        return HStack(spacing: 8) {
            Image(systemName: "play.rectangle.fill").foregroundStyle(WorkbenchPalette.emerald)
            Text(isDIPSCLIStage ? "Quick Pipeline Runner" : "DIPS & AI Runner")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Darkroom.text)
            Spacer()
            if session.kind == .spots && model.bundle != nil {
                Button {
                    model.openSpotManager(tab: .layers)
                } label: {
                    Label("Open Spots…", systemImage: "sparkles")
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
        HStack(spacing: 8) {
            Picker("Step", selection: Binding(get: { session.kind }, set: { copied = false; model.openRunner($0) })) {
                ForEach(DIPSCommandKind.allCases, id: \.self) { kind in
                    Text(verbatim: Self.shortTitle(kind)).tag(kind)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .disabled(session.isRunning)
        }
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

    private var cellposeAnyImageCard: some View {
        let channels = model.bundle?.channels ?? []
        let resolvedROIs = model.resolveROIGeometries(for: session.cellposeConfig.roiScope)
        let cfgBinding = Binding(get: { session.cellposeConfig }, set: { session.cellposeConfig = $0 })
        let isCustomModel = !CellposeRunConfig.builtinModels.contains(session.cellposeConfig.modelNameOrPath)
        let isFociPreset = session.cellposeConfig.modelNameOrPath == "cpsam"
            && (session.cellposeConfig.layerName == "Foci"
                || (session.cellposeConfig.diameterPx > 0 && session.cellposeConfig.diameterPx <= 15 && session.cellposeConfig.cellprobThreshold <= -0.5))

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "brain.head.profile").foregroundStyle(WorkbenchPalette.emerald)
                Text("Cellpose Segmentation")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Darkroom.text)
                if let b = model.bundle {
                    Text(verbatim: "· \(b.title) (\(b.width)×\(b.height))")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(Darkroom.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 4)
            }

            HStack(spacing: 5) {
                Text("Presets").font(.system(size: 10.5)).foregroundStyle(Darkroom.tertiary)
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
                    .help("CellposeSAM tuned for small foci / puncta: Diam = 10 px (upscales small features), Flow = 0.80, Cellprob = -1.0, Min = 5 px, Linear scaling")
                Spacer(minLength: 4)
                Button { chooseCustomCellposeModel() } label: {
                    Label("Custom Model…", systemImage: "folder.badge.plus")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
            }

            HStack(spacing: 10) {
                HStack(spacing: 4) {
                    Text("Model").font(.system(size: 10.5)).foregroundStyle(Darkroom.tertiary)
                    if isCustomModel {
                        Text(verbatim: URL(fileURLWithPath: session.cellposeConfig.modelNameOrPath).lastPathComponent)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(WorkbenchPalette.emerald)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(RoundedRectangle(cornerRadius: 4).fill(WorkbenchPalette.emerald.opacity(0.14)))
                    } else {
                        Picker("", selection: cfgBinding.modelNameOrPath) {
                            ForEach(CellposeRunConfig.builtinModels, id: \.self) { m in
                                Text(verbatim: m).tag(m)
                            }
                        }
                        .labelsHidden()
                        .controlSize(.small)
                        .frame(width: 124)
                    }
                }

                HStack(spacing: 4) {
                    Text("Primary Ch").font(.system(size: 10.5)).foregroundStyle(Darkroom.tertiary)
                    Picker("", selection: cfgBinding.primaryChannelIndex) {
                        ForEach(channels) { ch in
                            Text(verbatim: "C\(ch.index + 1) · \(ch.label)").tag(ch.index)
                        }
                    }
                    .labelsHidden()
                    .controlSize(.small)
                    .frame(width: 148)
                }

                if channels.count >= 2 {
                    HStack(spacing: 4) {
                        Text("Nuclear Ch").font(.system(size: 10.5)).foregroundStyle(Darkroom.tertiary)
                        Picker("", selection: Binding<Int>(
                            get: { session.cellposeConfig.secondaryChannelIndex ?? -1 },
                            set: { session.cellposeConfig.secondaryChannelIndex = ($0 < 0 ? nil : $0) }
                        )) {
                            Text("None (1-ch)").tag(-1)
                            ForEach(channels) { ch in
                                Text(verbatim: "C\(ch.index + 1) · \(ch.label)").tag(ch.index)
                            }
                        }
                        .labelsHidden()
                        .controlSize(.small)
                        .frame(width: 132)
                    }
                }
            }

            HStack(spacing: 12) {
                HStack(spacing: 4) {
                    Text("Diam (0=auto)").font(.system(size: 10)).foregroundStyle(Darkroom.tertiary)
                    TextField("0", value: cfgBinding.diameterPx, format: .number.locale(Self.posixLocale).precision(.fractionLength(0)))
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 10.5, design: .monospaced))
                        .monospacedDigit()
                        .frame(width: 52)
                    Text("px").font(.system(size: 10)).foregroundStyle(Darkroom.tertiary)
                }
                HStack(spacing: 4) {
                    Text("Flow").font(.system(size: 10)).foregroundStyle(Darkroom.tertiary)
                    TextField("0.40", value: cfgBinding.flowThreshold, format: .number.locale(Self.posixLocale).precision(.fractionLength(2)))
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 10.5, design: .monospaced))
                        .monospacedDigit()
                        .frame(width: 50)
                }
                HStack(spacing: 4) {
                    Text("Cellprob").font(.system(size: 10)).foregroundStyle(Darkroom.tertiary)
                    TextField("0.0", value: cfgBinding.cellprobThreshold, format: .number.locale(Self.posixLocale).precision(.fractionLength(1)))
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 10.5, design: .monospaced))
                        .monospacedDigit()
                        .frame(width: 50)
                }
                HStack(spacing: 4) {
                    Text("Min px").font(.system(size: 10)).foregroundStyle(Darkroom.tertiary)
                    TextField("15", value: cfgBinding.minSizePx, format: .number.locale(Self.posixLocale))
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 10.5, design: .monospaced))
                        .monospacedDigit()
                        .frame(width: 48)
                }
                HStack(spacing: 4) {
                    Text("Scaling").font(.system(size: 10)).foregroundStyle(Darkroom.tertiary)
                    Picker("", selection: cfgBinding.intensityScaling) {
                        ForEach(CellposeIntensityScaling.allCases) { sc in
                            Text(verbatim: sc.displayName).tag(sc)
                        }
                    }
                    .labelsHidden()
                    .controlSize(.small)
                    .frame(width: 126)
                    .help("Linear: standard 1–99% scaling. Log (log1p): compresses extreme bright spikes so dim foci/puncta segment cleanly. Display (B/W/γ): matches your active sidebar windowing.")
                }
                Spacer()
            }

            HStack(spacing: 10) {
                HStack(spacing: 4) {
                    Text("Scope").font(.system(size: 10.5)).foregroundStyle(Darkroom.tertiary)
                    Picker("", selection: cfgBinding.roiScope) {
                        ForEach(ROIRunScope.allCases) { sc in
                            Text(verbatim: sc.rawValue).tag(sc)
                        }
                    }
                    .labelsHidden()
                    .controlSize(.small)
                    .frame(width: 142)

                    if session.cellposeConfig.roiScope != .fullImage {
                        Text(verbatim: resolvedROIs.isEmpty ? "0 ROIs" : "\(resolvedROIs.count) ROI\(resolvedROIs.count == 1 ? "" : "s")")
                            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(resolvedROIs.isEmpty ? Darkroom.amber : WorkbenchPalette.emerald)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Capsule().fill((resolvedROIs.isEmpty ? Darkroom.amber : WorkbenchPalette.emerald).opacity(0.14)))
                    }
                }

                HStack(spacing: 4) {
                    Text("Output").font(.system(size: 10.5)).foregroundStyle(Darkroom.tertiary)
                    Picker("", selection: cfgBinding.outputMode) {
                        ForEach(CellposeOutputMode.allCases) { m in
                            Text(verbatim: m.rawValue).tag(m)
                        }
                    }
                    .labelsHidden()
                    .controlSize(.small)
                    .frame(width: 158)
                }

                HStack(spacing: 4) {
                    Text("Layer").font(.system(size: 10.5)).foregroundStyle(Darkroom.tertiary)
                    TextField("CellposeSAM", text: cfgBinding.layerName)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 10.5, design: .monospaced))
                        .frame(minWidth: 110)
                }
            }

            if session.cellposeConfig.roiScope != .fullImage && resolvedROIs.isEmpty {
                Text("Draw a crop box (X) or select an ROI first — or switch Scope to Full Image.")
                    .font(.system(size: 10))
                    .foregroundStyle(Darkroom.amber)
            }

            HStack(spacing: 6) {
                Text("Mask").font(.system(size: 10.5)).foregroundStyle(Darkroom.tertiary).frame(width: 44, alignment: .leading)
                MiddleTruncatingPathField(
                    placeholder: "Output *_mask.tif path",
                    text: Binding(
                        get: { session.cellposeOutputMaskPath },
                        set: { session.setCustomCellposeOutputMaskPath($0) }
                    ),
                    fontSize: 10.5
                )
                Button("Choose…") { chooseCellposeOutputMask() }.buttonStyle(DarkroomButtonStyle(compact: true))
                Toggle("Auto-attach", isOn: Binding(
                    get: { session.autoAttachCellposeMask },
                    set: { session.autoAttachCellposeMask = $0 }
                ))
                .toggleStyle(.checkbox)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(Darkroom.secondary)
                .help("Automatically attach the produced mask layer to the active canvas when Cellpose finishes")
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Darkroom.card))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Darkroom.hairline))
        .disabled(session.isRunning)
    }

    private var availableSpotChannelOptions: [(token: Int, label: String)] {
        guard let b = model.bundle, !b.channels.isEmpty else {
            return [(488, "488"), (561, "561"), (637, "637")]
        }
        var seen = Set<Int>()
        var options: [(token: Int, label: String)] = []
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
            options.append((token, label))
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
                Image(systemName: "sparkles").foregroundStyle(WorkbenchPalette.emerald)
                Text("Spotiflow Batch")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Darkroom.text)
                if let b = model.bundle {
                    let dimSuffix: String = {
                        guard let d = b.stackDimensions else { return "" }
                        if d.isMIP { return " (MIP)" }
                        if d.sizeZ > 1 { return " (Z \(d.currentZ + 1)/\(d.sizeZ))" }
                        return ""
                    }()
                    Text(verbatim: "· \(b.title)\(dimSuffix)")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(Darkroom.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 4)
                HStack(spacing: 4) {
                    Text("Scope").font(.system(size: 10)).foregroundStyle(Darkroom.tertiary)
                    Picker("", selection: Binding(get: { session.spotiflowROIScope }, set: { session.spotiflowROIScope = $0 })) {
                        ForEach(ROIRunScope.allCases) { sc in
                            Text(verbatim: sc.rawValue).tag(sc)
                        }
                    }
                    .labelsHidden()
                    .controlSize(.small)
                    .frame(width: 138)
                    if session.spotiflowROIScope != .fullImage {
                        Text(verbatim: resolvedSpotROIs.isEmpty ? "0 ROIs" : "\(resolvedSpotROIs.count) ROI\(resolvedSpotROIs.count == 1 ? "" : "s")")
                            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(resolvedSpotROIs.isEmpty ? Darkroom.amber : WorkbenchPalette.emerald)
                            .padding(.horizontal, 5).padding(.vertical, 2)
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
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Darkroom.card))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Darkroom.hairline))
        .disabled(session.isRunning)
    }

    @ViewBuilder
    private func spotiflowRunRow(index: Int, run: SpotiflowRunConfig) -> some View {
        let isCustom = !SpotiflowRunConfig.builtinModels.contains(run.modelNameOrPath)
        HStack(spacing: 6) {
            Toggle("", isOn: Binding(
                get: { session.spotiflowRuns.indices.contains(index) ? session.spotiflowRuns[index].enabled : false },
                set: { if session.spotiflowRuns.indices.contains(index) { session.spotiflowRuns[index].enabled = $0 } }
            ))
            .toggleStyle(.checkbox)
            .labelsHidden()

            TextField("Run label", text: Binding(
                get: { session.spotiflowRuns.indices.contains(index) ? session.spotiflowRuns[index].label : "" },
                set: { if session.spotiflowRuns.indices.contains(index) { session.spotiflowRuns[index].label = $0 } }
            ))
            .textFieldStyle(.roundedBorder)
            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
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
                Picker("", selection: Binding(
                    get: { session.spotiflowRuns.indices.contains(index) ? session.spotiflowRuns[index].modelNameOrPath : "general" },
                    set: { newVal in
                        guard session.spotiflowRuns.indices.contains(index) else { return }
                        let old = session.spotiflowRuns[index].modelNameOrPath
                        session.spotiflowRuns[index].modelNameOrPath = newVal
                        if session.spotiflowRuns[index].label == old {
                            session.spotiflowRuns[index].label = newVal
                        }
                    }
                )) {
                    ForEach(SpotiflowRunConfig.builtinModels, id: \.self) { m in
                        Text(verbatim: m).tag(m)
                    }
                }
                .labelsHidden()
                .controlSize(.small)
                .frame(width: 122)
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
                            Text(verbatim: opt.label)
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .padding(.horizontal, 5).padding(.vertical, 2)
                                .foregroundStyle(on ? Color.black.opacity(0.88) : Darkroom.secondary)
                                .background(RoundedRectangle(cornerRadius: 4).fill(on ? WorkbenchPalette.emerald : Color.white.opacity(0.08)))
                                .contentShape(RoundedRectangle(cornerRadius: 4))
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
                TextField("0.30", value: probBinding, format: .number.locale(Self.posixLocale).precision(.fractionLength(2)))
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 10, design: .monospaced))
                .monospacedDigit()
                .frame(width: 46)
            }

            Toggle("HM", isOn: Binding(
                get: { session.spotiflowRuns.indices.contains(index) ? session.spotiflowRuns[index].saveHeatmap : true },
                set: { if session.spotiflowRuns.indices.contains(index) { session.spotiflowRuns[index].saveHeatmap = $0 } }
            ))
            .toggleStyle(.checkbox)
            .font(.system(size: 10, design: .monospaced))
            .help("Save Spotiflow probability heatmap (*_spots_heatmap.tif)")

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
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.black.opacity(run.enabled ? 0.28 : 0.14)))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(run.enabled && run.channels.isEmpty ? Darkroom.amber.opacity(0.7) : Darkroom.hairline))
        .opacity(run.enabled ? 1 : 0.55)
    }

    private var optionsCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: session.kind.title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Darkroom.secondary)
            HStack(spacing: 6) {
                Text("Input").font(.system(size: 10.5)).foregroundStyle(Darkroom.tertiary).frame(width: 44, alignment: .leading)
                MiddleTruncatingPathField(
                    placeholder: "Folder or file",
                    text: Binding(get: { session.inputPath }, set: { session.inputPath = $0 }),
                    fontSize: 11
                )
                Button("Choose…") { chooseInput() }.buttonStyle(DarkroomButtonStyle(compact: true))
            }
            optionFields
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Darkroom.card))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Darkroom.hairline))
        .disabled(session.isRunning)
    }

    @ViewBuilder
    private var optionFields: some View {
        let o = Binding(get: { session.options }, set: { session.options = $0 })
        switch session.kind {
        case .process:
            HStack(spacing: 12) {
                field("Projection", o.projection, helpText: "CLI flag: --projection")
                field("TIFF format", o.tiffFormat, helpText: "CLI flag: --tiff-format")
            }
            HStack(spacing: 14) {
                toggle("Skip flat-field (FFC)", o.skipFFC, helpText: "CLI flag: --skip-ffc")
                toggle("Skip chromatic aberration (CA)", o.skipCA, helpText: "CLI flag: --skip-ca")
                toggle("Save raw planes", o.storeRaw, helpText: "CLI flag: --store-raw")
            }
            HStack(spacing: 14) {
                toggle("Save multichannel TIFF", o.storeMultichannel, helpText: "CLI flag: --store-multichannel")
                toggle("Overwrite existing", o.force, helpText: "CLI flag: --force")
            }
        case .denoise:
            HStack(spacing: 12) {
                Stepper(value: o.denoiseEpochs, in: 1...200) {
                    Text(verbatim: "Epochs: \(session.options.denoiseEpochs)")
                        .font(.system(size: 11, design: .monospaced))
                        .monospacedDigit()
                }
                .frame(width: 170)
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
                HStack(spacing: 4) {
                    Text("Mode").font(.system(size: 10.5)).foregroundStyle(Darkroom.tertiary)
                    Picker("", selection: o.segmentMode) {
                        Text("auto").tag("auto")
                        Text("stitched").tag("stitched")
                        Text("tiles").tag("tiles")
                    }
                    .labelsHidden()
                    .controlSize(.small)
                    .frame(width: 104)
                }
                .help("CLI flag: --mode")
                field("Channel", o.segmentChannel, helpText: "CLI flag: --channel")
                field("Model", o.segmentModel, helpText: "CLI flag: --model")
                toggle("Use GPU", o.segmentUseGPU, helpText: "CLI flag: --gpu")
            }
        case .stats:
            HStack(spacing: 12) {
                field("Background", o.statsBackgroundMode, helpText: "CLI flag: --background-mode")
                HStack(spacing: 4) {
                    Text("SNR threshold").font(.system(size: 10.5)).foregroundStyle(Darkroom.tertiary)
                    TextField("3.0", value: o.statsSNRThreshold, format: .number.locale(Self.posixLocale).precision(.fractionLength(0...2)))
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11, design: .monospaced))
                        .monospacedDigit()
                        .frame(width: 54)
                }
                .help("CLI flag: --snr-threshold")
                toggle("Save QC plots", o.statsVisualize, helpText: "CLI flag: --visualize")
            }
        case .spots, .cellpose:
            EmptyView()
        case .zproject:
            HStack(spacing: 12) {
                HStack(spacing: 4) {
                    Text("Method").font(.system(size: 10.5)).foregroundStyle(Darkroom.tertiary)
                    Picker("", selection: Binding(get: { session.zprojectMethod }, set: { session.zprojectMethod = $0 })) {
                        ForEach(DIPSRunnerSession.zprojectMethods, id: \.self) { m in
                            Text(verbatim: m).tag(m)
                        }
                    }
                    .labelsHidden()
                    .controlSize(.small)
                    .frame(width: 128)
                }
                .help("CLI flag: --method")
                Spacer()
            }
        }
    }

    private func field(_ title: String, _ binding: Binding<String>, helpText: String? = nil) -> some View {
        HStack(spacing: 4) {
            Text(verbatim: title).font(.system(size: 10.5)).foregroundStyle(Darkroom.tertiary)
            TextField("", text: binding)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11, design: .monospaced))
        }
        .help(helpText ?? title)
    }

    private func toggle(_ title: String, _ binding: Binding<Bool>, helpText: String? = nil) -> some View {
        Toggle(isOn: binding) {
            Text(verbatim: title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Darkroom.text)
        }
        .toggleStyle(.checkbox)
        .help(helpText ?? title)
    }

    private var executableRow: some View {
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

        return HStack(spacing: 8) {
            Image(systemName: resolvedURL == nil ? "xmark.circle.fill" : "checkmark.circle.fill")
                .font(.system(size: 11))
                .foregroundStyle(resolvedURL == nil ? Darkroom.clipRed : WorkbenchPalette.emerald)
            Text(verbatim: label)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(Darkroom.secondary)
                .fixedSize()
            Text(verbatim: resolvedURL?.path ?? missingText)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(resolvedURL == nil ? Darkroom.amber : Darkroom.tertiary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                .help(resolvedURL?.path ?? missingText)
            Button {
                model.openPreferences(tab: .pythonGPU)
            } label: {
                Label("Configure in Settings…", systemImage: "gearshape")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .fixedSize()
            .help("Open Settings › Python & GPU to manage executable paths and the unified ~/.fieldglass/env suite")
        }
        .padding(.horizontal, 9).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 7).fill(Color.black.opacity(0.24)))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Darkroom.hairline))
        .disabled(session.isRunning)
    }

    private var commandPreview: some View {
        let previewText = session.commandPreview(
            bundle: model.bundle,
            currentZ: model.bundle?.stackDimensions?.currentZ,
            isMIP: model.bundle?.stackDimensions?.isMIP ?? false,
            activeROIRect: model.activeRegionContext?.rect,
            cellposeROIs: model.resolveROIGeometries(for: session.cellposeConfig.roiScope),
            spotiflowROIs: model.resolveROIGeometries(for: session.spotiflowROIScope),
            currentT: model.bundle?.stackDimensions?.currentT
        )
        return HStack(alignment: .top, spacing: 8) {
            Text(verbatim: previewText)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(Darkroom.text)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(previewText, forType: .string)
                copied = true
            } label: {
                Label(copied ? "Copied" : "Copy Command", systemImage: copied ? "checkmark" : "doc.on.doc")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .fixedSize()
        }
        .padding(8)
        .frame(minHeight: 36, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 7).fill(Color.black.opacity(0.35)))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Darkroom.hairline))
        .onChange(of: previewText) { _, _ in
            if copied { copied = false }
        }
    }

    private var console: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Text(verbatim: session.console.isEmpty ? "Console output streams here…" : session.console)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(session.console.isEmpty ? Darkroom.tertiary : Color(hex: 0xC8D3E0))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Color.clear.frame(height: 1).id("console-end")
                }
                .padding(8)
            }
            .background(RoundedRectangle(cornerRadius: 7).fill(Color(hex: 0x070A0E)))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Darkroom.hairline))
            .onChange(of: session.console.count) {
                proxy.scrollTo("console-end", anchor: .bottom)
            }
        }
        .frame(minHeight: 72, maxHeight: .infinity)
    }

    private var footer: some View {
        let cellposeROIs = model.resolveROIGeometries(for: session.cellposeConfig.roiScope)
        let spotiflowROIs = model.resolveROIGeometries(for: session.spotiflowROIScope)
        let cellposeMissingROI = session.kind == .cellpose && session.cellposeConfig.roiScope != .fullImage && cellposeROIs.isEmpty
        let spotsMissingROI = session.kind == .spots && session.spotiflowROIScope != .fullImage && spotiflowROIs.isEmpty
        let cellposeRunDisabled = session.kind == .cellpose && (model.bundle == nil || cellposeMissingROI)
        let spotsRunDisabled = session.kind == .spots && (model.bundle == nil || session.enabledSpotiflowCount == 0 || hasEmptyEnabledSpotiflowRun || spotsMissingROI)
        let runDisabled = spotsRunDisabled || cellposeRunDisabled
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
                    .buttonStyle(EmeraldPillStyle())
                } else {
                    Button { loadOutput() } label: {
                        Label(session.kind == .cellpose ? "Attach Mask Overlay Now" : "Load Output in Fieldglass",
                              systemImage: session.kind == .cellpose ? "hexagon.fill" : "arrow.down.doc")
                    }
                    .buttonStyle(EmeraldPillStyle())
                }
            }
            if session.isRunning {
                Button { session.cancel() } label: { Label("Stop", systemImage: "stop.fill") }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .keyboardShortcut(".", modifiers: .command)
            } else {
                let runLabel: String = {
                    if session.kind == .spots {
                        let n = session.enabledSpotiflowCount
                        let scopeTag = spotiflowROIs.count > 1 ? " (\(spotiflowROIs.count) ROIs)" : (spotiflowROIs.count == 1 ? " (ROI)" : "")
                        return n > 1 ? "Run Batch (\(n))\(scopeTag)" : "Run Spotiflow\(scopeTag)"
                    }
                    if session.kind == .cellpose {
                        if cellposeROIs.count > 1 { return "Run Cellpose (\(cellposeROIs.count) ROIs)" }
                        if cellposeROIs.count == 1 { return "Run Cellpose (ROI)" }
                        return "Run Cellpose"
                    }
                    return "Run"
                }()
                let runHelp: String = {
                    if cellposeMissingROI || spotsMissingROI {
                        return "Draw a crop box (X) or select an ROI first — or switch Scope to Full Image"
                    }
                    if hasEmptyEnabledSpotiflowRun && session.kind == .spots {
                        return "Select at least one channel for each enabled Spotiflow run"
                    }
                    return "Start run (⌘↩)"
                }()
                Button {
                    copied = false
                    configureCellposeAutoAttachCallback()
                    session.start(
                        bundle: model.bundle,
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

    private func loadOutput() {
        guard session.lastRunSourceLoadToken == nil || session.lastRunSourceLoadToken == model.loadToken else {
            model.flashStatus("Skipped loading runner output — active image changed while job was running")
            return
        }
        model.showRunnerSheet = false
        if session.kind == .cellpose, let maskURL = session.lastCellposeOutputMaskURL,
           FileManager.default.fileExists(atPath: maskURL.path) {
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
            model.loadSpotiflowFromDirectory(outDir)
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
                            model.reload(urls: [outURL])
                            return
                        }
                        if let enumerator = fm.enumerator(at: outURL, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) {
                            var found: [URL] = []
                            for case let fileURL as URL in enumerator where ["tif", "tiff"].contains(fileURL.pathExtension.lowercased()) {
                                found.append(fileURL)
                            }
                            if let first = found.sorted(by: { $0.path < $1.path }).first {
                                model.reload(urls: [first])
                                return
                            }
                        }
                    }
                    model.reload(urls: [outURL])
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
                model.reload(urls: step.openURLs)
                return
            }
        }
        if let b = model.bundle {
            model.reload(urls: b.sourceURLs.isEmpty ? [b.sourceDirectory] : b.sourceURLs)
        } else if !session.inputPath.isEmpty {
            model.reload(urls: [session.inputURL])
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

/// Editable path field that displays crisp middle-truncation at rest (keeping the filename visible)
/// and switches to a native scrollable `TextField` on click.
private struct MiddleTruncatingPathField: View {
    let placeholder: String
    @Binding var text: String
    var fontSize: CGFloat = 10.5

    @ViewState private var isEditing = false
    @FocusState private var isFocused: Bool

    var body: some View {
        Group {
            if isEditing {
                TextField(placeholder, text: $text)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: fontSize, design: .monospaced))
                    .focused($isFocused)
                    .onAppear { isFocused = true }
                    .onSubmit { isEditing = false }
                    .onExitCommand { isEditing = false }
                    .onChange(of: isFocused) { _, focused in
                        if !focused { isEditing = false }
                    }
            } else {
                Text(verbatim: text.isEmpty ? placeholder : text)
                    .font(.system(size: fontSize, design: .monospaced))
                    .foregroundStyle(text.isEmpty ? Darkroom.tertiary : Darkroom.text)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3.5)
                    .background(RoundedRectangle(cornerRadius: 5).fill(Color.white.opacity(0.06)))
                    .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color.white.opacity(0.14)))
                    .contentShape(Rectangle())
                    .onTapGesture {
                        isEditing = true
                    }
                    .help(text.isEmpty ? placeholder : "\(text)\nClick to edit path")
            }
        }
    }
}
