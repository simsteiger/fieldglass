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
        let hoveredID = model.hoveredSpotID
        let tiles = model.renderTiles
        let markerStyle = model.spotMarkerStyle
        let activeRunID = model.activeSpotiflowRun?.id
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
                            if spot.id == selectedID { selectedSpot = spot; continue }
                            if spot.id == hoveredID { hoveredSpot = spot }
                            let isShared = cmp.sharedIDsA.contains(spot.id)
                            if isShared && !showConsensus { continue }
                            if !isShared && !showOnlyA { continue }
                            let vx = ox + CGFloat(spot.xPx + 0.5) * pxScale
                            let vy = oy + CGFloat(spot.yPx + 0.5) * pxScale
                            guard claimCell(vx: vx, vy: vy) else { continue }
                            if isShared { addMarker(to: &sharedPath, x: vx, y: vy, denseDot: denseDotMode) }
                            else { addMarker(to: &onlyAPath, x: vx, y: vy, denseDot: denseDotMode) }
                        }
                        if showOnlyB {
                            for spot in cmp.onlyInB {
                                guard matchesTile(spot) else { continue }
                                if spot.id == selectedID { selectedSpot = spot; continue }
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
                            let isActiveLayer = (entry.run.id == activeRunID)
                            for spot in layerSpots {
                                guard matchesTile(spot) else { continue }
                                if spot.id == selectedID && (isActiveLayer || selectedSpot == nil) {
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
    @ViewState private var showPerChannelPopover = false
    @ViewState private var showLayersPopover = false

    var body: some View {
        let maxRibbonWidth = max(280, model.viewportPixelSize.width / max(model.backingScale, 0.5) - 24)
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
                .help("Switch active spot layer, toggle visibility, or open Spots Manager (⇧⌘O)")
                .popover(isPresented: $showLayersPopover, arrowEdge: .bottom) {
                    spotLayersPickerPopover(runs: runs)
                }
            } else {
                Button { model.openSpotManager() } label: {
                    Label("Layers", systemImage: "square.stack.3d.up")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showSpotManager))
                .help("Open Spots & RS-FISH Manager (⇧⌘O)")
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
                    if let sp = dataset.spots.first(where: { $0.id == sid }) {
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
                .help("Inspect clicked Spot #\(sid) and its local neighborhood")
            }
            Button { model.openSpotiflowInvestigator() } label: {
                Label("Spot Inspector", systemImage: "scope")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
            .help("Open Spot Inspector scoped to selected cell, ROI box, or current view (⌥⌘O)")
            Button { model.toggleSpots() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 8.5, weight: .bold))
            }
            .buttonStyle(.plain)
            .foregroundStyle(Darkroom.secondary)
            .help("Hide Spotiflow overlay (O)")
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
                    model.openSpotManager()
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

enum SpotInvestigatorTab: Equatable, Hashable {
    case all
    case channel(String)
    case colocalization
}

struct SpotiflowInvestigatorView: View {
    let model: AppModel

    @ViewState private var summary: SpotiflowAnalyticsSummary?
    @ViewState private var listTab: SpotInvestigatorTab = .all
    @ViewState private var selectedSpotID: Int?
    @ViewState private var selectedPairID: Int?
    @ViewState private var colocChannelA: String = ""
    @ViewState private var colocChannelB: String = ""
    @ViewState private var colocRadiusPx: Double = 2.5
    @ViewState private var colocalization: SpotiflowColocalizationSummary?
    @ViewState private var loupeImage: NSImage?
    @ViewState private var scopeCropImage: NSImage?
    @ViewState private var scopeCropRect: ExportCropRect?
    @ViewState private var scopeCropToken = 0
    @ViewState private var showScopeRings = true
    @ViewState private var heatmapAlpha: Double = 0.0
    @ViewState private var loadedHeatmaps: [Int: TIFFPlane] = [:]
    @ViewState private var isLoadingHeatmap = false
    @ViewState private var heatmapToken = 0
    @ViewState private var sortMode: SpotiflowReader.SpotSortMode = .probabilityDesc
    @ViewState private var scopedComparison: SpotiflowComparison?
    @ViewState private var showExportPopover = false
    @ViewState private var showColocChAPopover = false
    @ViewState private var showColocChBPopover = false
    @ViewState private var displayRefreshToken = 0

    private var dataset: SpotiflowDataset? { model.effectiveSpotiflow }
    private var activeScope: SpotInvestigationScope { model.spotInvestigationScope }

    private var selectedPair: SpotiflowColocalizedPair? {
        guard case .colocalization = listTab, let coloc = colocalization else { return nil }
        if let id = selectedPairID, let p = coloc.topPairs.first(where: { $0.id == id }) { return p }
        return coloc.topPairs.first
    }

    private var selectedSpot: SpotiflowSpot? {
        guard let sum = summary else { return nil }
        if let id = selectedSpotID, let s = sum.topSpots.first(where: { $0.id == id }) { return s }
        return sum.topSpots.first
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Rectangle().fill(Darkroom.hairline).frame(height: 1)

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
                        .frame(minWidth: 620, maxWidth: .infinity, maxHeight: .infinity)
                        .background(Darkroom.canvas)
                }
            } else {
                emptyState
            }
        }
        .frame(minWidth: 980, maxWidth: .infinity, minHeight: 660, maxHeight: .infinity)
        .background(Darkroom.canvas)
        .preferredColorScheme(.dark)
        .onAppear {
            selectedSpotID = model.selectedSpotID
            recomputeAnalytics()
        }
        .onChange(of: model.activeSpotiflowRun?.id) { _, _ in
            heatmapToken += 1
            loadedHeatmaps = [:]
            heatmapAlpha = 0
            selectedSpotID = nil
            recomputeAnalytics()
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

            Button {
                model.openSpotManager()
            } label: {
                Label("Spot Layers…", systemImage: "square.stack.3d.up")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showSpotManager))
            .help("Manage, detect, or import spot layers in Spots Manager (⇧⌘O)")

            if model.canOpenZOrtho {
                Button {
                    model.openZOrthoForScope(activeScope)
                } label: {
                    Label("3D Z-View", systemImage: "cube")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .help("Inspect this cell / region / spot in 3D orthogonal XY/XZ/YZ from the original .ims or Z-stack")
            }

            if dataset != nil {
                Button { copyFilteredSpotsTSV() } label: {
                    Label("Copy TSV", systemImage: "doc.on.doc")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .help("Copy currently filtered spots in scope to clipboard as TSV (paste into Excel / Prism / R)")
            }

            Button {
                showExportPopover.toggle()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "square.and.arrow.up")
                    Text("Export")
                    Image(systemName: "chevron.down").font(.system(size: 7.5, weight: .bold))
                }
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, active: showExportPopover))
            .disabled(model.bundle == nil)
            .help("Export Spotiflow CSV, RS-FISH CSV, or measurements folder")
            .popover(isPresented: $showExportPopover, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 5) {
                    if dataset != nil {
                        Button {
                            showExportPopover = false
                            exportCSV()
                        } label: {
                            Label(listTab == .colocalization ? "Overlap Pairs CSV…" : "Spotiflow CSV…", systemImage: "tablecells")
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true))

                        if let run = model.activeSpotiflowRun {
                            Button {
                                showExportPopover = false
                                model.exportSpotLayerRSFishCSV(run.id)
                            } label: {
                                Label("RS-FISH CSV…", systemImage: "doc.text")
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true))
                        }
                    }
                    Button {
                        showExportPopover = false
                        ExportDataBridge.presentDataBundleFolderExport(model: model)
                    } label: {
                        Label("Export Measurements…", systemImage: "folder.badge.plus")
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .disabled(model.bundle == nil)
                }
                .padding(8)
                .frame(width: 210)
                .background(Darkroom.card)
            }

            Button("Done") { model.closeSubwindow(.spotiflowInvestigator) }
                .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                .keyboardShortcut(.cancelAction)
                .help("Close Spot Inspector (Esc)")
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(Darkroom.sidebar)
    }

    // MARK: - Spatial Scope Selector Bar (Cell / ROI Box / Spot / Current View / Full Image)

    private func scopeBar(_ ds: SpotiflowDataset) -> some View {
        HStack(spacing: 6) {
            Text("SCOPE")
                .font(.system(size: 9.5, weight: .bold, design: .rounded))
                .tracking(0.8)
                .foregroundStyle(Darkroom.tertiary)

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

                    if let sid = model.selectedSpotID, let sp = ds.spots.first(where: { $0.id == sid }) {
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
                .help("Scope immediately to the densest 128×128 px spot hotspot")
            }

            Button {
                model.bringMainWindowToFront()
                model.showSpotiflowOverlay = true
                model.toggleSpotROIMode(autoOpenInvestigator: true)
            } label: {
                Label("Pick Region…", systemImage: "rectangle.dashed.badge.record")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
            .help("Focus the main image and drag a box (or click a cell/spot) to update this investigator")
        }
        .padding(.horizontal, 14).padding(.vertical, 7)
        .background(Darkroom.card.opacity(0.65))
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
                        Button("Manage…") {
                            model.openSpotManager()
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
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
            HStack(spacing: 4) {
                Text(verbatim: "PROBABILITY (\(activeScope.shortLabel.uppercased()))")
                    .font(.system(size: 9.5, weight: .bold, design: .rounded))
                    .tracking(0.6)
                    .foregroundStyle(Darkroom.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                let focusThreshold: Double = {
                    if case .channel(let lbl) = listTab { return model.effectiveSpotThreshold(for: lbl) }
                    return model.spotProbThreshold
                }()
                Text(verbatim: model.hasCustomPerChannelSpotThresholds && listTab == .all
                     ? "per-ch p"
                     : String(format: "p ≥ %.2f", focusThreshold))
                    .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(model.hasCustomPerChannelSpotThresholds && listTab == .all ? Darkroom.amber : WorkbenchPalette.emerald)
            }

            let activeHistThreshold: Double = {
                if case .channel(let lbl) = listTab { return model.effectiveSpotThreshold(for: lbl) }
                return model.spotProbThreshold
            }()
            ProbabilityHistogramView(bins: sum?.probabilityBins ?? Array(repeating: 0, count: 32), threshold: activeHistThreshold)
                .frame(height: 80)
                .background(RoundedRectangle(cornerRadius: 8).fill(Darkroom.canvas))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Darkroom.hairline))

            HStack(spacing: 6) {
                Text("0.00").font(.system(size: 9, design: .monospaced)).foregroundStyle(Darkroom.tertiary)
                Slider(
                    value: Binding(
                        get: {
                            if case .channel(let lbl) = listTab { return model.effectiveSpotThreshold(for: lbl) }
                            return model.spotProbThreshold
                        },
                        set: { v in
                            if case .channel(let lbl) = listTab {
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
        let isColocTab = (listTab == .colocalization)

        return VStack(alignment: .leading, spacing: 10) {
            // Top Inspector Card: Fluid GeometryReader ensures ROI Map + 8× PSF Loupe + Spot Metrics NEVER clip at any width!
            GeometryReader { cardGeo in
                let innerW = max(560, cardGeo.size.width - 20)
                let previewSide = min(232.0, max(164.0, floor((innerW - 268.0) * 0.5)))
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
                            HStack {
                                Text(isColocTab ? "8× DUAL PSF" : "8× PSF LOUPE")
                                    .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                                    .foregroundStyle(WorkbenchPalette.gold)
                                    .padding(.horizontal, 5).padding(.vertical, 2)
                                    .background(Capsule().fill(Color.black.opacity(0.76)))
                                Spacer()
                            }
                            Spacer()
                        }
                        .padding(7)
                        .allowsHitTesting(false)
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
                                spotMetric("Subpixel X", String(format: "%.2f px", s.xPx), color: Darkroom.text)
                                spotMetric("Subpixel Y", String(format: "%.2f px", s.yPx), color: Darkroom.text)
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
                    .frame(minWidth: 230, maxWidth: .infinity, maxHeight: previewSide, alignment: .topLeading)
                }
                .padding(10)
                .frame(width: cardGeo.size.width, height: cardGeo.size.height, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 10).fill(Darkroom.card))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Darkroom.hairline))
            }
            .frame(height: 252)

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

                if !isColocTab {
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

            if isColocTab, ds.channels.count >= 2 {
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

                if let coloc, coloc.colocalizedCount > 0 {
                    Button {
                        if model.spotColocOnlyOverlay {
                            model.spotColocOnlyOverlay = false
                            model.spotColocHighlightIDs = []
                            model.spotColocPairLabels = nil
                        } else {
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

    private func recomputeAnalytics() {
        guard let ds = dataset else { summary = nil; loupeImage = nil; return }
        let hidden = model.effectiveHiddenSpotChannelLabels(for: ds)
        let cellFilterMode: Int = switch model.spotCellFilter {
        case .all: 0
        case .inCell: 1
        case .outsideCell: 2
        }

        // Scoped multi-run comparison (runs only on scoped spots so even 110k stitches compare in milliseconds!)
        var sourceSpots = ds.spots
        var allowedIDs: Set<Int>? = nil
        if let runA = model.activeSpotiflowRun, let runB = model.compareSpotiflowRun {
            let scope = activeScope
            let thresh = model.spotProbThreshold
            let perCh = model.spotChannelThresholds
            let spotsA = runA.dataset.spots.filter { s in
                scope.contains(s) && s.probability >= (perCh[s.channelLabel] ?? thresh) && !hidden.contains(s.channelLabel) &&
                (cellFilterMode == 0 || (cellFilterMode == 1 ? s.isInsideCell : !s.isInsideCell))
            }
            let spotsB = runB.dataset.spots.filter { s in
                scope.contains(s) && s.probability >= (perCh[s.channelLabel] ?? thresh) && !hidden.contains(s.channelLabel) &&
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
            case .onlyB: sourceSpots = cmp.onlyInB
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
            hiddenChannelLabels: hidden,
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
        guard let nm = spot.wavelengthNm, loadedHeatmaps[nm] == nil,
              let url = ds.channels.first(where: { $0.wavelengthNm == nm })?.heatmapURL else { return }
        heatmapToken += 1
        let token = heatmapToken
        isLoadingHeatmap = true
        Task {
            let plane = await Task.detached(priority: .userInitiated) { try? TIFFReader.read(url: url) }.value
            await MainActor.run {
                guard token == heatmapToken else { return }
                isLoadingHeatmap = false
                if let plane {
                    loadedHeatmaps[nm] = plane
                    updateLoupe(for: selectedSpot)
                }
            }
        }
    }

    private func updateLoupe(for spot: SpotiflowSpot?) {
        guard let spot, let b = model.bundle else { loupeImage = nil; return }
        let ch = b.channels.first { SpotiflowReader.spotMatchesChannel(spot, channel: $0) } ?? b.channels.first
        guard let ch else { loupeImage = nil; return }
        // O(1) spatial hash lookup strictly restricted to THIS spot's channel so other channels' spots never masquerade as neighbors!
        let nearby: [SpotiflowSpot]
        if let idx = model.activeSpotSpatialIndex() {
            let effThresh = model.effectiveSpotThreshold(for: spot.channelLabel)
            nearby = idx.spots(inMinX: spot.xPx - 18, minY: spot.yPx - 18, maxX: spot.xPx + 18, maxY: spot.yPx + 18)
                .filter { $0.id != spot.id && $0.probability >= effThresh && SpotiflowReader.spotMatchesChannel($0, channel: ch) }
        } else {
            nearby = []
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
        guard let ds = dataset else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        let scopeSlug = activeScope.shortLabel.lowercased().replacingOccurrences(of: " ", with: "_")
        if case .colocalization = listTab, let coloc = colocalization {
            panel.title = "Export Overlapping Spot Pairs CSV"
            panel.nameFieldStringValue = "spotiflow_overlap_\(scopeSlug)_r\(String(format: "%.1f", coloc.radiusPx))px.csv"
            guard panel.runModal() == .OK, let url = panel.url else { return }
            var lines = ["pair_id,ch_a,x_a,y_a,prob_a,ch_b,x_b,y_b,prob_b,distance_px,distance_nm,cell_id"]
            for p in coloc.topPairs {
                let nm = p.distanceNm.map { String(format: "%.1f", $0) } ?? ""
                let cid = p.cellID.map(String.init) ?? "0"
                lines.append(String(format: "%d,%@,%.3f,%.3f,%.4f,%@,%.3f,%.3f,%.4f,%.3f,%@,%@",
                                    p.id, p.spotA.channelLabel, p.spotA.xPx, p.spotA.yPx, p.spotA.probability,
                                    p.spotB.channelLabel, p.spotB.xPx, p.spotB.yPx, p.spotB.probability,
                                    p.distancePx, nm, cid))
            }
            do {
                try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
                model.flashStatus("Exported \(Fmt.grouped(coloc.topPairs.count)) overlapping pairs to \(url.lastPathComponent)")
            } catch {
                model.errorMessage = "Could not export overlap CSV: \(error.localizedDescription)"
            }
            return
        }

        panel.title = "Export Scoped Spotiflow CSV"
        let tabTag: String = {
            if case .channel(let lbl) = listTab { return "_\(lbl.replacingOccurrences(of: " ", with: ""))" }
            return ""
        }()
        panel.nameFieldStringValue = "spotiflow_\(scopeSlug)\(tabTag)_p\(Int((model.spotProbThreshold * 100).rounded())).csv"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let hidden = model.effectiveHiddenSpotChannelLabels(for: ds)
        let scope = activeScope
        let thresh = model.spotProbThreshold
        let perCh = model.spotChannelThresholds
        let cellFilter = model.spotCellFilter
        let focusChannel: String? = { if case .channel(let lbl) = listTab { return lbl }; return nil }()
        var sourceSpots = ds.spots
        var allowedIDs: Set<Int>? = nil
        if let cmp = scopedComparison {
            switch model.spotCompareFilter {
            case .all: break
            case .consensus: allowedIDs = cmp.sharedIDsA
            case .onlyA: allowedIDs = Set(cmp.onlyInA.map(\.id))
            case .onlyB: sourceSpots = cmp.onlyInB
            }
        }
        let exportSpots = sourceSpots.filter { s in
            guard scope.contains(s), s.probability >= (perCh[s.channelLabel] ?? thresh), !hidden.contains(s.channelLabel) else { return false }
            if let focusChannel, s.channelLabel != focusChannel { return false }
            if let allowedIDs, !allowedIDs.contains(s.id) { return false }
            switch cellFilter {
            case .all: return true
            case .inCell: return s.isInsideCell
            case .outsideCell: return !s.isInsideCell
            }
        }
        do {
            try SpotiflowReader.exportFilteredCSV(spots: exportSpots, to: url)
            model.flashStatus("Exported \(Fmt.grouped(exportSpots.count)) spots to \(url.lastPathComponent)")
        } catch {
            model.errorMessage = "Could not export spots CSV: \(error.localizedDescription)"
        }
    }

    private func copyFilteredSpotsTSV() {
        guard let ds = dataset else { return }
        let scope = activeScope
        let thresh = model.spotProbThreshold
        let perCh = model.spotChannelThresholds
        let hidden = model.effectiveHiddenSpotChannelLabels(for: ds)
        let cellFilter = model.spotCellFilter
        let focusChannel: String? = { if case .channel(let lbl) = listTab { return lbl }; return nil }()
        var sourceSpots = ds.spots
        var allowedIDs: Set<Int>? = nil
        if let cmp = scopedComparison {
            switch model.spotCompareFilter {
            case .all: break
            case .consensus: allowedIDs = cmp.sharedIDsA
            case .onlyA: allowedIDs = Set(cmp.onlyInA.map(\.id))
            case .onlyB: sourceSpots = cmp.onlyInB
            }
        }
        let filtered = sourceSpots.filter { s in
            guard scope.contains(s), s.probability >= (perCh[s.channelLabel] ?? thresh), !hidden.contains(s.channelLabel) else { return false }
            if let focusChannel, s.channelLabel != focusChannel { return false }
            if let allowedIDs, !allowedIDs.contains(s.id) { return false }
            switch cellFilter {
            case .all: return true
            case .inCell: return s.isInsideCell
            case .outsideCell: return !s.isInsideCell
            }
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
