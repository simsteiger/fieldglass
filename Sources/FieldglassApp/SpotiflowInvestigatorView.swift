import AppKit
import SwiftUI
import UniformTypeIdentifiers
import FieldglassCore

// MARK: - Spotiflow Subpixel Spot Canvas Overlay & Interactive Investigator

enum SpotCellFilter: String, CaseIterable {
    case all = "All"
    case inCell = "In Cells"
    case outsideCell = "Outside"
}

enum SpotColorMode: String, CaseIterable {
    case channel = "By Channel"
    case probability = "By Prob"
}

struct SpotiflowCanvasOverlay: View {
    let model: AppModel
    let dataset: SpotiflowDataset

    var body: some View {
        let s = max(model.backingScale, 0.5)
        let w = model.viewportPixelSize.width / s
        let h = model.viewportPixelSize.height / s
        let filtered = model.filteredSpotiflowSpots()
        let selectedID = model.selectedSpotID

        ZStack(alignment: .topLeading) {
            Canvas { ctx, _ in
                let radius: CGFloat = min(9, max(3.5, CGFloat(model.scale / s) * 2.2))
                for spot in filtered {
                    let pt = model.viewPoint(fromImage: CGPoint(x: spot.xPx, y: spot.yPx))
                    guard pt.x >= -14, pt.y >= -14, pt.x <= w + 14, pt.y <= h + 14 else { continue }
                    let isSel = spot.id == selectedID
                    let color = spotColor(spot, model: model)
                    let r = isSel ? radius * 1.65 : radius
                    let rect = CGRect(x: pt.x - r, y: pt.y - r, width: r * 2, height: r * 2)
                    ctx.stroke(
                        Path(ellipseIn: rect),
                        with: .color(isSel ? WorkbenchPalette.gold : color.opacity(0.92)),
                        lineWidth: isSel ? 2.2 : 1.35
                    )
                    let dot = CGRect(x: pt.x - 1.2, y: pt.y - 1.2, width: 2.4, height: 2.4)
                    ctx.fill(Path(ellipseIn: dot), with: .color(isSel ? .white : color))
                }
            }
            .allowsHitTesting(false)

            // Compact live top-center badge with quick open into Investigator
            HStack(spacing: 8) {
                Image(systemName: "sparkles")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(WorkbenchPalette.emerald)
                Text(verbatim: String(
                    format: "Spotiflow · %@ / %@ spots  (p ≥ %.2f)",
                    Fmt.grouped(filtered.count), Fmt.grouped(dataset.totalCount), model.spotProbThreshold
                ))
                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(Darkroom.text)
                Button { model.showSpotiflowInvestigator = true } label: {
                    Label("Investigator…", systemImage: "scope")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
            }
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(Capsule().fill(Color.black.opacity(0.76)))
            .overlay(Capsule().strokeBorder(WorkbenchPalette.emerald.opacity(0.35)))
            .shadow(color: .black.opacity(0.5), radius: 8, y: 3)
            .fixedSize()
            .frame(width: max(w, 1), alignment: .center)
            .padding(.top, model.showStitchSeams ? 48 : 12)
        }
    }

    private func spotColor(_ spot: SpotiflowSpot, model: AppModel) -> Color {
        switch model.spotColorMode {
        case .channel:
            if let nm = spot.wavelengthNm,
               let ch = model.bundle?.channels.first(where: { $0.wavelengthNm == nm }) {
                return ch.display.tint.color
            }
            return spot.wavelengthNm.map { ChannelLoader.defaultTint(forWavelengthNm: $0, fallbackIndex: 0).color } ?? WorkbenchPalette.emerald
        case .probability:
            if spot.probability >= 0.85 { return WorkbenchPalette.emerald }
            if spot.probability >= 0.60 { return WorkbenchPalette.amber }
            return WorkbenchPalette.red
        }
    }
}

// MARK: - Full Spotiflow Investigator Sheet

struct SpotiflowInvestigatorView: View {
    let model: AppModel

    @ViewState private var selectedSpotID: Int?
    @ViewState private var loupeImage: NSImage?
    @ViewState private var heatmapAlpha: Double = 0.0
    @ViewState private var loadedHeatmaps: [Int: TIFFPlane] = [:]
    @ViewState private var sortByProbDesc = true

    private var dataset: SpotiflowDataset? { model.effectiveSpotiflow }

    private var filteredSpots: [SpotiflowSpot] {
        let base = model.filteredSpotiflowSpots()
        if sortByProbDesc {
            return base.sorted { $0.probability != $1.probability ? $0.probability > $1.probability : $0.id < $1.id }
        }
        return base.sorted { ($0.peakIntensity ?? 0) > ($1.peakIntensity ?? 0) }
    }

    private var selectedSpot: SpotiflowSpot? {
        if let id = selectedSpotID, let s = filteredSpots.first(where: { $0.id == id }) { return s }
        return filteredSpots.first
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Rectangle().fill(Darkroom.hairline).frame(height: 1)

            if let ds = dataset {
                HStack(spacing: 0) {
                    analyticsColumn(ds)
                        .frame(width: 420)
                        .background(Darkroom.sidebar)
                    Rectangle().fill(Darkroom.hairline).frame(width: 1)
                    loupeAndTableColumn(ds)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Darkroom.canvas)
                }
            } else {
                emptyState
            }
        }
        .frame(width: 1120, height: 740)
        .background(Darkroom.canvas)
        .preferredColorScheme(.dark)
        .onAppear {
            selectedSpotID = model.selectedSpotID ?? filteredSpots.first?.id
            preloadHeatmaps()
            updateLoupe()
        }
    }

    private var headerBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "sparkles")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(WorkbenchPalette.emerald)
            VStack(alignment: .leading, spacing: 1) {
                Text("Spotiflow Subpixel Spot Investigator")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(Darkroom.text)
                if let ds = dataset {
                    Text(verbatim: String(
                        format: "%@ spots (%@ channels) · %@ passing p ≥ %.2f%@",
                        Fmt.grouped(ds.totalCount), "\(ds.channels.count)",
                        Fmt.grouped(filteredSpots.count), model.spotProbThreshold,
                        ds.modelName.map { " · model \($0)" } ?? ""
                    ))
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(Darkroom.secondary)
                }
            }
            Spacer(minLength: 0)
            Button { model.presentLoadSpotiflowCSVPanel() } label: {
                Label("Load CSV…", systemImage: "doc.badge.plus")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            if dataset != nil {
                Button { exportCSV() } label: {
                    Label("Export Filtered CSV…", systemImage: "square.and.arrow.up")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                if let cluster = dataset?.denseCluster {
                    Button {
                        model.showSpotiflowOverlay = true
                        model.showSpotiflowInvestigator = false
                        model.focus(onImage: CGPoint(x: cluster.xPx, y: cluster.yPx), atScale: 4.0)
                        model.flashStatus("Densest hotspot: \(cluster.count) spots in 64×64 px")
                    } label: {
                        Label("Hotspot (\(cluster.count))", systemImage: "flame")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                }
            }
            Button("Done") { model.showSpotiflowInvestigator = false }
                .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(Darkroom.sidebar)
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "sparkles")
                .font(.system(size: 32, weight: .light))
                .foregroundStyle(Darkroom.tertiary)
            Text("No Spotiflow detections found next to this image")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(Darkroom.text)
            Text("Fieldglass auto-discovers _spots/*_spots.csv from `dips spots` or sibling `spotiflow-predict` CSVs.")
                .font(.system(size: 11.5))
                .foregroundStyle(Darkroom.secondary)
            Button { model.presentLoadSpotiflowCSVPanel() } label: {
                Label("Load Spotiflow CSV…", systemImage: "doc.badge.plus")
            }
            .buttonStyle(DarkroomButtonStyle(prominent: true))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Left Column: Probability Histogram, Channel Stats, Per-Cell Ranking

    private func analyticsColumn(_ ds: SpotiflowDataset) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            // Probability distribution histogram + threshold slider
            HStack {
                Text("PROBABILITY DISTRIBUTION & THRESHOLD")
                    .font(.system(size: 10, weight: .bold, design: .rounded))
                    .tracking(0.8)
                    .foregroundStyle(Darkroom.secondary)
                Spacer()
                Text(verbatim: String(format: "p ≥ %.2f", model.spotProbThreshold))
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundStyle(WorkbenchPalette.emerald)
            }

            ProbabilityHistogramView(spots: ds.spots, threshold: model.spotProbThreshold)
                .frame(height: 92)
                .background(RoundedRectangle(cornerRadius: 8).fill(Darkroom.canvas))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Darkroom.hairline))

            HStack(spacing: 8) {
                Text("0.00").font(.system(size: 9.5, design: .monospaced)).foregroundStyle(Darkroom.tertiary)
                Slider(
                    value: Binding(
                        get: { model.spotProbThreshold },
                        set: { model.spotProbThreshold = ($0 * 100).rounded() / 100; updateLoupe() }
                    ),
                    in: 0.0...0.99
                )
                .controlSize(.small)
                Text("0.99").font(.system(size: 9.5, design: .monospaced)).foregroundStyle(Darkroom.tertiary)
            }

            // Spatial filter + color mode
            HStack(spacing: 6) {
                ForEach(SpotCellFilter.allCases, id: \.self) { f in
                    Button {
                        model.spotCellFilter = f
                        updateLoupe()
                    } label: {
                        Text(verbatim: f.rawValue).font(.system(size: 10, weight: .semibold))
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: model.spotCellFilter == f))
                    .disabled(f != .all && model.bundle?.hasMaskOverlay != true)
                }
                Spacer(minLength: 0)
                ForEach(SpotColorMode.allCases, id: \.self) { m in
                    Button { model.spotColorMode = m } label: {
                        Text(verbatim: m.rawValue).font(.system(size: 10, weight: .semibold))
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: model.spotColorMode == m))
                }
            }

            // Per-channel cards
            Text("CHANNELS (\(ds.channels.count))")
                .font(.system(size: 10, weight: .bold, design: .rounded))
                .tracking(0.8)
                .foregroundStyle(Darkroom.secondary)

            VStack(spacing: 5) {
                ForEach(ds.channels) { ch in
                    let isHidden = model.hiddenSpotChannels.contains(ch.id)
                    let passing = filteredSpots.filter { $0.channelLabel == ch.label }.count
                    let tint = ch.wavelengthNm.map { ChannelLoader.defaultTint(forWavelengthNm: $0, fallbackIndex: 0).color } ?? WorkbenchPalette.emerald
                    Button {
                        if isHidden { model.hiddenSpotChannels.remove(ch.id) }
                        else { model.hiddenSpotChannels.insert(ch.id) }
                        updateLoupe()
                    } label: {
                        HStack(spacing: 8) {
                            Circle().fill(tint).frame(width: 8, height: 8).opacity(isHidden ? 0.25 : 1)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(verbatim: ch.label)
                                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(isHidden ? Darkroom.tertiary : Darkroom.text)
                                Text(verbatim: String(
                                    format: "med p %.2f · %d in cells%@",
                                    ch.medianProbability, ch.spotsInCells,
                                    ch.heatmapURL != nil ? " · heatmap" : ""
                                ))
                                .font(.system(size: 9.5, design: .monospaced))
                                .foregroundStyle(Darkroom.tertiary)
                            }
                            Spacer(minLength: 0)
                            Text(verbatim: "\(Fmt.grouped(passing)) / \(Fmt.grouped(ch.totalSpots))")
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                                .foregroundStyle(isHidden ? Darkroom.tertiary : WorkbenchPalette.emerald)
                        }
                        .padding(.horizontal, 9).padding(.vertical, 6)
                        .background(RoundedRectangle(cornerRadius: 7).fill(Darkroom.card))
                        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(isHidden ? Darkroom.hairline : tint.opacity(0.38)))
                    }
                    .buttonStyle(.plain)
                }
            }

            // Per-cell spot counts ranking (when Cellpose mask is attached)
            if !ds.totalSpotsPerCell.isEmpty {
                let rankedCells = filteredPerCellCounts().sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
                HStack {
                    Text("SPOTS PER CELL (\(rankedCells.count) CELLS)")
                        .font(.system(size: 10, weight: .bold, design: .rounded))
                        .tracking(0.8)
                        .foregroundStyle(Darkroom.secondary)
                    Spacer()
                    let meanPerCell = rankedCells.isEmpty ? 0 : Double(rankedCells.map(\.value).reduce(0, +)) / Double(rankedCells.count)
                    Text(verbatim: String(format: "mean %.1f / cell", meanPerCell))
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(WorkbenchPalette.gold)
                }

                ScrollView {
                    LazyVStack(spacing: 3) {
                        ForEach(Array(rankedCells.prefix(60)), id: \.key) { cid, count in
                            Button {
                                model.showSpotiflowOverlay = true
                                model.showSpotiflowInvestigator = false
                                model.selectAndCenter(cell: cid)
                            } label: {
                                HStack(spacing: 8) {
                                    CellIDPill(id: cid)
                                    let maxC = max(1, rankedCells.first?.value ?? 1)
                                    GeometryReader { g in
                                        RoundedRectangle(cornerRadius: 3)
                                            .fill(WorkbenchPalette.emerald.opacity(0.72))
                                            .frame(width: g.size.width * CGFloat(count) / CGFloat(maxC), height: 7)
                                            .frame(maxHeight: .infinity, alignment: .center)
                                    }
                                    .frame(height: 14)
                                    Text(verbatim: "\(count)")
                                        .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                                        .foregroundStyle(Darkroom.text)
                                        .frame(width: 34, alignment: .trailing)
                                }
                                .padding(.horizontal, 7).padding(.vertical, 3.5)
                                .background(RoundedRectangle(cornerRadius: 5).fill(Darkroom.card.opacity(0.55)))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxHeight: .infinity)
            } else {
                Spacer(minLength: 0)
            }
        }
        .padding(12)
    }

    // MARK: - Right Column: Subpixel PSF Loupe + Interactive Spot Table

    private func loupeAndTableColumn(_ ds: SpotiflowDataset) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            // Top PSF Loupe Card
            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10)
                        .fill(Color(hex: 0x07090D))
                        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Darkroom.hairline))
                    if let img = loupeImage {
                        Image(nsImage: img)
                            .resizable()
                            .interpolation(.none)
                            .aspectRatio(1, contentMode: .fit)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                            .padding(6)
                    } else {
                        Text("Select a spot to inspect PSF")
                            .font(.system(size: 11))
                            .foregroundStyle(Darkroom.tertiary)
                    }
                }
                .frame(width: 248, height: 248)

                VStack(alignment: .leading, spacing: 8) {
                    if let s = selectedSpot {
                        HStack(spacing: 6) {
                            Text(verbatim: "Spot #\(s.id)")
                                .font(.system(size: 14, weight: .bold, design: .monospaced))
                                .foregroundStyle(WorkbenchPalette.gold)
                            Text(verbatim: s.channelLabel)
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .padding(.horizontal, 7).padding(.vertical, 2)
                                .background(Capsule().fill(Color.white.opacity(0.08)))
                            if let cid = s.cellID { CellIDPill(id: cid) }
                            Spacer(minLength: 0)
                        }

                        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                            spotMetric("Probability", String(format: "%.4f", s.probability), color: s.probability >= 0.8 ? WorkbenchPalette.emerald : WorkbenchPalette.amber)
                            spotMetric("16-bit Peak", s.peakIntensity.map { Fmt.grouped(Int($0)) } ?? "—", color: Darkroom.text)
                            spotMetric("Subpixel X", String(format: "%.2f px", s.xPx), color: Darkroom.text)
                            spotMetric("Subpixel Y", String(format: "%.2f px", s.yPx), color: Darkroom.text)
                        }

                        if ds.hasHeatmaps {
                            HStack(spacing: 8) {
                                Text("Heatmap")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(Darkroom.secondary)
                                Slider(
                                    value: Binding(get: { heatmapAlpha }, set: { heatmapAlpha = $0; updateLoupe() }),
                                    in: 0...0.85
                                )
                                .controlSize(.small)
                                Text(verbatim: "\(Int((heatmapAlpha * 100).rounded()))%")
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(Darkroom.tertiary)
                                    .frame(width: 34, alignment: .trailing)
                            }
                        }

                        Spacer(minLength: 0)

                        HStack(spacing: 8) {
                            Button {
                                model.selectedSpotID = s.id
                                model.showSpotiflowOverlay = true
                                model.showSpotiflowInvestigator = false
                                model.focus(onImage: CGPoint(x: s.xPx, y: s.yPx), atScale: 8.0)
                                model.flashStatus(String(format: "Spot #%d · p=%.3f · (%.1f, %.1f)", s.id, s.probability, s.xPx, s.yPx))
                            } label: {
                                Label("Zoom 800% on Canvas", systemImage: "scope")
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))

                            if let cid = s.cellID {
                                Button {
                                    model.showSpotiflowOverlay = true
                                    model.showSpotiflowInvestigator = false
                                    model.selectAndCenter(cell: cid)
                                } label: {
                                    Label("Inspect Cell #\(cid)", systemImage: "circle.dotted")
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true))
                            }
                        }
                    } else {
                        Text("No spots match the current threshold.")
                            .foregroundStyle(Darkroom.secondary)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: 248, alignment: .topLeading)
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 10).fill(Darkroom.card))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Darkroom.hairline))

            // Sortable Spot Table Header
            HStack {
                Text("DETECTED SPOTS (TOP \(min(filteredSpots.count, 400)) OF \(Fmt.grouped(filteredSpots.count)))")
                    .font(.system(size: 10, weight: .bold, design: .rounded))
                    .tracking(0.8)
                    .foregroundStyle(Darkroom.secondary)
                Spacer()
                Button { sortByProbDesc = true } label: { Text("Sort: Prob ↓") }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: sortByProbDesc))
                Button { sortByProbDesc = false } label: { Text("Sort: Peak ↓") }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: !sortByProbDesc))
            }

            // Table rows
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(Array(filteredSpots.prefix(400))) { spot in
                        let isSel = spot.id == selectedSpot?.id
                        Button {
                            selectedSpotID = spot.id
                            model.selectedSpotID = spot.id
                            updateLoupe()
                        } label: {
                            HStack(spacing: 10) {
                                Text(verbatim: "#\(spot.id)")
                                    .frame(width: 48, alignment: .leading)
                                    .foregroundStyle(Darkroom.tertiary)
                                Text(verbatim: spot.channelLabel)
                                    .frame(width: 78, alignment: .leading)
                                    .foregroundStyle(Darkroom.text)
                                Text(verbatim: String(format: "(%.1f, %.1f)", spot.xPx, spot.yPx))
                                    .frame(width: 120, alignment: .leading)
                                    .foregroundStyle(Darkroom.secondary)
                                Text(verbatim: String(format: "p %.3f", spot.probability))
                                    .frame(width: 62, alignment: .trailing)
                                    .foregroundStyle(spot.probability >= 0.85 ? WorkbenchPalette.emerald : WorkbenchPalette.amber)
                                Text(verbatim: spot.peakIntensity.map { Fmt.grouped(Int($0)) } ?? "—")
                                    .frame(width: 66, alignment: .trailing)
                                    .foregroundStyle(Darkroom.text)
                                Spacer(minLength: 0)
                                if let cid = spot.cellID {
                                    Text(verbatim: "Cell #\(cid)")
                                        .foregroundStyle(WorkbenchPalette.gold)
                                } else {
                                    Text("bg").foregroundStyle(Darkroom.tertiary)
                                }
                            }
                            .font(.system(size: 10.5, design: .monospaced))
                            .padding(.horizontal, 9).padding(.vertical, 4.5)
                            .background(RoundedRectangle(cornerRadius: 5).fill(isSel ? Color.white.opacity(0.12) : Darkroom.card.opacity(0.45)))
                            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(isSel ? WorkbenchPalette.gold.opacity(0.6) : Color.clear))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .frame(maxHeight: .infinity)
        }
        .padding(12)
    }

    private func spotMetric(_ title: String, _ value: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: title).font(.system(size: 9, weight: .medium)).foregroundStyle(Darkroom.tertiary)
            Text(verbatim: value).font(.system(size: 12, weight: .bold, design: .monospaced)).foregroundStyle(color)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 8).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 6).fill(Darkroom.canvas))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Darkroom.hairline))
    }

    private func filteredPerCellCounts() -> [UInt16: Int] {
        var counts: [UInt16: Int] = [:]
        for s in filteredSpots {
            if let cid = s.cellID, cid > 0 { counts[cid, default: 0] += 1 }
        }
        return counts
    }

    private func preloadHeatmaps() {
        guard let ds = dataset else { return }
        for ch in ds.channels {
            guard let url = ch.heatmapURL, let nm = ch.wavelengthNm, loadedHeatmaps[nm] == nil else { continue }
            Task {
                let plane = await Task.detached(priority: .utility) { try? TIFFReader.read(url: url) }.value
                if let plane {
                    loadedHeatmaps[nm] = plane
                    if heatmapAlpha == 0 { heatmapAlpha = 0.45 }
                    updateLoupe()
                }
            }
        }
    }

    private func updateLoupe() {
        guard let spot = selectedSpot, let b = model.bundle else { loupeImage = nil; return }
        let ch = b.channels.first { spot.wavelengthNm != nil && $0.wavelengthNm == spot.wavelengthNm } ?? b.channels.first
        guard let ch else { loupeImage = nil; return }
        let nearby = filteredSpots.filter {
            $0.id != spot.id && abs($0.xPx - spot.xPx) <= 18 && abs($0.yPx - spot.yPx) <= 18
        }
        let hm = spot.wavelengthNm.flatMap { loadedHeatmaps[$0] }
        if let cg = SpotiflowReader.renderSpotLoupe(
            plane: ch.plane,
            black: Float(ch.display.blackPoint),
            white: Float(max(ch.display.whitePoint, ch.display.blackPoint + 1)),
            tint: ch.display.tint,
            spot: spot,
            nearbySpots: nearby,
            heatmapPlane: hm,
            heatmapAlpha: Float(heatmapAlpha),
            halfSizePx: 18,
            pixelScale: 8
        ) {
            loupeImage = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        }
    }

    private func exportCSV() {
        let panel = NSSavePanel()
        panel.title = "Export Filtered Spotiflow CSV"
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = "spotiflow_filtered_p\(Int((model.spotProbThreshold * 100).rounded())).csv"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try SpotiflowReader.exportFilteredCSV(spots: filteredSpots, to: url)
            model.flashStatus("Exported \(Fmt.grouped(filteredSpots.count)) spots to \(url.lastPathComponent)")
        } catch {
            model.errorMessage = "Could not export spots CSV: \(error.localizedDescription)"
        }
    }
}

private struct ProbabilityHistogramView: View {
    let spots: [SpotiflowSpot]
    let threshold: Double

    var body: some View {
        Canvas { ctx, size in
            let binCount = 32
            var bins = [Int](repeating: 0, count: binCount)
            for s in spots {
                let idx = min(binCount - 1, max(0, Int(s.probability * Double(binCount))))
                bins[idx] += 1
            }
            let maxCount = max(1, bins.max() ?? 1)
            let padX: CGFloat = 8, padY: CGFloat = 8
            let chartW = max(1, size.width - padX * 2)
            let chartH = max(1, size.height - padY * 2)
            let barW = chartW / CGFloat(binCount)

            for i in 0..<binCount {
                let frac = CGFloat(bins[i]) / CGFloat(maxCount)
                let h = max(frac > 0 ? 2 : 0, frac * chartH)
                let binCenter = (Double(i) + 0.5) / Double(binCount)
                let active = binCenter >= threshold
                let rect = CGRect(x: padX + CGFloat(i) * barW + 1, y: size.height - padY - h, width: max(1, barW - 2), height: h)
                ctx.fill(
                    Path(roundedRect: rect, cornerRadius: 1.5),
                    with: .color(active ? WorkbenchPalette.emerald.opacity(0.82) : Color.white.opacity(0.18))
                )
            }

            // Threshold vertical marker line
            let tx = padX + CGFloat(min(1, max(0, threshold))) * chartW
            var line = Path()
            line.move(to: CGPoint(x: tx, y: 4))
            line.addLine(to: CGPoint(x: tx, y: size.height - 4))
            ctx.stroke(line, with: .color(WorkbenchPalette.gold), style: StrokeStyle(lineWidth: 1.8, dash: [4, 2]))
        }
    }
}
