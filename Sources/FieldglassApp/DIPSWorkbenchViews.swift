import AppKit
import SwiftUI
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

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 0) {
                ForEach(Array(overview.steps.enumerated()), id: \.element.id) { index, step in
                    Button { model.activate(step: step) } label: {
                        cell(step, first: index == 0, last: index == overview.steps.count - 1)
                    }
                    .buttonStyle(.plain)
                    .help(help(for: step))
                }
            }
            HStack(spacing: 6) {
                Text(verbatim: overview.experimentName)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Darkroom.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
                Button { model.openRunner() } label: {
                    Label("Run DIPS…", systemImage: "play.rectangle")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .help("Run a dips step in-app with a live console (⇧⌘D)")
            }
        }
        .padding(.vertical, 5).padding(.horizontal, 4)
        .background(RoundedRectangle(cornerRadius: 7).fill(Color.black.opacity(0.22)))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Darkroom.hairline))
    }

    private func cell(_ step: DIPSPipelineStep, first: Bool, last: Bool) -> some View {
        let lit = step.isPresent
        let dotColor = step.isCurrent ? Color.white : (lit ? WorkbenchPalette.emerald : Color.white.opacity(0.25))
        return VStack(spacing: 2) {
            HStack(spacing: 0) {
                Rectangle().fill(first ? Color.clear : Color.white.opacity(lit ? 0.22 : 0.08)).frame(height: 1)
                ZStack {
                    if lit {
                        Circle().fill(dotColor).frame(width: 8, height: 8)
                            .shadow(color: dotColor.opacity(step.isCurrent ? 0.9 : 0.5), radius: step.isCurrent ? 4 : 3)
                        if step.isCurrent {
                            Circle().strokeBorder(WorkbenchPalette.emerald, lineWidth: 1.5).frame(width: 12, height: 12)
                        }
                    } else {
                        Circle().strokeBorder(Color.white.opacity(0.28), style: StrokeStyle(lineWidth: 1, dash: [2, 2]))
                            .frame(width: 8, height: 8)
                    }
                }
                .frame(width: 14, height: 14)
                Rectangle().fill(last ? Color.clear : Color.white.opacity(lit ? 0.22 : 0.08)).frame(height: 1)
            }
            Text(verbatim: step.step.label)
                .font(.system(size: 9.5, weight: step.isCurrent ? .bold : .medium))
                .foregroundStyle(step.isCurrent ? Darkroom.text : (lit ? Darkroom.secondary : Darkroom.tertiary))
            Text(verbatim: step.badge ?? (lit ? "·" : "run"))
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
        if step.isPresent, !step.openURLs.isEmpty { return "Open the \(step.step.label) output in Fieldglass" }
        if step.step == .rawIMS { return "Raw .ims source" }
        return "\(step.step.label) not run yet — click to open the DIPS runner"
    }
}

// MARK: - Sidebar compare + seam controls

struct WorkbenchControlRow: View {
    let model: AppModel
    let bundle: ChannelBundle

    var body: some View {
        if model.canCompare || model.compareMode != .off || bundle.stitchOverlay != nil || model.effectiveSpotiflow != nil || model.canOpenIMSTileGrid {
            VStack(alignment: .leading, spacing: 5) {
                if model.canCompare || model.compareMode != .off || bundle.stitchOverlay != nil {
                    HStack(spacing: 5) {
                        if model.canCompare || model.compareMode != .off {
                            Button { model.toggleCompare(.wipe) } label: {
                                Label("Wipe", systemImage: "rectangle.split.2x1")
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: model.compareMode == .wipe))
                            .help("Split-curtain stage wipe (W)")
                            Button { model.toggleCompare(.difference) } label: {
                                Label("Residual", systemImage: "plusminus")
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: model.compareMode == .difference))
                            .help("Signed residual: current − partner stage (D)")
                            if model.isCompareLoading { ProgressView().controlSize(.mini) }
                        }
                        if let overlay = bundle.stitchOverlay {
                            Button { model.toggleSeams() } label: {
                                Label("Seams", systemImage: "square.grid.3x3")
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showStitchSeams))
                            .help("Show exact pixel overlap corridors & seam confidence (S)")
                            Button { model.openStitchInspector() } label: {
                                Label("Pre-Stitch", systemImage: "point.3.connected.trianglepath.dotted")
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showStitchInspector))
                            .help("Open Stitch Graph Optimization & Pre-Stitch Alignment Inspector (⌥⌘S)")
                            if let worst = overlay.worstSeam {
                                Button { model.jumpToWorstSeam() } label: {
                                    Text(verbatim: String(format: "Worst %.2f", worst.confidence))
                                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(WorkbenchPalette.seam(worst.qualityBucket))
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true))
                                .help("Jump to the lowest-confidence seam at 200 %")
                            }
                        }
                        Spacer(minLength: 0)
                    }
                }
                if model.effectiveSpotiflow != nil || model.canOpenIMSTileGrid {
                    HStack(spacing: 5) {
                        if let ds = model.effectiveSpotiflow {
                            Button { model.toggleSpots() } label: {
                                Label("Spots (\(Fmt.grouped(model.filteredSpotiflowSpots().count)))", systemImage: "sparkles")
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showSpotiflowOverlay))
                            .help("Toggle Spotiflow subpixel spot overlay (O) · \(Fmt.grouped(ds.totalCount)) total")
                            Button { model.openSpotiflowInvestigator() } label: {
                                Label("Investigate", systemImage: "scope")
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showSpotiflowInvestigator))
                            .help("Open Spotiflow Probability, PSF Loupe & Per-Cell Investigator (⌥⌘O)")
                        }
                        if model.canOpenIMSTileGrid, bundle.dipsOverview == nil {
                            Button { model.openIMSTileGrid() } label: {
                                Label("IMS Grid (\(model.stitchableIMSTileURLs.count))", systemImage: "square.grid.3x3.topleft.filled")
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showIMSTileGrid))
                            .help("Preview all \(model.stitchableIMSTileURLs.count) stitchable raw .ims tiles in their stage grid (⌥⌘I)")
                        }
                        Spacer(minLength: 0)
                    }
                }
            }
        }
    }
}

// MARK: - Population summary strip + quick-jump list

struct CellPopulationStrip: View {
    let model: AppModel
    let table: DIPSCellTable
    @ViewState private var isPresented = false

    var body: some View {
        HStack(spacing: 6) {
            Button { isPresented.toggle() } label: {
                Label("Stats · \(Fmt.grouped(table.cellCount)) cells", systemImage: "chart.bar.doc.horizontal")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, active: isPresented))
            .help("Per-cell DIPS statistics · \(table.csvURL.lastPathComponent)")
            .popover(isPresented: $isPresented, arrowEdge: .bottom) { PopulationPopover(model: model, table: table) }
            if let f = model.activeSignalProfileFilter {
                Button { model.setSignalProfileFilter(nil) } label: {
                    Text(verbatim: "\(f) ✕")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 7).padding(.vertical, 3)
                .foregroundStyle(WorkbenchPalette.gold)
                .background(Capsule().fill(WorkbenchPalette.gold.opacity(0.16)))
                .overlay(Capsule().strokeBorder(WorkbenchPalette.gold.opacity(0.5)))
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
    let id: UInt16

    var body: some View {
        let stats = bundle.cellTable?.cellsByID[id]
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                CellIDPill(id: id)
                if let profile = stats?.signalProfile {
                    Text(verbatim: profile)
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .foregroundStyle(WorkbenchPalette.gold)
                        .background(Capsule().fill(WorkbenchPalette.gold.opacity(0.14)))
                        .overlay(Capsule().strokeBorder(WorkbenchPalette.gold.opacity(0.4)))
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                Button { model.selectCell(id: nil) } label: {
                    Image(systemName: "xmark").font(.system(size: 9.5, weight: .bold))
                }
                .buttonStyle(.plain)
                .foregroundStyle(Darkroom.secondary)
                .help("Clear selection (Esc)")
            }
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
                Text("Cell #\(id) is not in \(bundle.cellTable?.csvURL.lastPathComponent ?? "the stats CSV")")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Darkroom.tertiary)
            }
            if let ds = model.effectiveSpotiflow {
                let perCh = ds.spotsPerCell[id] ?? [:]
                let total = ds.totalSpotsPerCell[id] ?? 0
                HStack(spacing: 6) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(WorkbenchPalette.emerald)
                    Text(verbatim: "Spotiflow: \(total) spots")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(Darkroom.text)
                    if !perCh.isEmpty {
                        Text(verbatim: perCh.sorted(by: { $0.key < $1.key }).map { $0.key > 0 ? "\($0.key)nm:\($0.value)" : "\($0.value)" }.joined(separator: " · "))
                            .font(.system(size: 9.5, design: .monospaced))
                            .foregroundStyle(Darkroom.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.top, 2)
            }
        }
        .padding(10)
        .frame(width: 300, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Darkroom.card.opacity(0.95)))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(WorkbenchPalette.gold.opacity(0.35)))
        .shadow(color: .black.opacity(0.5), radius: 12, y: 4)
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

    var body: some View {
        GeometryReader { geo in
            let width = max(geo.size.width, 1)
            let x = model.wipePosition * width
            let labels = model.compareLabels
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
                .padding(.top, 12)
                .allowsHitTesting(false)

                // Draggable glass handle (the 1-px divider itself is drawn by the shader).
                ZStack {
                    Capsule()
                        .fill(.ultraThinMaterial)
                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.55), lineWidth: 1))
                        .frame(width: 22, height: 44)
                        .shadow(color: .black.opacity(0.5), radius: 6, y: 2)
                    Text(verbatim: "◀▶")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(Color.white.opacity(0.95))
                }
                .frame(width: 34, height: 80)
                .contentShape(Rectangle())
                .position(x: x, y: geo.size.height / 2)
                .gesture(
                    DragGesture(minimumDistance: 0, coordinateSpace: .named("wipeSpace"))
                        .onChanged { model.setWipe(fraction: $0.location.x / width) }
                )
                .onHover { inside in
                    if inside { NSCursor.resizeLeftRight.set() } else { NSCursor.crosshair.set() }
                }
                .help("Drag to wipe between \(labels.partner.capitalized) and \(labels.current.capitalized)")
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

    var body: some View {
        let labels = model.compareLabels
        VStack {
            Spacer(minLength: 0)
            HStack(spacing: 8) {
                Text(verbatim: "Δ \(labels.current) − \(labels.partner)")
                    .font(.system(size: 9.5, weight: .bold, design: .rounded))
                    .tracking(0.8)
                    .foregroundStyle(Darkroom.secondary)
                Divider().frame(height: 12)
                Text(verbatim: "− Removed").foregroundStyle(WorkbenchPalette.removed)
                LinearGradient(colors: [WorkbenchPalette.removed, Color(hex: 0x0B0E13), WorkbenchPalette.amplified],
                               startPoint: .leading, endPoint: .trailing)
                    .frame(width: 84, height: 6)
                    .clipShape(Capsule())
                    .overlay(Capsule().strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5))
                Text(verbatim: "0").foregroundStyle(Darkroom.tertiary)
                Text(verbatim: "+ Amplified").foregroundStyle(WorkbenchPalette.amplified)
                Text(verbatim: "·").foregroundStyle(Darkroom.tertiary)
                Text(verbatim: "Gain \(Int(model.diffGain))×").foregroundStyle(Darkroom.text)
                HStack(spacing: 2) {
                    Button { model.setDiffGain(model.diffGain - 1) } label: { Image(systemName: "minus") }
                        .disabled(model.diffGain <= 1)
                        .help("Lower residual gain")
                    Button { model.setDiffGain(model.diffGain + 1) } label: { Image(systemName: "plus") }
                        .disabled(model.diffGain >= 10)
                        .help("Raise residual gain (up to 10×)")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
            }
            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(Capsule().fill(Color.black.opacity(0.7)))
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.16)))
            .shadow(color: .black.opacity(0.45), radius: 8, y: 3)
            .fixedSize()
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
        let w = model.viewportPixelSize.width / s
        let h = model.viewportPixelSize.height / s
        ZStack(alignment: .topLeading) {
            // Non-interactive geometry layer: tile footprints, exact pixel overlap corridors, blend centerlines.
            ZStack(alignment: .topLeading) {
                ForEach(overlay.tiles) { tile in
                    if let ir = model.tileImageRect(tile) {
                        let tl = model.viewPoint(fromImage: CGPoint(x: ir.minX, y: ir.minY))
                        let br = model.viewPoint(fromImage: CGPoint(x: ir.maxX, y: ir.maxY))
                        let rw = max(1, br.x - tl.x)
                        let rh = max(1, br.y - tl.y)
                        Rectangle()
                            .strokeBorder(Color.white.opacity(0.22), lineWidth: 1)
                            .frame(width: rw, height: rh)
                            .offset(x: tl.x, y: tl.y)
                        if tl.x > -60, tl.y > -30, tl.x < w + 60, tl.y < h + 30 {
                            let insetX: CGFloat = tile.gridCol > 0 ? min(rw * 0.14, 38) : 10
                            let insetY: CGFloat = tile.gridRow > 0 ? min(rh * 0.14, 38) : 10
                            Text(verbatim: "F\(tile.id)")
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .foregroundStyle(Color.white.opacity(0.92))
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(RoundedRectangle(cornerRadius: 4).fill(Color.black.opacity(0.72)))
                                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Color.white.opacity(0.24), lineWidth: 0.6))
                                .fixedSize()
                                .offset(x: tl.x + insetX, y: tl.y + insetY)
                        }
                    }
                }

                // Exact pixel-overlap corridors (tileA ∩ tileB)
                ForEach(overlay.seams) { seam in
                    if let ov = model.seamOverlapImageRect(seam) {
                        let tl = model.viewPoint(fromImage: CGPoint(x: ov.minX, y: ov.minY))
                        let br = model.viewPoint(fromImage: CGPoint(x: ov.maxX, y: ov.maxY))
                        let rw = max(2, br.x - tl.x)
                        let rh = max(2, br.y - tl.y)
                        let color = WorkbenchPalette.seam(seam.qualityBucket)
                        Rectangle()
                            .fill(color.opacity(0.16))
                            .overlay(
                                Rectangle()
                                    .strokeBorder(color.opacity(0.65), style: StrokeStyle(lineWidth: 1, dash: [5, 3]))
                            )
                            .frame(width: rw, height: rh)
                            .offset(x: tl.x, y: tl.y)
                    }
                }

                // Exact blend centerlines
                ForEach(overlay.seams) { seam in
                    if let (ia, ib) = model.seamImagePoints(seam) {
                        let a = model.viewPoint(fromImage: ia)
                        let b = model.viewPoint(fromImage: ib)
                        let color = WorkbenchPalette.seam(seam.qualityBucket)
                        Path { p in p.move(to: a); p.addLine(to: b) }
                            .stroke(Color.black.opacity(0.65), style: StrokeStyle(lineWidth: 4, lineCap: .round))
                        Path { p in p.move(to: a); p.addLine(to: b) }
                            .stroke(color, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    }
                }
            }
            .allowsHitTesting(false)

            // Interactive seam pills (click any seam to inspect its pre-stitch overlap & alignment)
            ForEach(overlay.seams) { seam in
                if let (ia, ib) = model.seamImagePoints(seam) {
                    let a = model.viewPoint(fromImage: ia)
                    let b = model.viewPoint(fromImage: ib)
                    let mid = CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
                    let color = WorkbenchPalette.seam(seam.qualityBucket)
                    if mid.x > -40, mid.y > -20, mid.x < w + 40, mid.y < h + 20 {
                        Button { model.openStitchInspector(seam: seam) } label: {
                            Text(verbatim: String(format: "F%d↔F%d · %.2f · Δ%.1fpx", seam.tileA, seam.tileB, seam.confidence, seam.residualPx))
                                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                .foregroundStyle(Color.black.opacity(0.90))
                                .padding(.horizontal, 7).padding(.vertical, 2.5)
                                .background(Capsule().fill(color))
                                .overlay(Capsule().strokeBorder(Color.black.opacity(0.45), lineWidth: 0.6))
                                .shadow(color: .black.opacity(0.45), radius: 4, y: 2)
                        }
                        .buttonStyle(.plain)
                        .fixedSize()
                        .position(x: mid.x, y: mid.y)
                        .help("Inspect pre-stitch overlap & alignment for F\(seam.tileA) ↔ F\(seam.tileB)")
                    }
                }
            }

            // Top summary ribbon with 1-click entry to the Graph & Pre-Stitch Inspector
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
                Button { model.openStitchInspector() } label: {
                    Label("Graph & Pre-Stitch…", systemImage: "slider.horizontal.below.square.filled.and.square")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
            }
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(Capsule().fill(Color.black.opacity(0.76)))
            .overlay(Capsule().strokeBorder(WorkbenchPalette.emerald.opacity(0.35)))
            .shadow(color: .black.opacity(0.5), radius: 8, y: 3)
            .fixedSize()
            .frame(width: max(w, 1), alignment: .center)
            .padding(.top, 12)
        }
    }
}

// MARK: - DIPS runner sheet (⇧⌘D)

struct DIPSRunnerSheet: View {
    let model: AppModel
    @ViewState private var copied = false

    private var session: DIPSRunnerSession { model.runner }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            stepPicker
            optionsCard
            executableRow
            commandPreview
            console
            footer
        }
        .padding(16)
        .frame(width: 640, height: 520)
        .background(Darkroom.sidebar)
        .preferredColorScheme(.dark)
    }

    private var header: some View {
        HStack {
            Image(systemName: "play.rectangle.fill").foregroundStyle(WorkbenchPalette.emerald)
            Text("DIPS Pipeline Runner")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Darkroom.text)
            Spacer()
            Button { model.showRunnerSheet = false } label: { Image(systemName: "xmark") }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .keyboardShortcut(.cancelAction)
                .help("Close (a running job keeps going)")
        }
    }

    private var stepPicker: some View {
        HStack(spacing: 8) {
            Picker("Step", selection: Binding(get: { session.kind }, set: { model.openRunner($0) })) {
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
        case .segment: return "Segment"
        case .stats: return "Stats"
        case .zproject: return "Z-Project"
        }
    }

    private var optionsCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: session.kind.title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Darkroom.secondary)
            HStack(spacing: 6) {
                Text("Input").font(.system(size: 10.5)).foregroundStyle(Darkroom.tertiary).frame(width: 44, alignment: .leading)
                TextField("Folder or file", text: Binding(get: { session.inputPath }, set: { session.inputPath = $0 }))
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11, design: .monospaced))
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
                field("projection", o.projection)
                field("tiff format", o.tiffFormat)
            }
            HStack(spacing: 12) {
                toggle("--skip-ffc", o.skipFFC)
                toggle("--skip-ca", o.skipCA)
                toggle("--store-raw", o.storeRaw)
            }
        case .denoise:
            HStack(spacing: 12) {
                Stepper(value: o.denoiseEpochs, in: 1...200) {
                    Text(verbatim: "--epochs \(session.options.denoiseEpochs)")
                        .font(.system(size: 11, design: .monospaced))
                }
                .frame(width: 170)
                field("mode", o.denoiseMode)
            }
        case .stitch:
            HStack(spacing: 12) {
                field("--registration", o.stitchRegistration)
                toggle("--gpu", o.stitchUseGPU)
                toggle("diagnostics", o.stitchDiagnostics)
            }
        case .segment:
            HStack(spacing: 12) {
                field("--channel", o.segmentChannel)
                field("--model", o.segmentModel)
                toggle("--gpu", o.segmentUseGPU)
            }
        case .stats:
            HStack(spacing: 12) {
                field("--background-mode", o.statsBackgroundMode)
                HStack(spacing: 4) {
                    Text("--snr-threshold").font(.system(size: 10.5)).foregroundStyle(Darkroom.tertiary)
                    TextField("", value: o.statsSNRThreshold, format: .number)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11, design: .monospaced))
                        .frame(width: 54)
                }
                toggle("visualize", o.statsVisualize)
            }
        case .zproject:
            HStack(spacing: 12) {
                field("projection", o.projection)
                field("tiff format", o.tiffFormat)
            }
        }
    }

    private func field(_ title: String, _ binding: Binding<String>) -> some View {
        HStack(spacing: 4) {
            Text(verbatim: title).font(.system(size: 10.5)).foregroundStyle(Darkroom.tertiary)
            TextField("", text: binding)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11, design: .monospaced))
        }
    }

    private func toggle(_ title: String, _ binding: Binding<Bool>) -> some View {
        Toggle(isOn: binding) {
            Text(verbatim: title).font(.system(size: 11, design: .monospaced))
        }
        .toggleStyle(.checkbox)
    }

    private var executableRow: some View {
        HStack(spacing: 6) {
            Text("dips").font(.system(size: 10.5)).foregroundStyle(Darkroom.tertiary).frame(width: 44, alignment: .leading)
            TextField(session.executable?.path ?? "Path to dips executable",
                      text: Binding(get: { session.executableOverride }, set: { session.setExecutableOverride($0) }))
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11, design: .monospaced))
            Button("Browse…") { chooseExecutable() }.buttonStyle(DarkroomButtonStyle(compact: true))
            Image(systemName: session.executable == nil ? "xmark.circle.fill" : "checkmark.circle.fill")
                .foregroundStyle(session.executable == nil ? Darkroom.clipRed : WorkbenchPalette.emerald)
                .help(session.executable?.path ?? "dips not found")
        }
        .disabled(session.isRunning)
    }

    private var commandPreview: some View {
        HStack(alignment: .top, spacing: 8) {
            Text(verbatim: session.commandPreview)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(Darkroom.text)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .lineLimit(3)
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(session.commandPreview, forType: .string)
                copied = true
            } label: {
                Label(copied ? "Copied" : "Copy Command", systemImage: copied ? "checkmark" : "doc.on.doc")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 7).fill(Color.black.opacity(0.35)))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Darkroom.hairline))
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
        .frame(maxHeight: .infinity)
    }

    private var footer: some View {
        HStack(spacing: 10) {
            statusView
            Spacer()
            if session.succeeded {
                Button { loadOutput() } label: {
                    Label("Load Output in Fieldglass", systemImage: "arrow.down.doc")
                }
                .buttonStyle(EmeraldPillStyle())
            }
            if session.isRunning {
                Button { session.cancel() } label: { Label("Stop", systemImage: "stop.fill") }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .keyboardShortcut(".", modifiers: .command)
            } else {
                Button { copied = false; session.start() } label: { Label("Run", systemImage: "play.fill") }
                    .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                    .keyboardShortcut(.return, modifiers: .command)
            }
        }
    }

    @ViewBuilder
    private var statusView: some View {
        if let error = session.launchError {
            Text(verbatim: error).font(.system(size: 10.5)).foregroundStyle(Darkroom.clipRed).lineLimit(2)
        } else if let start = session.startedAt {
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
        model.showRunnerSheet = false
        if let b = model.bundle {
            model.reload(urls: b.sourceURLs.isEmpty ? [b.sourceDirectory] : b.sourceURLs)
        } else if !session.inputPath.isEmpty {
            model.reload(urls: [session.inputURL])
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

    private func chooseExecutable() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.title = "Choose the dips executable"
        if panel.runModal() == .OK, let url = panel.url { session.setExecutableOverride(url.path) }
    }
}
