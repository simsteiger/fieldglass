import AppKit
import SwiftUI
import UniformTypeIdentifiers
import FieldglassCore

// MARK: - Spotiflow Subpixel Spot Canvas Overlay (Grid-Safe, Per-Channel, Border-Clipped) & Spatial-First Investigator

enum SpotCellFilter: String, CaseIterable {
    case all = "All"
    case inCell = "In Cells"
    case outsideCell = "Outside"
}

enum SpotColorMode: String, CaseIterable {
    case channel = "By Channel"
    case layer = "By Layer"
    case probability = "By Prob"
}

enum SpotCompareFilter: String, CaseIterable {
    case all = "All"
    case consensus = "Consensus"
    case onlyA = "A Only"
    case onlyB = "B Only"
}

struct SpotiflowCanvasOverlay: View {
    let model: AppModel
    let dataset: SpotiflowDataset

    var body: some View {
        let s = max(model.backingScale, 0.5)
        let filteredComposite = model.filteredSpotiflowSpots(ignoringImageSync: false)
        let filteredSingleTiles = model.splitGrid ? model.filteredSpotiflowSpots(ignoringImageSync: true) : filteredComposite
        let comparison = model.activeSpotiflowComparison()
        let selectedID = model.selectedSpotID
        let selectedRunID = model.selectedSpotRunID
        let hoveredID = model.hoveredSpotID
        let tiles = model.renderTiles
        let markerStyle = model.spotMarkerStyle
        let activeRunID = model.activeSpotiflowRun?.id
        let compareRunID = model.compareSpotiflowRun?.id
        let compareRunBHiddenComposite: Set<String> = {
            guard let runB = model.compareSpotiflowRun else { return [] }
            return model.effectiveHiddenSpotChannelLabels(for: runB.dataset, ignoringImageSync: false)
        }()
        let visibleLayerEntries: [(run: SpotiflowRun, compSpots: [SpotiflowSpot], singleSpots: [SpotiflowSpot], layerColor: Color)] = {
            guard comparison == nil else { return [] }
            return model.visibleSpotLayers.map { run in
                let argb = model.spotLayerColorARGB(run)
                let col = Color(
                    red: Double((argb >> 16) & 0xFF) / 255.0,
                    green: Double((argb >> 8) & 0xFF) / 255.0,
                    blue: Double(argb & 0xFF) / 255.0
                )
                if run.id == activeRunID {
                    return (run, filteredComposite, filteredSingleTiles, col)
                }
                let comp = model.filteredSpots(in: run.dataset, ignoringImageSync: false, applyColocFilter: false)
                let single = model.splitGrid
                    ? model.filteredSpots(in: run.dataset, ignoringImageSync: true, applyColocFilter: false)
                    : comp
                return (run, comp, single, col)
            }
        }()

        Canvas { ctx, _ in
            let pxScale = CGFloat(model.scale / s)
            let origin = model.viewOrigin
            let channels = model.bundle?.channels ?? []

            let crosshairMode = pxScale >= 3.5
            let ringRadius: CGFloat = min(8.5, max(2.8, pxScale * 2.0))
            let dotRadius: CGFloat = markerStyle == 1
                ? min(4.2, max(1.7, pxScale * 0.85))
                : (pxScale < 0.6 ? 1.5 : 1.9)
            let crossArm: CGFloat = min(7.5, max(3.0, pxScale * 1.6))

            func addMarker(to path: inout Path, x: CGFloat, y: CGFloat, denseDot: Bool) {
                if markerStyle == 1 || (markerStyle == 0 && denseDot) {
                    path.addEllipse(in: CGRect(x: x - dotRadius, y: y - dotRadius, width: dotRadius * 2, height: dotRadius * 2))
                } else if markerStyle == 2 {
                    path.move(to: CGPoint(x: x - crossArm, y: y)); path.addLine(to: CGPoint(x: x + crossArm, y: y))
                    path.move(to: CGPoint(x: x, y: y - crossArm)); path.addLine(to: CGPoint(x: x, y: y + crossArm))
                } else {
                    path.addEllipse(in: CGRect(x: x - ringRadius, y: y - ringRadius, width: ringRadius * 2, height: ringRadius * 2))
                    if crosshairMode {
                        let c: CGFloat = 2.2
                        path.move(to: CGPoint(x: x - c, y: y)); path.addLine(to: CGPoint(x: x + c, y: y))
                        path.move(to: CGPoint(x: x, y: y - c)); path.addLine(to: CGPoint(x: x, y: y + c))
                    }
                }
            }

            // Render strictly per RenderTile with hard layer clipping — ZERO border bleed when panning/zooming in Grid View!
            // Guard against Partner tiles in Cross-Modality Split Grid so Primary spots NEVER draw onto Partner modality tiles!
            // On individual primary channel tiles (channelIndex >= 0), show ONLY that channel's spots (unaffected by sidebar soloing!);
            // on Composite (-1) or Merged Composite, show all active channels respecting Sync / All / Eye / Solo.
            for tile in tiles {
                guard tile.source == .primary || tile.source == .mergedComposite else { continue }
                let tileRectPt = CGRect(
                    x: tile.rect.minX / s,
                    y: tile.rect.minY / s,
                    width: tile.rect.width / s,
                    height: tile.rect.height / s
                )
                guard tileRectPt.width > 2, tileRectPt.height > 2 else { continue }

                let ox = (tile.rect.minX + origin.x) / s
                let oy = (tile.rect.minY + origin.y) / s

                // Exact image-space viewport bounds strictly inside THIS tile
                let padImg = Double(14.0 / max(pxScale, 0.01))
                let minImgX = Double((tileRectPt.minX - ox) / max(pxScale, 0.001)) - padImg
                let maxImgX = Double((tileRectPt.maxX - ox) / max(pxScale, 0.001)) + padImg
                let minImgY = Double((tileRectPt.minY - oy) / max(pxScale, 0.001)) - padImg
                let maxImgY = Double((tileRectPt.maxY - oy) / max(pxScale, 0.001)) + padImg

                let tileChannel: LoadedChannel? = (tile.source == .primary && tile.channelIndex >= 0 && tile.channelIndex < channels.count)
                    ? channels[tile.channelIndex]
                    : nil
                let tileSpots = tileChannel != nil ? filteredSingleTiles : filteredComposite
                let totalTileSpotCount: Int = {
                    if comparison != nil { return tileSpots.count }
                    return visibleLayerEntries.reduce(0) { $0 + (tileChannel != nil ? $1.singleSpots.count : $1.compSpots.count) }
                }()

                @inline(__always)
                func matchesTile(_ spot: SpotiflowSpot) -> Bool {
                    guard spot.xPx >= minImgX && spot.xPx <= maxImgX && spot.yPx >= minImgY && spot.yPx <= maxImgY else {
                        return false
                    }
                    if let tileChannel {
                        return SpotiflowReader.spotMatchesChannel(spot, channel: tileChannel)
                    }
                    return true
                }

                // Fast flat occupancy grid for ultra-dense (>3,500) zoomed-out spot clouds (5× faster than Set<Int>)
                let gridCell: CGFloat = 3.0
                let gridCols = max(1, Int(ceil(tileRectPt.width / gridCell)))
                let gridRows = max(1, Int(ceil(tileRectPt.height / gridCell)))
                let useThinning = pxScale < 1.25 && totalTileSpotCount > 3500
                let denseDotMode = markerStyle == 0 && pxScale < 1.25 && totalTileSpotCount > 600
                let fillMode = markerStyle == 1 || denseDotMode
                var occ = useThinning ? [UInt8](repeating: 0, count: gridCols * gridRows) : []

                @inline(__always)
                func claimCell(vx: CGFloat, vy: CGFloat) -> Bool {
                    guard useThinning else { return true }
                    let cx = Int((vx - tileRectPt.minX) / gridCell)
                    let cy = Int((vy - tileRectPt.minY) / gridCell)
                    guard cx >= 0 && cx < gridCols && cy >= 0 && cy < gridRows else { return false }
                    let idx = cy * gridCols + cx
                    if occ[idx] != 0 { return false }
                    occ[idx] = 1
                    return true
                }

                ctx.drawLayer { layerCtx in
                    layerCtx.clip(to: Path(tileRectPt))

                    var selectedSpot: SpotiflowSpot?
                    var hoveredSpot: SpotiflowSpot?

                    if let cmp = comparison {
                        let showConsensus = model.spotCompareFilter == .all || model.spotCompareFilter == .consensus
                        let showOnlyA = model.spotCompareFilter == .all || model.spotCompareFilter == .onlyA
                        let showOnlyB = model.spotCompareFilter == .all || model.spotCompareFilter == .onlyB

                        var sharedPath = Path()
                        var onlyAPath = Path()
                        var onlyBPath = Path()

                        for spot in tileSpots {
                            guard matchesTile(spot) else { continue }
                            let isShared = cmp.sharedIDsA.contains(spot.id)
                            if isShared && !showConsensus { continue }
                            if !isShared && !showOnlyA { continue }
                            if spot.id == selectedID && (selectedRunID == nil || selectedRunID == activeRunID) {
                                selectedSpot = spot
                                continue
                            }
                            if spot.id == hoveredID { hoveredSpot = spot }
                            let vx = ox + CGFloat(spot.xPx + 0.5) * pxScale
                            let vy = oy + CGFloat(spot.yPx + 0.5) * pxScale
                            guard claimCell(vx: vx, vy: vy) else { continue }
                            if isShared { addMarker(to: &sharedPath, x: vx, y: vy, denseDot: denseDotMode) }
                            else { addMarker(to: &onlyAPath, x: vx, y: vy, denseDot: denseDotMode) }
                        }
                        if showOnlyB {
                            for spot in cmp.onlyInB {
                                guard matchesTile(spot) else { continue }
                                if tileChannel == nil && compareRunBHiddenComposite.contains(spot.channelLabel) { continue }
                                if spot.id == selectedID && (selectedRunID == compareRunID || (selectedRunID == nil && selectedSpot == nil)) {
                                    selectedSpot = spot
                                    continue
                                }
                                if spot.id == hoveredID { hoveredSpot = spot }
                                let vx = ox + CGFloat(spot.xPx + 0.5) * pxScale
                                let vy = oy + CGFloat(spot.yPx + 0.5) * pxScale
                                guard claimCell(vx: vx, vy: vy) else { continue }
                                addMarker(to: &onlyBPath, x: vx, y: vy, denseDot: denseDotMode)
                            }
                        }

                        let emerald = WorkbenchPalette.emerald
                        let cyan = Color(red: 0.14, green: 0.88, blue: 0.98)
                        let amber = WorkbenchPalette.amber
                        if fillMode {
                            layerCtx.fill(sharedPath, with: .color(emerald.opacity(0.76)))
                            layerCtx.fill(onlyAPath, with: .color(cyan.opacity(0.82)))
                            layerCtx.fill(onlyBPath, with: .color(amber.opacity(0.82)))
                        } else {
                            layerCtx.stroke(sharedPath, with: .color(emerald.opacity(0.88)), lineWidth: 1.25)
                            layerCtx.stroke(onlyAPath, with: .color(cyan.opacity(0.90)), lineWidth: 1.25)
                            layerCtx.stroke(onlyBPath, with: .color(amber.opacity(0.90)), style: StrokeStyle(lineWidth: 1.25, dash: [3, 2]))
                        }
                    } else {
                        var buckets: [String: (color: Color, path: Path)] = [:]
                        let colorMode = model.spotColorMode

                        for entry in visibleLayerEntries {
                            let layerSpots = tileChannel != nil ? entry.singleSpots : entry.compSpots
                            let runID = entry.run.id
                            let isActiveLayer = (runID == activeRunID)
                            for spot in layerSpots {
                                guard matchesTile(spot) else { continue }
                                if spot.id == selectedID && (selectedRunID == nil ? (isActiveLayer || selectedSpot == nil) : selectedRunID == runID) {
                                    selectedSpot = spot
                                    continue
                                }
                                if spot.id == hoveredID && (isActiveLayer || hoveredSpot == nil) {
                                    hoveredSpot = spot
                                }
                                let vx = ox + CGFloat(spot.xPx + 0.5) * pxScale
                                let vy = oy + CGFloat(spot.yPx + 0.5) * pxScale
                                guard claimCell(vx: vx, vy: vy) else { continue }
                                let bucketKey: String
                                let color: Color
                                switch colorMode {
                                case .probability:
                                    if spot.probability >= 0.85 { bucketKey = "p-hi"; color = WorkbenchPalette.emerald }
                                    else if spot.probability >= 0.60 { bucketKey = "p-mid"; color = WorkbenchPalette.amber }
                                    else { bucketKey = "p-lo"; color = WorkbenchPalette.red }
                                case .layer:
                                    bucketKey = "layer-\(entry.run.id)"
                                    color = entry.layerColor
                                case .channel:
                                    bucketKey = spot.channelLabel
                                    color = model.spotChannelColor(wavelengthNm: spot.wavelengthNm, label: spot.channelLabel)
                                }
                                if buckets[bucketKey] == nil {
                                    buckets[bucketKey] = (color, Path())
                                }
                                addMarker(to: &buckets[bucketKey]!.path, x: vx, y: vy, denseDot: denseDotMode)
                            }
                        }

                        for (_, entry) in buckets {
                            if fillMode {
                                layerCtx.fill(entry.path, with: .color(entry.color.opacity(markerStyle == 1 ? 0.82 : 0.68)))
                            } else {
                                layerCtx.stroke(entry.path, with: .color(entry.color.opacity(0.86)), lineWidth: 1.2)
                            }
                        }
                    }

                    // Hover target halo (instant click feedback before you even press the mouse button!)
                    if let hov = hoveredSpot, hov.id != selectedSpot?.id {
                        let vx = ox + CGFloat(hov.xPx + 0.5) * pxScale
                        let vy = oy + CGFloat(hov.yPx + 0.5) * pxScale
                        let r = max(ringRadius * 1.45, 7.0)
                        layerCtx.stroke(Path(ellipseIn: CGRect(x: vx - r, y: vy - r, width: r * 2, height: r * 2)),
                                        with: .color(Color.white.opacity(0.92)), lineWidth: 1.6)
                    }

                    // Selected spot glowing gold ring
                    if let sel = selectedSpot {
                        let vx = ox + CGFloat(sel.xPx + 0.5) * pxScale
                        let vy = oy + CGFloat(sel.yPx + 0.5) * pxScale
                        let r = max(ringRadius * 1.65, 7.5)
                        layerCtx.stroke(Path(ellipseIn: CGRect(x: vx - r, y: vy - r, width: r * 2, height: r * 2)),
                                        with: .color(WorkbenchPalette.gold), lineWidth: 2.2)
                        layerCtx.fill(Path(ellipseIn: CGRect(x: vx - 1.5, y: vy - 1.5, width: 3, height: 3)),
                                      with: .color(.white))
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
    }
}

/// Top-center interactive Spotiflow bar on the main canvas — clearly separated from ROI & grid controls,
/// with live global & per-channel probability (`p`) sliders directly over the fluorescence image.
struct SpotiflowTopRibbon: View {
    let model: AppModel
    let dataset: SpotiflowDataset
    var maxWidth: CGFloat? = nil
    @ViewState private var showPerChannelPopover = false
    @ViewState private var showLayersPopover = false

    var body: some View {
        let maxRibbonWidth = max(280, maxWidth ?? (model.viewportPixelSize.width / max(model.backingScale, 0.5) - 24))
        ViewThatFits(in: .horizontal) {
            ribbonContent
                .padding(.horizontal, 11).padding(.vertical, 5.5)
                .background(Capsule().fill(Color.black.opacity(0.84)))
                .overlay(Capsule().strokeBorder(WorkbenchPalette.emerald.opacity(0.40)))
                .shadow(color: .black.opacity(0.55), radius: 10, y: 4)

            ScrollView(.horizontal, showsIndicators: false) {
                ribbonContent
                    .padding(.horizontal, 11).padding(.vertical, 5.5)
            }
            .frame(maxWidth: maxRibbonWidth)
            .background(Capsule().fill(Color.black.opacity(0.84)))
            .overlay(Capsule().strokeBorder(WorkbenchPalette.emerald.opacity(0.40)))
            .clipShape(Capsule())
            .shadow(color: .black.opacity(0.55), radius: 10, y: 4)
        }
    }

    private var ribbonContent: some View {
        let filteredCount = model.filteredSpotiflowSpots().count
        let comparison = model.activeSpotiflowComparison()
        let runs = model.allSpotiflowRuns
        let hasOverrides = model.hasCustomPerChannelSpotThresholds

        return HStack(spacing: 7) {
            Image(systemName: "sparkles")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(WorkbenchPalette.emerald)
            if let cmp = comparison {
                Text(verbatim: String(
                    format: "A↔B · F1 %.2f · ✓%d  A+%d  B+%d",
                    cmp.f1Score, cmp.sharedCount, cmp.onlyInA.count, cmp.onlyInB.count
                ))
                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(Darkroom.text)
                .lineLimit(1)
            } else {
                Text(verbatim: "\(Fmt.grouped(filteredCount)) / \(Fmt.grouped(dataset.totalCount))")
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Darkroom.text)
                    .lineLimit(1)
            }

            Rectangle().fill(Color.white.opacity(0.14)).frame(width: 1, height: 14)

            // Live global `p` slider directly on the main image canvas
            HStack(spacing: 5) {
                Text(verbatim: hasOverrides ? "p*" : String(format: "p %.2f", model.spotProbThreshold))
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(hasOverrides ? Darkroom.amber : WorkbenchPalette.emerald)
                    .frame(width: hasOverrides ? 20 : 40, alignment: .leading)
                Slider(
                    value: Binding(
                        get: { model.spotProbThreshold },
                        set: { model.setSpotProbThreshold($0) }
                    ),
                    in: 0.0...0.99
                )
                .controlSize(.mini)
                .frame(width: 78)
                .help("Live Spotiflow probability threshold across all channels (drag to filter spots on the image)")
            }

            if dataset.channels.count > 1 {
                Button {
                    showPerChannelPopover.toggle()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "slider.horizontal.3").font(.system(size: 9))
                        Text("Ch p").font(.system(size: 9.5, weight: .semibold))
                    }
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: showPerChannelPopover || hasOverrides))
                .help("Set independent Spotiflow probability thresholds per fluorescence channel")
                .popover(isPresented: $showPerChannelPopover, arrowEdge: .bottom) {
                    perChannelThresholdPopover
                }
            }

            if runs.count > 1, let activeRun = model.activeSpotiflowRun {
                let argb = model.spotLayerColorARGB(activeRun)
                let activeColor = Color(
                    red: Double((argb >> 16) & 0xFF) / 255.0,
                    green: Double((argb >> 8) & 0xFF) / 255.0,
                    blue: Double(argb & 0xFF) / 255.0
                )
                Button {
                    showLayersPopover.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Circle().fill(activeColor).frame(width: 6.5, height: 6.5)
                        Text(verbatim: model.spotLayerDisplayName(activeRun))
                            .font(.system(size: 9.5, weight: .semibold))
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Text(verbatim: "\(runs.count)")
                            .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                            .padding(.horizontal, 4).padding(.vertical, 0.5)
                            .background(Capsule().fill(showLayersPopover ? Color.black.opacity(0.16) : WorkbenchPalette.emerald.opacity(0.20)))
                            .foregroundStyle(showLayersPopover ? Color.black.opacity(0.85) : WorkbenchPalette.emerald)
                            .fixedSize()
                        Image(systemName: "chevron.down")
                            .font(.system(size: 7.5, weight: .bold))
                            .foregroundStyle(showLayersPopover ? Color.black.opacity(0.75) : Darkroom.tertiary)
                    }
                    .frame(maxWidth: 160, alignment: .leading)
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: showLayersPopover))
                .help("Switch active spot layer, toggle visibility, or open Spots (⇧⌘O)")
                .popover(isPresented: $showLayersPopover, arrowEdge: .bottom) {
                    spotLayersPickerPopover(runs: runs)
                }
            }

            if model.spotColocOnlyOverlay, let pair = model.spotColocPairLabels {
                Button {
                    model.clearSpotColocHighlight()
                    model.invalidateSpotCaches()
                } label: {
                    Text(verbatim: "Overlap \(pair.0)↔\(pair.1) ✕")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(Color.black.opacity(0.85))
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: true))
                .help("Showing only cross-channel overlapping spots — click to show all spots again")
            }
            if let sid = model.selectedSpotID {
                Button {
                    let targetDS = model.allSpotiflowRuns.first(where: { $0.id == model.selectedSpotRunID })?.dataset ?? dataset
                    if let sp = targetDS.spots.first(where: { $0.id == sid }) {
                        model.openSpotiflowInvestigator(scope: .spotNeighborhood(spotID: sp.id, centerX: sp.xPx, centerY: sp.yPx, radiusPx: 64))
                    } else {
                        model.openSpotiflowInvestigator()
                    }
                } label: {
                    Text(verbatim: "Spot #\(sid)")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(WorkbenchPalette.gold)
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .help("Inspect clicked Spot #\(sid) PSF and local neighborhood")
            }
            Button { model.openSpotManager() } label: {
                Label("Spots", systemImage: "sparkles")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true, active: model.showSpotManager))
            .help("Open unified Spots workspace — Layers, Detection, PSF & Overlap (⇧⌘O)")
            Button { model.toggleSpots() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 8.5, weight: .bold))
            }
            .buttonStyle(.plain)
            .foregroundStyle(Darkroom.secondary)
            .help("Hide spot overlay (O)")
        }
    }

    private func spotLayersPickerPopover(runs: [SpotiflowRun]) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(verbatim: "SPOT LAYERS (\(runs.count))")
                    .font(.system(size: 9.5, weight: .bold, design: .rounded))
                    .tracking(0.6)
                    .foregroundStyle(Darkroom.secondary)
                Spacer()
                Button("Manage…") {
                    showLayersPopover = false
                    model.openSpotManager(tab: .layers)
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
            }
            Rectangle().fill(Darkroom.hairline).frame(height: 1)
            ScrollView {
                LazyVStack(spacing: 4) {
                    ForEach(runs) { r in
                        let isActive = r.id == model.activeSpotiflowRun?.id
                        let isCompareB = model.compareSpotiflowRunID == r.id
                        let isVisible = model.isSpotLayerVisible(r.id)
                        let argb = model.spotLayerColorARGB(r)
                        let col = Color(
                            red: Double((argb >> 16) & 0xFF) / 255.0,
                            green: Double((argb >> 8) & 0xFF) / 255.0,
                            blue: Double(argb & 0xFF) / 255.0
                        )
                        let name = model.spotLayerDisplayName(r)
                        HStack(spacing: 6) {
                            Circle().fill(col).frame(width: 7.5, height: 7.5).opacity(isVisible ? 1 : 0.3)
                            Text(verbatim: name)
                                .font(.system(size: 10.5, weight: isActive ? .bold : .medium))
                                .foregroundStyle(isVisible ? Darkroom.text : Darkroom.tertiary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                            Text(verbatim: Fmt.grouped(r.dataset.totalCount))
                                .font(.system(size: 9.5, design: .monospaced))
                                .foregroundStyle(WorkbenchPalette.emerald)
                                .fixedSize()
                            if runs.count >= 2 && !isActive {
                                Button {
                                    model.toggleSpotiflowCompare(with: r.id)
                                } label: {
                                    Text("B")
                                        .font(.system(size: 8.5, weight: .heavy, design: .monospaced))
                                        .frame(width: 16, height: 16)
                                        .foregroundStyle(isCompareB ? Color.black.opacity(0.88) : Darkroom.secondary)
                                        .background(RoundedRectangle(cornerRadius: 3.5).fill(isCompareB ? WorkbenchPalette.amber : Color.white.opacity(0.08)))
                                }
                                .buttonStyle(.plain)
                                .help(isCompareB ? "Stop comparing with \(name)" : "Compare active A vs \(name) (B)")
                            }
                            Button {
                                model.toggleSpotLayerVisibility(r.id)
                            } label: {
                                Image(systemName: isVisible ? "eye" : "eye.slash")
                                    .font(.system(size: 10))
                                    .foregroundStyle(isVisible ? Darkroom.secondary : Darkroom.tertiary)
                            }
                            .buttonStyle(.plain)
                            Button {
                                model.removeSpotLayer(r.id)
                            } label: {
                                Image(systemName: "trash")
                                    .font(.system(size: 9.5))
                                    .foregroundStyle(Darkroom.tertiary)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 7).padding(.vertical, 5)
                        .background(RoundedRectangle(cornerRadius: 6).fill(isActive ? Color.white.opacity(0.11) : Darkroom.sidebar.opacity(0.5)))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(isActive ? col.opacity(0.75) : Darkroom.hairline))
                        .contentShape(RoundedRectangle(cornerRadius: 6))
                        .onTapGesture {
                            model.selectSpotiflowRun(r.id)
                        }
                    }
                }
            }
            .frame(maxHeight: 220)
        }
        .padding(10)
        .frame(width: 310)
        .background(Darkroom.card)
    }

    private var perChannelThresholdPopover: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Per-Channel Spot Threshold (p)")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Darkroom.text)
                Spacer()
                if model.hasCustomPerChannelSpotThresholds {
                    Button("Sync All") { model.resetSpotChannelThresholds() }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
                }
            }
            Rectangle().fill(Darkroom.hairline).frame(height: 1)
            ForEach(dataset.channels) { ch in
                let chP = model.effectiveSpotThreshold(for: ch.label)
                let tint = model.spotChannelColor(wavelengthNm: ch.wavelengthNm, label: ch.label)
                HStack(spacing: 8) {
                    Circle().fill(tint).frame(width: 8, height: 8)
                    Text(verbatim: ch.label)
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Darkroom.text)
                        .frame(width: 58, alignment: .leading)
                    Slider(
                        value: Binding(
                            get: { model.effectiveSpotThreshold(for: ch.label) },
                            set: { model.setSpotChannelThreshold($0, for: ch.label) }
                        ),
                        in: 0.0...0.99
                    )
                    .controlSize(.small)
                    Text(verbatim: String(format: "%.2f", chP))
                        .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(model.spotChannelThresholds[ch.label] != nil ? tint : WorkbenchPalette.emerald)
                        .frame(width: 34, alignment: .trailing)
                }
            }
        }
        .padding(12)
        .frame(width: 310)
        .background(Darkroom.card)
    }
}

// MARK: - Spatial-First High-Speed Spotiflow Investigator (< 15 ms on 110k+ Spots · Per-Channel & Overlap)

private let psfCyan = Color(hex: 0x38BDF8)

enum SpotInvestigatorTab: Equatable, Hashable {
    case all
    case channel(String)
    case psfSize
    case colocalization
}

struct SpotiflowInvestigatorView: View {
    let model: AppModel
    var embedded: Bool = false

    @ViewState private var summary: SpotiflowAnalyticsSummary?
    @ViewState private var listTab: SpotInvestigatorTab = .all
    @ViewState private var selectedSpotID: Int?
    @ViewState private var selectedPairID: Int?
    @ViewState private var colocChannelA: String = ""
    @ViewState private var colocChannelB: String = ""
    @ViewState private var colocRadiusPx: Double = 2.5
    @ViewState private var colocalization: SpotiflowColocalizationSummary?
    @ViewState private var loupeImage: NSImage?
    @ViewState private var selectedSpotPSF: SpotPSFFit?
    @ViewState private var showPSFRingOnLoupe = true
    @ViewState private var psfEnsemble: SpotPSFEnsembleSummary?
    @ViewState private var isComputingPSFEnsemble = false
    @ViewState private var psfEnsembleToken = 0
    @ViewState private var psfProfileMode = 0 // 0 = X / Y, 1 = Radial I(r)
    @ViewState private var selectedPSFChannelLabel: String?
    @ViewState private var ensembleMeanPSFImage: NSImage?
    @ViewState private var scopeCropImage: NSImage?
    @ViewState private var scopeCropRect: ExportCropRect?
    @ViewState private var scopeCropToken = 0
    @ViewState private var showScopeRings = true
    @ViewState private var heatmapAlpha: Double = 0.0
    @ViewState private var loadedHeatmaps: [String: TIFFPlane] = [:]
    @ViewState private var loadingHeatmapKeys: Set<String> = []
    @ViewState private var isLoadingHeatmap = false
    @ViewState private var heatmapToken = 0
    @ViewState private var sortMode: SpotiflowReader.SpotSortMode = .probabilityDesc
    @ViewState private var scopedComparison: SpotiflowComparison?
    @ViewState private var showColocChAPopover = false
    @ViewState private var showColocChBPopover = false
    @ViewState private var displayRefreshToken = 0

    private var dataset: SpotiflowDataset? { model.effectiveSpotiflow }
    private var activeScope: SpotInvestigationScope { model.spotInvestigationScope }

    private var currentTableRunID: String? {
        if scopedComparison != nil && model.spotCompareFilter == .onlyB {
            return model.compareSpotiflowRun?.id
        }
        return model.activeSpotiflowRun?.id
    }

    private var selectedPair: SpotiflowColocalizedPair? {
        guard case .colocalization = listTab, let coloc = colocalization else { return nil }
        if let id = selectedPairID, let p = coloc.topPairs.first(where: { $0.id == id }) { return p }
        return coloc.topPairs.first
    }

    private var selectedSpot: SpotiflowSpot? {
        if let id = selectedSpotID {
            if let s = summary?.topSpots.first(where: { $0.id == id }) { return s }
            if let runID = model.selectedSpotRunID,
               let run = model.allSpotiflowRuns.first(where: { $0.id == runID }),
               let s = run.dataset.spots.first(where: { $0.id == id }) {
                return s
            }
            if let s = dataset?.spots.first(where: { $0.id == id }) { return s }
        }
        return summary?.topSpots.first
    }

    var body: some View {
        VStack(spacing: 0) {
            if !embedded {
                headerBar
                Rectangle().fill(Darkroom.hairline).frame(height: 1)
            }

            if let ds = dataset {
                scopeBar(ds)
                Rectangle().fill(Darkroom.hairline).frame(height: 1)

                HStack(spacing: 0) {
                    analyticsColumn(ds)
                        .frame(width: 268)
                        .clipped()
                        .background(Darkroom.sidebar)
                    Rectangle().fill(Darkroom.hairline).frame(width: 1)
                    loupeAndTableColumn(ds)
                        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
                        .clipped()
                        .background(Darkroom.canvas)
                }
            } else {
                emptyState
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Darkroom.canvas)
        .preferredColorScheme(.dark)
        .onAppear {
            selectedSpotID = model.selectedSpotID
            recomputeAnalytics()
        }
        .onChange(of: model.activeSpotiflowRun?.id) { _, _ in
            heatmapToken += 1
            loadedHeatmaps = [:]
            loadingHeatmapKeys = []
            isLoadingHeatmap = false
            heatmapAlpha = 0
            selectedSpotID = nil
            selectedPairID = nil
            if let ds = dataset {
                normalizeListTab(for: ds)
            } else {
                listTab = .all
            }
            recomputeAnalytics()
        }
        .onChange(of: model.selectedSpotID) { _, newID in
            selectedSpotID = newID
            guard newID != nil else {
                if case .colocalization = listTab {
                    updateColocLoupe(for: selectedPair)
                } else {
                    updateLoupe(for: selectedSpot)
                }
                return
            }
            if case .colocalization = listTab {
                listTab = .all
                recomputeAnalytics()
                return
            }
            if let sp = selectedSpot {
                if heatmapAlpha > 0.01, let ds = dataset {
                    ensureHeatmapLoaded(for: sp, in: ds)
                }
                updateLoupe(for: sp)
            } else {
                updateLoupe(for: nil)
            }
        }
        .onChange(of: model.selectedSpotRunID) { _, _ in
            guard model.selectedSpotID != nil else { return }
            if case .colocalization = listTab { return }
            if let sp = selectedSpot {
                if heatmapAlpha > 0.01, let ds = dataset {
                    ensureHeatmapLoaded(for: sp, in: ds)
                }
                updateLoupe(for: sp)
            }
        }
        .onChange(of: model.allSpotiflowRuns.count) { _, _ in
            recomputeAnalytics()
        }
        .onChange(of: dataset?.totalCount) { _, _ in
            recomputeAnalytics()
        }
        .onChange(of: model.spotInvestigationScope) { _, _ in
            recomputeAnalytics()
        }
        .onChange(of: model.spotProbThreshold) { _, _ in
            recomputeAnalytics()
        }
        .onChange(of: model.spotChannelThresholds) { _, _ in
            recomputeAnalytics()
        }
        .onChange(of: model.hiddenSpotChannels) { _, _ in
            recomputeAnalytics()
        }
        .onChange(of: model.spotSyncWithImageChannels) { _, _ in
            recomputeAnalytics()
        }
        .onChange(of: model.spotCellFilter) { _, _ in
            recomputeAnalytics()
        }
        .onChange(of: model.compareSpotiflowRunID) { _, _ in
            recomputeAnalytics()
        }
        .onChange(of: model.spotCompareFilter) { _, _ in
            recomputeAnalytics()
        }
        .onChange(of: model.displayRevision) { _, _ in
            displayRefreshToken += 1
            let tok = displayRefreshToken
            Task {
                try? await Task.sleep(for: .milliseconds(80))
                await MainActor.run {
                    guard displayRefreshToken == tok else { return }
                    if model.spotSyncWithImageChannels {
                        recomputeAnalytics()
                    } else {
                        refreshScopeCropPreview()
                        if case .colocalization = listTab {
                            updateColocLoupe(for: selectedPair)
                        } else {
                            updateLoupe(for: selectedSpot)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Header

    private var headerBar: some View {
        let sum = summary
        return HStack(spacing: 8) {
            Image(systemName: "sparkles")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(WorkbenchPalette.emerald)
            VStack(alignment: .leading, spacing: 1) {
                Text("Spot Inspector")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(Darkroom.text)
                    .lineLimit(1)
                if let ds = dataset {
                    let passing = sum?.passingCount ?? 0
                    let inScope = sum?.totalInScope ?? ds.totalCount
                    let pInfo = model.hasCustomPerChannelSpotThresholds ? "per-ch p" : String(format: "p ≥ %.2f", model.spotProbThreshold)
                    Text(verbatim: String(
                        format: "%@: %@ passing / %@ in scope (%@ total · %d ch) · %@%@",
                        activeScope.shortLabel, Fmt.grouped(passing), Fmt.grouped(inScope),
                        Fmt.grouped(ds.totalCount), ds.channels.count, pInfo,
                        ds.modelName.map { " · \($0)" } ?? ""
                    ))
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(Darkroom.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                }
            }
            Spacer(minLength: 6)

            Button("Done") { model.closeSubwindow(.spotManager) }
                .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                .keyboardShortcut(.cancelAction)
                .help("Close Spot Inspector (Esc)")
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(Darkroom.sidebar)
    }

    // MARK: - Spatial Scope Selector Bar (Cell / ROI Box / Spot / Current View / Full Image)

    private func scopeBar(_ ds: SpotiflowDataset) -> some View {
        let selectedSpotDS = model.allSpotiflowRuns.first(where: { $0.id == model.selectedSpotRunID })?.dataset ?? ds
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                scopePillsStrip(ds: ds, selectedSpotDS: selectedSpotDS)
                scopeActionButtons(ds: ds)
            }
            VStack(alignment: .leading, spacing: 6) {
                scopePillsStrip(ds: ds, selectedSpotDS: selectedSpotDS)
                HStack(spacing: 6) {
                    Spacer(minLength: 0)
                    scopeActionButtons(ds: ds)
                }
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 7)
        .background(Darkroom.card.opacity(0.65))
    }

    private func scopePillsStrip(ds: SpotiflowDataset, selectedSpotDS: SpotiflowDataset) -> some View {
        HStack(spacing: 6) {
            Text("SCOPE")
                .font(.system(size: 9.5, weight: .bold, design: .rounded))
                .tracking(0.8)
                .foregroundStyle(Darkroom.tertiary)
                .fixedSize()

            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                    if let cid = model.selectedCellID {
                        let isCellScope: Bool = { if case .cell(let c) = activeScope { return c == cid }; return false }()
                        Button {
                            model.spotInvestigationScope = .cell(cid)
                        } label: {
                            Label { Text(verbatim: "Cell #\(cid)") } icon: { Image(systemName: "circle.dotted") }
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: isCellScope))
                    }

                    if let r = model.spotROIRect, r.width >= AppModel.minROISizePx, r.height >= AppModel.minROISizePx {
                        let isROIScope: Bool = { if case .region = activeScope { return true }; return false }()
                        Button {
                            model.spotInvestigationScope = .region(minX: r.minX, minY: r.minY, maxX: r.maxX, maxY: r.maxY)
                        } label: {
                            Label { Text(verbatim: "ROI \(Int(r.width))×\(Int(r.height))") } icon: { Image(systemName: "rectangle.dashed") }
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: isROIScope))
                    }

                    if let sid = model.selectedSpotID, let sp = selectedSpotDS.spots.first(where: { $0.id == sid }) {
                        let isSpotScope: Bool = { if case .spotNeighborhood(let id, _, _, _) = activeScope { return id == sid }; return false }()
                        Button {
                            model.spotInvestigationScope = .spotNeighborhood(spotID: sp.id, centerX: sp.xPx, centerY: sp.yPx, radiusPx: 64)
                        } label: {
                            Label { Text(verbatim: "Spot #\(sid)") } icon: { Image(systemName: "scope") }
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: isSpotScope))
                    }

                    if let vp = model.currentViewportImageRect() {
                        let isVP: Bool = { if case .viewport = activeScope { return true }; return false }()
                        Button {
                            model.spotInvestigationScope = .viewport(minX: vp.minX, minY: vp.minY, maxX: vp.maxX, maxY: vp.maxY)
                        } label: {
                            Label("Current View", systemImage: "viewfinder")
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: isVP))
                    }

                    Button {
                        model.spotInvestigationScope = .fullImage
                    } label: {
                        Label { Text(verbatim: "Full Image (\(Fmt.grouped(ds.totalCount)))") } icon: { Image(systemName: "square.grid.3x3") }
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: activeScope == .fullImage))
                }
            }
            .scrollIndicators(.never)
            .frame(minWidth: 160, maxWidth: .infinity)
        }
    }

    private func scopeActionButtons(ds: SpotiflowDataset) -> some View {
        HStack(spacing: 6) {
            if let cluster = ds.denseCluster {
                Button {
                    model.spotInvestigationScope = .region(
                        minX: max(0, cluster.xPx - 64), minY: max(0, cluster.yPx - 64),
                        maxX: cluster.xPx + 64, maxY: cluster.yPx + 64
                    )
                } label: {
                    Label { Text(verbatim: "Hotspot (\(cluster.count))") } icon: { Image(systemName: "flame") }
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .fixedSize()
                .help("Scope immediately to the densest 128×128 px spot hotspot")
            }

            Button {
                copyFilteredSpotsTSV()
            } label: {
                Label("Copy Scoped TSV", systemImage: "doc.on.doc")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .fixedSize()
            .help("Copy currently filtered spots in scope to clipboard as TSV")

            Button {
                exportCSV()
            } label: {
                Label("Export CSV…", systemImage: "tablecells")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .fixedSize()
            .help(listTab == .colocalization
                  ? "Export all overlapping spot pairs in scope as CSV"
                  : "Export currently filtered spots in scope as Spotiflow CSV")

            if model.canOpenZOrtho {
                Button {
                    model.openZOrthoForScope(activeScope)
                } label: {
                    Label("3D Z-View", systemImage: "cube")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .fixedSize()
                .help("Inspect this scope in 3D orthogonal XY/XZ/YZ from the original .ims or Z-stack")
            }

            Button {
                model.bringMainWindowToFront()
                model.showSpotiflowOverlay = true
                model.toggleSpotROIMode(autoOpenInvestigator: true)
            } label: {
                Label("Pick Region…", systemImage: "rectangle.dashed.badge.record")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
            .fixedSize()
            .help("Focus the main image and drag a box (or click a cell/spot) to update this investigator")
        }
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
            HStack(spacing: 10) {
                Button {
                    model.openRunner(.spots)
                } label: {
                    Label("Run Spotiflow (Single / Multi-Model)…", systemImage: "play.fill")
                }
                .buttonStyle(DarkroomButtonStyle(prominent: true))
                Button { model.presentLoadSpotiflowCSVPanel() } label: {
                    Label("Load Spotiflow CSV…", systemImage: "doc.badge.plus")
                }
                .buttonStyle(DarkroomButtonStyle())
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Left Column: Multi-Run, Precomputed Histogram, Channel Eye/Solo, Ranked Cells

    private func analyticsColumn(_ ds: SpotiflowDataset) -> some View {
        let runs = model.allSpotiflowRuns
        let cmp = scopedComparison
        let sum = summary
        let hiddenLabels = model.effectiveHiddenSpotChannelLabels(for: ds)

        return ScrollView {
            VStack(alignment: .leading, spacing: 9) {
            if !runs.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 4) {
                        Text(verbatim: "SPOT LAYERS (\(runs.count))")
                            .font(.system(size: 9.5, weight: .bold, design: .rounded))
                            .tracking(0.6)
                            .foregroundStyle(Darkroom.secondary)
                            .lineLimit(1)
                        Spacer(minLength: 2)
                        if cmp != nil {
                            Button("Exit B") {
                                model.toggleSpotiflowCompare(with: nil)
                                recomputeAnalytics()
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true))
                        }
                        Button("Layers") {
                            model.activeSpotsTab = .layers
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
                        .help("Switch to Layers & Table view")
                    }

                    ScrollView {
                        LazyVStack(spacing: 4) {
                            ForEach(runs) { r in
                                let isActive = r.id == model.activeSpotiflowRun?.id
                                let isCompareB = model.compareSpotiflowRunID == r.id
                                let isVisible = model.isSpotLayerVisible(r.id)
                                let argb = model.spotLayerColorARGB(r)
                                let layerColor = Color(
                                    red: Double((argb >> 16) & 0xFF) / 255.0,
                                    green: Double((argb >> 8) & 0xFF) / 255.0,
                                    blue: Double(argb & 0xFF) / 255.0
                                )
                                let displayName = model.spotLayerDisplayName(r)
                                let countLabel = r.dataset.totalCount >= 10_000
                                    ? String(format: "%.1fk", Double(r.dataset.totalCount) / 1000.0)
                                    : Fmt.grouped(r.dataset.totalCount)

                                HStack(spacing: 5) {
                                    Circle()
                                        .fill(layerColor)
                                        .frame(width: 7, height: 7)
                                        .opacity(isVisible ? 1.0 : 0.3)

                                    Text(verbatim: displayName)
                                        .font(.system(size: 10, weight: isActive ? .bold : .medium))
                                        .foregroundStyle(isVisible ? Darkroom.text : Darkroom.tertiary)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

                                    Text(verbatim: countLabel)
                                        .font(.system(size: 9, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(WorkbenchPalette.emerald)
                                        .fixedSize()

                                    if runs.count >= 2 && !isActive {
                                        Button {
                                            model.toggleSpotiflowCompare(with: r.id)
                                            recomputeAnalytics()
                                        } label: {
                                            Text("B")
                                                .font(.system(size: 8.5, weight: .heavy, design: .monospaced))
                                                .frame(width: 15, height: 15)
                                                .foregroundStyle(isCompareB ? Color.black.opacity(0.88) : Darkroom.secondary)
                                                .background(RoundedRectangle(cornerRadius: 3.5).fill(isCompareB ? WorkbenchPalette.amber : Color.white.opacity(0.08)))
                                        }
                                        .buttonStyle(.plain)
                                        .help(isCompareB ? "Stop comparing against \(displayName)" : "Compare active layer A vs \(displayName) (B)")
                                    }

                                    Button {
                                        model.toggleSpotLayerVisibility(r.id)
                                    } label: {
                                        Image(systemName: isVisible ? "eye" : "eye.slash")
                                            .font(.system(size: 9.5))
                                            .foregroundStyle(isVisible ? Darkroom.secondary : Darkroom.tertiary)
                                    }
                                    .buttonStyle(.plain)
                                    .help(isVisible ? "Hide \(displayName)" : "Show \(displayName)")

                                    Button {
                                        model.removeSpotLayer(r.id)
                                    } label: {
                                        Image(systemName: "trash")
                                            .font(.system(size: 9))
                                            .foregroundStyle(Darkroom.tertiary)
                                    }
                                    .buttonStyle(.plain)
                                    .help("Remove \(displayName) from session")
                                }
                                .padding(.horizontal, 6).padding(.vertical, 4)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(RoundedRectangle(cornerRadius: 6).fill(isActive ? Color.white.opacity(0.11) : Darkroom.card))
                                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(isActive ? layerColor.opacity(0.75) : (isCompareB ? WorkbenchPalette.amber.opacity(0.55) : Darkroom.hairline)))
                                .contentShape(RoundedRectangle(cornerRadius: 6))
                                .onTapGesture {
                                    model.selectSpotiflowRun(r.id)
                                }
                            }
                        }
                    }
                    .frame(maxHeight: 150)

                    if let cmp {
                        VStack(alignment: .leading, spacing: 5) {
                            HStack(spacing: 6) {
                                Text(verbatim: String(format: "F1 %.3f", cmp.f1Score))
                                    .foregroundStyle(WorkbenchPalette.emerald)
                                Text(verbatim: String(format: "J %.2f", cmp.jaccard))
                                    .foregroundStyle(Darkroom.text)
                                Text(verbatim: String(format: "Δ%.2fpx", cmp.meanDistancePx))
                                    .foregroundStyle(Darkroom.secondary)
                                Spacer(minLength: 0)
                            }
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)

                            LazyVGrid(columns: [GridItem(.flexible(), spacing: 4), GridItem(.flexible(), spacing: 4)], spacing: 4) {
                                ForEach(SpotCompareFilter.allCases, id: \.self) { f in
                                    let countStr: String = switch f {
                                    case .all: "\(cmp.totalA)"
                                    case .consensus: "✓\(cmp.sharedCount)"
                                    case .onlyA: "A+\(cmp.onlyInA.count)"
                                    case .onlyB: "B+\(cmp.onlyInB.count)"
                                    }
                                    let dotColor: Color? = switch f {
                                    case .all: nil
                                    case .consensus: WorkbenchPalette.emerald
                                    case .onlyA: Color(red: 0.14, green: 0.88, blue: 0.98)
                                    case .onlyB: WorkbenchPalette.amber
                                    }
                                    Button {
                                        model.spotCompareFilter = f
                                        recomputeAnalytics()
                                    } label: {
                                        HStack(spacing: 3) {
                                            if let dotColor { Circle().fill(dotColor).frame(width: 5.5, height: 5.5) }
                                            Text(verbatim: "\(f.rawValue) \(countStr)")
                                                .font(.system(size: 9, weight: .semibold, design: .monospaced))
                                                .lineLimit(1)
                                                .minimumScaleFactor(0.8)
                                        }
                                        .frame(maxWidth: .infinity)
                                    }
                                    .buttonStyle(DarkroomButtonStyle(compact: true, active: model.spotCompareFilter == f))
                                }
                            }
                        }
                        .padding(6)
                        .background(RoundedRectangle(cornerRadius: 7).fill(Darkroom.card))
                        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(WorkbenchPalette.emerald.opacity(0.35)))
                    }
                }
            }

            // Probability distribution histogram (precomputed 32 bins — O(1) draw!)
            let perChannelSliderTarget: String? = {
                guard ds.channels.count > 1, case .channel(let lbl) = listTab else { return nil }
                return lbl
            }()
            HStack(spacing: 4) {
                Text(verbatim: "PROBABILITY (\(activeScope.shortLabel.uppercased()))")
                    .font(.system(size: 9.5, weight: .bold, design: .rounded))
                    .tracking(0.6)
                    .foregroundStyle(Darkroom.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                let focusThreshold: Double = perChannelSliderTarget.map { model.effectiveSpotThreshold(for: $0) } ?? model.spotProbThreshold
                Text(verbatim: model.hasCustomPerChannelSpotThresholds && perChannelSliderTarget == nil && ds.channels.count > 1
                     ? "per-ch p"
                     : String(format: "p ≥ %.2f", focusThreshold))
                    .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(model.hasCustomPerChannelSpotThresholds && perChannelSliderTarget == nil && ds.channels.count > 1 ? Darkroom.amber : WorkbenchPalette.emerald)
            }

            let activeHistThreshold: Double = perChannelSliderTarget.map { model.effectiveSpotThreshold(for: $0) } ?? model.spotProbThreshold
            ProbabilityHistogramView(bins: sum?.probabilityBins ?? Array(repeating: 0, count: 32), threshold: activeHistThreshold)
                .frame(height: 80)
                .background(RoundedRectangle(cornerRadius: 8).fill(Darkroom.canvas))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Darkroom.hairline))

            HStack(spacing: 6) {
                Text("0.00").font(.system(size: 9, design: .monospaced)).foregroundStyle(Darkroom.tertiary)
                Slider(
                    value: Binding(
                        get: {
                            if let lbl = perChannelSliderTarget { return model.effectiveSpotThreshold(for: lbl) }
                            return model.spotProbThreshold
                        },
                        set: { v in
                            if let lbl = perChannelSliderTarget {
                                model.setSpotChannelThreshold(v, for: lbl)
                            } else {
                                model.setSpotProbThreshold(v)
                            }
                            recomputeAnalytics()
                        }
                    ),
                    in: 0.0...0.99
                )
                .controlSize(.small)
                Text("0.99").font(.system(size: 9, design: .monospaced)).foregroundStyle(Darkroom.tertiary)
            }

            // Spatial filter + color mode (two crisp rows so 268 pt sidebar NEVER overflows!)
            VStack(spacing: 4) {
                HStack(spacing: 4) {
                    ForEach(SpotCellFilter.allCases, id: \.self) { f in
                        let lbl = f == .inCell ? "In Cells" : f.rawValue
                        Button {
                            model.spotCellFilter = f
                            model.invalidateSpotCaches()
                            recomputeAnalytics()
                        } label: {
                            Text(verbatim: lbl)
                                .font(.system(size: 9.5, weight: .semibold))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: model.spotCellFilter == f))
                        .disabled(f != .all && model.bundle?.hasMaskOverlay != true)
                    }
                }
                HStack(spacing: 4) {
                    ForEach(SpotColorMode.allCases, id: \.self) { m in
                        let lbl: String = switch m {
                        case .channel: "By Ch"
                        case .layer: "By Layer"
                        case .probability: "By Prob"
                        }
                        Button {
                            model.spotColorMode = m
                            model.requestRedraw()
                        } label: {
                            Text(verbatim: lbl)
                                .font(.system(size: 9.5, weight: .semibold))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: model.spotColorMode == m))
                        .help(m == .channel ? "Color spots by fluorescence channel" : (m == .layer ? "Color spots by spot layer color" : "Color spots by probability"))
                    }
                }
            }

            // Channel-viewer style Spot Channels header (All / Sync / Sync p + per-channel Eye, Solo & p slider)
            HStack(spacing: 4) {
                Text(verbatim: "CHANNELS (\(ds.channels.count))")
                    .font(.system(size: 9.5, weight: .bold, design: .rounded))
                    .tracking(0.6)
                    .foregroundStyle(Darkroom.secondary)
                Spacer(minLength: 2)
                if model.hasCustomPerChannelSpotThresholds {
                    Button("Sync p") {
                        model.resetSpotChannelThresholds()
                        recomputeAnalytics()
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .help("Reset all per-channel probability overrides back to global p")
                }
                Button("All") {
                    model.showAllSpotChannels()
                    recomputeAnalytics()
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: !model.spotSyncWithImageChannels && model.hiddenSpotChannels.isEmpty))
                Button("Sync") {
                    model.toggleSpotSyncWithImageChannels()
                    recomputeAnalytics()
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: model.spotSyncWithImageChannels))
                .help("Mirror the image's visible / soloed channels automatically")
            }

            VStack(spacing: 5) {
                ForEach(ds.channels) { ch in
                    let isHidden = hiddenLabels.contains(ch.label)
                    let passing = sum?.perChannelPassing[ch.label] ?? 0
                    let inScopeTotal = sum?.perChannelTotal[ch.label] ?? 0
                    let tint = model.spotChannelColor(wavelengthNm: ch.wavelengthNm, label: ch.label)
                    let isTabSelected = listTab == .channel(ch.label)
                    let chThresh = model.effectiveSpotThreshold(for: ch.label)
                    let hasOverride = model.spotChannelThresholds[ch.label] != nil
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Button {
                                listTab = isTabSelected ? .all : .channel(ch.label)
                                recomputeAnalytics()
                            } label: {
                                HStack(spacing: 6) {
                                    Circle().fill(tint).frame(width: 8, height: 8).opacity(isHidden ? 0.25 : 1)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(verbatim: ch.label)
                                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                            .foregroundStyle(isHidden ? Darkroom.tertiary : Darkroom.text)
                                            .lineLimit(1)
                                        Text(verbatim: String(
                                            format: "med %.2f · %@ in scope%@",
                                            ch.medianProbability, Fmt.grouped(inScopeTotal),
                                            ch.heatmapURL != nil ? " · hm" : ""
                                        ))
                                        .font(.system(size: 9, design: .monospaced))
                                        .foregroundStyle(Darkroom.tertiary)
                                        .lineLimit(1)
                                    }
                                    Spacer(minLength: 0)
                                    Text(verbatim: Fmt.grouped(passing))
                                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                                        .foregroundStyle(isHidden ? Darkroom.tertiary : WorkbenchPalette.emerald)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help("Click to focus spot list strictly on \(ch.label)")
                            Button {
                                model.toggleSpotChannel(ch.id)
                                recomputeAnalytics()
                            } label: {
                                Image(systemName: isHidden ? "eye.slash" : "eye").frame(width: 14)
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true))
                            .help("Toggle \(ch.label) spots")
                            if ds.channels.count > 1 {
                                Button("S") {
                                    model.soloSpotChannel(ch.id)
                                    recomputeAnalytics()
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true, active: model.isSpotChannelSoloed(ch.id)))
                                .help("Solo \(ch.label) spots")
                            }
                        }

                        if ds.channels.count > 1 {
                            HStack(spacing: 5) {
                                Text("p")
                                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                                    .foregroundStyle(hasOverride ? tint : Darkroom.tertiary)
                                Slider(
                                    value: Binding(
                                        get: { model.effectiveSpotThreshold(for: ch.label) },
                                        set: {
                                            model.setSpotChannelThreshold($0, for: ch.label)
                                            recomputeAnalytics()
                                        }
                                    ),
                                    in: 0.0...0.99
                                )
                                .controlSize(.mini)
                                Text(verbatim: String(format: "%.2f", chThresh))
                                    .font(.system(size: 9.5, weight: hasOverride ? .bold : .medium, design: .monospaced))
                                    .foregroundStyle(hasOverride ? tint : Darkroom.secondary)
                                    .frame(width: 30, alignment: .trailing)
                            }
                        }
                    }
                    .padding(.horizontal, 8).padding(.vertical, 5)
                    .background(RoundedRectangle(cornerRadius: 7).fill(isTabSelected ? tint.opacity(0.14) : Darkroom.card))
                    .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(isTabSelected ? tint.opacity(0.85) : (isHidden ? Darkroom.hairline : tint.opacity(0.38))))
                }
            }

            // Per-cell spot counts ranking (click to scope right into that cell or jump on canvas!)
            if let sum, !sum.topCells.isEmpty {
                HStack {
                    Text("SPOTS PER CELL (\(sum.totalCellsWithSpots) CELLS)")
                        .font(.system(size: 10, weight: .bold, design: .rounded))
                        .tracking(0.8)
                        .foregroundStyle(Darkroom.secondary)
                    Spacer()
                    Text(verbatim: String(format: "mean %.1f / cell", sum.meanSpotsPerCell))
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(WorkbenchPalette.gold)
                }

                ScrollView {
                    LazyVStack(spacing: 3) {
                        let maxC = max(1, sum.topCells.first?.count ?? 1)
                        ForEach(sum.topCells, id: \.cellID) { item in
                            let isScoped: Bool = { if case .cell(let c) = activeScope { return c == item.cellID }; return false }()
                            HStack(spacing: 6) {
                                Button {
                                    model.selectCell(id: item.cellID)
                                    model.spotInvestigationScope = .cell(item.cellID)
                                } label: {
                                    HStack(spacing: 8) {
                                        CellIDPill(id: item.cellID)
                                        GeometryReader { g in
                                            RoundedRectangle(cornerRadius: 3)
                                                .fill(WorkbenchPalette.emerald.opacity(0.75))
                                                .frame(width: g.size.width * CGFloat(item.count) / CGFloat(maxC), height: 7)
                                                .frame(maxHeight: .infinity, alignment: .center)
                                        }
                                        .frame(height: 14)
                                        Text(verbatim: "\(item.count)")
                                            .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                                            .foregroundStyle(Darkroom.text)
                                            .frame(width: 34, alignment: .trailing)
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .help("Scope Investigator to Cell #\(item.cellID)")

                                Button {
                                    model.showSpotiflowOverlay = true
                                    model.bringMainWindowToFront()
                                    model.selectAndCenter(cell: item.cellID)
                                } label: {
                                    Image(systemName: "arrow.up.right.square")
                                        .font(.system(size: 10))
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true))
                                .help("Jump to Cell #\(item.cellID) on the full canvas")
                            }
                            .padding(.horizontal, 7).padding(.vertical, 3)
                            .background(RoundedRectangle(cornerRadius: 5).fill(isScoped ? WorkbenchPalette.emerald.opacity(0.16) : Darkroom.card.opacity(0.55)))
                            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(isScoped ? WorkbenchPalette.emerald.opacity(0.5) : Color.clear))
                        }
                    }
                }
                .frame(height: 190)
            }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollIndicators(.never)
    }

    // MARK: - Right Column: Subpixel PSF Loupe + Per-Channel Tabs & Cross-Channel Overlap Table

    private func loupeAndTableColumn(_ ds: SpotiflowDataset) -> some View {
        let topSpots = summary?.topSpots ?? []
        let passingTotal = summary?.passingCount ?? 0
        let currentSpot = selectedSpot
        let currentSelID = currentSpot?.id
        let activePair = selectedPair
        let coloc = colocalization
        let isColocTab = (listTab == .colocalization && ds.channels.count >= 2)

        return VStack(alignment: .leading, spacing: 10) {
            // Top Inspector Card: Fluid GeometryReader ensures ROI Map + 8× PSF Loupe + Spot Metrics NEVER clip at any width!
            GeometryReader { cardGeo in
                let innerW = max(360, cardGeo.size.width - 20)
                let previewSide = min(224.0, max(124.0, floor((innerW - 220.0) * 0.5)))
                HStack(spacing: 10) {
                    scopeROIMapView(ds: ds, topSpots: topSpots, currentSpot: currentSpot, activePair: activePair, isColocTab: isColocTab)
                        .frame(width: previewSide, height: previewSide)

                    ZStack {
                        RoundedRectangle(cornerRadius: 10)
                            .fill(Color(hex: 0x07090D))
                            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Darkroom.hairline))
                        if let img = loupeImage {
                            Image(nsImage: img)
                                .resizable()
                                .interpolation(.none)
                                .aspectRatio(1, contentMode: .fit)
                                .overlay {
                                    if !isColocTab, showPSFRingOnLoupe, let fit = selectedSpotPSF, let spot = currentSpot, fit.isReliable {
                                        PSFLoupeOverlayCanvas(fit: fit, spot: spot, halfSizePx: 18)
                                            .allowsHitTesting(false)
                                    }
                                }
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                                .padding(5)
                        } else {
                            Text(isColocTab ? "Select an overlapping pair" : "Select a spot to inspect PSF")
                                .font(.system(size: 11))
                                .foregroundStyle(Darkroom.tertiary)
                                .multilineTextAlignment(.center)
                                .padding(8)
                        }
                        VStack {
                            HStack(spacing: 4) {
                                Text(isColocTab ? "8× DUAL PSF" : "8× PSF LOUPE")
                                    .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                                    .foregroundStyle(WorkbenchPalette.gold)
                                    .padding(.horizontal, 5).padding(.vertical, 2)
                                    .background(Capsule().fill(Color.black.opacity(0.76)))
                                Spacer(minLength: 2)
                                if !isColocTab, let fit = selectedSpotPSF, fit.isReliable {
                                    let fwhmPillText = fit.fwhmXYNm.map { String(format: "FWHM %.0f nm", $0) }
                                        ?? String(format: "FWHM %.2f px", fit.fwhmXYPx)
                                    Button {
                                        showPSFRingOnLoupe.toggle()
                                    } label: {
                                        Text(verbatim: fwhmPillText)
                                            .font(.system(size: 8, weight: .bold, design: .monospaced))
                                            .foregroundStyle(showPSFRingOnLoupe ? psfCyan : Darkroom.secondary)
                                            .padding(.horizontal, 5).padding(.vertical, 2)
                                            .background(Capsule().fill(Color.black.opacity(0.78)))
                                            .overlay(Capsule().strokeBorder((showPSFRingOnLoupe ? psfCyan : Darkroom.hairline).opacity(0.6), lineWidth: 0.7))
                                    }
                                    .buttonStyle(.plain)
                                    .help("Toggle 2D Gaussian FWHM ellipse overlay on the 8× PSF loupe")
                                }
                            }
                            Spacer()
                        }
                        .padding(7)
                    }
                    .frame(width: previewSide, height: previewSide)

                    VStack(alignment: .leading, spacing: 7) {
                        if isColocTab, let pair = activePair, let coloc {
                            HStack(spacing: 5) {
                                Text(verbatim: "Overlap #\(pair.id)")
                                    .font(.system(size: 13.5, weight: .bold, design: .monospaced))
                                    .foregroundStyle(WorkbenchPalette.emerald)
                                    .lineLimit(1)
                                Text(verbatim: "\(coloc.channelALabel) ↔ \(coloc.channelBLabel)")
                                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                    .padding(.horizontal, 6).padding(.vertical, 2)
                                    .background(Capsule().fill(WorkbenchPalette.emerald.opacity(0.16)))
                                    .lineLimit(1)
                                if let cid = pair.cellID { CellIDPill(id: cid) }
                                Spacer(minLength: 0)
                            }
                            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                                let dStr = pair.distanceNm.map { String(format: "%.2f px (%.0f nm)", pair.distancePx, $0) }
                                    ?? String(format: "%.2f px", pair.distancePx)
                                spotMetric("Subpixel Sep.", dStr, color: WorkbenchPalette.emerald)
                                spotMetric("Midpoint", String(format: "(%.1f, %.1f)", (pair.spotA.xPx + pair.spotB.xPx) * 0.5, (pair.spotA.yPx + pair.spotB.yPx) * 0.5), color: Darkroom.text)
                                spotMetric("\(coloc.channelALabel)", String(format: "p %.3f · %@", pair.spotA.probability, pair.spotA.peakIntensity.map { Fmt.grouped(Int($0)) } ?? "—"), color: model.spotChannelColor(wavelengthNm: pair.spotA.wavelengthNm, label: pair.spotA.channelLabel))
                                spotMetric("\(coloc.channelBLabel)", String(format: "p %.3f · %@", pair.spotB.probability, pair.spotB.peakIntensity.map { Fmt.grouped(Int($0)) } ?? "—"), color: model.spotChannelColor(wavelengthNm: pair.spotB.wavelengthNm, label: pair.spotB.channelLabel))
                            }
                            Spacer(minLength: 0)
                            HStack(spacing: 5) {
                                Button {
                                    model.selectedSpotID = pair.spotA.id
                                    model.selectedSpotRunID = model.activeSpotiflowRun?.id
                                    model.showSpotiflowOverlay = true
                                    model.bringMainWindowToFront()
                                    model.focus(onImage: CGPoint(x: (pair.spotA.xPx + pair.spotB.xPx) * 0.5, y: (pair.spotA.yPx + pair.spotB.yPx) * 0.5), atScale: 8.0)
                                    model.flashStatus(String(format: "Overlap #%d (%@ ↔ %@) · Δ%.2f px", pair.id, coloc.channelALabel, coloc.channelBLabel, pair.distancePx))
                                } label: {
                                    Label("Zoom 8×", systemImage: "scope")
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))

                                if model.canOpenZOrtho {
                                    Button {
                                        let mx = (pair.spotA.xPx + pair.spotB.xPx) * 0.5
                                        let my = (pair.spotA.yPx + pair.spotB.yPx) * 0.5
                                        model.openZOrthoForScope(.spotNeighborhood(spotID: pair.spotA.id, centerX: mx, centerY: my, radiusPx: 64))
                                    } label: {
                                        Label("3D Z", systemImage: "cube")
                                    }
                                    .buttonStyle(DarkroomButtonStyle(compact: true))
                                }
                                Spacer(minLength: 0)
                            }
                        } else if let s = currentSpot {
                            HStack(spacing: 5) {
                                Text(verbatim: "Spot #\(s.id)")
                                    .font(.system(size: 13.5, weight: .bold, design: .monospaced))
                                    .foregroundStyle(WorkbenchPalette.gold)
                                    .lineLimit(1)
                                let chCol = model.spotChannelColor(wavelengthNm: s.wavelengthNm, label: s.channelLabel)
                                HStack(spacing: 4) {
                                    Circle().fill(chCol).frame(width: 6, height: 6)
                                    Text(verbatim: s.channelLabel)
                                }
                                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(Capsule().fill(chCol.opacity(0.16)))
                                .lineLimit(1)
                                if let coloc, coloc.colocalizedSpotIDs.contains(s.id) {
                                    Text("↔")
                                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                        .foregroundStyle(WorkbenchPalette.emerald)
                                        .padding(.horizontal, 5).padding(.vertical, 2)
                                        .background(Capsule().fill(WorkbenchPalette.emerald.opacity(0.16)))
                                        .help("Overlaps with another channel within \(String(format: "%.1f", colocRadiusPx)) px")
                                }
                                if let cid = s.cellID { CellIDPill(id: cid) }
                                Spacer(minLength: 0)
                            }

                            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                                spotMetric("Probability", String(format: "%.4f", s.probability), color: s.probability >= 0.8 ? WorkbenchPalette.emerald : WorkbenchPalette.amber)
                                spotMetric("16-bit Peak", s.peakIntensity.map { Fmt.grouped(Int($0)) } ?? "—", color: Darkroom.text)
                                spotMetric("Position", String(format: "(%.1f, %.1f) px", s.xPx, s.yPx), color: Darkroom.text)
                                let fwhmText: String = {
                                    guard let fit = selectedSpotPSF else { return "—" }
                                    if let nm = fit.fwhmXYNm {
                                        return String(format: "%.2f px (%.0f nm)", fit.fwhmXYPx, nm)
                                    }
                                    return String(format: "%.2f px (σ %.2f)", fit.fwhmXYPx, fit.sigmaXYPx)
                                }()
                                let fwhmColor: Color = {
                                    guard let fit = selectedSpotPSF else { return Darkroom.tertiary }
                                    return fit.rSquared >= 0.75 ? psfCyan : (fit.isReliable ? WorkbenchPalette.amber : Darkroom.secondary)
                                }()
                                spotMetric("PSF FWHM", fwhmText, color: fwhmColor)
                            }

                            if ds.hasHeatmaps {
                                HStack(spacing: 6) {
                                    Text("Heatmap")
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(Darkroom.secondary)
                                    Slider(
                                        value: Binding(
                                            get: { heatmapAlpha },
                                            set: { v in
                                                heatmapAlpha = v
                                                if v > 0.01 { ensureHeatmapLoaded(for: s, in: ds) }
                                                updateLoupe(for: s)
                                            }
                                        ),
                                        in: 0...0.85
                                    )
                                    .controlSize(.small)
                                    if isLoadingHeatmap {
                                        ProgressView().controlSize(.mini).scaleEffect(0.75)
                                    } else {
                                        Text(verbatim: "\(Int((heatmapAlpha * 100).rounded()))%")
                                            .font(.system(size: 9.5, design: .monospaced))
                                            .foregroundStyle(Darkroom.tertiary)
                                            .frame(width: 30, alignment: .trailing)
                                    }
                                }
                            }

                            Spacer(minLength: 0)

                            HStack(spacing: 5) {
                                Button {
                                    model.selectedSpotID = s.id
                                    model.selectedSpotRunID = currentTableRunID
                                    model.showSpotiflowOverlay = true
                                    model.bringMainWindowToFront()
                                    model.focus(onImage: CGPoint(x: s.xPx, y: s.yPx), atScale: 8.0)
                                    model.flashStatus(String(format: "Spot #%d · p=%.3f · (%.1f, %.1f)", s.id, s.probability, s.xPx, s.yPx))
                                } label: {
                                    Label("Zoom 8×", systemImage: "scope")
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                                .help("Center the main image on Spot #\(s.id) at 800%")

                                if let cid = s.cellID {
                                    Button {
                                        model.selectCell(id: cid)
                                        model.spotInvestigationScope = .cell(cid)
                                    } label: {
                                        Label { Text(verbatim: "Cell #\(cid)") } icon: { Image(systemName: "circle.dotted") }
                                    }
                                    .buttonStyle(DarkroomButtonStyle(compact: true))
                                    .help("Scope Investigator to Cell #\(cid)")
                                }

                                if model.canOpenZOrtho {
                                    Button {
                                        model.openZOrthoForScope(.spotNeighborhood(spotID: s.id, centerX: s.xPx, centerY: s.yPx, radiusPx: 64))
                                    } label: {
                                        Label("3D Z", systemImage: "cube")
                                    }
                                    .buttonStyle(DarkroomButtonStyle(compact: true))
                                    .help("Inspect this spot's axial Z profile in 3D orthogonal view")
                                }
                                Spacer(minLength: 0)
                            }
                        } else {
                            Text(isColocTab ? "No overlapping spots found between \(colocChannelA) and \(colocChannelB) within \(String(format: "%.1f", colocRadiusPx)) px." : "No spots match the current scope and threshold.")
                                .foregroundStyle(Darkroom.secondary)
                        }
                    }
                    .frame(minWidth: 160, maxWidth: .infinity, maxHeight: previewSide, alignment: .topLeading)
                }
                .padding(10)
                .frame(width: cardGeo.size.width, height: cardGeo.size.height, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 10).fill(Darkroom.card))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Darkroom.hairline))
            }
            .frame(height: 244)

            // Per-Channel Tab Strip (horizontally scrollable) + pinned Sort buttons so Peak ↓ NEVER clips!
            let allPassingCount = summary?.perChannelPassing.values.reduce(0, +) ?? passingTotal
            HStack(spacing: 6) {
                ScrollView(.horizontal) {
                    HStack(spacing: 5) {
                        Button {
                            listTab = .all
                            recomputeAnalytics()
                        } label: {
                            Text(verbatim: "All (\(Fmt.grouped(allPassingCount)))")
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: listTab == .all))

                        ForEach(ds.channels) { ch in
                            let cnt = summary?.perChannelPassing[ch.label] ?? 0
                            let tint = model.spotChannelColor(wavelengthNm: ch.wavelengthNm, label: ch.label)
                            Button {
                                listTab = .channel(ch.label)
                                recomputeAnalytics()
                            } label: {
                                HStack(spacing: 4) {
                                    Circle().fill(tint).frame(width: 6, height: 6)
                                    Text(verbatim: "\(ch.label) (\(Fmt.grouped(cnt)))")
                                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                }
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: listTab == .channel(ch.label)))
                        }

                        Button {
                            listTab = .psfSize
                            recomputePSFEnsemble()
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "waveform.path.ecg")
                                    .font(.system(size: 9.5))
                                    .foregroundStyle(psfCyan)
                                Text(verbatim: psfEnsemble.map {
                                    if let nm = $0.overallMedianFWHMNm, $0.totalReliable > 0 {
                                        return String(format: "PSF Size (%.0f nm)", nm)
                                    }
                                    return $0.totalReliable > 0 ? String(format: "PSF Size (%.2f px)", $0.overallMedianFWHMPx) : "PSF Size"
                                } ?? "PSF Size")
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                            }
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: listTab == .psfSize))
                        .help("Inspect 2D Gaussian PSF profile, FWHM spot size distribution, and ensemble average PSF")

                        if ds.channels.count >= 2 {
                            Button {
                                listTab = .colocalization
                                recomputeColocalization()
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "circle.lefthalf.filled.righthalf.striped.horizontal")
                                        .font(.system(size: 9.5))
                                        .foregroundStyle(WorkbenchPalette.emerald)
                                    Text(verbatim: "Overlap (\(Fmt.grouped(coloc?.colocalizedCount ?? 0)))")
                                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                                }
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: isColocTab))
                            .help("Find spots that physically overlap across two channels within a subpixel colocalization radius")
                        }
                    }
                }
                .scrollIndicators(.never)
                .frame(minWidth: 0, maxWidth: .infinity)

                if !isColocTab && listTab != .psfSize {
                    HStack(spacing: 4) {
                        Button {
                            sortMode = .probabilityDesc
                            recomputeAnalytics()
                        } label: { Text("Prob ↓") }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: sortMode == .probabilityDesc))
                        Button {
                            sortMode = .peakIntensityDesc
                            recomputeAnalytics()
                        } label: { Text("Peak ↓") }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: sortMode == .peakIntensityDesc))
                    }
                    .fixedSize()
                }
            }

            if listTab == .psfSize {
                psfSizeVisualizerPane(ds)
            } else if isColocTab, ds.channels.count >= 2 {
                colocalizationControlsAndTable(ds)
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(topSpots) { spot in
                            let isSel = spot.id == currentSelID
                            let chCol = model.spotChannelColor(wavelengthNm: spot.wavelengthNm, label: spot.channelLabel)
                            let overlaps = coloc?.colocalizedSpotIDs.contains(spot.id) == true
                            Button {
                                selectedSpotID = spot.id
                                model.selectedSpotID = spot.id
                                model.selectedSpotRunID = currentTableRunID
                                if heatmapAlpha > 0.01, let ds = dataset {
                                    ensureHeatmapLoaded(for: spot, in: ds)
                                }
                                updateLoupe(for: spot)
                            } label: {
                                HStack(spacing: 8) {
                                    Text(verbatim: "#\(spot.id)")
                                        .frame(width: 58, alignment: .leading)
                                        .foregroundStyle(Darkroom.tertiary)
                                    HStack(spacing: 4) {
                                        Circle().fill(chCol).frame(width: 6, height: 6)
                                        Text(verbatim: spot.channelLabel)
                                            .lineLimit(1)
                                    }
                                    .frame(width: 72, alignment: .leading)
                                    .foregroundStyle(Darkroom.text)
                                    Text(verbatim: String(format: "(%.1f, %.1f)", spot.xPx, spot.yPx))
                                        .frame(width: 108, alignment: .leading)
                                        .foregroundStyle(Darkroom.secondary)
                                    Text(verbatim: String(format: "p %.3f", spot.probability))
                                        .frame(width: 52, alignment: .trailing)
                                        .foregroundStyle(spot.probability >= 0.85 ? WorkbenchPalette.emerald : WorkbenchPalette.amber)
                                    Text(verbatim: spot.peakIntensity.map { Fmt.grouped(Int($0)) } ?? "—")
                                        .frame(width: 58, alignment: .trailing)
                                        .foregroundStyle(Darkroom.text)
                                    Text(overlaps ? "↔" : "")
                                        .frame(width: 14, alignment: .center)
                                        .font(.system(size: 10, weight: .bold))
                                        .foregroundStyle(WorkbenchPalette.emerald)
                                        .help(overlaps ? "Colocalizes with another channel within \(String(format: "%.1f", colocRadiusPx)) px" : "")
                                    Spacer(minLength: 4)
                                    if let cid = spot.cellID {
                                        Text(verbatim: "Cell #\(cid)")
                                            .foregroundStyle(WorkbenchPalette.gold)
                                            .fixedSize()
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
        }
        .padding(12)
    }

    private func colocalizationControlsAndTable(_ ds: SpotiflowDataset) -> some View {
        let coloc = colocalization
        let labels = ds.channels.map(\.label)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("Pair:").font(.system(size: 10, weight: .semibold)).foregroundStyle(Darkroom.tertiary)
                Button {
                    showColocChAPopover.toggle()
                } label: {
                    HStack(spacing: 3) {
                        Text(verbatim: colocChannelA.isEmpty ? "Ch A" : colocChannelA)
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .lineLimit(1)
                        Image(systemName: "chevron.down").font(.system(size: 7.5, weight: .bold))
                    }
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: showColocChAPopover))
                .popover(isPresented: $showColocChAPopover, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(labels, id: \.self) { lbl in
                            Button(lbl) {
                                colocChannelA = lbl
                                if colocChannelB == lbl, let other = labels.first(where: { $0 != lbl }) { colocChannelB = other }
                                showColocChAPopover = false
                                recomputeColocalization()
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: colocChannelA == lbl))
                        }
                    }
                    .padding(8)
                    .background(Darkroom.card)
                }

                Text("↔").font(.system(size: 11, weight: .bold)).foregroundStyle(WorkbenchPalette.emerald)

                Button {
                    showColocChBPopover.toggle()
                } label: {
                    HStack(spacing: 3) {
                        Text(verbatim: colocChannelB.isEmpty ? "Ch B" : colocChannelB)
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .lineLimit(1)
                        Image(systemName: "chevron.down").font(.system(size: 7.5, weight: .bold))
                    }
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: showColocChBPopover))
                .popover(isPresented: $showColocChBPopover, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(labels, id: \.self) { lbl in
                            Button(lbl) {
                                colocChannelB = lbl
                                if colocChannelA == lbl, let other = labels.first(where: { $0 != lbl }) { colocChannelA = other }
                                showColocChBPopover = false
                                recomputeColocalization()
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: colocChannelB == lbl))
                        }
                    }
                    .padding(8)
                    .background(Darkroom.card)
                }

                Text("r:").font(.system(size: 10, weight: .semibold)).foregroundStyle(Darkroom.tertiary)
                ForEach([1.5, 2.5, 4.0, 6.0], id: \.self) { r in
                    Button(String(format: "%.1fpx", r)) {
                        colocRadiusPx = r
                        recomputeColocalization()
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: abs(colocRadiusPx - r) < 0.05))
                }

                Spacer(minLength: 4)

                if model.spotColocOnlyOverlay || (coloc?.colocalizedCount ?? 0) > 0 {
                    Button {
                        if model.spotColocOnlyOverlay {
                            model.clearSpotColocHighlight()
                        } else if let coloc {
                            model.spotColocHighlightIDs = coloc.colocalizedSpotIDs
                            model.spotColocPairLabels = (coloc.channelALabel, coloc.channelBLabel)
                            model.spotColocOnlyOverlay = true
                            model.showSpotiflowOverlay = true
                        }
                        model.invalidateSpotCaches()
                    } label: {
                        Label("Overlap Only", systemImage: "sparkles")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: model.spotColocOnlyOverlay))
                    .help(model.spotColocOnlyOverlay ? "Showing only overlapping spots on canvas — click to show all" : "Show only cross-channel overlapping spots on canvas")
                }
            }

            if let coloc {
                HStack(spacing: 12) {
                    Text(verbatim: "\(Fmt.grouped(coloc.colocalizedCount)) overlapping pairs")
                        .foregroundStyle(WorkbenchPalette.emerald)
                    Text(verbatim: String(format: "%.1f%% of %@", coloc.fractionOfA * 100, coloc.channelALabel))
                        .foregroundStyle(Darkroom.text)
                    Text(verbatim: String(format: "%.1f%% of %@", coloc.fractionOfB * 100, coloc.channelBLabel))
                        .foregroundStyle(Darkroom.text)
                    Text(verbatim: String(format: "Jaccard %.2f", coloc.jaccard))
                        .foregroundStyle(Darkroom.secondary)
                    if let um = model.bundle?.physicalSizeXUm, um > 0, coloc.colocalizedCount > 0 {
                        Text(verbatim: String(format: "med Δ%.2f px (%.0f nm)", coloc.medianDistancePx, coloc.medianDistancePx * um * 1000))
                            .foregroundStyle(WorkbenchPalette.gold)
                    } else if coloc.colocalizedCount > 0 {
                        Text(verbatim: String(format: "med Δ%.2f px", coloc.medianDistancePx))
                            .foregroundStyle(WorkbenchPalette.gold)
                    }
                    Spacer(minLength: 0)
                }
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 7).fill(Darkroom.card))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(WorkbenchPalette.emerald.opacity(0.32)))

                ScrollView {
                    LazyVStack(spacing: 2) {
                        let selPairID = selectedPair?.id
                        ForEach(coloc.topPairs) { pair in
                            let isSel = pair.id == selPairID
                            Button {
                                selectedPairID = pair.id
                                updateColocLoupe(for: pair)
                            } label: {
                                HStack(spacing: 9) {
                                    Text(verbatim: "#\(pair.id)")
                                        .frame(width: 44, alignment: .leading)
                                        .foregroundStyle(Darkroom.tertiary)
                                    Text(verbatim: String(format: "Δ%.2f px", pair.distancePx))
                                        .frame(width: 64, alignment: .leading)
                                        .foregroundStyle(WorkbenchPalette.emerald)
                                    if let nm = pair.distanceNm {
                                        Text(verbatim: String(format: "%.0f nm", nm))
                                            .frame(width: 54, alignment: .trailing)
                                            .foregroundStyle(Darkroom.secondary)
                                    }
                                    Text(verbatim: String(format: "(%.1f, %.1f)", pair.spotA.xPx, pair.spotA.yPx))
                                        .frame(width: 112, alignment: .leading)
                                        .foregroundStyle(Darkroom.secondary)
                                    Text(verbatim: String(format: "pA %.2f · pB %.2f", pair.spotA.probability, pair.spotB.probability))
                                        .foregroundStyle(Darkroom.text)
                                    Spacer(minLength: 0)
                                    if let cid = pair.cellID {
                                        Text(verbatim: "Cell #\(cid)")
                                            .foregroundStyle(WorkbenchPalette.gold)
                                    } else {
                                        Text("bg").foregroundStyle(Darkroom.tertiary)
                                    }
                                }
                                .font(.system(size: 10.5, design: .monospaced))
                                .padding(.horizontal, 9).padding(.vertical, 4.5)
                                .background(RoundedRectangle(cornerRadius: 5).fill(isSel ? WorkbenchPalette.emerald.opacity(0.16) : Darkroom.card.opacity(0.45)))
                                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(isSel ? WorkbenchPalette.emerald.opacity(0.65) : Color.clear))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxHeight: .infinity)
            }
        }
    }

    /// Live cropped fluorescence map strictly focused on the active ROI / Cell / Viewport / Spot scope.
    /// Click any spot inside the cropped map to focus its 8× subpixel PSF loupe immediately!
    private func scopeROIMapView(
        ds: SpotiflowDataset,
        topSpots: [SpotiflowSpot],
        currentSpot: SpotiflowSpot?,
        activePair: SpotiflowColocalizedPair?,
        isColocTab: Bool
    ) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 10)
                .fill(Color(hex: 0x07090D))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(WorkbenchPalette.emerald.opacity(activeScope == .fullImage ? 0.25 : 0.60)))
            if let img = scopeCropImage, let crop = scopeCropRect {
                GeometryReader { geo in
                    let pad: CGFloat = 5
                    let availW = max(1, geo.size.width - pad * 2)
                    let availH = max(1, geo.size.height - pad * 2)
                    let aspect = CGFloat(crop.width) / CGFloat(max(1, crop.height))
                    let drawW = (availW / availH > aspect) ? availH * aspect : availW
                    let drawH = drawW / aspect
                    let ox = (geo.size.width - drawW) * 0.5
                    let oy = (geo.size.height - drawH) * 0.5
                    let sx = drawW / CGFloat(max(1, crop.width))
                    let sy = drawH / CGFloat(max(1, crop.height))

                    ZStack(alignment: .topLeading) {
                        Image(nsImage: img)
                            .resizable()
                            .interpolation(crop.width < 220 ? .none : .high)
                            .frame(width: drawW, height: drawH)
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                            .position(x: geo.size.width * 0.5, y: geo.size.height * 0.5)

                        Canvas { ctx, _ in
                            let clipRect = CGRect(x: ox, y: oy, width: drawW, height: drawH)
                            ctx.clip(to: Path(clipRect))
                            guard showScopeRings else {
                                // Even when rings are hidden, keep the selected gold target indicator so you know where the PSF loupe points!
                                if isColocTab, let pair = activePair {
                                    let px = ox + CGFloat((pair.spotA.xPx + pair.spotB.xPx) * 0.5 + 0.5 - Double(crop.x)) * sx
                                    let py = oy + CGFloat((pair.spotA.yPx + pair.spotB.yPx) * 0.5 + 0.5 - Double(crop.y)) * sy
                                    ctx.stroke(Path(ellipseIn: CGRect(x: px - 6.5, y: py - 6.5, width: 13, height: 13)),
                                               with: .color(WorkbenchPalette.gold), lineWidth: 2.0)
                                } else if let sp = currentSpot {
                                    let px = ox + CGFloat(sp.xPx + 0.5 - Double(crop.x)) * sx
                                    let py = oy + CGFloat(sp.yPx + 0.5 - Double(crop.y)) * sy
                                    ctx.stroke(Path(ellipseIn: CGRect(x: px - 6.5, y: py - 6.5, width: 13, height: 13)),
                                               with: .color(WorkbenchPalette.gold), lineWidth: 2.0)
                                }
                                return
                            }
                            if isColocTab, let coloc = colocalization {
                                for pair in coloc.topPairs {
                                    let px = ox + CGFloat((pair.spotA.xPx + pair.spotB.xPx) * 0.5 + 0.5 - Double(crop.x)) * sx
                                    let py = oy + CGFloat((pair.spotA.yPx + pair.spotB.yPx) * 0.5 + 0.5 - Double(crop.y)) * sy
                                    let sel = pair.id == activePair?.id
                                    let r: CGFloat = sel ? 6.5 : 3.2
                                    ctx.stroke(Path(ellipseIn: CGRect(x: px - r, y: py - r, width: r * 2, height: r * 2)),
                                               with: .color(sel ? WorkbenchPalette.gold : WorkbenchPalette.emerald.opacity(0.9)),
                                               lineWidth: sel ? 2.0 : 1.1)
                                }
                            } else {
                                for sp in topSpots {
                                    let px = ox + CGFloat(sp.xPx + 0.5 - Double(crop.x)) * sx
                                    let py = oy + CGFloat(sp.yPx + 0.5 - Double(crop.y)) * sy
                                    let sel = sp.id == currentSpot?.id
                                    let r: CGFloat = sel ? 6.5 : 3.0
                                    let col = sel ? WorkbenchPalette.gold : model.spotChannelColor(wavelengthNm: sp.wavelengthNm, label: sp.channelLabel).opacity(0.88)
                                    ctx.stroke(Path(ellipseIn: CGRect(x: px - r, y: py - r, width: r * 2, height: r * 2)),
                                               with: .color(col), lineWidth: sel ? 2.0 : 1.0)
                                }
                            }
                        }
                        .allowsHitTesting(false)
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { loc in
                        let imgX = Double(crop.x) + Double((loc.x - ox) / max(0.001, sx)) - 0.5
                        let imgY = Double(crop.y) + Double((loc.y - oy) / max(0.001, sy)) - 0.5
                        if isColocTab, let coloc = colocalization {
                            if let best = coloc.topPairs.min(by: {
                                let d1 = hypot(($0.spotA.xPx + $0.spotB.xPx) * 0.5 - imgX, ($0.spotA.yPx + $0.spotB.yPx) * 0.5 - imgY)
                                let d2 = hypot(($1.spotA.xPx + $1.spotB.xPx) * 0.5 - imgX, ($1.spotA.yPx + $1.spotB.yPx) * 0.5 - imgY)
                                return d1 < d2
                            }) {
                                selectedPairID = best.id
                                updateColocLoupe(for: best)
                            }
                        } else if let best = topSpots.min(by: { hypot($0.xPx - imgX, $0.yPx - imgY) < hypot($1.xPx - imgX, $1.yPx - imgY) }) {
                            selectedSpotID = best.id
                            model.selectedSpotID = best.id
                            model.selectedSpotRunID = currentTableRunID
                            if heatmapAlpha > 0.01 { ensureHeatmapLoaded(for: best, in: ds) }
                            updateLoupe(for: best)
                        }
                    }
                }
            } else {
                ProgressView().controlSize(.small)
            }

            VStack {
                HStack {
                    Text(verbatim: activeScope.shortLabel.uppercased())
                        .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(WorkbenchPalette.emerald)
                        .padding(.horizontal, 5).padding(.vertical, 2)
                        .background(Capsule().fill(Color.black.opacity(0.76)))
                        .allowsHitTesting(false)
                    Spacer()
                    Button {
                        showScopeRings.toggle()
                    } label: {
                        Text(showScopeRings ? "Rings" : "Raw")
                            .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(showScopeRings ? Darkroom.text : WorkbenchPalette.gold)
                            .padding(.horizontal, 5).padding(.vertical, 2)
                            .background(Capsule().fill(Color.black.opacity(0.76)))
                    }
                    .buttonStyle(.plain)
                    .help("Toggle spot rings over the cropped fluorescence map")
                }
                Spacer()
            }
            .padding(7)
        }
    }

    private func computeScopeCropRect(for bundle: ChannelBundle) -> ExportCropRect {
        switch activeScope {
        case .fullImage:
            return ExportCropRect(x: 0, y: 0, width: bundle.width, height: bundle.height)
        case .region(let x0, let y0, let x1, let y1), .viewport(let x0, let y0, let x1, let y1):
            return ExportCropRect(
                x: Int(floor(x0)), y: Int(floor(y0)),
                width: max(16, Int(ceil(x1 - x0))), height: max(16, Int(ceil(y1 - y0)))
            ).clamped(toWidth: bundle.width, height: bundle.height)
        case .cell(let cid):
            if let mask = bundle.maskPlane, let r = ZOrthoExtractor.cellBoundingRect(in: mask, cellID: cid, padPx: 24) {
                return ExportCropRect(x: Int(r.minX), y: Int(r.minY), width: max(16, Int(r.width)), height: max(16, Int(r.height)))
                    .clamped(toWidth: bundle.width, height: bundle.height)
            }
            if let st = bundle.cellTable?.cellsByID[cid], let cx = st.centroidX, let cy = st.centroidY {
                return ExportCropRect(x: Int(cx - 72), y: Int(cy - 72), width: 144, height: 144)
                    .clamped(toWidth: bundle.width, height: bundle.height)
            }
            return ExportCropRect(x: 0, y: 0, width: bundle.width, height: bundle.height)
        case .spotNeighborhood(_, let cx, let cy, let rad):
            let r = max(32.0, rad)
            return ExportCropRect(x: Int(floor(cx - r)), y: Int(floor(cy - r)), width: Int(ceil(r * 2)), height: Int(ceil(r * 2)))
                .clamped(toWidth: bundle.width, height: bundle.height)
        }
    }

    private func refreshScopeCropPreview() {
        guard let b = model.bundle else { scopeCropImage = nil; scopeCropRect = nil; return }
        let crop = computeScopeCropRect(for: b)
        let targetFocusLabel: String? = { if case .channel(let lbl) = listTab { return lbl }; return nil }()
        var displayBundle = b
        // When focused on a single channel tab, render that channel's fluorescence clearly in the ROI map!
        if let focus = targetFocusLabel {
            for i in displayBundle.channels.indices {
                let matches = displayBundle.channels[i].label.lowercased() == focus.lowercased()
                    || (displayBundle.channels[i].wavelengthNm.map { "\($0) nm" }?.lowercased() == focus.lowercased())
                displayBundle.channels[i].display.isVisible = matches
            }
            if !displayBundle.channels.contains(where: \.display.isVisible) {
                displayBundle = b
            }
        }
        scopeCropToken += 1
        let token = scopeCropToken
        let raw = model.showRaw
        let masks = model.showMasks && b.hasMaskOverlay
        let cfg = ExportConfiguration(
            layout: .composite, format: .png, cropRect: crop,
            showRaw: raw, showMasks: masks, showScaleBar: true,
            showChannelLegend: false, maxOutputEdge: 560
        )
        let snapshotBundle = displayBundle
        Task {
            let cg = await Task.detached(priority: .userInitiated) {
                try? HeadlessExporter.renderConfiguredCGImage(bundle: snapshotBundle, config: cfg)
            }.value
            await MainActor.run {
                guard token == scopeCropToken else { return }
                scopeCropRect = crop
                if let cg {
                    scopeCropImage = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                }
            }
        }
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

    // MARK: - Single-Pass O(N) Analytics + Lazy Heatmap + O(1) Loupe

    private func normalizeListTab(for ds: SpotiflowDataset) {
        switch listTab {
        case .colocalization:
            if ds.channels.count < 2 {
                listTab = .all
                selectedPairID = nil
            }
        case .channel(let lbl):
            if !ds.channels.contains(where: { $0.label == lbl }) {
                listTab = .all
                selectedPairID = nil
            }
        case .all, .psfSize:
            break
        }
    }

    private func recomputeAnalytics() {
        guard let ds = dataset else {
            summary = nil
            colocalization = nil
            loupeImage = nil
            listTab = .all
            selectedPairID = nil
            return
        }
        normalizeListTab(for: ds)
        let hidden = model.effectiveHiddenSpotChannelLabels(for: ds)
        let cellFilterMode: Int = switch model.spotCellFilter {
        case .all: 0
        case .inCell: 1
        case .outsideCell: 2
        }

        // Scoped multi-run comparison (runs only on scoped spots so even 110k stitches compare in milliseconds!)
        var sourceSpots = ds.spots
        var effectiveHidden = hidden
        var allowedIDs: Set<Int>? = nil
        if let runA = model.activeSpotiflowRun, let runB = model.compareSpotiflowRun {
            let scope = activeScope
            let thresh = model.spotProbThreshold
            let perCh = model.spotChannelThresholds
            let hiddenB = model.effectiveHiddenSpotChannelLabels(for: runB.dataset)
            let spotsA = runA.dataset.spots.filter { s in
                scope.contains(s) && s.probability >= (perCh[s.channelLabel] ?? thresh) && !hidden.contains(s.channelLabel) &&
                (cellFilterMode == 0 || (cellFilterMode == 1 ? s.isInsideCell : !s.isInsideCell))
            }
            let spotsB = runB.dataset.spots.filter { s in
                scope.contains(s) && s.probability >= (perCh[s.channelLabel] ?? thresh) && !hiddenB.contains(s.channelLabel) &&
                (cellFilterMode == 0 || (cellFilterMode == 1 ? s.isInsideCell : !s.isInsideCell))
            }
            let cmp = SpotiflowReader.compare(
                runAName: runA.name, spotsA: spotsA,
                runBName: runB.name, spotsB: spotsB,
                matchRadiusPx: model.spotMatchRadiusPx
            )
            scopedComparison = cmp
            switch model.spotCompareFilter {
            case .all: break
            case .consensus: allowedIDs = cmp.sharedIDsA
            case .onlyA: allowedIDs = Set(cmp.onlyInA.map(\.id))
            case .onlyB:
                sourceSpots = cmp.onlyInB
                effectiveHidden = hiddenB
            }
        } else {
            scopedComparison = nil
        }

        let focusLabel: String? = {
            if case .channel(let onlyLabel) = listTab { return onlyLabel }
            return nil
        }()

        let result = SpotiflowReader.analyze(
            spots: sourceSpots,
            scope: activeScope,
            threshold: model.spotProbThreshold,
            perChannelThresholds: model.spotChannelThresholds,
            hiddenChannelLabels: effectiveHidden,
            cellFilterMode: cellFilterMode,
            allowedIDs: allowedIDs,
            focusChannelLabel: focusLabel,
            sortMode: sortMode,
            topK: 300
        )
        summary = result
        refreshScopeCropPreview()
        recomputeColocalization(updateLoupeIfColocTab: false)
        if case .colocalization = listTab {
            updateColocLoupe(for: selectedPair)
        } else {
            let chosen = selectedSpot ?? result.topSpots.first
            selectedSpotID = chosen?.id
            if let chosen, heatmapAlpha > 0.01 { ensureHeatmapLoaded(for: chosen, in: ds) }
            updateLoupe(for: chosen)
        }
        if case .psfSize = listTab {
            recomputePSFEnsemble()
        }
    }

    private func recomputePSFEnsemble() {
        guard let ds = dataset, let b = model.bundle else {
            psfEnsemble = nil
            ensembleMeanPSFImage = nil
            isComputingPSFEnsemble = false
            return
        }
        let hidden = model.effectiveHiddenSpotChannelLabels(for: ds)
        let scope = activeScope
        let thresh = model.spotProbThreshold
        let perCh = model.spotChannelThresholds
        let cellFilter = model.spotCellFilter
        var sourceSpots = ds.spots
        var effectiveHidden = hidden
        var allowedIDs: Set<Int>? = nil
        if let cmp = scopedComparison {
            switch model.spotCompareFilter {
            case .all: break
            case .consensus: allowedIDs = cmp.sharedIDsA
            case .onlyA: allowedIDs = Set(cmp.onlyInA.map(\.id))
            case .onlyB:
                sourceSpots = cmp.onlyInB
                if let runB = model.compareSpotiflowRun {
                    effectiveHidden = model.effectiveHiddenSpotChannelLabels(for: runB.dataset)
                }
            }
        }
        let filtered = sourceSpots.filter { s in
            guard scope.contains(s), s.probability >= (perCh[s.channelLabel] ?? thresh), !effectiveHidden.contains(s.channelLabel) else { return false }
            if let allowedIDs, !allowedIDs.contains(s.id) { return false }
            switch cellFilter {
            case .all: return true
            case .inCell: return s.isInsideCell
            case .outsideCell: return !s.isInsideCell
            }
        }
        let channels = b.channels
        let um = b.physicalSizeXUm
        psfEnsembleToken &+= 1
        let token = psfEnsembleToken
        isComputingPSFEnsemble = true
        Task.detached(priority: .userInitiated) {
            let ensemble = SpotPSFAnalyzer.analyzeEnsemble(
                spots: filtered,
                channels: channels,
                physicalSizeXUm: um,
                maxSpotsPerChannel: 200,
                halfRadiusPx: 7
            )
            await MainActor.run {
                guard token == psfEnsembleToken else { return }
                psfEnsemble = ensemble
                isComputingPSFEnsemble = false
                if let sel = selectedPSFChannelLabel, !ensemble.channels.contains(where: { $0.channelLabel == sel }) {
                    selectedPSFChannelLabel = nil
                }
                refreshEnsembleMeanPSFImage()
            }
        }
    }

    private func refreshEnsembleMeanPSFImage() {
        guard let ensemble = psfEnsemble, let b = model.bundle else {
            ensembleMeanPSFImage = nil
            return
        }
        let activeCh = selectedPSFChannelLabel.flatMap { lbl in ensemble.channels.first(where: { $0.channelLabel == lbl }) }
            ?? ensemble.channels.first(where: { $0.reliableCount > 0 })
            ?? ensemble.channels.first
        guard let chSum = activeCh, !chSum.meanPatch.isEmpty else {
            ensembleMeanPSFImage = nil
            return
        }
        let tint: ChannelTint = {
            if let nm = chSum.wavelengthNm, let match = b.channels.first(where: { $0.wavelengthNm == nm }) {
                return match.display.tint
            }
            if let match = b.channels.first(where: { $0.label == chSum.channelLabel }) {
                return match.display.tint
            }
            return ChannelTint(name: "Cyan", r: 0.35, g: 0.90, b: 1.0)
        }()
        if let cg = SpotPSFAnalyzer.renderMeanPSFCGImage(patch: chSum.meanPatch, patchSize: chSum.patchSize, tint: tint, pixelScale: 10) {
            ensembleMeanPSFImage = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        } else {
            ensembleMeanPSFImage = nil
        }
    }

    private func psfSizeVisualizerPane(_ ds: SpotiflowDataset) -> some View {
        let ensemble = psfEnsemble
        let fit = selectedSpotPSF
        let activeChSum: SpotPSFChannelSummary? = {
            guard let ensemble else { return nil }
            if let sel = selectedPSFChannelLabel, let match = ensemble.channels.first(where: { $0.channelLabel == sel }) {
                return match
            }
            return ensemble.channels.first(where: { $0.reliableCount > 0 }) ?? ensemble.channels.first
        }()
        let calUm = model.bundle?.physicalSizeXUm

        return ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 10) {
                    // Left Card: Selected Spot 2D Gaussian Profile (X/Y Cross-Section or Radial I(r))
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 6) {
                            Text(fit.map { "Spot #\($0.spotID) Gaussian PSF Fit" } ?? "Selected Spot PSF Fit")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(Darkroom.text)
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            HStack(spacing: 2) {
                                Button("X / Y") { psfProfileMode = 0 }
                                    .buttonStyle(DarkroomButtonStyle(compact: true, active: psfProfileMode == 0))
                                Button("Radial") { psfProfileMode = 1 }
                                    .buttonStyle(DarkroomButtonStyle(compact: true, active: psfProfileMode == 1))
                            }
                        }

                        if let fit {
                            PSFProfilePlotCanvas(fit: fit, mode: psfProfileMode)
                                .frame(height: 158)
                                .background(RoundedRectangle(cornerRadius: 7).fill(Color(hex: 0x07090D)))
                                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Darkroom.hairline))

                            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 5) {
                                let fx = fit.fwhmXNm.map { String(format: "%.2f px · %.0f nm", fit.fwhmXPx, $0) } ?? String(format: "%.2f px", fit.fwhmXPx)
                                let fy = fit.fwhmYNm.map { String(format: "%.2f px · %.0f nm", fit.fwhmYPx, $0) } ?? String(format: "%.2f px", fit.fwhmYPx)
                                let sig = fit.sigmaXYNm.map { String(format: "%.2f px · %.0f nm", fit.sigmaXYPx, $0) } ?? String(format: "%.2f px", fit.sigmaXYPx)
                                psfMiniStat("FWHM X", fx, color: psfCyan)
                                psfMiniStat("FWHM Y", fy, color: WorkbenchPalette.amber)
                                psfMiniStat("σ (iso)", sig, color: Darkroom.text)
                                psfMiniStat("Ellipticity", String(format: "%.2f×", fit.ellipticity), color: fit.ellipticity <= 1.35 ? WorkbenchPalette.emerald : WorkbenchPalette.amber)
                                psfMiniStat("Fit R²", String(format: "%.3f", fit.rSquared), color: fit.rSquared >= 0.80 ? WorkbenchPalette.emerald : (fit.rSquared >= 0.55 ? WorkbenchPalette.amber : WorkbenchPalette.red))
                                psfMiniStat("Local SNR", String(format: "%.1f", fit.snr), color: fit.snr >= 5.0 ? WorkbenchPalette.emerald : Darkroom.secondary)
                            }
                        } else {
                            Text("Select a spot in the All or Channel tab to inspect its 2D Gaussian PSF fit and cross-section.")
                                .font(.system(size: 11))
                                .foregroundStyle(Darkroom.tertiary)
                                .frame(maxWidth: .infinity, minHeight: 170, alignment: .center)
                                .multilineTextAlignment(.center)
                                .padding(12)
                        }
                    }
                    .padding(10)
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .topLeading)
                    .background(RoundedRectangle(cornerRadius: 9).fill(Darkroom.card))
                    .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Darkroom.hairline))

                    // Right Card: Population FWHM Distribution + Ensemble Mean PSF
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 6) {
                            Text("Spot Size Distribution (FWHM)")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(Darkroom.text)
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            if isComputingPSFEnsemble {
                                ProgressView().controlSize(.mini)
                            } else if let ensemble {
                                Text(verbatim: "\(ensemble.totalReliable) fitted")
                                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(psfCyan)
                            }
                            Button {
                                copyPSFSummaryTSV()
                            } label: {
                                Label("Copy TSV", systemImage: "doc.on.doc")
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true))
                            .disabled(ensemble == nil || (ensemble?.totalReliable ?? 0) == 0)
                        }

                        if let ensemble, ensemble.totalReliable > 0 {
                            PSFSizeHistogramCanvas(
                                ensemble: ensemble,
                                focusedChannel: selectedPSFChannelLabel,
                                channelColor: { lbl in
                                    let nm = ds.channels.first(where: { $0.label == lbl })?.wavelengthNm
                                    return model.spotChannelColor(wavelengthNm: nm, label: lbl)
                                }
                            )
                            .frame(height: 116)
                            .background(RoundedRectangle(cornerRadius: 7).fill(Color(hex: 0x07090D)))
                            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Darkroom.hairline))

                            HStack(spacing: 8) {
                                if let meanImg = ensembleMeanPSFImage, let chSum = activeChSum {
                                    ZStack {
                                        RoundedRectangle(cornerRadius: 7).fill(Color(hex: 0x07090D))
                                        Image(nsImage: meanImg)
                                            .resizable()
                                            .interpolation(.none)
                                            .aspectRatio(1, contentMode: .fit)
                                            .overlay {
                                                if let eFit = chSum.ensemblePatchFit, eFit.isReliable {
                                                    PSFEnsembleRingCanvas(fit: eFit, patchSize: chSum.patchSize)
                                                }
                                            }
                                            .clipShape(RoundedRectangle(cornerRadius: 6))
                                            .padding(3)
                                    }
                                    .frame(width: 78, height: 78)
                                    .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Darkroom.hairline))
                                }

                                VStack(alignment: .leading, spacing: 4) {
                                    if let chSum = activeChSum {
                                        let chCol = model.spotChannelColor(wavelengthNm: chSum.wavelengthNm, label: chSum.channelLabel)
                                        HStack(spacing: 4) {
                                            Circle().fill(chCol).frame(width: 6.5, height: 6.5)
                                            Text(verbatim: "Mean PSF · \(chSum.channelLabel)")
                                                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                                .foregroundStyle(Darkroom.text)
                                                .lineLimit(1)
                                        }
                                        let medStr: String = {
                                            if let nm = chSum.medianFWHMNm, let lo = chSum.iqrLowFWHMNm, let hi = chSum.iqrHighFWHMNm {
                                                return String(format: "Med %.0f nm (IQR %.0f–%.0f nm)", nm, lo, hi)
                                            }
                                            return String(format: "Med %.2f px (IQR %.2f–%.2f px)", chSum.medianFWHMPx, chSum.iqrLowFWHMPx, chSum.iqrHighFWHMPx)
                                        }()
                                        Text(verbatim: medStr)
                                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                                            .foregroundStyle(psfCyan)
                                        Text(verbatim: String(format: "%.2f px · σ %.2f px · ellip %.2f× · R² %.2f",
                                                              chSum.medianFWHMPx, chSum.medianSigmaPx, chSum.medianEllipticity, chSum.medianRSquared))
                                            .font(.system(size: 9.5, design: .monospaced))
                                            .foregroundStyle(Darkroom.secondary)
                                        if let eFit = chSum.ensemblePatchFit, eFit.isReliable {
                                            let ensText = eFit.fwhmXYNm.map { String(format: "Aligned mean PSF: %.2f px (%.0f nm)", eFit.fwhmXYPx, $0) }
                                                ?? String(format: "Aligned mean PSF: %.2f px", eFit.fwhmXYPx)
                                            Text(verbatim: ensText)
                                                .font(.system(size: 9.5, design: .monospaced))
                                                .foregroundStyle(Darkroom.tertiary)
                                        }
                                    }
                                }
                                Spacer(minLength: 0)
                            }
                        } else if !isComputingPSFEnsemble {
                            Text("No reliable Gaussian spot fits in the current scope/threshold.")
                                .font(.system(size: 11))
                                .foregroundStyle(Darkroom.tertiary)
                                .frame(maxWidth: .infinity, minHeight: 170, alignment: .center)
                                .multilineTextAlignment(.center)
                        }
                    }
                    .padding(10)
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .topLeading)
                    .background(RoundedRectangle(cornerRadius: 9).fill(Darkroom.card))
                    .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Darkroom.hairline))
                }

                // Per-Channel PSF Summary Table (click any row to inspect its mean PSF & histogram)
                if let ensemble, !ensemble.channels.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            Text("Channel").frame(minWidth: 96, maxWidth: .infinity, alignment: .leading)
                            Text("N").frame(width: 44, alignment: .trailing)
                            Text(calUm != nil ? "Med FWHM (nm)" : "Med FWHM (px)").frame(width: 108, alignment: .trailing)
                            Text("FWHM (px)").frame(width: 72, alignment: .trailing)
                            Text("IQR (px)").frame(width: 96, alignment: .trailing)
                            Text("Ellip.").frame(width: 52, alignment: .trailing)
                            Text("Med R²").frame(width: 52, alignment: .trailing)
                        }
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(Darkroom.tertiary)
                        .padding(.horizontal, 9).padding(.vertical, 4)

                        ForEach(ensemble.channels) { chSum in
                            let isFocused = (selectedPSFChannelLabel == chSum.channelLabel)
                                || (selectedPSFChannelLabel == nil && activeChSum?.channelLabel == chSum.channelLabel)
                            let chCol = model.spotChannelColor(wavelengthNm: chSum.wavelengthNm, label: chSum.channelLabel)
                            Button {
                                selectedPSFChannelLabel = (selectedPSFChannelLabel == chSum.channelLabel) ? nil : chSum.channelLabel
                                refreshEnsembleMeanPSFImage()
                            } label: {
                                HStack(spacing: 8) {
                                    HStack(spacing: 5) {
                                        Circle().fill(chCol).frame(width: 6.5, height: 6.5)
                                        Text(verbatim: chSum.channelLabel).lineLimit(1)
                                    }
                                    .frame(minWidth: 96, maxWidth: .infinity, alignment: .leading)
                                    .foregroundStyle(Darkroom.text)

                                    Text(verbatim: "\(chSum.reliableCount)")
                                        .frame(width: 44, alignment: .trailing)
                                        .foregroundStyle(Darkroom.secondary)

                                    Text(verbatim: chSum.medianFWHMNm.map { String(format: "%.0f nm", $0) } ?? String(format: "%.2f px", chSum.medianFWHMPx))
                                        .frame(width: 108, alignment: .trailing)
                                        .foregroundStyle(psfCyan)

                                    Text(verbatim: String(format: "%.2f", chSum.medianFWHMPx))
                                        .frame(width: 72, alignment: .trailing)
                                        .foregroundStyle(Darkroom.text)

                                    Text(verbatim: String(format: "%.2f–%.2f", chSum.iqrLowFWHMPx, chSum.iqrHighFWHMPx))
                                        .frame(width: 96, alignment: .trailing)
                                        .foregroundStyle(Darkroom.secondary)

                                    Text(verbatim: String(format: "%.2f×", chSum.medianEllipticity))
                                        .frame(width: 52, alignment: .trailing)
                                        .foregroundStyle(chSum.medianEllipticity <= 1.35 ? WorkbenchPalette.emerald : WorkbenchPalette.amber)

                                    Text(verbatim: String(format: "%.2f", chSum.medianRSquared))
                                        .frame(width: 52, alignment: .trailing)
                                        .foregroundStyle(chSum.medianRSquared >= 0.75 ? WorkbenchPalette.emerald : Darkroom.secondary)
                                }
                                .font(.system(size: 10.5, design: .monospaced))
                                .padding(.horizontal, 9).padding(.vertical, 5)
                                .background(RoundedRectangle(cornerRadius: 6).fill(isFocused ? chCol.opacity(0.14) : Darkroom.card.opacity(0.6)))
                                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(isFocused ? chCol.opacity(0.65) : Darkroom.hairline))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(8)
                    .background(RoundedRectangle(cornerRadius: 9).fill(Darkroom.sidebar.opacity(0.55)))
                    .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Darkroom.hairline))
                }
            }
        }
        .frame(maxHeight: .infinity)
    }

    private func psfMiniStat(_ label: String, _ value: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 1.5) {
            Text(verbatim: label)
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(Darkroom.tertiary)
                .lineLimit(1)
            Text(verbatim: value)
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundStyle(color)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .padding(.horizontal, 6).padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 5).fill(Darkroom.sidebar.opacity(0.75)))
    }

    private func copyPSFSummaryTSV() {
        guard let ensemble = psfEnsemble, !ensemble.channels.isEmpty else {
            model.flashStatus("No PSF fits available to copy")
            return
        }
        var lines = ["channel\tn_fitted\tmedian_fwhm_px\tiqr_low_px\tiqr_high_px\tmedian_fwhm_nm\tmedian_sigma_px\tmedian_ellipticity\tmedian_r2\tmedian_snr"]
        for ch in ensemble.channels {
            let nm = ch.medianFWHMNm.map { String(format: "%.1f", $0) } ?? ""
            lines.append(String(format: "%@\t%d\t%.3f\t%.3f\t%.3f\t%@\t%.3f\t%.3f\t%.3f\t%.2f",
                                ch.channelLabel, ch.reliableCount, ch.medianFWHMPx, ch.iqrLowFWHMPx, ch.iqrHighFWHMPx,
                                nm, ch.medianSigmaPx, ch.medianEllipticity, ch.medianRSquared, ch.medianSNR))
        }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(lines.joined(separator: "\n") + "\n", forType: .string)
        model.flashStatus("Copied PSF summary (\(ensemble.channels.count) channel(s)) as TSV")
    }

    private func recomputeColocalization(updateLoupeIfColocTab: Bool = true) {
        guard let ds = dataset, ds.channels.count >= 2 else { colocalization = nil; return }
        if colocChannelA.isEmpty || !ds.channels.contains(where: { $0.label == colocChannelA }) {
            // Prefer non-DAPI fluorescence channels (e.g. 488 & 637) as default overlap pair!
            let nonDapi = ds.channels.filter { $0.wavelengthNm != 405 }
            let pairSrc = nonDapi.count >= 2 ? nonDapi : ds.channels
            colocChannelA = pairSrc[0].label
            colocChannelB = pairSrc[1].label
        } else if colocChannelB.isEmpty || colocChannelB == colocChannelA || !ds.channels.contains(where: { $0.label == colocChannelB }) {
            colocChannelB = ds.channels.first(where: { $0.label != colocChannelA })?.label ?? ds.channels[1].label
        }
        let cellFilterMode: Int = switch model.spotCellFilter {
        case .all: 0
        case .inCell: 1
        case .outsideCell: 2
        }
        let nmA = ds.channels.first(where: { $0.label == colocChannelA })?.wavelengthNm
        let nmB = ds.channels.first(where: { $0.label == colocChannelB })?.wavelengthNm
        let c = SpotiflowReader.colocalize(
            spots: ds.spots,
            channelALabel: colocChannelA, channelANm: nmA,
            channelBLabel: colocChannelB, channelBNm: nmB,
            scope: activeScope,
            threshold: model.spotProbThreshold,
            perChannelThresholds: model.spotChannelThresholds,
            cellFilterMode: cellFilterMode,
            radiusPx: colocRadiusPx,
            physicalSizeXUm: model.bundle?.physicalSizeXUm,
            topK: 300
        )
        colocalization = c
        if model.spotColocOnlyOverlay {
            model.spotColocHighlightIDs = c.colocalizedSpotIDs
            model.spotColocPairLabels = (c.channelALabel, c.channelBLabel)
            model.invalidateSpotCaches()
        }
        if updateLoupeIfColocTab, case .colocalization = listTab {
            if selectedPairID == nil || !c.topPairs.contains(where: { $0.id == selectedPairID }) {
                selectedPairID = c.topPairs.first?.id
            }
            updateColocLoupe(for: selectedPair)
        }
    }

    private func updateColocLoupe(for pair: SpotiflowColocalizedPair?) {
        guard let pair, let b = model.bundle else { loupeImage = nil; return }
        let chA = b.channels.first { SpotiflowReader.spotMatchesChannel(pair.spotA, channel: $0) } ?? b.channels.first
        let chB = b.channels.first { SpotiflowReader.spotMatchesChannel(pair.spotB, channel: $0) } ?? b.channels.last
        guard let chA, let chB else { loupeImage = nil; return }
        if let cg = SpotiflowReader.renderDualChannelSpotLoupe(
            planeA: chA.plane, blackA: Float(chA.display.blackPoint),
            whiteA: Float(max(chA.display.whitePoint, chA.display.blackPoint + 1)), tintA: chA.display.tint,
            planeB: chB.plane, blackB: Float(chB.display.blackPoint),
            whiteB: Float(max(chB.display.whitePoint, chB.display.blackPoint + 1)), tintB: chB.display.tint,
            pair: pair, halfSizePx: 18, pixelScale: 8
        ) {
            loupeImage = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        }
    }

    private func ensureHeatmapLoaded(for spot: SpotiflowSpot, in ds: SpotiflowDataset) {
        let key = spot.channelLabel
        guard loadedHeatmaps[key] == nil, !loadingHeatmapKeys.contains(key) else { return }
        guard let url = ds.channels.first(where: { $0.label == key })?.heatmapURL
            ?? spot.wavelengthNm.flatMap({ nm in ds.channels.first(where: { $0.wavelengthNm == nm })?.heatmapURL }) else {
            return
        }
        let token = heatmapToken
        loadingHeatmapKeys.insert(key)
        isLoadingHeatmap = !loadingHeatmapKeys.isEmpty
        Task {
            let plane = await Task.detached(priority: .userInitiated) { try? TIFFReader.read(url: url) }.value
            await MainActor.run {
                guard token == heatmapToken else { return }
                loadingHeatmapKeys.remove(key)
                isLoadingHeatmap = !loadingHeatmapKeys.isEmpty
                if let plane {
                    loadedHeatmaps[key] = plane
                    updateLoupe(for: selectedSpot)
                }
            }
        }
    }

    private func updateLoupe(for spot: SpotiflowSpot?) {
        guard let spot, let b = model.bundle else {
            loupeImage = nil
            selectedSpotPSF = nil
            return
        }
        let ch = b.channels.first { SpotiflowReader.spotMatchesChannel(spot, channel: $0) } ?? b.channels.first
        guard let ch else {
            loupeImage = nil
            selectedSpotPSF = nil
            return
        }
        selectedSpotPSF = SpotPSFAnalyzer.fitSpot(
            plane: ch.plane,
            spot: spot,
            physicalSizeXUm: b.physicalSizeXUm,
            halfRadiusPx: 7
        )
        // O(1) spatial hash lookup strictly restricted to THIS spot's channel (and matching run for Run B / Layer 2..N)!
        let effThresh = model.effectiveSpotThreshold(for: spot.channelLabel)
        let isFromRunB = (scopedComparison != nil && model.spotCompareFilter == .onlyB)
            || (model.selectedSpotRunID != nil && model.selectedSpotRunID == model.compareSpotiflowRun?.id)
        let nearby: [SpotiflowSpot]
        if isFromRunB, let runB = model.compareSpotiflowRun {
            nearby = runB.dataset.spots.filter {
                $0.id != spot.id
                && abs($0.xPx - spot.xPx) <= 18 && abs($0.yPx - spot.yPx) <= 18
                && $0.probability >= effThresh
                && SpotiflowReader.spotMatchesChannel($0, channel: ch)
            }
        } else if let selRunID = model.selectedSpotRunID,
                  selRunID != model.activeSpotiflowRun?.id,
                  let otherRun = model.allSpotiflowRuns.first(where: { $0.id == selRunID }) {
            nearby = otherRun.dataset.spots.filter {
                $0.id != spot.id
                && abs($0.xPx - spot.xPx) <= 18 && abs($0.yPx - spot.yPx) <= 18
                && $0.probability >= effThresh
                && SpotiflowReader.spotMatchesChannel($0, channel: ch)
            }
        } else if let idx = model.activeSpotSpatialIndex() {
            nearby = idx.spots(inMinX: spot.xPx - 18, minY: spot.yPx - 18, maxX: spot.xPx + 18, maxY: spot.yPx + 18)
                .filter { $0.id != spot.id && $0.probability >= effThresh && SpotiflowReader.spotMatchesChannel($0, channel: ch) }
        } else {
            nearby = []
        }
        let hm = loadedHeatmaps[spot.channelLabel]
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
        guard let ds = dataset else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        let scopeSlug = activeScope.shortLabel.lowercased().replacingOccurrences(of: " ", with: "_")
        if case .psfSize = listTab, let ensemble = psfEnsemble, !ensemble.channels.isEmpty {
            panel.title = "Export PSF & Spot Size Summary CSV"
            panel.nameFieldStringValue = "spot_psf_summary_\(scopeSlug).csv"
            guard panel.runModal() == .OK, let url = panel.url else { return }
            var lines = ["channel,n_fitted,median_fwhm_px,iqr_low_px,iqr_high_px,median_fwhm_nm,median_sigma_px,median_ellipticity,median_r2,median_snr"]
            for ch in ensemble.channels {
                let nm = ch.medianFWHMNm.map { String(format: "%.1f", $0) } ?? ""
                lines.append(String(format: "%@,%d,%.3f,%.3f,%.3f,%@,%.3f,%.3f,%.3f,%.2f",
                                    ch.channelLabel, ch.reliableCount, ch.medianFWHMPx, ch.iqrLowFWHMPx, ch.iqrHighFWHMPx,
                                    nm, ch.medianSigmaPx, ch.medianEllipticity, ch.medianRSquared, ch.medianSNR))
            }
            do {
                try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
                model.flashStatus("Exported PSF summary to \(url.lastPathComponent)")
            } catch {
                model.errorMessage = "Could not export PSF CSV: \(error.localizedDescription)"
            }
            return
        }

        if case .colocalization = listTab, let coloc = colocalization {
            guard coloc.colocalizedCount > 0 else {
                model.flashStatus("No overlapping spot pairs in scope to export")
                return
            }
            let cellFilterMode: Int = switch model.spotCellFilter {
            case .all: 0
            case .inCell: 1
            case .outsideCell: 2
            }
            let nmA = ds.channels.first(where: { $0.label == coloc.channelALabel })?.wavelengthNm
            let nmB = ds.channels.first(where: { $0.label == coloc.channelBLabel })?.wavelengthNm
            let fullColoc = SpotiflowReader.colocalize(
                spots: ds.spots,
                channelALabel: coloc.channelALabel, channelANm: nmA,
                channelBLabel: coloc.channelBLabel, channelBNm: nmB,
                scope: activeScope,
                threshold: model.spotProbThreshold,
                perChannelThresholds: model.spotChannelThresholds,
                cellFilterMode: cellFilterMode,
                radiusPx: colocRadiusPx,
                physicalSizeXUm: model.bundle?.physicalSizeXUm,
                topK: Int.max
            )
            panel.title = "Export Overlapping Spot Pairs CSV"
            panel.nameFieldStringValue = "spotiflow_overlap_\(scopeSlug)_r\(String(format: "%.1f", fullColoc.radiusPx))px.csv"
            guard panel.runModal() == .OK, let url = panel.url else { return }
            var lines = ["pair_id,ch_a,x_a,y_a,prob_a,ch_b,x_b,y_b,prob_b,distance_px,distance_nm,cell_id"]
            lines.reserveCapacity(fullColoc.topPairs.count + 1)
            for p in fullColoc.topPairs {
                let nm = p.distanceNm.map { String(format: "%.1f", $0) } ?? ""
                let cid = p.cellID.map(String.init) ?? "0"
                lines.append(String(format: "%d,%@,%.3f,%.3f,%.4f,%@,%.3f,%.3f,%.4f,%.3f,%@,%@",
                                    p.id, p.spotA.channelLabel, p.spotA.xPx, p.spotA.yPx, p.spotA.probability,
                                    p.spotB.channelLabel, p.spotB.xPx, p.spotB.yPx, p.spotB.probability,
                                    p.distancePx, nm, cid))
            }
            do {
                try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
                model.flashStatus("Exported \(Fmt.grouped(fullColoc.topPairs.count)) overlapping pairs to \(url.lastPathComponent)")
            } catch {
                model.errorMessage = "Could not export overlap CSV: \(error.localizedDescription)"
            }
            return
        }

        let hidden = model.effectiveHiddenSpotChannelLabels(for: ds)
        let scope = activeScope
        let thresh = model.spotProbThreshold
        let perCh = model.spotChannelThresholds
        let cellFilter = model.spotCellFilter
        let focusChannel: String? = { if case .channel(let lbl) = listTab { return lbl }; return nil }()
        var sourceSpots = ds.spots
        var effectiveHidden = hidden
        var allowedIDs: Set<Int>? = nil
        if let cmp = scopedComparison {
            switch model.spotCompareFilter {
            case .all: break
            case .consensus: allowedIDs = cmp.sharedIDsA
            case .onlyA: allowedIDs = Set(cmp.onlyInA.map(\.id))
            case .onlyB:
                sourceSpots = cmp.onlyInB
                if let runB = model.compareSpotiflowRun {
                    effectiveHidden = model.effectiveHiddenSpotChannelLabels(for: runB.dataset)
                }
            }
        }
        let exportSpots = sourceSpots.filter { s in
            guard scope.contains(s), s.probability >= (perCh[s.channelLabel] ?? thresh), !effectiveHidden.contains(s.channelLabel) else { return false }
            if let focusChannel, s.channelLabel != focusChannel { return false }
            if let allowedIDs, !allowedIDs.contains(s.id) { return false }
            switch cellFilter {
            case .all: return true
            case .inCell: return s.isInsideCell
            case .outsideCell: return !s.isInsideCell
            }
        }
        guard !exportSpots.isEmpty else {
            model.flashStatus("No spots passing current filter in scope to export")
            return
        }
        panel.title = "Export Scoped Spotiflow CSV"
        let tabTag: String = {
            if case .channel(let lbl) = listTab { return "_\(lbl.replacingOccurrences(of: " ", with: ""))" }
            return ""
        }()
        panel.nameFieldStringValue = "spotiflow_\(scopeSlug)\(tabTag)_p\(Int((model.spotProbThreshold * 100).rounded())).csv"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try SpotiflowReader.exportFilteredCSV(spots: exportSpots, to: url)
            model.flashStatus("Exported \(Fmt.grouped(exportSpots.count)) spots to \(url.lastPathComponent)")
        } catch {
            model.errorMessage = "Could not export spots CSV: \(error.localizedDescription)"
        }
    }

    private func copyFilteredSpotsTSV() {
        if case .psfSize = listTab {
            copyPSFSummaryTSV()
            return
        }
        guard let ds = dataset else { return }
        let scope = activeScope
        let thresh = model.spotProbThreshold
        let perCh = model.spotChannelThresholds
        let hidden = model.effectiveHiddenSpotChannelLabels(for: ds)
        let cellFilter = model.spotCellFilter
        let focusChannel: String? = { if case .channel(let lbl) = listTab { return lbl }; return nil }()
        var sourceSpots = ds.spots
        var effectiveHidden = hidden
        var allowedIDs: Set<Int>? = nil
        if let cmp = scopedComparison {
            switch model.spotCompareFilter {
            case .all: break
            case .consensus: allowedIDs = cmp.sharedIDsA
            case .onlyA: allowedIDs = Set(cmp.onlyInA.map(\.id))
            case .onlyB:
                sourceSpots = cmp.onlyInB
                if let runB = model.compareSpotiflowRun {
                    effectiveHidden = model.effectiveHiddenSpotChannelLabels(for: runB.dataset)
                }
            }
        }
        let filtered = sourceSpots.filter { s in
            guard scope.contains(s), s.probability >= (perCh[s.channelLabel] ?? thresh), !effectiveHidden.contains(s.channelLabel) else { return false }
            if let focusChannel, s.channelLabel != focusChannel { return false }
            if let allowedIDs, !allowedIDs.contains(s.id) { return false }
            switch cellFilter {
            case .all: return true
            case .inCell: return s.isInsideCell
            case .outsideCell: return !s.isInsideCell
            }
        }
        guard !filtered.isEmpty else {
            model.flashStatus("No filtered spots in scope to copy")
            return
        }
        var lines = ["id\tx_px\ty_px\tprobability\tpeak_uint16\tchannel\tcell_id"]
        lines.reserveCapacity(filtered.count + 1)
        for s in filtered {
            let cid = s.cellID.map(String.init) ?? ""
            let peak = s.peakIntensity.map(String.init) ?? ""
            lines.append(String(format: "%d\t%.3f\t%.3f\t%.5f\t%@\t%@\t%@",
                                s.id, s.xPx, s.yPx, s.probability, peak, s.channelLabel, cid))
        }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(lines.joined(separator: "\n") + "\n", forType: .string)
        model.flashStatus("Copied \(Fmt.grouped(filtered.count)) filtered spots (TSV) to clipboard")
    }
}

private struct ProbabilityHistogramView: View {
    let bins: [Int]
    let threshold: Double

    var body: some View {
        Canvas { ctx, size in
            let binCount = max(1, bins.count)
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
                    with: .color(active ? WorkbenchPalette.emerald.opacity(0.82) : Color.white.opacity(0.16))
                )
            }

            let tx = padX + CGFloat(min(max(threshold, 0), 1)) * chartW
            var line = Path()
            line.move(to: CGPoint(x: tx, y: 4))
            line.addLine(to: CGPoint(x: tx, y: size.height - 4))
            ctx.stroke(line, with: .color(WorkbenchPalette.gold), lineWidth: 1.6)
        }
    }
}

// MARK: - PSF Visualizers (FWHM Loupe Ring, X/Y + Radial Gaussian Fit Plot, Population FWHM Histogram)

private struct PSFLoupeOverlayCanvas: View {
    let fit: SpotPSFFit
    let spot: SpotiflowSpot
    let halfSizePx: Int

    var body: some View {
        Canvas { ctx, size in
            let spanPx = CGFloat(2 * halfSizePx + 1)
            let pxToPtX = size.width / spanPx
            let pxToPtY = size.height / spanPx
            let dx = CGFloat(fit.centerX - spot.xPx)
            let dy = CGFloat(fit.centerY - spot.yPx)
            let cx = (CGFloat(halfSizePx) + 0.5 + dx) * pxToPtX
            let cy = (CGFloat(halfSizePx) + 0.5 + dy) * pxToPtY
            let rx = max(3.0, CGFloat(fit.fwhmMajorPx * 0.5) * pxToPtX)
            let ry = max(3.0, CGFloat(fit.fwhmMinorPx * 0.5) * pxToPtY)

            ctx.drawLayer { layer in
                layer.translateBy(x: cx, y: cy)
                layer.rotate(by: Angle(radians: fit.thetaRad))
                let ellipseRect = CGRect(x: -rx, y: -ry, width: rx * 2, height: ry * 2)
                layer.stroke(
                    Path(ellipseIn: ellipseRect),
                    with: .color(psfCyan.opacity(0.92)),
                    style: StrokeStyle(lineWidth: 1.35, dash: [4, 2.5])
                )
                // Principal FWHM axes ticks
                var axes = Path()
                axes.move(to: CGPoint(x: -rx, y: 0))
                axes.addLine(to: CGPoint(x: rx, y: 0))
                axes.move(to: CGPoint(x: 0, y: -ry))
                axes.addLine(to: CGPoint(x: 0, y: ry))
                layer.stroke(axes, with: .color(psfCyan.opacity(0.35)), lineWidth: 0.8)
            }
        }
    }
}

private struct PSFEnsembleRingCanvas: View {
    let fit: SpotPSFFit
    let patchSize: Int

    var body: some View {
        Canvas { ctx, size in
            let spanPx = CGFloat(max(1, patchSize))
            let scale = min(size.width, size.height) / spanPx
            let cx = size.width * 0.5
            let cy = size.height * 0.5
            let rx = max(3.0, CGFloat(fit.fwhmMajorPx * 0.5) * scale)
            let ry = max(3.0, CGFloat(fit.fwhmMinorPx * 0.5) * scale)
            ctx.drawLayer { layer in
                layer.translateBy(x: cx, y: cy)
                layer.rotate(by: Angle(radians: fit.thetaRad))
                layer.stroke(
                    Path(ellipseIn: CGRect(x: -rx, y: -ry, width: rx * 2, height: ry * 2)),
                    with: .color(psfCyan.opacity(0.9)),
                    style: StrokeStyle(lineWidth: 1.2, dash: [3, 2])
                )
            }
        }
    }
}

private struct PSFProfilePlotCanvas: View {
    let fit: SpotPSFFit
    let mode: Int // 0 = X / Y, 1 = Radial

    var body: some View {
        Canvas { ctx, size in
            let padL: CGFloat = 10
            let padR: CGFloat = 10
            let padT: CGFloat = 18
            let padB: CGFloat = 20
            let w = max(1, size.width - padL - padR)
            let h = max(1, size.height - padT - padB)

            let allY: [Double] = mode == 0
                ? (fit.xProfileRaw + fit.yProfileRaw + fit.xProfileFit + fit.yProfileFit)
                : (fit.radialRaw + fit.radialFit)
            let minY = min(fit.background, allY.min() ?? 0)
            let maxY = max(minY + 1.0, (allY.max() ?? (fit.background + fit.amplitude)) * 1.04)
            let spanY = max(1e-6, maxY - minY)

            func yPt(_ v: Double) -> CGFloat {
                padT + h * CGFloat(1.0 - max(0.0, min(1.0, (v - minY) / spanY)))
            }

            // Subtle horizontal gridlines & background baseline
            for frac in [0.25, 0.5, 0.75] {
                let gy = padT + h * CGFloat(frac)
                var gPath = Path()
                gPath.move(to: CGPoint(x: padL, y: gy))
                gPath.addLine(to: CGPoint(x: padL + w, y: gy))
                ctx.stroke(gPath, with: .color(Color.white.opacity(0.06)), lineWidth: 0.7)
            }
            let bgY = yPt(fit.background)
            var bgLine = Path()
            bgLine.move(to: CGPoint(x: padL, y: bgY))
            bgLine.addLine(to: CGPoint(x: padL + w, y: bgY))
            ctx.stroke(bgLine, with: .color(Color.white.opacity(0.18)), style: StrokeStyle(lineWidth: 0.8, dash: [3, 3]))

            if mode == 0 {
                let r = Double(max(1, fit.halfRadiusPx))
                func xPt(_ off: Double) -> CGFloat {
                    padL + w * CGFloat((off + r) / (2.0 * r))
                }
                // Center axis line
                let cx = xPt(0)
                var cPath = Path()
                cPath.move(to: CGPoint(x: cx, y: padT))
                cPath.addLine(to: CGPoint(x: cx, y: padT + h))
                ctx.stroke(cPath, with: .color(Color.white.opacity(0.1)), lineWidth: 0.7)

                // Smooth fitted Gaussian curves
                var xCurve = Path()
                var yCurve = Path()
                for i in fit.curveOffsetsPx.indices {
                    let xp = xPt(fit.curveOffsetsPx[i])
                    let pX = CGPoint(x: xp, y: yPt(fit.xProfileFit[i]))
                    let pY = CGPoint(x: xp, y: yPt(fit.yProfileFit[i]))
                    if i == 0 {
                        xCurve.move(to: pX)
                        yCurve.move(to: pY)
                    } else {
                        xCurve.addLine(to: pX)
                        yCurve.addLine(to: pY)
                    }
                }
                ctx.stroke(yCurve, with: .color(WorkbenchPalette.amber.opacity(0.88)), lineWidth: 1.5)
                ctx.stroke(xCurve, with: .color(psfCyan.opacity(0.95)), lineWidth: 1.6)

                // Raw measured points along X and Y
                for i in fit.profileOffsetsPx.indices {
                    let xp = xPt(fit.profileOffsetsPx[i])
                    let dotY = CGRect(x: xp - 2.0, y: yPt(fit.yProfileRaw[i]) - 2.0, width: 4.0, height: 4.0)
                    let dotX = CGRect(x: xp - 2.2, y: yPt(fit.xProfileRaw[i]) - 2.2, width: 4.4, height: 4.4)
                    ctx.fill(Path(ellipseIn: dotY), with: .color(WorkbenchPalette.amber.opacity(0.85)))
                    ctx.fill(Path(ellipseIn: dotX), with: .color(psfCyan))
                }

                // Annotated FWHM span bar at half maximum (B + 0.5 * A)
                let halfMaxY = yPt(fit.background + 0.5 * fit.amplitude)
                let xLeft = xPt(-fit.fwhmXPx * 0.5)
                let xRight = xPt(fit.fwhmXPx * 0.5)
                var fwhmBar = Path()
                fwhmBar.move(to: CGPoint(x: xLeft, y: halfMaxY))
                fwhmBar.addLine(to: CGPoint(x: xRight, y: halfMaxY))
                fwhmBar.move(to: CGPoint(x: xLeft, y: halfMaxY - 3.5))
                fwhmBar.addLine(to: CGPoint(x: xLeft, y: halfMaxY + 3.5))
                fwhmBar.move(to: CGPoint(x: xRight, y: halfMaxY - 3.5))
                fwhmBar.addLine(to: CGPoint(x: xRight, y: halfMaxY + 3.5))
                ctx.stroke(fwhmBar, with: .color(Color.white.opacity(0.88)), lineWidth: 1.1)

                // Legend & axis ticks
                ctx.draw(
                    Text("— X   — Y").font(.system(size: 8.5, weight: .bold, design: .monospaced)).foregroundStyle(Darkroom.secondary),
                    at: CGPoint(x: padL + 36, y: 9)
                )
                let fwhmBadge = fit.fwhmXYNm.map { String(format: "FWHM %.2f px (%.0f nm)", fit.fwhmXYPx, $0) }
                    ?? String(format: "FWHM %.2f px", fit.fwhmXYPx)
                ctx.draw(
                    Text(fwhmBadge).font(.system(size: 8.5, weight: .bold, design: .monospaced)).foregroundStyle(psfCyan),
                    at: CGPoint(x: size.width - padR - 64, y: 9)
                )
                ctx.draw(Text("-\(fit.halfRadiusPx) px").font(.system(size: 8, design: .monospaced)).foregroundStyle(Darkroom.tertiary), at: CGPoint(x: padL + 16, y: size.height - 9))
                ctx.draw(Text("0").font(.system(size: 8, design: .monospaced)).foregroundStyle(Darkroom.tertiary), at: CGPoint(x: cx, y: size.height - 9))
                ctx.draw(Text("+\(fit.halfRadiusPx) px").font(.system(size: 8, design: .monospaced)).foregroundStyle(Darkroom.tertiary), at: CGPoint(x: size.width - padR - 16, y: size.height - 9))
            } else {
                let maxR = max(1.0, fit.radialOffsetsPx.last ?? Double(fit.halfRadiusPx))
                func xPt(_ rad: Double) -> CGFloat {
                    padL + w * CGFloat(rad / maxR)
                }
                var radCurve = Path()
                for i in fit.radialOffsetsPx.indices {
                    let pt = CGPoint(x: xPt(fit.radialOffsetsPx[i]), y: yPt(fit.radialFit[i]))
                    if i == 0 { radCurve.move(to: pt) } else { radCurve.addLine(to: pt) }
                }
                ctx.stroke(radCurve, with: .color(WorkbenchPalette.emerald.opacity(0.95)), lineWidth: 1.7)
                for i in fit.radialOffsetsPx.indices {
                    let pt = CGPoint(x: xPt(fit.radialOffsetsPx[i]), y: yPt(fit.radialRaw[i]))
                    ctx.fill(Path(ellipseIn: CGRect(x: pt.x - 2.3, y: pt.y - 2.3, width: 4.6, height: 4.6)), with: .color(psfCyan))
                }
                // Half-width at half-maximum marker (r = FWHM / 2)
                let hwhmX = xPt(fit.fwhmXYPx * 0.5)
                let halfMaxY = yPt(fit.background + 0.5 * fit.amplitude)
                var hwhmPath = Path()
                hwhmPath.move(to: CGPoint(x: padL, y: halfMaxY))
                hwhmPath.addLine(to: CGPoint(x: hwhmX, y: halfMaxY))
                hwhmPath.addLine(to: CGPoint(x: hwhmX, y: padT + h))
                ctx.stroke(hwhmPath, with: .color(Color.white.opacity(0.7)), style: StrokeStyle(lineWidth: 1.0, dash: [3, 2]))

                ctx.draw(
                    Text("Radial I(r) + Fit").font(.system(size: 8.5, weight: .bold, design: .monospaced)).foregroundStyle(WorkbenchPalette.emerald),
                    at: CGPoint(x: padL + 54, y: 9)
                )
                let hwhmLabel = fit.fwhmXYNm.map { String(format: "r½ = %.2f px (%.0f nm)", fit.fwhmXYPx * 0.5, $0 * 0.5) }
                    ?? String(format: "r½ = %.2f px", fit.fwhmXYPx * 0.5)
                ctx.draw(
                    Text(hwhmLabel).font(.system(size: 8.5, weight: .bold, design: .monospaced)).foregroundStyle(psfCyan),
                    at: CGPoint(x: size.width - padR - 64, y: 9)
                )
                ctx.draw(Text("0 px").font(.system(size: 8, design: .monospaced)).foregroundStyle(Darkroom.tertiary), at: CGPoint(x: padL + 14, y: size.height - 9))
                ctx.draw(Text(String(format: "%.1f px", maxR)).font(.system(size: 8, design: .monospaced)).foregroundStyle(Darkroom.tertiary), at: CGPoint(x: size.width - padR - 18, y: size.height - 9))
            }
        }
    }
}

private struct PSFSizeHistogramCanvas: View {
    let ensemble: SpotPSFEnsembleSummary
    let focusedChannel: String?
    let channelColor: (String) -> Color

    var body: some View {
        Canvas { ctx, size in
            let bins: [Int]
            let barColor: Color
            let medPx: Double
            let iqrLowPx: Double
            let iqrHighPx: Double

            if let focusedChannel,
               let chHist = ensemble.perChannelHistograms[focusedChannel],
               let chSum = ensemble.channels.first(where: { $0.channelLabel == focusedChannel }) {
                bins = chHist
                barColor = channelColor(focusedChannel)
                medPx = chSum.medianFWHMPx
                iqrLowPx = chSum.iqrLowFWHMPx
                iqrHighPx = chSum.iqrHighFWHMPx
            } else {
                bins = ensemble.overallHistogram
                barColor = psfCyan
                medPx = ensemble.overallMedianFWHMPx
                iqrLowPx = ensemble.overallIQRLowFWHMPx
                iqrHighPx = ensemble.overallIQRHighFWHMPx
            }

            let binCount = max(1, bins.count)
            let maxCount = max(1, bins.max() ?? 1)
            let padL: CGFloat = 10
            let padR: CGFloat = 10
            let padT: CGFloat = 14
            let padB: CGFloat = 18
            let chartW = max(1, size.width - padL - padR)
            let chartH = max(1, size.height - padT - padB)
            let span = max(1e-6, ensemble.histMaxPx - ensemble.histMinPx)

            func xForPx(_ v: Double) -> CGFloat {
                padL + CGFloat(max(0.0, min(1.0, (v - ensemble.histMinPx) / span))) * chartW
            }

            // IQR shading band
            let xLo = xForPx(iqrLowPx)
            let xHi = xForPx(iqrHighPx)
            if xHi > xLo {
                ctx.fill(
                    Path(CGRect(x: xLo, y: padT, width: xHi - xLo, height: chartH)),
                    with: .color(barColor.opacity(0.14))
                )
            }

            // Histogram bars
            let barW = chartW / CGFloat(binCount)
            for i in 0..<binCount {
                let frac = CGFloat(bins[i]) / CGFloat(maxCount)
                let bh = max(frac > 0 ? 2 : 0, frac * chartH)
                let rect = CGRect(x: padL + CGFloat(i) * barW + 1, y: padT + chartH - bh, width: max(1, barW - 2), height: bh)
                ctx.fill(Path(roundedRect: rect, cornerRadius: 1.5), with: .color(barColor.opacity(0.84)))
            }

            // Median FWHM line
            let xMed = xForPx(medPx)
            var medLine = Path()
            medLine.move(to: CGPoint(x: xMed, y: padT - 2))
            medLine.addLine(to: CGPoint(x: xMed, y: padT + chartH))
            ctx.stroke(medLine, with: .color(WorkbenchPalette.gold), lineWidth: 1.6)

            // Axis labels (nm when calibrated, px otherwise)
            let minLabel: String
            let medLabel: String
            let maxLabel: String
            if let um = ensemble.physicalSizeXUm, um > 0 {
                minLabel = String(format: "%.0f nm", ensemble.histMinPx * um * 1000.0)
                medLabel = String(format: "med %.0f nm", medPx * um * 1000.0)
                maxLabel = String(format: "%.0f nm", ensemble.histMaxPx * um * 1000.0)
            } else {
                minLabel = String(format: "%.1f px", ensemble.histMinPx)
                medLabel = String(format: "med %.2f px", medPx)
                maxLabel = String(format: "%.1f px", ensemble.histMaxPx)
            }
            ctx.draw(Text(medLabel).font(.system(size: 8.5, weight: .bold, design: .monospaced)).foregroundStyle(WorkbenchPalette.gold), at: CGPoint(x: min(max(xMed, padL + 36), size.width - padR - 36), y: 7))
            ctx.draw(Text(minLabel).font(.system(size: 8, design: .monospaced)).foregroundStyle(Darkroom.tertiary), at: CGPoint(x: padL + 20, y: size.height - 8))
            ctx.draw(Text(maxLabel).font(.system(size: 8, design: .monospaced)).foregroundStyle(Darkroom.tertiary), at: CGPoint(x: size.width - padR - 22, y: size.height - 8))
        }
    }
}
