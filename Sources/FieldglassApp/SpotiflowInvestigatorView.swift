import AppKit
import SwiftUI
import UniformTypeIdentifiers
import FieldglassCore

// MARK: - Spotiflow Subpixel Spot Canvas Overlay (Grid-Safe, Per-Channel, Border-Clipped) & Spatial-First Investigator

enum SpotCellFilter: String, CaseIterable, Sendable {
    case all = "All"
    case inCell = "In Cells"
    case outsideCell = "Outside"
}

enum SpotColorMode: String, CaseIterable, Sendable {
    case channel = "By Channel"
    case layer = "By Layer"
    case probability = "By Prob"
}

enum SpotCompareFilter: String, CaseIterable, Sendable {
    case all = "All"
    case consensus = "Consensus"
    case onlyA = "A Only"
    case onlyB = "B Only"
}

/// Shared channel-matching and O(1) spot lookup helpers for Spotiflow canvas overlays,
/// decoupled from `model.bundle` so B/W and gamma slider drags never invalidate spot rendering.
private enum SpotiflowOverlayChannelMatcher {
    @inline(__always)
    static func spotMatches(_ spot: SpotiflowSpot, channel: SpotOverlayChannelInfo) -> Bool {
        if let cNm = channel.wavelengthNm {
            if let sNm = spot.wavelengthNm { return sNm == cNm }
            if let parsed = ChannelLoader.parseWavelengthNm(from: spot.channelLabel) {
                return parsed == cNm
            }
            return false
        }
        return spot.channelLabel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            == channel.label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    static func summaryMatches(_ summary: SpotiflowChannelSummary, channel: SpotOverlayChannelInfo) -> Bool {
        if let cNm = channel.wavelengthNm {
            if let sNm = summary.wavelengthNm { return sNm == cNm }
            if let parsed = ChannelLoader.parseWavelengthNm(from: summary.label) {
                return parsed == cNm
            }
            return false
        }
        return summary.label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            == channel.label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    static func hiddenChannelLabels(
        for dataset: SpotiflowDataset,
        hiddenSpotChannels: Set<String>,
        syncWithImageChannels: Bool,
        ignoringImageSync: Bool,
        channelMeta: [SpotOverlayChannelInfo]
    ) -> Set<String> {
        var hidden = Set(dataset.channels.filter { hiddenSpotChannels.contains($0.id) }.map(\.label))
        if syncWithImageChannels && !ignoringImageSync && !channelMeta.isEmpty {
            for ch in dataset.channels {
                var matchesAny = false
                var matchesVisible = false
                for imgCh in channelMeta {
                    if summaryMatches(ch, channel: imgCh) {
                        matchesAny = true
                        if imgCh.isVisible {
                            matchesVisible = true
                            break
                        }
                    }
                }
                if matchesAny && !matchesVisible {
                    hidden.insert(ch.label)
                }
            }
        }
        return hidden
    }

    @inline(__always)
    static func findSpot(id: Int, in spots: [SpotiflowSpot]) -> SpotiflowSpot? {
        let directIdx = id - 1
        if spots.indices.contains(directIdx), spots[directIdx].id == id {
            return spots[directIdx]
        }
        return spots.first(where: { $0.id == id })
    }
}

struct SpotiflowCanvasOverlay: View {
    let model: AppModel
    let dataset: SpotiflowDataset

    var body: some View {
        let s = max(model.backingScale, 0.5)
        let splitGrid = model.splitGrid
        let comparison = model.activeSpotiflowComparison()
        let tiles = model.renderTiles
        let markerStyle = model.spotMarkerStyle
        let colorMode = model.spotColorMode
        let compareFilter = model.spotCompareFilter
        let activeRunID = model.activeSpotiflowRun?.id
        let compareRun = model.compareSpotiflowRun
        let channelMeta = model.spotOverlayChannelMeta
        let imageSize = model.spotOverlayImageSize
        let probThreshold = model.spotProbThreshold
        let perChannelThresholds = model.spotChannelThresholds
        let hiddenSpotChannels = model.hiddenSpotChannels
        let syncWithImageChannels = model.spotSyncWithImageChannels
        let cellFilter = model.spotCellFilter
        let colocOnlyOverlay = model.spotColocOnlyOverlay
        let colocHighlightIDs = model.spotColocHighlightIDs
        let _ = model.spotRevisionToken

        let compareRunBHiddenComposite: Set<String> = {
            guard let runB = compareRun else { return [] }
            return SpotiflowOverlayChannelMatcher.hiddenChannelLabels(
                for: runB.dataset,
                hiddenSpotChannels: hiddenSpotChannels,
                syncWithImageChannels: syncWithImageChannels,
                ignoringImageSync: false,
                channelMeta: channelMeta
            )
        }()

        let pxScale = CGFloat(model.scale / s)
        let origin = model.viewOrigin
        let imgW = max(1.0, Double(imageSize.width))
        let imgH = max(1.0, Double(imageSize.height))
        let imgArea = imgW * imgH

        let allTilesZoomedIn: Bool = {
            guard comparison == nil, !tiles.isEmpty else { return false }
            var foundPrimary = false
            for tile in tiles {
                guard tile.source == .primary || tile.source == .mergedComposite else { continue }
                let tileRectPt = CGRect(
                    x: tile.rect.minX / s,
                    y: tile.rect.minY / s,
                    width: tile.rect.width / s,
                    height: tile.rect.height / s
                )
                guard tileRectPt.width > 2, tileRectPt.height > 2 else { continue }
                foundPrimary = true
                let ox = (tile.rect.minX + origin.x) / s
                let oy = (tile.rect.minY + origin.y) / s
                let padImg = Double(14.0 / max(pxScale, 0.01))
                let minImgX = Double((tileRectPt.minX - ox) / max(pxScale, 0.001)) - padImg
                let maxImgX = Double((tileRectPt.maxX - ox) / max(pxScale, 0.001)) + padImg
                let minImgY = Double((tileRectPt.minY - oy) / max(pxScale, 0.001)) - padImg
                let maxImgY = Double((tileRectPt.maxY - oy) / max(pxScale, 0.001)) + padImg
                let visibleArea = max(0.0, maxImgX - minImgX) * max(0.0, maxImgY - minImgY)
                if visibleArea >= 0.35 * imgArea { return false }
            }
            return foundPrimary
        }()

        let activeCompSpots: [SpotiflowSpot] = comparison != nil
            ? model.filteredSpotiflowSpots(ignoringImageSync: false)
            : []
        let activeSingleSpots: [SpotiflowSpot] = (comparison != nil && splitGrid)
            ? model.filteredSpotiflowSpots(ignoringImageSync: true)
            : activeCompSpots

        let visibleLayerMeta: [(
            run: SpotiflowRun,
            layerColor: Color,
            spatialIndex: SpotiflowSpatialIndex?,
            compSpots: [SpotiflowSpot],
            singleSpots: [SpotiflowSpot]
        )] = {
            guard comparison == nil else { return [] }
            return model.visibleSpotLayers.map { run in
                let argb = model.spotLayerColorARGB(run)
                let col = Color(
                    red: Double((argb >> 16) & 0xFF) / 255.0,
                    green: Double((argb >> 8) & 0xFF) / 255.0,
                    blue: Double(argb & 0xFF) / 255.0
                )
                let useSpatial = run.dataset.totalCount > 2_000
                let index: SpotiflowSpatialIndex? = useSpatial ? model.spotSpatialIndex(for: run) : nil
                let needsFilteredArrays = !useSpatial || !allTilesZoomedIn || pxScale < 1.25
                let comp: [SpotiflowSpot] = needsFilteredArrays
                    ? (run.id == activeRunID
                        ? model.filteredSpotiflowSpots(ignoringImageSync: false)
                        : model.cachedFilteredSpots(for: run, ignoringImageSync: false))
                    : []
                let single: [SpotiflowSpot] = (needsFilteredArrays && splitGrid)
                    ? (run.id == activeRunID
                        ? model.filteredSpotiflowSpots(ignoringImageSync: true)
                        : model.cachedFilteredSpots(for: run, ignoringImageSync: true))
                    : comp
                return (run, col, index, comp, single)
            }
        }()

        Canvas { ctx, _ in
            let crosshairMode = pxScale >= 3.5
            let ringRadius: CGFloat = min(8.5, max(2.8, pxScale * 2.0))
            let dotRadius: CGFloat = markerStyle == 1
                ? min(4.2, max(1.7, pxScale * 0.85))
                : (pxScale < 0.6 ? 1.5 : 1.9)
            let crossArm: CGFloat = min(7.5, max(3.0, pxScale * 1.6))

            // Precompute channel tint lookup tables ONCE outside all tile/spot loops (zero `.lowercased()` per spot!)
            var colorByWavelength: [Int: Color] = [:]
            var colorByLowerLabel: [String: Color] = [:]
            colorByWavelength.reserveCapacity(channelMeta.count)
            colorByLowerLabel.reserveCapacity(channelMeta.count)
            for info in channelMeta {
                let col = Color(red: info.tintR, green: info.tintG, blue: info.tintB)
                if let nm = info.wavelengthNm, colorByWavelength[nm] == nil {
                    colorByWavelength[nm] = col
                }
                let lower = info.label.lowercased()
                if colorByLowerLabel[lower] == nil {
                    colorByLowerLabel[lower] = col
                }
            }
            var colorByLabel: [String: Color] = [:]
            for entry in visibleLayerMeta {
                for ch in entry.run.dataset.channels where colorByLabel[ch.label] == nil {
                    if let nm = ch.wavelengthNm, let c = colorByWavelength[nm] {
                        colorByLabel[ch.label] = c
                    } else if let c = colorByLowerLabel[ch.label.lowercased()] {
                        colorByLabel[ch.label] = c
                    } else if let nm = ch.wavelengthNm {
                        colorByLabel[ch.label] = ChannelLoader.defaultTint(forWavelengthNm: nm, fallbackIndex: 0).color
                    } else {
                        colorByLabel[ch.label] = WorkbenchPalette.emerald
                    }
                }
            }

            @inline(__always)
            func resolvedChannelColor(for spot: SpotiflowSpot) -> Color {
                if let cached = colorByLabel[spot.channelLabel] {
                    return cached
                }
                let resolved: Color
                if let nm = spot.wavelengthNm, let c = colorByWavelength[nm] {
                    resolved = c
                } else if let c = colorByLowerLabel[spot.channelLabel.lowercased()] {
                    resolved = c
                } else if let nm = spot.wavelengthNm {
                    resolved = ChannelLoader.defaultTint(forWavelengthNm: nm, fallbackIndex: 0).color
                } else {
                    resolved = WorkbenchPalette.emerald
                }
                colorByLabel[spot.channelLabel] = resolved
                return resolved
            }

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

                let tileChannel: SpotOverlayChannelInfo? = (tile.source == .primary && tile.channelIndex >= 0 && tile.channelIndex < channelMeta.count)
                    ? channelMeta[tile.channelIndex]
                    : nil
                let isSingleChannelTile = (tileChannel != nil)
                let visibleArea = max(0.0, maxImgX - minImgX) * max(0.0, maxImgY - minImgY)
                let isZoomedInTile = visibleArea < 0.35 * imgArea

                // Per-tile memoized channel matcher (100% identical to SpotiflowReader.spotMatchesChannel, zero per-spot lowercasing)
                let tileChannelNormLabel: String? = tileChannel?.label
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                var parsedNmByLabel: [String: Int] = [:]
                var parsedNmMisses: Set<String> = []
                var labelMatchCache: [String: Bool] = [:]

                @inline(__always)
                func matchesTileChannel(_ spot: SpotiflowSpot) -> Bool {
                    guard let tileChannel else { return true }
                    if let cNm = tileChannel.wavelengthNm {
                        if let sNm = spot.wavelengthNm { return sNm == cNm }
                        if let cached = parsedNmByLabel[spot.channelLabel] { return cached == cNm }
                        if parsedNmMisses.contains(spot.channelLabel) { return false }
                        if let parsed = ChannelLoader.parseWavelengthNm(from: spot.channelLabel) {
                            parsedNmByLabel[spot.channelLabel] = parsed
                            return parsed == cNm
                        }
                        parsedNmMisses.insert(spot.channelLabel)
                        return false
                    }
                    if let cached = labelMatchCache[spot.channelLabel] { return cached }
                    let matched = spot.channelLabel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == tileChannelNormLabel
                    labelMatchCache[spot.channelLabel] = matched
                    return matched
                }

                @inline(__always)
                func matchesTile(_ spot: SpotiflowSpot) -> Bool {
                    guard spot.xPx >= minImgX && spot.xPx <= maxImgX && spot.yPx >= minImgY && spot.yPx <= maxImgY else {
                        return false
                    }
                    return matchesTileChannel(spot)
                }

                let totalTileSpotCount: Int = {
                    guard pxScale < 1.25 else { return 0 }
                    if comparison != nil {
                        return (isSingleChannelTile ? activeSingleSpots : activeCompSpots).count
                    }
                    return visibleLayerMeta.reduce(0) { acc, entry in
                        acc + (isSingleChannelTile ? entry.singleSpots : entry.compSpots).count
                    }
                }()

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

                    if let cmp = comparison {
                        let showConsensus = compareFilter == .all || compareFilter == .consensus
                        let showOnlyA = compareFilter == .all || compareFilter == .onlyA
                        let showOnlyB = compareFilter == .all || compareFilter == .onlyB
                        let tileSpots = isSingleChannelTile ? activeSingleSpots : activeCompSpots

                        var sharedPath = Path()
                        var onlyAPath = Path()
                        var onlyBPath = Path()

                        for spot in tileSpots {
                            guard matchesTile(spot) else { continue }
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
                                if tileChannel == nil && compareRunBHiddenComposite.contains(spot.channelLabel) { continue }
                                let vx = ox + CGFloat(spot.xPx + 0.5) * pxScale
                                let vy = oy + CGFloat(spot.yPx + 0.5) * pxScale
                                guard claimCell(vx: vx, vy: vy) else { continue }
                                addMarker(to: &onlyBPath, x: vx, y: vy, denseDot: denseDotMode)
                            }
                        }

                        let emerald = WorkbenchPalette.emerald
                        let cyan = Color(hex: 0x56B4D3)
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
                        var probHiPath = Path()
                        var probMidPath = Path()
                        var probLoPath = Path()
                        var layerBuckets: [(color: Color, path: Path)] = []
                        var channelBucketIdx: [String: Int] = [:]
                        var channelColors: [Color] = []
                        var channelPaths: [Path] = []
                        let hasPerChannelOverrides = !perChannelThresholds.isEmpty

                        for entry in visibleLayerMeta {
                            let run = entry.run
                            let isActiveLayer = (run.id == activeRunID)
                            var currentLayerPath = Path()

                            @inline(__always)
                            func emitSpot(_ spot: SpotiflowSpot) {
                                let vx = ox + CGFloat(spot.xPx + 0.5) * pxScale
                                let vy = oy + CGFloat(spot.yPx + 0.5) * pxScale
                                guard claimCell(vx: vx, vy: vy) else { return }
                                switch colorMode {
                                case .probability:
                                    if spot.probability >= 0.85 {
                                        addMarker(to: &probHiPath, x: vx, y: vy, denseDot: denseDotMode)
                                    } else if spot.probability >= 0.60 {
                                        addMarker(to: &probMidPath, x: vx, y: vy, denseDot: denseDotMode)
                                    } else {
                                        addMarker(to: &probLoPath, x: vx, y: vy, denseDot: denseDotMode)
                                    }
                                case .layer:
                                    addMarker(to: &currentLayerPath, x: vx, y: vy, denseDot: denseDotMode)
                                case .channel:
                                    let idx: Int
                                    if let existing = channelBucketIdx[spot.channelLabel] {
                                        idx = existing
                                    } else {
                                        idx = channelPaths.count
                                        channelBucketIdx[spot.channelLabel] = idx
                                        channelColors.append(resolvedChannelColor(for: spot))
                                        channelPaths.append(Path())
                                    }
                                    addMarker(to: &channelPaths[idx], x: vx, y: vy, denseDot: denseDotMode)
                                }
                            }

                            if isZoomedInTile, let spatialIndex = entry.spatialIndex {
                                // Zoomed-in O(visible) spatial index query — avoids scanning 118,000+ spots per frame!
                                let hiddenLabels = SpotiflowOverlayChannelMatcher.hiddenChannelLabels(
                                    for: run.dataset,
                                    hiddenSpotChannels: hiddenSpotChannels,
                                    syncWithImageChannels: syncWithImageChannels,
                                    ignoringImageSync: isSingleChannelTile,
                                    channelMeta: channelMeta
                                )
                                let hasHidden = !hiddenLabels.isEmpty
                                let applyColoc = isActiveLayer && colocOnlyOverlay
                                spatialIndex.forEachSpot(
                                    inMinX: minImgX,
                                    maxX: maxImgX,
                                    minY: minImgY,
                                    maxY: maxImgY
                                ) { spot in
                                    let thresh = hasPerChannelOverrides
                                        ? (perChannelThresholds[spot.channelLabel] ?? probThreshold)
                                        : probThreshold
                                    guard spot.probability >= thresh else { return }
                                    if applyColoc && !colocHighlightIDs.contains(spot.id) { return }
                                    if hasHidden && hiddenLabels.contains(spot.channelLabel) { return }
                                    switch cellFilter {
                                    case .all: break
                                    case .inCell: guard spot.isInsideCell else { return }
                                    case .outsideCell: guard !spot.isInsideCell else { return }
                                    }
                                    guard matchesTileChannel(spot) else { return }
                                    emitSpot(spot)
                                }
                            } else {
                                let layerSpots = isSingleChannelTile ? entry.singleSpots : entry.compSpots
                                for spot in layerSpots {
                                    guard matchesTile(spot) else { continue }
                                    emitSpot(spot)
                                }
                            }

                            if colorMode == .layer && !currentLayerPath.isEmpty {
                                layerBuckets.append((entry.layerColor, currentLayerPath))
                            }
                        }

                        let fillOpacity: Double = (markerStyle == 1 ? 0.82 : 0.68)
                        switch colorMode {
                        case .probability:
                            if fillMode {
                                if !probHiPath.isEmpty { layerCtx.fill(probHiPath, with: .color(WorkbenchPalette.emerald.opacity(fillOpacity))) }
                                if !probMidPath.isEmpty { layerCtx.fill(probMidPath, with: .color(WorkbenchPalette.amber.opacity(fillOpacity))) }
                                if !probLoPath.isEmpty { layerCtx.fill(probLoPath, with: .color(WorkbenchPalette.red.opacity(fillOpacity))) }
                            } else {
                                if !probHiPath.isEmpty { layerCtx.stroke(probHiPath, with: .color(WorkbenchPalette.emerald.opacity(0.86)), lineWidth: 1.2) }
                                if !probMidPath.isEmpty { layerCtx.stroke(probMidPath, with: .color(WorkbenchPalette.amber.opacity(0.86)), lineWidth: 1.2) }
                                if !probLoPath.isEmpty { layerCtx.stroke(probLoPath, with: .color(WorkbenchPalette.red.opacity(0.86)), lineWidth: 1.2) }
                            }
                        case .layer:
                            for entry in layerBuckets {
                                if fillMode {
                                    layerCtx.fill(entry.path, with: .color(entry.color.opacity(fillOpacity)))
                                } else {
                                    layerCtx.stroke(entry.path, with: .color(entry.color.opacity(0.86)), lineWidth: 1.2)
                                }
                            }
                        case .channel:
                            for idx in channelPaths.indices {
                                if fillMode {
                                    layerCtx.fill(channelPaths[idx], with: .color(channelColors[idx].opacity(fillOpacity)))
                                } else {
                                    layerCtx.stroke(channelPaths[idx], with: .color(channelColors[idx].opacity(0.86)), lineWidth: 1.2)
                                }
                            }
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
    }
}

/// Lightweight hover & selection reticle overlay mounted directly above `SpotiflowCanvasOverlay`.
/// Isolates `hoveredSpotID` / `selectedSpotID` observation so mouse hover and click selection
/// redraw ONLY 1–2 markers (< 0.05 ms) without re-rendering 118,000+ spot markers.
struct SpotHoverSelectionOverlay: View {
    let model: AppModel

    private func resolveSelectedSpot(id: Int, runID: String?) -> (spot: SpotiflowSpot, dataset: SpotiflowDataset)? {
        let comparisonActive = (model.compareSpotiflowRun != nil)
        let candidateRuns: [SpotiflowRun] = comparisonActive
            ? model.allSpotiflowRuns
            : model.visibleSpotLayers
        if let runID, let run = candidateRuns.first(where: { $0.id == runID }),
           let hit = SpotiflowOverlayChannelMatcher.findSpot(id: id, in: run.dataset.spots) {
            return (hit, run.dataset)
        }
        if let active = model.activeSpotiflowRun,
           (comparisonActive || model.isSpotLayerVisible(active.id)),
           let hit = SpotiflowOverlayChannelMatcher.findSpot(id: id, in: active.dataset.spots) {
            return (hit, active.dataset)
        }
        for run in candidateRuns {
            if let hit = SpotiflowOverlayChannelMatcher.findSpot(id: id, in: run.dataset.spots) {
                return (hit, run.dataset)
            }
        }
        return nil
    }

    var body: some View {
        let hoveredID = model.hoveredSpotID
        let selectedID = model.selectedSpotID
        let selectedRunID = model.selectedSpotRunID

        if hoveredID == nil && selectedID == nil {
            Color.clear
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .allowsHitTesting(false)
        } else {
            let s = max(model.backingScale, 0.5)
            let tiles = model.renderTiles
            let channelMeta = model.spotOverlayChannelMeta
            let hiddenSpotChannels = model.hiddenSpotChannels
            let syncWithImageChannels = model.spotSyncWithImageChannels
            let hoveredSpot: SpotiflowSpot? = hoveredID != nil ? model.hoveredSpot : nil
            let selectedMatch: (spot: SpotiflowSpot, dataset: SpotiflowDataset)? = selectedID.flatMap {
                resolveSelectedSpot(id: $0, runID: selectedRunID)
            }
            let selectedCompositeHidden: Bool = {
                guard let sel = selectedMatch else { return false }
                let hidden = SpotiflowOverlayChannelMatcher.hiddenChannelLabels(
                    for: sel.dataset,
                    hiddenSpotChannels: hiddenSpotChannels,
                    syncWithImageChannels: syncWithImageChannels,
                    ignoringImageSync: false,
                    channelMeta: channelMeta
                )
                return hidden.contains(sel.spot.channelLabel)
            }()

            Canvas { ctx, _ in
                let pxScale = CGFloat(model.scale / s)
                let origin = model.viewOrigin
                let ringRadius: CGFloat = min(8.5, max(2.8, pxScale * 2.0))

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
                    let padImg = Double(14.0 / max(pxScale, 0.01))
                    let minImgX = Double((tileRectPt.minX - ox) / max(pxScale, 0.001)) - padImg
                    let maxImgX = Double((tileRectPt.maxX - ox) / max(pxScale, 0.001)) + padImg
                    let minImgY = Double((tileRectPt.minY - oy) / max(pxScale, 0.001)) - padImg
                    let maxImgY = Double((tileRectPt.maxY - oy) / max(pxScale, 0.001)) + padImg

                    let tileChannel: SpotOverlayChannelInfo? = (tile.source == .primary && tile.channelIndex >= 0 && tile.channelIndex < channelMeta.count)
                        ? channelMeta[tile.channelIndex]
                        : nil

                    func spotVisibleOnTile(_ spot: SpotiflowSpot) -> Bool {
                        guard spot.xPx >= minImgX && spot.xPx <= maxImgX && spot.yPx >= minImgY && spot.yPx <= maxImgY else {
                            return false
                        }
                        if let tileChannel {
                            return SpotiflowOverlayChannelMatcher.spotMatches(spot, channel: tileChannel)
                        }
                        return true
                    }

                    let drawSelected: SpotiflowSpot? = selectedMatch.flatMap { sel in
                        if tileChannel == nil && selectedCompositeHidden { return nil }
                        return spotVisibleOnTile(sel.spot) ? sel.spot : nil
                    }
                    let drawHover: SpotiflowSpot? = hoveredSpot.flatMap { hov in
                        if let sel = drawSelected, hov.id == sel.id { return nil }
                        return spotVisibleOnTile(hov) ? hov : nil
                    }
                    guard drawHover != nil || drawSelected != nil else { continue }

                    ctx.drawLayer { layerCtx in
                        layerCtx.clip(to: Path(tileRectPt))

                        // Hover target halo (instant click feedback before you even press the mouse button!)
                        if let hov = drawHover {
                            let vx = ox + CGFloat(hov.xPx + 0.5) * pxScale
                            let vy = oy + CGFloat(hov.yPx + 0.5) * pxScale
                            let r = max(ringRadius * 1.45, 7.0)
                            layerCtx.stroke(
                                Path(ellipseIn: CGRect(x: vx - r, y: vy - r, width: r * 2, height: r * 2)),
                                with: .color(Color.white.opacity(0.92)),
                                lineWidth: 1.6
                            )
                        }

                        // Selected spot glowing gold ring
                        if let sel = drawSelected {
                            let vx = ox + CGFloat(sel.xPx + 0.5) * pxScale
                            let vy = oy + CGFloat(sel.yPx + 0.5) * pxScale
                            let r = max(ringRadius * 1.65, 7.5)
                            layerCtx.stroke(
                                Path(ellipseIn: CGRect(x: vx - r, y: vy - r, width: r * 2, height: r * 2)),
                                with: .color(WorkbenchPalette.gold),
                                lineWidth: 2.2
                            )
                            layerCtx.fill(
                                Path(ellipseIn: CGRect(x: vx - 1.5, y: vy - 1.5, width: 3, height: 3)),
                                with: .color(.white)
                            )
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .allowsHitTesting(false)
        }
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

    private var selectedSpotDodgeOffset: CGSize {
        guard let sid = model.selectedSpotID else { return .zero }
        let targetDS = model.allSpotiflowRuns.first(where: { $0.id == model.selectedSpotRunID })?.dataset ?? dataset
        guard let spot = SpotiflowOverlayChannelMatcher.findSpot(id: sid, in: targetDS.spots) else { return .zero }
        let s = max(model.backingScale, 0.5)
        let vpW = model.viewportPixelSize.width / s
        let vpH = model.viewportPixelSize.height / s
        guard vpW > 240, vpH > 180 else { return .zero }
        let pxScale = CGFloat(model.scale / s)
        let origin = model.viewOrigin
        guard let tile = model.renderTiles.first(where: { $0.source == .mergedComposite || $0.source == .primary }) else {
            return .zero
        }
        let ox = (tile.rect.minX + origin.x) / s
        let oy = (tile.rect.minY + origin.y) / s
        let vx = ox + CGFloat(spot.xPx + 0.5) * pxScale
        let vy = oy + CGFloat(spot.yPx + 0.5) * pxScale

        // Top-center ribbon sits near y = 10..62; dodge smoothly if the selected spot sits directly under it
        let maxRibbonW = max(280, maxWidth ?? (vpW - 24))
        let estRibbonW = min(maxRibbonW, 430)
        let halfW = estRibbonW * 0.5
        let centerX = vpW * 0.5
        guard vy >= 0 && vy <= 82 && abs(vx - centerX) <= halfW + 16 else { return .zero }

        let maxShiftX = max(0, (vpW - 24 - estRibbonW) * 0.5)
        let neededRight = (vx + 22) - (centerX - halfW)
        let neededLeft = (centerX + halfW) - (vx - 22)
        if neededRight <= maxShiftX && neededRight >= 0 {
            return CGSize(width: neededRight, height: 0)
        }
        if neededLeft <= maxShiftX && neededLeft >= 0 {
            return CGSize(width: -neededLeft, height: 0)
        }
        let dropY = min(max(0, vy + 24 - 10), min(104, vpH * 0.24))
        return CGSize(width: 0, height: dropY)
    }

    var body: some View {
        let maxRibbonWidth = max(280, maxWidth ?? (model.viewportPixelSize.width / max(model.backingScale, 0.5) - 24))
        let dodge = selectedSpotDodgeOffset
        ViewThatFits(in: .horizontal) {
            ribbonContent
                .padding(.horizontal, 11).padding(.vertical, 5.5)
                .canvasHUDShell(cornerRadius: 8)

            ScrollView(.horizontal, showsIndicators: false) {
                ribbonContent
                    .padding(.horizontal, 11).padding(.vertical, 5.5)
            }
            .frame(maxWidth: maxRibbonWidth)
            .clipShape(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard, style: .continuous))
            .canvasHUDShell(cornerRadius: 8)
        }
        .offset(dodge)
        .animation(.easeOut(duration: 0.16), value: dodge)
    }

    private var ribbonContent: some View {
        let filteredCount = model.filteredSpotiflowSpots().count
        let comparison = model.activeSpotiflowComparison()
        let runs = model.allSpotiflowRuns
        let hasOverrides = model.hasCustomPerChannelSpotThresholds

        return HStack(spacing: 7) {
            Image(systemName: "dot.scope")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(Darkroom.secondary)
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

            // Live global probability slider directly on the main image canvas
            HStack(spacing: 5) {
                Text(verbatim: hasOverrides ? "prob*" : String(format: "prob %.2f", model.spotProbThreshold))
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(hasOverrides ? Darkroom.amber : Darkroom.text)
                    .monospacedDigit()
                    .fixedSize()
                    .help(hasOverrides
                          ? "Per-channel probability overrides are active — dragging this global slider resets all per-channel overrides to a uniform probability threshold"
                          : "Live global Spotiflow probability threshold")
                Slider(
                    value: Binding(
                        get: { model.spotProbThreshold },
                        set: { model.setSpotProbThreshold($0) }
                    ),
                    in: 0.0...0.99
                )
                .controlSize(.mini)
                .frame(width: 78)
                .help(hasOverrides
                      ? "Per-channel probability overrides are active — dragging this global slider resets all per-channel overrides to a uniform probability threshold"
                      : "Live Spotiflow probability threshold across all channels (drag to filter spots on the image)")
            }

            if dataset.channels.count > 1 {
                Button {
                    showPerChannelPopover.toggle()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "slider.horizontal.3").font(.system(size: 10))
                        Text("Per-Ch prob").font(.system(size: 10, weight: .semibold))
                    }
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: showPerChannelPopover || hasOverrides))
                .help("Set separate probability thresholds per fluorescence channel (overrides the global probability slider)")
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
                            .font(.system(size: 10, weight: .semibold))
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Text(verbatim: "\(runs.count)")
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .padding(.horizontal, 4.5).padding(.vertical, 0.5)
                            .background(Capsule().fill(Color.white.opacity(0.10)))
                            .foregroundStyle(Darkroom.secondary)
                            .fixedSize()
                        Image(systemName: "chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Darkroom.tertiary)
                    }
                    .frame(maxWidth: 168, alignment: .leading)
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: showLayersPopover))
                .help("Switch active spot layer, toggle visibility, or open Spots (⇧⌘O)")
                .popover(isPresented: $showLayersPopover, arrowEdge: .bottom) {
                    spotLayersPickerPopover(runs: runs)
                }
            }

            if !model.spotCompartmentHighlightIDs.isEmpty {
                let compLabel = model.activeCompartmentFilter?.shortLabel ?? "Compartment"
                Button {
                    model.clearSpotCompartmentHighlight()
                    model.invalidateSpotCaches()
                    model.requestRedraw()
                } label: {
                    Text(verbatim: "Comp: \(compLabel) (\(Fmt.grouped(model.spotCompartmentHighlightIDs.count))) ✕")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Darkroom.text)
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: true))
                .help("Highlighting spots in this spatial compartment with cyan halos on the canvas — click to clear highlight")
            }

            if model.spotColocOnlyOverlay, let pair = model.spotColocPairLabels {
                let badgeLabel = (pair.1.isEmpty || pair.1.contains("cluster") || pair.1.contains("cl"))
                    ? "Overlap \(pair.0)\(pair.1.isEmpty ? "" : " · \(pair.1)") ✕"
                    : "Overlap \(pair.0)↔\(pair.1) ✕"
                Button {
                    model.clearSpotColocHighlight()
                    model.invalidateSpotCaches()
                } label: {
                    Text(verbatim: badgeLabel)
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Darkroom.text)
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
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(WorkbenchPalette.gold)
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .help(Text(verbatim: "Inspect clicked Spot #\(sid) PSF and local neighborhood"))
            }
            Button { model.openSpotManager() } label: {
                Label("Spots", systemImage: "dot.scope")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showSpotManager))
            .help("Open unified Spots workspace — Layers, Detection, PSF & Overlap (⇧⌘O)")
            Button { model.toggleSpots() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(Darkroom.secondary)
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Hide spot overlay (O)")
        }
    }

    private func spotLayersPickerPopover(runs: [SpotiflowRun]) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(verbatim: "Spot Layers (\(runs.count))")
                    .font(.system(size: 10.5, weight: .semibold))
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
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(Darkroom.secondary)
                                .fixedSize()
                            if runs.count >= 2 && !isActive {
                                Button {
                                    model.toggleSpotiflowCompare(with: r.id)
                                } label: {
                                    Text("B")
                                        .font(.system(size: 10, weight: .heavy, design: .monospaced))
                                        .frame(width: 20, height: 20)
                                        .foregroundStyle(isCompareB ? Color.black.opacity(0.88) : Darkroom.secondary)
                                        .background(RoundedRectangle(cornerRadius: 4).fill(isCompareB ? WorkbenchPalette.amber : Color.white.opacity(0.08)))
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .help(Text(verbatim: isCompareB ? "Stop comparing with \(name)" : "Compare active A vs \(name) (B)"))
                            }
                            DarkroomEyeToggle(
                                isVisible: isVisible && model.showSpotiflowOverlay,
                                bordered: false,
                                compact: true,
                                helpText: (isVisible && model.showSpotiflowOverlay) ? "Hide \(name)" : "Show \(name)"
                            ) {
                                model.toggleSpotLayerVisibility(r.id)
                            }
                            Button {
                                model.removeSpotLayer(r.id)
                            } label: {
                                Image(systemName: "trash")
                                    .font(.system(size: 10))
                                    .foregroundStyle(Darkroom.tertiary)
                                    .frame(width: 22, height: 22)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help(Text(verbatim: "Remove \(name) from session"))
                        }
                        .padding(.horizontal, 8).padding(.vertical, 5)
                        .background(isActive ? Color.white.opacity(0.10) : Darkroom.sidebar.opacity(0.5))
                        .overlay(alignment: .leading) {
                            if isActive {
                                Rectangle().fill(col).frame(width: 2)
                            }
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 6))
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

private let psfCyan = Color(hex: 0x56B4D3)

enum SpotInvestigatorTab: Equatable, Hashable {
    case all
    case channel(String)
    case psfSize
    case colocalization
}

private enum SpotOverlapColorFilter: String, CaseIterable, Identifiable {
    case anyMulti = "Any ≥2 Colors"
    case threePlus = "3-Color+"
    case twoOnly = "2-Color"
    var id: String { rawValue }

    var shortTag: String {
        switch self {
        case .anyMulti: return "≥2-color"
        case .threePlus: return "3-color+"
        case .twoOnly: return "2-color"
        }
    }
}

private struct CrossChannelPSFCheck: Equatable, Sendable {
    let nativeSpot: SpotiflowSpot
    let nativeFit: SpotPSFFit?
    let targetChannelLabel: String
    let targetWavelengthNm: Int?
    let radiusPx: Double
    let nearestPartner: SpotiflowSpot?
    let partnerDistancePx: Double?
    let partnerDistanceNm: Double?
    let targetFit: SpotPSFFit?
    let localPeak3x3: UInt16
}

private struct NearestOtherChannelPartner: Equatable, Sendable {
    let forSpotID: Int
    let spot: SpotiflowSpot
    let distancePx: Double
}

private enum SelectedSpotOverlapFix {
    case switchToSpotRun(spotID: Int, runID: String)
    case switchCompareFilterToAll
    case showChannel(channelID: String?)
    case lowerThreshold(channelLabel: String, targetP: Double)
    case scopeAroundSpot(SpotiflowSpot)
    case clearCellFilter
}

private enum SelectedSpotOverlapState {
    case computing
    case excludedFromAnalysis(reason: String, fixTitle: String?, fixAction: SelectedSpotOverlapFix?)
    case inFilteredOutCluster(SpotOverlapCluster)
    case inVisibleCluster(SpotOverlapCluster)
    case partnerPairedElsewhere(NearestOtherChannelPartner)
    case partnerOutsideScope(NearestOtherChannelPartner)
    case noOverlap(NearestOtherChannelPartner?)
}

struct SpotiflowInvestigatorView: View {
    let model: AppModel
    var embedded: Bool = false
    var initialTab: SpotInvestigatorTab = .all

    @ViewState private var summary: SpotiflowAnalyticsSummary?
    @ViewState private var listTab: SpotInvestigatorTab = .all
    @ViewState private var selectedSpotID: Int?
    @ViewState private var overlapAnalysis: SpotOverlapAnalysisResult?
    @ViewState private var isComputingOverlap = false
    @ViewState private var overlapTask: Task<Void, Never>?
    @ViewState private var overlapToken = 0
    @ViewState private var overlapColorFilter: SpotOverlapColorFilter = .anyMulti
    @ViewState private var selectedComboSignature: String?
    @ViewState private var selectedClusterID: Int?
    @ViewState private var overlapScrollToRowID: String? = nil
    @ViewState private var overlapScrollToRowToken: Int = 0
    @ViewState private var suppressNextOverlapAutoScrollSpotID: Int? = nil
    @ViewState private var pendingFocusSelectedSpotInOverlap: Bool = false
    @ViewState private var pendingSwitchSpotRestore: (spotID: Int, runID: String)? = nil
    @ViewState private var showExtraPSFMetrics: Bool = false
    @ViewState private var overlapSortSpec: ScientificSortSpec? = ScientificSortSpec(columnID: "colors", direction: .descending)
    @ViewState private var psfTableSortSpec: ScientificSortSpec? = ScientificSortSpec(columnID: "reliable", direction: .descending)
    @ViewState private var loupeImage: NSImage?
    @ViewState private var selectedSpotPSF: SpotPSFFit?
    @ViewState private var unmatchedSpotChannelLabel: String?
    @ViewState private var crossChannelPSFCheck: CrossChannelPSFCheck?
    @ViewState private var crossChannelPSFTask: Task<Void, Never>?
    @ViewState private var crossChannelPSFToken = 0
    @ViewState private var cachedNearestOtherChannelPartner: NearestOtherChannelPartner? = nil
    @ViewState private var showPSFRingOnLoupe = true
    @ViewState private var psfEnsemble: SpotPSFEnsembleSummary?
    @ViewState private var isComputingPSFEnsemble = false
    @ViewState private var psfEnsembleToken = 0
    @ViewState private var psfEnsembleNeedsRefresh = true
    @ViewState private var lastAnalyticsSignature = ""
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
    @ViewState private var lastObservedVisMask: String = ""
    @ViewState private var scopeCropDebounceTask: Task<Void, Never>?
    @ViewState private var analyticsTask: Task<Void, Never>?
    @ViewState private var analyticsToken = 0
    @ViewState private var overlapAnalysisRevision = 0
    @ViewState private var cachedOverlapRowsKey = ""
    @ViewState private var cachedOverlapSortedRows: [ScientificTableRow] = []
    @ViewState private var cachedOverlapClusterByID: [String: SpotOverlapCluster] = [:]
    @ViewState private var showDisplayPopover = false
    @ViewState private var highBitCellScope: (cellID: UInt32, rect: CGRect)? = nil
    @ViewState private var topInspectorCardWidth: CGFloat = 680

    /// 32-bit-safe Cell ID badge supporting both 16-bit and >65,535 32-bit segmentation labels.
    private func spotCellIDPill(_ id: UInt32) -> some View {
        let colorKey = UInt16(truncatingIfNeeded: id == 0 ? 0 : ((id - 1) % 65535) + 1)
        return HStack(spacing: 4.5) {
            if id != 0 {
                Circle()
                    .fill(LabelPalette.color(colorKey))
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

    private func scopeToCell(_ cid32: UInt32) {
        model.selectCell32(id: cid32)
        highBitCellScope = nil
        model.spotInvestigationScope = .cell(cid32)
    }

    private var dataset: SpotiflowDataset? { model.effectiveSpotiflow }
    private var activeScope: SpotInvestigationScope { model.spotInvestigationScope }
    private var currentChannelVisMask: String {
        model.bundle?.channels.map { $0.display.isVisible ? "1" : "0" }.joined() ?? ""
    }
    private var overlapRowsCacheKey: String {
        let sortKey = overlapSortSpec.map { "\($0.columnID):\($0.direction.rawValue)" } ?? "none"
        return "\(overlapAnalysisRevision)|\(overlapAnalysis?.clusters.count ?? -1)|\(overlapColorFilter.shortTag)|\(selectedComboSignature ?? "")|\(sortKey)"
    }

    private func matchesHighBitCellScope(_ scope: SpotInvestigationScope, cellID: UInt32) -> Bool {
        guard let hb = highBitCellScope, hb.cellID == cellID else { return false }
        if case .region(let x0, let y0, let x1, let y1) = scope {
            return abs(x0 - Double(hb.rect.minX)) < 0.5
                && abs(y0 - Double(hb.rect.minY)) < 0.5
                && abs(x1 - Double(hb.rect.maxX)) < 0.5
                && abs(y1 - Double(hb.rect.maxY)) < 0.5
        }
        return false
    }

    private var currentTableRunID: String? {
        if scopedComparison != nil && model.spotCompareFilter == .onlyB {
            return model.compareSpotiflowRun?.id
        }
        return model.activeSpotiflowRun?.id
    }

    private func displayedPlane(for ch: LoadedChannel) -> TIFFPlane {
        (model.showRaw ? ch.rawPlane : nil) ?? ch.plane
    }

    private func honestScopeLabel(_ scope: SpotInvestigationScope) -> String {
        if let hb = highBitCellScope, matchesHighBitCellScope(scope, cellID: hb.cellID) {
            return "Cell #\(hb.cellID)"
        }
        switch scope {
        case .spotNeighborhood(let id, _, _, let rad):
            return "Around #\(id) (±\(Int(rad.rounded())) px)"
        default:
            return scope.shortLabel
        }
    }

    private var filteredOverlapClusters: [SpotOverlapCluster] {
        guard let analysis = overlapAnalysis else { return [] }
        var list = analysis.clusters
        switch overlapColorFilter {
        case .anyMulti: break
        case .threePlus: list = list.filter { $0.colorCount >= 3 }
        case .twoOnly: list = list.filter { $0.colorCount == 2 }
        }
        if let sig = selectedComboSignature {
            list = list.filter { $0.signature == sig || $0.shortSignature == sig }
        }
        return list
    }

    private var isSelectedSpotInAnalyzedRun: Bool {
        guard selectedSpotID != nil else { return false }
        guard let selRunID = model.selectedSpotRunID else { return true }
        guard let analyzedRunID = currentTableRunID else { return true }
        return selRunID == analyzedRunID
    }

    private func isHotspotScope(_ scope: SpotInvestigationScope, in ds: SpotiflowDataset) -> Bool {
        guard let cluster = ds.denseCluster,
              case .region(let x0, let y0, let x1, let y1) = scope else { return false }
        let hx0 = max(0, cluster.xPx - 64)
        let hy0 = max(0, cluster.yPx - 64)
        let hx1 = cluster.xPx + 64
        let hy1 = cluster.yPx + 64
        return abs(x0 - hx0) < 0.5 && abs(y0 - hy0) < 0.5 && abs(x1 - hx1) < 0.5 && abs(y1 - hy1) < 0.5
    }

    private var selectedCluster: SpotOverlapCluster? {
        guard case .colocalization = listTab else { return nil }
        let list = filteredOverlapClusters
        if let id = selectedClusterID, let match = list.first(where: { $0.id == id }) {
            return match
        }
        if let sid = selectedSpotID {
            guard isSelectedSpotInAnalyzedRun else { return nil }
            return list.first(where: { c in c.spots.contains(where: { $0.id == sid }) })
        }
        return list.first
    }

    private var selectedSpot: SpotiflowSpot? {
        if let id = selectedSpotID {
            if let runID = model.selectedSpotRunID {
                if let run = model.allSpotiflowRuns.first(where: { $0.id == runID }),
                   let s = SpotiflowOverlayChannelMatcher.findSpot(id: id, in: run.dataset.spots) {
                    return s
                }
                if runID == currentTableRunID {
                    if let s = summary?.topSpots.first(where: { $0.id == id }) { return s }
                    if let spots = dataset?.spots,
                       let s = SpotiflowOverlayChannelMatcher.findSpot(id: id, in: spots) {
                        return s
                    }
                }
                return nil
            }
            if let s = summary?.topSpots.first(where: { $0.id == id }) { return s }
            if let spots = dataset?.spots,
               let s = SpotiflowOverlayChannelMatcher.findSpot(id: id, in: spots) {
                return s
            }
            return nil
        }
        return summary?.topSpots.first
    }

    private func selectedSpotOverlapState(for spot: SpotiflowSpot, ds: SpotiflowDataset) -> SelectedSpotOverlapState {
        if isComputingOverlap {
            return .computing
        }
        if !isSelectedSpotInAnalyzedRun {
            if scopedComparison != nil && model.spotCompareFilter == .onlyB
                && model.selectedSpotRunID == model.activeSpotiflowRun?.id {
                return .excludedFromAnalysis(
                    reason: "compare filter is B Only",
                    fixTitle: "Show All",
                    fixAction: .switchCompareFilterToAll
                )
            }
            if let runID = model.selectedSpotRunID,
               let run = model.allSpotiflowRuns.first(where: { $0.id == runID }) {
                return .excludedFromAnalysis(
                    reason: "from layer \(model.spotLayerDisplayName(run))",
                    fixTitle: "Switch to Run",
                    fixAction: .switchToSpotRun(spotID: spot.id, runID: runID)
                )
            }
            return .excludedFromAnalysis(
                reason: "from another spot layer",
                fixTitle: nil,
                fixAction: nil
            )
        }
        if let cmp = scopedComparison {
            let excludedByCompare: Bool = {
                switch model.spotCompareFilter {
                case .all: return false
                case .consensus: return !cmp.sharedIDsA.contains(spot.id)
                case .onlyA: return cmp.sharedIDsA.contains(spot.id)
                case .onlyB: return !cmp.onlyInB.contains(where: { $0.id == spot.id })
                }
            }()
            if excludedByCompare {
                return .excludedFromAnalysis(
                    reason: "excluded by \(model.spotCompareFilter.rawValue) filter",
                    fixTitle: "Show All",
                    fixAction: .switchCompareFilterToAll
                )
            }
        }
        let analyzedDS: SpotiflowDataset = (scopedComparison != nil && model.spotCompareFilter == .onlyB)
            ? (model.compareSpotiflowRun?.dataset ?? ds)
            : ds
        let hiddenLabels = model.effectiveHiddenSpotChannelLabels(for: analyzedDS)
        if hiddenLabels.contains(spot.channelLabel) {
            let chID = analyzedDS.channels.first(where: { $0.label == spot.channelLabel })?.id
            return .excludedFromAnalysis(
                reason: "channel \(spot.channelLabel) is hidden",
                fixTitle: "Show Channel",
                fixAction: .showChannel(channelID: chID)
            )
        }
        let effThresh = model.effectiveSpotThreshold(for: spot.channelLabel)
        if spot.probability < effThresh {
            let targetP = max(0.0, floor(spot.probability * 100.0) / 100.0)
            return .excludedFromAnalysis(
                reason: String(format: "p %.3f < %.2f threshold", spot.probability, effThresh),
                fixTitle: String(format: "Lower p to %.2f", targetP),
                fixAction: .lowerThreshold(channelLabel: spot.channelLabel, targetP: targetP)
            )
        }
        if !activeScope.contains(spot) {
            return .excludedFromAnalysis(
                reason: "outside \(honestScopeLabel(activeScope))",
                fixTitle: "Scope Around Spot",
                fixAction: .scopeAroundSpot(spot)
            )
        }
        switch model.spotCellFilter {
        case .all:
            break
        case .inCell:
            if !spot.isInsideCell {
                return .excludedFromAnalysis(
                    reason: "outside cells (In Cells filter)",
                    fixTitle: "Show All Cells",
                    fixAction: .clearCellFilter
                )
            }
        case .outsideCell:
            if spot.isInsideCell {
                return .excludedFromAnalysis(
                    reason: "inside cell (Outside filter)",
                    fixTitle: "Show All Cells",
                    fixAction: .clearCellFilter
                )
            }
        }
        guard let overlapAnalysis else {
            return .computing
        }
        if let cl = overlapAnalysis.clusterBySpotID[spot.id] {
            if filteredOverlapClusters.contains(where: { $0.id == cl.id }) {
                return .inVisibleCluster(cl)
            }
            return .inFilteredOutCluster(cl)
        }
        let nearest = cachedNearestOtherChannelPartner.flatMap { $0.forSpotID == spot.id ? $0 : nil }
        if let nearest, nearest.distancePx <= model.spotOverlapRadiusPx {
            if !activeScope.contains(nearest.spot) {
                return .partnerOutsideScope(nearest)
            }
            return .partnerPairedElsewhere(nearest)
        }
        return .noOverlap(nearest)
    }

    private func performOverlapFix(_ fix: SelectedSpotOverlapFix) {
        switch fix {
        case .switchToSpotRun(let spotID, let runID):
            pendingSwitchSpotRestore = (spotID: spotID, runID: runID)
            model.selectSpotiflowRun(runID)
        case .switchCompareFilterToAll:
            pendingFocusSelectedSpotInOverlap = true
            model.spotCompareFilter = .all
        case .showChannel(let channelID):
            pendingFocusSelectedSpotInOverlap = true
            if let channelID {
                model.toggleSpotChannel(channelID)
            } else {
                model.showAllSpotChannels()
            }
        case .lowerThreshold(let channelLabel, let targetP):
            pendingFocusSelectedSpotInOverlap = true
            if model.hasCustomPerChannelSpotThresholds || model.spotChannelThresholds[channelLabel] != nil {
                model.setSpotChannelThreshold(targetP, for: channelLabel)
            } else {
                model.setSpotProbThreshold(targetP)
            }
        case .scopeAroundSpot(let spot):
            highBitCellScope = nil
            pendingFocusSelectedSpotInOverlap = true
            let preservedRadius: Double = {
                if case .spotNeighborhood(_, _, _, let rad) = activeScope { return rad }
                return 64
            }()
            model.spotInvestigationScope = .spotNeighborhood(spotID: spot.id, centerX: spot.xPx, centerY: spot.yPx, radiusPx: preservedRadius)
        case .clearCellFilter:
            pendingFocusSelectedSpotInOverlap = true
            model.spotCellFilter = .all
            model.invalidateSpotCaches()
        }
    }

    private func revealOverlapCluster(_ cl: SpotOverlapCluster) {
        overlapColorFilter = .anyMulti
        selectedComboSignature = nil
        selectedClusterID = cl.id
        rebuildOverlapRowsCache()
        overlapScrollToRowID = "\(cl.id)"
        overlapScrollToRowToken &+= 1
        syncCanvasOverlapHighlightIfActive()
        updateClusterLoupe(for: cl)
    }

    private func effectivePSFChannelSummary(from ensemble: SpotPSFEnsembleSummary?) -> SpotPSFChannelSummary? {
        guard let ensemble, !ensemble.channels.isEmpty else { return nil }
        if let explicit = selectedPSFChannelLabel {
            return ensemble.channels.first(where: { $0.channelLabel == explicit })
        }
        if let sp = selectedSpot,
           let nativeMatch = ensemble.channels.first(where: { $0.channelLabel == sp.channelLabel }) {
            return nativeMatch
        }
        return ensemble.channels.first(where: { $0.reliableCount > 0 }) ?? ensemble.channels.first
    }

    var body: some View {
        attachImageDataObservers(
            attachCompareAndDisplayObservers(
                attachFilterObservers(
                    attachSelectionObservers(rootContent)
                )
            )
        )
    }

    private var rootContent: some View {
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
            listTab = initialTab
            model.activeSpotInvestigatorListTabIsOverlap = (initialTab == .colocalization)
            selectedSpotID = model.selectedSpotID
            selectedPSFChannelLabel = nil
            pendingFocusSelectedSpotInOverlap = (initialTab == .colocalization && model.selectedSpotID != nil)
            lastObservedVisMask = currentChannelVisMask
            recomputeAnalytics()
            rebuildOverlapRowsCache()
        }
        .onDisappear {
            overlapTask?.cancel()
            overlapTask = nil
            overlapToken &+= 1
            isComputingOverlap = false
            crossChannelPSFTask?.cancel()
            crossChannelPSFTask = nil
            crossChannelPSFToken &+= 1
            scopeCropDebounceTask?.cancel()
            scopeCropDebounceTask = nil
            psfEnsembleToken &+= 1
            isComputingPSFEnsemble = false
            if analyticsTask != nil {
                analyticsTask?.cancel()
                analyticsTask = nil
                lastAnalyticsSignature = ""
            }
            model.activeSpotInvestigatorListTabIsOverlap = false
        }
    }

    private func attachSelectionObservers<V: View>(_ content: V) -> some View {
        content
            .onChange(of: model.activeSpotiflowRun?.id) { _, _ in
                handleActiveRunChanged()
            }
            .onChange(of: model.selectedSpotID) { _, newID in
                handleSelectedSpotChanged(newID)
            }
            .onChange(of: selectedSpotID) { _, _ in
                refreshNearestOtherChannelPartner()
            }
            .onChange(of: model.selectedSpotRunID) { _, _ in
                guard model.selectedSpotID != nil else { return }
                if case .colocalization = listTab {
                    updateClusterLoupe(for: selectedCluster)
                    refreshNearestOtherChannelPartner()
                    return
                }
                if let sp = selectedSpot {
                    if heatmapAlpha > 0.01, let ds = dataset {
                        ensureHeatmapLoaded(for: sp, in: ds)
                    }
                    updateLoupe(for: sp)
                    refreshPSFChannelVisuals()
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
    }

    private func attachFilterObservers<V: View>(_ content: V) -> some View {
        content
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
            .onChange(of: model.maskLayerVersionToken) { _, _ in
                if let ds = dataset {
                    let hasCellMembership = (model.bundle?.hasMaskOverlay == true)
                        || ds.channels.contains(where: { $0.spotsInCells > 0 })
                    if !hasCellMembership && model.spotCellFilter != .all {
                        model.spotCellFilter = .all
                    }
                }
                recomputeAnalytics()
            }
            .onChange(of: model.spotCurationVersion) { _, _ in
                recomputeAnalytics()
            }
            .onChange(of: model.spotRevisionToken) { _, _ in
                recomputeAnalytics()
            }
            .onChange(of: calibrationSignature) { _, _ in
                recomputeAnalytics()
            }
    }

    private func attachCompareAndDisplayObservers<V: View>(_ content: V) -> some View {
        content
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
                handleDisplayRevisionChanged()
            }
            .onChange(of: model.spotStepRowSignal) { _, _ in
                guard !embedded || model.activeSpotsTab == .inspector else { return }
                stepScopedSpot(by: model.spotStepRowDelta)
            }
    }

    private func attachImageDataObservers<V: View>(_ content: V) -> some View {
        content
            .onChange(of: model.imagePixelGeneration) { _, _ in
                recomputeAnalytics()
            }
            .onChange(of: model.showRaw) { _, _ in
                recomputeAnalytics()
            }
            .onChange(of: listTab) { _, tab in
                model.activeSpotInvestigatorListTabIsOverlap = (tab == .colocalization)
                if tab == .psfSize {
                    if (psfEnsembleNeedsRefresh || psfEnsemble == nil) && !isComputingPSFEnsemble {
                        psfEnsembleNeedsRefresh = false
                        recomputePSFEnsemble()
                    } else if !isComputingPSFEnsemble {
                        refreshPSFChannelVisuals()
                    }
                } else if tab == .colocalization {
                    refreshNearestOtherChannelPartner()
                } else {
                    cachedNearestOtherChannelPartner = nil
                }
            }
            .onChange(of: model.spotOverlapRadiusPx) { _, _ in
                recomputeOverlapAnalysis(updateLoupeIfOverlapTab: listTab == .colocalization, immediate: true)
                if listTab == .psfSize {
                    updateCrossChannelPSFCheck()
                }
            }
            .onChange(of: model.spotOverlapClusterStepSignal) { _, _ in
                stepSelectedOverlapCluster(by: model.spotOverlapClusterStepDelta)
            }
            .onChange(of: overlapRowsCacheKey) { _, _ in
                rebuildOverlapRowsCache()
            }
    }

    private func rebuildOverlapRowsCache() {
        let key = overlapRowsCacheKey
        guard key != cachedOverlapRowsKey else { return }
        let visible = filteredOverlapClusters
        let rawRows = buildOverlapClusterRows(visible)
        cachedOverlapSortedRows = ScientificDataTableSorter.sort(rawRows, by: overlapSortSpec)
        cachedOverlapClusterByID = Dictionary(visible.map { ("\($0.id)", $0) }, uniquingKeysWith: { first, _ in first })
        cachedOverlapRowsKey = key
    }

    private func stepScopedSpot(by delta: Int) {
        guard delta != 0 else { return }
        if case .colocalization = listTab {
            stepSelectedOverlapCluster(by: delta)
            return
        }
        let ordered = summary?.topSpots ?? []
        guard !ordered.isEmpty else { return }
        let curIdx = selectedSpotID.flatMap { sid in ordered.firstIndex(where: { $0.id == sid }) } ?? -1
        let nextIdx: Int
        if curIdx < 0 {
            nextIdx = delta >= 0 ? 0 : ordered.count - 1
        } else {
            nextIdx = (curIdx + (delta % ordered.count) + ordered.count) % ordered.count
        }
        let spot = ordered[nextIdx]
        selectedSpotID = spot.id
        model.selectedSpotID = spot.id
        model.selectedSpotRunID = currentTableRunID
        selectedPSFChannelLabel = nil
        if heatmapAlpha > 0.01, let ds = dataset {
            ensureHeatmapLoaded(for: spot, in: ds)
        }
        updateLoupe(for: spot)
        refreshPSFChannelVisuals()
        model.showSpotiflowOverlay = true
        model.focus(onImage: CGPoint(x: spot.xPx, y: spot.yPx), atScale: max(model.scale, 4.0))
        model.requestRedraw()
    }

    private func stepSelectedOverlapCluster(by delta: Int) {
        guard case .colocalization = listTab, delta != 0 else { return }
        rebuildOverlapRowsCache()
        let ordered = cachedOverlapSortedRows.compactMap { cachedOverlapClusterByID[$0.id] }
        guard !ordered.isEmpty else { return }
        let curIdx = selectedCluster.flatMap { cur in ordered.firstIndex(where: { $0.id == cur.id }) } ?? -1
        let nextIdx: Int
        if curIdx < 0 {
            nextIdx = delta >= 0 ? 0 : ordered.count - 1
        } else {
            nextIdx = (curIdx + (delta % ordered.count) + ordered.count) % ordered.count
        }
        let nextCluster = ordered[nextIdx]
        selectedClusterID = nextCluster.id
        updateClusterLoupe(for: nextCluster)
        if let anchor = nextCluster.spots.first {
            selectedSpotID = anchor.id
            model.selectedSpotID = anchor.id
            model.selectedSpotRunID = currentTableRunID
            model.showSpotiflowOverlay = true
            model.focus(onImage: CGPoint(x: nextCluster.centroidX, y: nextCluster.centroidY), atScale: max(model.scale, 4.0))
            model.requestRedraw()
        }
    }

    private func handleActiveRunChanged() {
        heatmapToken += 1
        loadedHeatmaps = [:]
        loadingHeatmapKeys = []
        isLoadingHeatmap = false
        heatmapAlpha = 0
        if let restore = pendingSwitchSpotRestore {
            pendingSwitchSpotRestore = nil
            selectedSpotID = restore.spotID
            model.selectedSpotID = restore.spotID
            model.selectedSpotRunID = restore.runID
            pendingFocusSelectedSpotInOverlap = (listTab == .colocalization)
        } else {
            selectedSpotID = nil
        }
        selectedClusterID = nil
        selectedComboSignature = nil
        selectedPSFChannelLabel = nil
        unmatchedSpotChannelLabel = nil
        clearCrossChannelPSFCheck()
        cachedNearestOtherChannelPartner = nil
        psfEnsembleToken &+= 1
        isComputingPSFEnsemble = false
        psfEnsemble = nil
        ensembleMeanPSFImage = nil
        psfEnsembleNeedsRefresh = true
        lastAnalyticsSignature = ""
        if let ds = dataset {
            normalizeListTab(for: ds)
        } else {
            listTab = .all
        }
        recomputeAnalytics(force: true)
    }

    private func handleSelectedSpotChanged(_ newID: Int?) {
        let isDirectTableClick = (newID != nil && newID == suppressNextOverlapAutoScrollSpotID)
        suppressNextOverlapAutoScrollSpotID = nil
        selectedSpotID = newID
        guard newID != nil else {
            if case .colocalization = listTab {
                updateClusterLoupe(for: selectedCluster)
            } else {
                updateLoupe(for: selectedSpot)
                refreshPSFChannelVisuals()
            }
            return
        }
        if case .colocalization = listTab {
            if isDirectTableClick {
                return
            }
            if let sp = selectedSpot, isSelectedSpotInAnalyzedRun, !activeScope.contains(sp) {
                pendingFocusSelectedSpotInOverlap = true
                model.spotInvestigationScope = .spotNeighborhood(spotID: sp.id, centerX: sp.xPx, centerY: sp.yPx, radiusPx: 64)
                return
            }
            focusSelectedSpotInOverlap(from: overlapAnalysis, scrollToRow: true)
            return
        }
        // When selecting a new spot, let PSF histogram & Mean PSF follow the clicked spot's channel by default!
        selectedPSFChannelLabel = nil
        if let sp = selectedSpot {
            if heatmapAlpha > 0.01, let ds = dataset {
                ensureHeatmapLoaded(for: sp, in: ds)
            }
            updateLoupe(for: sp)
            refreshPSFChannelVisuals()
        } else {
            updateLoupe(for: nil)
            clearCrossChannelPSFCheck()
        }
    }

    private func focusSelectedSpotInOverlap(from analysis: SpotOverlapAnalysisResult?, scrollToRow: Bool = true) {
        let sid = selectedSpotID ?? model.selectedSpotID
        if let sid, isSelectedSpotInAnalyzedRun, let cl = analysis?.clusterBySpotID[sid] {
            if (overlapColorFilter == .threePlus && cl.colorCount < 3)
                || (overlapColorFilter == .twoOnly && cl.colorCount != 2) {
                overlapColorFilter = .anyMulti
            }
            if let sig = selectedComboSignature, cl.signature != sig && cl.shortSignature != sig {
                selectedComboSignature = nil
            }
            selectedClusterID = cl.id
            rebuildOverlapRowsCache()
            if scrollToRow {
                overlapScrollToRowID = "\(cl.id)"
                overlapScrollToRowToken &+= 1
            }
            cachedNearestOtherChannelPartner = nil
            updateClusterLoupe(for: cl)
        } else if let sp = selectedSpot {
            selectedClusterID = nil
            refreshNearestOtherChannelPartner()
            updateSpotCompositeOverlapLoupe(for: sp)
        } else if selectedSpotID != nil {
            selectedClusterID = nil
            cachedNearestOtherChannelPartner = nil
            updateClusterLoupe(for: nil)
        } else {
            let first = filteredOverlapClusters.first
            selectedClusterID = first?.id
            updateClusterLoupe(for: first)
        }
    }

    private func scheduleDebouncedScopeCropPreview(delayMs: Int = 200) {
        scopeCropDebounceTask?.cancel()
        scopeCropDebounceTask = Task {
            if delayMs > 0 {
                try? await Task.sleep(for: .milliseconds(delayMs))
            }
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard !Task.isCancelled else { return }
                refreshScopeCropPreview()
                if case .colocalization = listTab {
                    updateClusterLoupe(for: selectedCluster)
                } else {
                    updateLoupe(for: selectedSpot)
                    refreshPSFChannelVisuals()
                }
            }
        }
    }

    private func handleDisplayRevisionChanged() {
        let visMask = currentChannelVisMask
        let visChanged = (visMask != lastObservedVisMask)
        if visChanged {
            lastObservedVisMask = visMask
        }
        if model.spotSyncWithImageChannels && visChanged {
            recomputeAnalytics()
        } else {
            scheduleDebouncedScopeCropPreview(delayMs: 200)
        }
    }

    // MARK: - Header

    private var headerBar: some View {
        let sum = summary
        return HStack(spacing: 8) {
            Image(systemName: "dot.scope")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(WorkbenchPalette.emerald)
            VStack(alignment: .leading, spacing: 1) {
                Text("Spot PSF & Overlap")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(Darkroom.text)
                    .lineLimit(1)
                if let ds = dataset {
                    let passing = sum?.passingCount ?? 0
                    let inScope = sum?.totalInScope ?? ds.totalCount
                    let isNativeScore = (ds.modelName ?? "").lowercased().contains("radialsymmetry")
                        || (ds.modelName ?? "").lowercased().contains("dog")
                    let pInfo = model.hasCustomPerChannelSpotThresholds
                        ? (isNativeScore ? "per-ch SNR score" : "per-ch prob")
                        : String(format: isNativeScore ? "SNR score ≥ %.2f" : "prob ≥ %.2f", model.spotProbThreshold)
                    Text(verbatim: String(
                        format: "%@: %@ passing / %@ in scope (%@ total · %d ch) · %@%@",
                        honestScopeLabel(activeScope), Fmt.grouped(passing), Fmt.grouped(inScope),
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

            WorkbenchWindowTrailingControls(model: model, kind: .spotManager, showPin: true, onClose: nil)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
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
            Text("Scope")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(Darkroom.tertiary)
                .fixedSize()

            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                    let activeCellID32 = model.selectedCellID32 ?? model.selectedCellID.map(UInt32.init)
                    if let cid32 = activeCellID32 {
                        let isCellScope: Bool = {
                            if case .cell(let c) = activeScope { return c == cid32 }
                            return matchesHighBitCellScope(activeScope, cellID: cid32)
                        }()
                        Button {
                            scopeToCell(cid32)
                        } label: {
                            Label { Text(verbatim: "Cell #\(cid32)") } icon: { Image(systemName: "circle.dotted") }
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: isCellScope))
                    }

                    let roiScopeRect: CGRect? = {
                        if let r = model.spotROIRect, r.width >= AppModel.minROISizePx, r.height >= AppModel.minROISizePx {
                            return r
                        }
                        if let ctx = model.activeRegionContext, ctx.rect.width >= AppModel.minROISizePx, ctx.rect.height >= AppModel.minROISizePx {
                            return ctx.rect
                        }
                        if case .region(let x0, let y0, let x1, let y1) = activeScope {
                            let isHighBitCell = highBitCellScope.map { matchesHighBitCellScope(activeScope, cellID: $0.cellID) } ?? false
                            if !isHighBitCell && !isHotspotScope(activeScope, in: ds) {
                                return CGRect(x: x0, y: y0, width: max(0, x1 - x0), height: max(0, y1 - y0))
                            }
                        }
                        return nil
                    }()
                    if let r = roiScopeRect, r.width >= AppModel.minROISizePx, r.height >= AppModel.minROISizePx {
                        let isROIScope: Bool = {
                            if let hb = highBitCellScope, matchesHighBitCellScope(activeScope, cellID: hb.cellID) { return false }
                            if case .region(let x0, let y0, let x1, let y1) = activeScope {
                                return abs(x0 - Double(r.minX)) < 0.5
                                    && abs(y0 - Double(r.minY)) < 0.5
                                    && abs(x1 - Double(r.maxX)) < 0.5
                                    && abs(y1 - Double(r.maxY)) < 0.5
                            }
                            return false
                        }()
                        Button {
                            highBitCellScope = nil
                            model.spotInvestigationScope = .region(minX: r.minX, minY: r.minY, maxX: r.maxX, maxY: r.maxY)
                        } label: {
                            Label { Text(verbatim: "ROI \(Int(r.width.rounded()))×\(Int(r.height.rounded()))") } icon: { Image(systemName: "rectangle.dashed") }
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: isROIScope))
                    }

                    if let sid = model.selectedSpotID, let sp = SpotiflowOverlayChannelMatcher.findSpot(id: sid, in: selectedSpotDS.spots) {
                        let neighborhoodRadius: Double = {
                            if case .spotNeighborhood(let id, _, _, let rad) = activeScope, id == sid { return rad }
                            return 64
                        }()
                        let isSpotScope: Bool = { if case .spotNeighborhood(let id, _, _, _) = activeScope { return id == sid }; return false }()
                        Button {
                            highBitCellScope = nil
                            model.spotInvestigationScope = .spotNeighborhood(spotID: sp.id, centerX: sp.xPx, centerY: sp.yPx, radiusPx: neighborhoodRadius)
                        } label: {
                            Label { Text(verbatim: "Around #\(sid) (±\(Int(neighborhoodRadius.rounded())) px)") } icon: { Image(systemName: "scope") }
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: isSpotScope))
                        .help(Text(verbatim: "Scope analytics to all passing spots within ±\(Int(neighborhoodRadius.rounded())) px of Spot #\(sid)"))
                    }

                    if let vp = model.currentViewportImageRect() {
                        let isVP: Bool = { if case .viewport = activeScope { return true }; return false }()
                        Button {
                            highBitCellScope = nil
                            model.spotInvestigationScope = .viewport(minX: vp.minX, minY: vp.minY, maxX: vp.maxX, maxY: vp.maxY)
                        } label: {
                            Label("Current View", systemImage: "viewfinder")
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: isVP))
                    }

                    Button {
                        highBitCellScope = nil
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
        let canExportCurrentTab: Bool = {
            switch listTab {
            case .psfSize:
                return (psfEnsemble?.totalReliable ?? 0) > 0
            case .colocalization:
                return !filteredOverlapClusters.isEmpty
            case .all:
                return (summary?.passingCount ?? 0) > 0
            case .channel(let lbl):
                return (summary?.perChannelPassing[lbl] ?? 0) > 0
            }
        }()

        let copyButtonTitle: String = {
            switch listTab {
            case .psfSize:
                return "Copy PSF Summary"
            case .colocalization:
                let count = filteredOverlapClusters.count
                return "Copy \(Fmt.grouped(count)) \(count == 1 ? "Cluster" : "Clusters")"
            case .all:
                let count = summary?.passingCount ?? 0
                return "Copy \(Fmt.grouped(count)) \(count == 1 ? "Spot" : "Spots")"
            case .channel(let lbl):
                let count = summary?.perChannelPassing[lbl] ?? 0
                return "Copy \(Fmt.grouped(count)) \(count == 1 ? "Spot" : "Spots")"
            }
        }()

        return HStack(spacing: 6) {
            if let cluster = ds.denseCluster {
                Button {
                    highBitCellScope = nil
                    model.spotInvestigationScope = .region(
                        minX: max(0, cluster.xPx - 64), minY: max(0, cluster.yPx - 64),
                        maxX: cluster.xPx + 64, maxY: cluster.yPx + 64
                    )
                } label: {
                    Label { Text(verbatim: "Hotspot (\(cluster.count))") } icon: { Image(systemName: "flame") }
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: isHotspotScope(activeScope, in: ds)))
                .fixedSize()
                .help("Scope immediately to the densest 128×128 px spot hotspot")
            }

            Button {
                copyFilteredSpotsTSV()
            } label: {
                Label(copyButtonTitle, systemImage: "doc.on.doc")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .fixedSize()
            .disabled(!canExportCurrentTab)
            .help(listTab == .colocalization
                  ? "Copy filtered multi-color overlap clusters as TSV"
                  : (listTab == .psfSize
                     ? "Copy per-channel PSF summary as TSV"
                     : "Copy currently filtered spots in scope to clipboard as TSV"))

            Button {
                exportCSV()
            } label: {
                Label("Export CSV…", systemImage: "tablecells")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .fixedSize()
            .disabled(!canExportCurrentTab)
            .help(listTab == .colocalization
                  ? "Export filtered multi-color overlap clusters as CSV"
                  : (listTab == .psfSize
                     ? "Export per-channel PSF summary as CSV"
                     : "Export currently filtered spots in scope as Spotiflow CSV"))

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
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .fixedSize()
            .help("Focus the main image and drag a box (or click a cell/spot) to update this investigator")
        }
    }

    private var emptyState: some View {
        let isLabelMask = (model.bundle?.isLabelMask == true)
        let canDetectSpots = (model.bundle != nil && !isLabelMask)
        return VStack(spacing: 12) {
            Image(systemName: "dot.scope")
                .font(.system(size: 32, weight: .light))
                .foregroundStyle(Darkroom.tertiary)
            Text("No spots loaded")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Darkroom.text)
            Text(isLabelMask
                 ? "Spot detection requires a fluorescence image — open a fluorescence image to find or import spots."
                 : "Find subpixel spots directly with DoG + Radial Symmetry, run Spotiflow, or import a CSV (RS-FISH, TrackMate, Big-FISH, or Spotiflow).")
                .font(.system(size: 11.5))
                .foregroundStyle(isLabelMask ? Darkroom.amber : Darkroom.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 460)
            HStack(spacing: 8) {
                Button {
                    model.ensureSpotDetectionChannelsInitialized()
                    model.runInstantRadialSymmetryLayer()
                } label: {
                    HStack(spacing: 5) {
                        if model.isRunningInstantSpots {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "bolt.fill")
                        }
                        Text("Find Spots (DoG + Radial Symmetry)")
                    }
                }
                .buttonStyle(DarkroomButtonStyle(prominent: true))
                .disabled(!canDetectSpots || model.isRunningInstantSpots)
                .help(isLabelMask
                      ? "Spot detection requires a fluorescence image"
                      : "Native 2D Difference-of-Gaussians + Radial Symmetry subpixel spot detection")

                Button {
                    model.openRunner(.spots)
                } label: {
                    Label("Run Spotiflow…", systemImage: "play.fill")
                }
                .buttonStyle(DarkroomButtonStyle())
                .disabled(!canDetectSpots)
                .help(isLabelMask
                      ? "Spot detection requires a fluorescence image"
                      : "Open Spotiflow AI spot detection runner (MPS/GPU)")

                Button { model.presentLoadSpotiflowCSVPanel() } label: {
                    Label("Import CSV…", systemImage: "doc.badge.plus")
                }
                .buttonStyle(DarkroomButtonStyle())
                .disabled(!canDetectSpots)
                .help(isLabelMask
                      ? "Spot detection and CSV import require a fluorescence image"
                      : "Import Fiji RS-FISH, TrackMate, Big-FISH, or Spotiflow CSV detections as a new spot layer")
            }
        }
        .padding(24)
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
                        Text(verbatim: "Spot Layers (\(runs.count))")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(Darkroom.secondary)
                            .lineLimit(1)
                        Spacer(minLength: 2)
                        if cmp != nil {
                            Button("Stop A↔B") {
                                model.toggleSpotiflowCompare(with: nil)
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true))
                        }
                        Button {
                            showDisplayPopover.toggle()
                        } label: {
                            Image(systemName: "slider.horizontal.3")
                                .font(.system(size: 10))
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: showDisplayPopover))
                        .help("Spot color mode & marker style")
                        .popover(isPresented: $showDisplayPopover, arrowEdge: .bottom) {
                            investigatorDisplayPopover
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
                                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                                        .foregroundStyle(Darkroom.secondary)
                                        .fixedSize()

                                    if runs.count >= 2 && !isActive {
                                        Button {
                                            model.toggleSpotiflowCompare(with: r.id)
                                        } label: {
                                            Text("B")
                                                .font(.system(size: 10, weight: .heavy, design: .monospaced))
                                                .frame(width: 20, height: 20)
                                                .foregroundStyle(isCompareB ? Color.black.opacity(0.88) : Darkroom.secondary)
                                                .background(RoundedRectangle(cornerRadius: 4).fill(isCompareB ? WorkbenchPalette.amber : Color.white.opacity(0.08)))
                                                .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)
                                        .help(Text(verbatim: isCompareB ? "Stop comparing against \(displayName)" : "Compare active layer A vs \(displayName) (B)"))
                                    }

                                    DarkroomEyeToggle(
                                        isVisible: isVisible && model.showSpotiflowOverlay,
                                        bordered: false,
                                        compact: true,
                                        helpText: (isVisible && model.showSpotiflowOverlay) ? "Hide \(displayName)" : "Show \(displayName)"
                                    ) {
                                        model.toggleSpotLayerVisibility(r.id)
                                    }

                                    Button {
                                        model.removeSpotLayer(r.id)
                                    } label: {
                                        Image(systemName: "trash")
                                            .font(.system(size: 10))
                                            .foregroundStyle(Darkroom.tertiary)
                                            .frame(width: 22, height: 22)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .help(Text(verbatim: "Remove \(displayName) from session"))
                                }
                                .padding(.horizontal, 7).padding(.vertical, 4)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(isActive ? Color.white.opacity(0.10) : Darkroom.card)
                                .overlay(alignment: .leading) {
                                    if isActive {
                                        Rectangle().fill(layerColor).frame(width: 2)
                                    } else if isCompareB {
                                        Rectangle().fill(WorkbenchPalette.amber).frame(width: 2)
                                    }
                                }
                                .clipShape(RoundedRectangle(cornerRadius: 6))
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
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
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
                                    case .onlyA: Color(hex: 0x56B4D3)
                                    case .onlyB: WorkbenchPalette.amber
                                    }
                                    Button {
                                        model.spotCompareFilter = f
                                    } label: {
                                        HStack(spacing: 3) {
                                            if let dotColor { Circle().fill(dotColor).frame(width: 5.5, height: 5.5) }
                                            Text(verbatim: "\(f.rawValue) \(countStr)")
                                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                                .lineLimit(1)
                                                .minimumScaleFactor(0.8)
                                        }
                                    }
                                    .buttonStyle(DarkroomButtonStyle(compact: true, active: model.spotCompareFilter == f, fill: true))
                                }
                            }
                        }
                        .padding(7)
                        .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).fill(Darkroom.card))
                    }
                }
            }

            // Probability distribution histogram (precomputed 32 bins — O(1) draw!)
            let perChannelSliderTarget: String? = {
                guard ds.channels.count > 1, case .channel(let lbl) = listTab else { return nil }
                return lbl
            }()
            let isNativeHistScore = (ds.modelName ?? "").lowercased().contains("radialsymmetry")
                || (ds.modelName ?? "").lowercased().contains("dog")
            HStack(spacing: 4) {
                Text(verbatim: "\(isNativeHistScore ? "SNR Score" : "Probability") (\(honestScopeLabel(activeScope)))")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Darkroom.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                let focusThreshold: Double = perChannelSliderTarget.map { model.effectiveSpotThreshold(for: $0) } ?? model.spotProbThreshold
                Text(verbatim: model.hasCustomPerChannelSpotThresholds && perChannelSliderTarget == nil && ds.channels.count > 1
                     ? (isNativeHistScore ? "per-ch score" : "per-ch prob")
                     : String(format: isNativeHistScore ? "SNR score ≥ %.2f" : "prob ≥ %.2f", focusThreshold))
                    .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(model.hasCustomPerChannelSpotThresholds && perChannelSliderTarget == nil && ds.channels.count > 1 ? Darkroom.amber : Darkroom.text)
            }

            let activeHistThreshold: Double = perChannelSliderTarget.map { model.effectiveSpotThreshold(for: $0) } ?? model.spotProbThreshold
            let globalThresholdResetsOverrides = (perChannelSliderTarget == nil && model.hasCustomPerChannelSpotThresholds)
            ProbabilityHistogramView(
                bins: sum?.probabilityBins ?? Array(repeating: 0, count: 32),
                threshold: activeHistThreshold,
                onScrubThreshold: { v in
                    if let lbl = perChannelSliderTarget {
                        model.setSpotChannelThreshold(v, for: lbl)
                    } else {
                        model.setSpotProbThreshold(v)
                    }
                }
            )
            .frame(height: 82)
            .background(RoundedRectangle(cornerRadius: 8).fill(Darkroom.well))
            .help(globalThresholdResetsOverrides
                  ? "Per-channel probability overrides are active — dragging across this global histogram resets all per-channel overrides to a uniform probability threshold"
                  : "Click or drag across the histogram to scrub the probability threshold")

            HStack(spacing: 6) {
                Text("0.00").font(.system(size: 10, design: .monospaced)).foregroundStyle(Darkroom.tertiary)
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
                        }
                    ),
                    in: 0.0...0.99
                )
                .controlSize(.small)
                .help(Text(verbatim: globalThresholdResetsOverrides
                           ? "Per-channel probability overrides are active — dragging this global slider resets all per-channel overrides to a uniform probability threshold"
                           : (perChannelSliderTarget.map { "Adjust probability threshold for \($0)" } ?? "Adjust global probability threshold across all channels")))
                Text("0.99").font(.system(size: 10, design: .monospaced)).foregroundStyle(Darkroom.tertiary)
            }

            // Spatial filter (recessed DarkroomSegmentedSwitch)
            let hasCellMembership = (model.bundle?.hasMaskOverlay == true)
                || ds.channels.contains(where: { $0.spotsInCells > 0 })
            let disabledCellFilters: Set<SpotCellFilter> = hasCellMembership ? [] : [.inCell, .outsideCell]
            let activeMaskCaption: String = {
                if let name = model.activeMaskLayer?.name.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
                    return "Mask: \(name)"
                }
                if model.bundle?.hasMaskOverlay == true {
                    return "Mask: Active mask"
                }
                return "No mask"
            }()
            VStack(alignment: .leading, spacing: 2) {
                DarkroomSegmentedSwitch(
                    options: SpotCellFilter.allCases.map { (value: $0, title: $0 == .inCell ? "In Cells" : $0.rawValue) },
                    selection: model.spotCellFilter,
                    compact: true,
                    fill: true,
                    disabledValues: disabledCellFilters
                ) { f in
                    model.spotCellFilter = f
                    model.invalidateSpotCaches()
                }
                Text(verbatim: activeMaskCaption)
                    .font(.system(size: 10))
                    .foregroundStyle(Darkroom.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .padding(.leading, 2)
                    .help("Active segmentation mask used for In Cells / Outside filtering: \(activeMaskCaption)")
            }

            // Channel-viewer style Spot Channels header (All / Sync / Sync prob + per-channel Eye, Solo & prob slider)
            HStack(spacing: 4) {
                Text(verbatim: "Channels (\(ds.channels.count))")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Darkroom.secondary)
                Spacer(minLength: 2)
                if model.hasCustomPerChannelSpotThresholds {
                    Button("Sync prob") {
                        model.resetSpotChannelThresholds()
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .help("Reset all per-channel probability overrides back to global threshold")
                }
                Button("All") {
                    model.showAllSpotChannels()
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: !model.spotSyncWithImageChannels && model.hiddenSpotChannels.isEmpty))
                Button("Sync") {
                    model.toggleSpotSyncWithImageChannels()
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
                    let activePSFLabel = effectivePSFChannelSummary(from: psfEnsemble)?.channelLabel
                    let isTabSelected = (listTab == .channel(ch.label))
                        || (listTab == .psfSize && activePSFLabel == ch.label)
                    let chThresh = model.effectiveSpotThreshold(for: ch.label)
                    let hasOverride = model.spotChannelThresholds[ch.label] != nil
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Button {
                                if listTab == .psfSize {
                                    selectedPSFChannelLabel = ch.label
                                    refreshPSFChannelVisuals()
                                } else {
                                    listTab = (listTab == .channel(ch.label)) ? .all : .channel(ch.label)
                                    recomputeAnalytics()
                                }
                            } label: {
                                HStack(spacing: 6) {
                                    Circle().fill(tint).frame(width: 8, height: 8).opacity(isHidden ? 0.25 : 1)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(verbatim: ch.label)
                                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                            .foregroundStyle(isHidden ? Darkroom.tertiary : Darkroom.text)
                                            .lineLimit(1)
                                        let scopeCountText = inScopeTotal >= 10_000
                                            ? String(format: "%.1fk", Double(inScopeTotal) / 1000.0)
                                            : Fmt.grouped(inScopeTotal)
                                        Text(verbatim: String(
                                            format: "med %.2f · %@%@",
                                            ch.medianProbability, scopeCountText,
                                            ch.heatmapURL != nil ? " · hm" : ""
                                        ))
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(Darkroom.tertiary)
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.85)
                                    }
                                    Spacer(minLength: 0)
                                    Text(verbatim: Fmt.grouped(passing))
                                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(isHidden ? Darkroom.tertiary : Darkroom.text)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help(String(
                                format: "Click to focus spot list strictly on %@ (med %.2f · %@ in scope%@)",
                                ch.label, ch.medianProbability, Fmt.grouped(inScopeTotal),
                                ch.heatmapURL != nil ? " · heatmap available" : ""
                            ))
                            DarkroomEyeToggle(
                                isVisible: !isHidden,
                                helpText: isHidden ? "Show \(ch.label) spots" : "Hide \(ch.label) spots"
                            ) {
                                model.toggleSpotChannel(ch.id)
                            }
                            if ds.channels.count > 1 {
                                DarkroomSoloButton(
                                    isSoloed: model.isSpotChannelSoloed(ch.id),
                                    helpText: "Solo \(ch.label) spots"
                                ) {
                                    model.soloSpotChannel(ch.id)
                                }
                            }
                        }

                        if ds.channels.count > 1 {
                            HStack(spacing: 5) {
                                Text("prob")
                                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(hasOverride ? tint : Darkroom.tertiary)
                                Slider(
                                    value: Binding(
                                        get: { model.effectiveSpotThreshold(for: ch.label) },
                                        set: {
                                            model.setSpotChannelThreshold($0, for: ch.label)
                                        }
                                    ),
                                    in: 0.0...0.99
                                )
                                .controlSize(.mini)
                                Text(verbatim: String(format: "%.2f", chThresh))
                                    .font(.system(size: 10, weight: hasOverride ? .bold : .medium, design: .monospaced))
                                    .foregroundStyle(hasOverride ? tint : Darkroom.secondary)
                                    .frame(width: 32, alignment: .trailing)
                            }
                        }
                    }
                    .padding(.horizontal, 9).padding(.vertical, 6)
                    .background(isTabSelected ? Color.white.opacity(0.10) : Darkroom.card)
                    .overlay(alignment: .leading) {
                        if isTabSelected || !isHidden {
                            Rectangle()
                                .fill(isTabSelected ? tint : tint.opacity(0.45))
                                .frame(width: 2)
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard))
                }
            }

            // Per-cell spot counts ranking (click to scope right into that cell or jump on canvas!)
            if let sum, !sum.topCells.isEmpty {
                HStack {
                    Text(verbatim: "Spots per Cell (\(sum.totalCellsWithSpots))")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Darkroom.secondary)
                    Spacer()
                    Text(verbatim: String(format: "mean %.1f / cell", sum.meanSpotsPerCell))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(Darkroom.text)
                }

                ScrollView {
                    LazyVStack(spacing: 3) {
                        let maxC = max(1, sum.topCells.first?.count ?? 1)
                        ForEach(sum.topCells, id: \.cellID) { item in
                            let isScoped: Bool = { if case .cell(let c) = activeScope { return c == item.cellID }; return false }()
                            HStack(spacing: 6) {
                                Button {
                                    scopeToCell(item.cellID)
                                } label: {
                                    HStack(spacing: 8) {
                                        spotCellIDPill(item.cellID)
                                        GeometryReader { g in
                                            RoundedRectangle(cornerRadius: DarkroomMetrics.radiusBadge)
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
                                .help(Text(verbatim: "Scope Investigator to Cell #\(item.cellID)"))

                                Button {
                                    model.showSpotiflowOverlay = true
                                    model.bringMainWindowToFront()
                                    if item.cellID <= UInt32(UInt16.max) {
                                        model.selectAndCenter(cell: UInt16(item.cellID))
                                    } else {
                                        model.selectCell32(id: item.cellID)
                                        if let b = model.bundle,
                                           let r = model.activeMask32Plane(for: b)?.boundingRect(of: item.cellID, padPx: 0) {
                                            model.focus(onImage: CGPoint(x: r.midX, y: r.midY), atScale: 2.0)
                                        }
                                    }
                                } label: {
                                    Image(systemName: "arrow.up.right.square")
                                        .font(.system(size: 10))
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true))
                                .help(Text(verbatim: "Jump to Cell #\(item.cellID) on the full canvas"))
                            }
                            .padding(.horizontal, 7).padding(.vertical, 3)
                            .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl).fill(isScoped ? WorkbenchPalette.emerald.opacity(0.16) : Darkroom.card.opacity(0.55)))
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

    private var investigatorDisplayPopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Spot Display")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(Darkroom.text)

            VStack(alignment: .leading, spacing: 5) {
                Text("Color")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Darkroom.secondary)
                HStack(spacing: 4) {
                    ForEach(SpotColorMode.allCases, id: \.self) { m in
                        let lbl: String = switch m {
                        case .channel: "By Ch"
                        case .layer: "By Layer"
                        case .probability: "By Prob"
                        }
                        Button(lbl) {
                            model.spotColorMode = m
                            model.requestRedraw()
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: model.spotColorMode == m, fill: true))
                        .help(m == .channel ? "Color spots by fluorescence channel" : (m == .layer ? "Color spots by spot layer color" : "Color spots by probability"))
                    }
                }
            }

            VStack(alignment: .leading, spacing: 5) {
                Text("Style")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Darkroom.secondary)
                HStack(spacing: 4) {
                    ForEach([(0, "Rings"), (1, "Dots"), (2, "Cross")], id: \.0) { code, label in
                        Button(label) {
                            model.spotMarkerStyle = code
                            if !model.showSpotiflowOverlay && !model.allSpotiflowRuns.isEmpty { model.toggleSpots() }
                            model.requestRedraw()
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: model.spotMarkerStyle == code, fill: true))
                    }
                }
            }
        }
        .padding(12)
        .frame(width: 248)
        .background(Darkroom.card)
        .preferredColorScheme(.dark)
    }

    // MARK: - Right Column: Subpixel PSF Loupe + Per-Channel Tabs & Multi-Color Spot Overlap Finder

    private func loupeAndTableColumn(_ ds: SpotiflowDataset) -> some View {
        let topSpots = summary?.topSpots ?? []
        let passingTotal = summary?.passingCount ?? 0
        let currentSpot = selectedSpot
        let currentSelID = currentSpot?.id
        let activeCluster = selectedCluster
        let overlap = overlapAnalysis
        let visibleClusters = filteredOverlapClusters
        let isColocTab = (listTab == .colocalization && ds.channels.count >= 2)
        let activePSFChannelLabel = effectivePSFChannelSummary(from: psfEnsemble)?.channelLabel

        return VStack(alignment: .leading, spacing: 10) {
            // Top Inspector Card: Fluid width measurement with flexible height (`minHeight: 224`) so ROI Map + 8× PSF Loupe + Metrics + Action Buttons NEVER clip!
            let innerW = max(360, topInspectorCardWidth - 20)
            let previewSide = min(224.0, max(124.0, floor((innerW - 260.0) * 0.5)))
            HStack(alignment: .top, spacing: 10) {
                scopeROIMapView(
                    ds: ds,
                    topSpots: topSpots,
                    currentSpot: currentSpot,
                    activeCluster: activeCluster,
                    clusters: visibleClusters,
                    isColocTab: isColocTab,
                    compactChrome: previewSide < CGFloat(156)
                )
                .frame(width: previewSide, height: previewSide)

                ZStack {
                    RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard)
                        .fill(Darkroom.canvas)
                        .overlay(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).strokeBorder(Darkroom.hairline))
                    if let img = loupeImage {
                        Image(nsImage: img)
                            .resizable()
                            .interpolation(.none)
                            .aspectRatio(1, contentMode: .fit)
                            .overlay {
                                if isColocTab, let cluster = activeCluster {
                                    ClusterLoupeOverlayCanvas(
                                        cluster: cluster,
                                        halfSizePx: 18,
                                        physicalSizeXUm: model.bundle?.physicalSizeXUm
                                    )
                                    .allowsHitTesting(false)
                                } else if !isColocTab, showPSFRingOnLoupe, let fit = selectedSpotPSF, let spot = currentSpot, fit.isReliable {
                                    PSFLoupeOverlayCanvas(fit: fit, spot: spot, halfSizePx: 18)
                                        .allowsHitTesting(false)
                                }
                            }
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                            .padding(5)
                    } else if !isColocTab, let unmatched = unmatchedSpotChannelLabel {
                        VStack(spacing: 5) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 16))
                                .foregroundStyle(WorkbenchPalette.amber)
                            Text("Channel unmatched")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(WorkbenchPalette.amber)
                            Text(verbatim: "No loaded image channel matches '\(unmatched)'.")
                                .font(.system(size: 10))
                                .foregroundStyle(Darkroom.secondary)
                                .multilineTextAlignment(.center)
                        }
                        .padding(10)
                    } else {
                        Text(isColocTab ? "Select an overlap cluster" : "Select a spot to inspect PSF")
                            .font(.system(size: 11))
                            .foregroundStyle(Darkroom.tertiary)
                            .multilineTextAlignment(.center)
                            .padding(8)
                    }
                    VStack {
                        HStack(spacing: 4) {
                            Text(isColocTab ? (activeCluster != nil ? "8× Cluster PSF" : "8× Multi-Ch Loupe") : "8× PSF Loupe")
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .foregroundStyle(Darkroom.text)
                                .lineLimit(1)
                                .fixedSize()
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(Capsule().fill(Color.black.opacity(0.76)))
                            Spacer(minLength: 2)
                        }
                        Spacer()
                        if !isColocTab, let fit = selectedSpotPSF, fit.isReliable {
                            let fwhmValueText = fit.fwhmXYNm.map { String(format: "%.0f nm", $0) }
                                ?? String(format: "%.2f px", fit.fwhmXYPx)
                            let fwhmPillText = isComputingPSFEnsemble
                                ? "This spot · \(fwhmValueText)"
                                : "FWHM \(fwhmValueText)"
                            HStack {
                                Spacer(minLength: 0)
                                Button {
                                    showPSFRingOnLoupe.toggle()
                                } label: {
                                    Text(verbatim: fwhmPillText)
                                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                                        .foregroundStyle(showPSFRingOnLoupe ? psfCyan : Darkroom.secondary)
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.84)
                                        .allowsTightening(true)
                                        .padding(.horizontal, 6).padding(.vertical, 2)
                                        .background(Capsule().fill(Color.black.opacity(0.78)))
                                        .overlay(Capsule().strokeBorder((showPSFRingOnLoupe ? psfCyan : Darkroom.hairline).opacity(0.6), lineWidth: 0.7))
                                        .contentShape(Capsule())
                                }
                                .buttonStyle(.plain)
                                .help(isComputingPSFEnsemble
                                      ? "Single-spot FWHM for this selected spot while ensemble PSF distribution is fitting — click to toggle ellipse overlay"
                                      : "Toggle 2D Gaussian FWHM ellipse overlay on the 8× PSF loupe")
                            }
                        }
                    }
                    .padding(7)
                }
                .frame(width: previewSide, height: previewSide)

                VStack(alignment: .leading, spacing: 7) {
                    if isColocTab, let cluster = activeCluster {
                        let badgeColor: Color = cluster.colorCount >= 3 ? WorkbenchPalette.gold : WorkbenchPalette.emerald
                        let compactSig = compactWavelengthSignature(for: cluster.channelsPresent, fallback: cluster.shortSignature)
                        let clusterSigPill = HStack(spacing: 4) {
                            HStack(spacing: 2.5) {
                                ForEach(cluster.channelsPresent, id: \.self) { chLabel in
                                    let nm = cluster.spots.first(where: { $0.channelLabel == chLabel })?.wavelengthNm
                                    Circle()
                                        .fill(model.spotChannelColor(wavelengthNm: nm, label: chLabel))
                                        .frame(width: 6.5, height: 6.5)
                                        .overlay(Circle().strokeBorder(Color.black.opacity(0.45), lineWidth: 0.5))
                                }
                            }
                            Text(verbatim: "\(cluster.colorCount)-color · \(compactSig)")
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .foregroundStyle(badgeColor)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(badgeColor.opacity(0.16)))
                        .fixedSize()

                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 6) {
                                Text(verbatim: "Cluster #\(cluster.id)")
                                    .font(.system(size: 13.5, weight: .bold, design: .monospaced))
                                    .foregroundStyle(badgeColor)
                                    .lineLimit(1)
                                    .fixedSize()
                                clusterSigPill
                                if let cid = cluster.cellID { spotCellIDPill(UInt32(cid)) }
                                Spacer(minLength: 0)
                            }
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 6) {
                                    Text(verbatim: "Cluster #\(cluster.id)")
                                        .font(.system(size: 13.5, weight: .bold, design: .monospaced))
                                        .foregroundStyle(badgeColor)
                                        .lineLimit(1)
                                    if let cid = cluster.cellID { spotCellIDPill(UInt32(cid)) }
                                    Spacer(minLength: 0)
                                }
                                clusterSigPill
                            }
                        }
                        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                            let meanStr = cluster.meanPairwiseDistanceNm.map { String(format: "%.2f px (%.0f nm)", cluster.meanPairwiseDistancePx, $0) }
                                ?? String(format: "%.2f px", cluster.meanPairwiseDistancePx)
                            let maxStr = cluster.maxPairwiseDistanceNm.map { String(format: "%.2f px (%.0f nm)", cluster.maxPairwiseDistancePx, $0) }
                                ?? String(format: "%.2f px", cluster.maxPairwiseDistancePx)
                            spotMetric("Mean Dist", meanStr, color: Darkroom.text)
                            spotMetric("Max Dist", maxStr, color: Darkroom.text)
                            spotMetric("Centroid", String(format: "(%.1f,%.1f) px", cluster.centroidX, cluster.centroidY), color: Darkroom.text)
                            let spotSummary = cluster.spots.map { "\(compactChannelToken($0.channelLabel)):#\($0.id)" }.joined(separator: " · ")
                            spotMetric("Member Spots", spotSummary, color: Darkroom.secondary)
                        }
                        Spacer(minLength: 0)
                        HStack(spacing: 5) {
                            Button {
                                if let anchor = cluster.spots.first {
                                    model.selectedSpotID = anchor.id
                                    model.selectedSpotRunID = currentTableRunID
                                }
                                model.showSpotiflowOverlay = true
                                model.bringMainWindowToFront()
                                model.focus(onImage: CGPoint(x: cluster.centroidX, y: cluster.centroidY), atScale: 8.0)
                                model.flashStatus(String(format: "Cluster #%d (%@) · mean Δ%.2f px", cluster.id, cluster.shortSignature, cluster.meanPairwiseDistancePx))
                            } label: {
                                Label("Zoom 8×", systemImage: "scope")
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true))
                            .fixedSize()

                            if model.canOpenZOrtho, let anchor = cluster.spots.first {
                                Button {
                                    model.openZOrthoForScope(.spotNeighborhood(spotID: anchor.id, centerX: cluster.centroidX, centerY: cluster.centroidY, radiusPx: 64))
                                } label: {
                                    Label("3D Z", systemImage: "cube")
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true))
                                .fixedSize()
                            }
                            Spacer(minLength: 0)
                        }
                        .layoutPriority(1)
                    } else if isColocTab, let s = currentSpot {
                        overlapSoloSpotInspectorCard(spot: s, ds: ds)
                    } else if let s = currentSpot {
                        let probColor: Color = s.probability < max(0.50, model.effectiveSpotThreshold(for: s.channelLabel))
                            ? WorkbenchPalette.amber
                            : Darkroom.text
                        let chCol = model.spotChannelColor(wavelengthNm: s.wavelengthNm, label: s.channelLabel)
                        let chPill = HStack(spacing: 4) {
                            Circle().fill(chCol).frame(width: 6, height: 6)
                            Text(verbatim: s.channelLabel)
                        }
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(chCol.opacity(0.16)))
                        .lineLimit(1)
                        .fixedSize()
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 5) {
                                Text(verbatim: "Spot #\(s.id)")
                                    .font(.system(size: 13.5, weight: .bold, design: .monospaced))
                                    .foregroundStyle(WorkbenchPalette.gold)
                                    .lineLimit(1)
                                    .fixedSize()
                                chPill
                                if isSelectedSpotInAnalyzedRun, let cl = overlap?.clusterBySpotID[s.id] {
                                    let badgeCol: Color = cl.colorCount >= 3 ? WorkbenchPalette.gold : WorkbenchPalette.emerald
                                    Text(verbatim: "\(cl.colorCount)-color")
                                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                                        .foregroundStyle(badgeCol)
                                        .padding(.horizontal, 5).padding(.vertical, 2)
                                        .background(Capsule().fill(badgeCol.opacity(0.16)))
                                        .fixedSize()
                                        .help(Text(verbatim: "Member of Cluster #\(cl.id) (\(cl.shortSignature)) within \(String(format: "%.1f", model.spotOverlapRadiusPx)) px"))
                                }
                                if let cid = s.cellID { spotCellIDPill(UInt32(cid)) }
                                Spacer(minLength: 0)
                            }
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 5) {
                                    Text(verbatim: "Spot #\(s.id)")
                                        .font(.system(size: 13.5, weight: .bold, design: .monospaced))
                                        .foregroundStyle(WorkbenchPalette.gold)
                                        .lineLimit(1)
                                    chPill
                                    Spacer(minLength: 0)
                                }
                                HStack(spacing: 5) {
                                    if isSelectedSpotInAnalyzedRun, let cl = overlap?.clusterBySpotID[s.id] {
                                        let badgeCol: Color = cl.colorCount >= 3 ? WorkbenchPalette.gold : WorkbenchPalette.emerald
                                        Text(verbatim: "\(cl.colorCount)-color")
                                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                                            .foregroundStyle(badgeCol)
                                            .padding(.horizontal, 5).padding(.vertical, 2)
                                            .background(Capsule().fill(badgeCol.opacity(0.16)))
                                            .fixedSize()
                                            .help(Text(verbatim: "Member of Cluster #\(cl.id) (\(cl.shortSignature)) within \(String(format: "%.1f", model.spotOverlapRadiusPx)) px"))
                                    }
                                    if let cid = s.cellID { spotCellIDPill(UInt32(cid)) }
                                    Spacer(minLength: 0)
                                }
                            }
                        }

                        let isNativeScore: Bool = {
                            let selectedRun = model.selectedSpotRunID.flatMap { runID in
                                model.allSpotiflowRuns.first(where: { $0.id == runID })
                            }
                            let m = (selectedRun?.modelName ?? selectedRun?.dataset.modelName ?? ds.modelName ?? "").lowercased()
                            return m.contains("radialsymmetry") || m.contains("dog")
                        }()
                        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                            spotMetric(isNativeScore ? "SNR score" : "Probability", String(format: "%.4f", s.probability), color: probColor)
                            spotMetric("16-bit Peak", s.peakIntensity.map { Fmt.grouped(Int($0)) } ?? "—", color: Darkroom.text)
                            spotMetric("Position", String(format: "(%.1f,%.1f) px", s.xPx, s.yPx), color: Darkroom.text)
                            let fwhmText: String = {
                                guard let fit = selectedSpotPSF else { return "—" }
                                if let nm = fit.fwhmXYNm {
                                    return String(format: "%.0f nm (%.2f px)", nm, fit.fwhmXYPx)
                                }
                                return String(format: "%.2f px (σ %.2f)", fit.fwhmXYPx, fit.sigmaXYPx)
                            }()
                            let fwhmColor: Color = {
                                guard let fit = selectedSpotPSF else { return Darkroom.tertiary }
                                if fit.rSquared < 0.55 { return WorkbenchPalette.amber }
                                return fit.isReliable ? Darkroom.text : Darkroom.secondary
                            }()
                            spotMetric(isComputingPSFEnsemble ? "This spot" : "PSF FWHM", fwhmText, color: fwhmColor)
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
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(Darkroom.tertiary)
                                        .frame(width: 32, alignment: .trailing)
                                }
                            }
                        }

                        Spacer(minLength: 0)

                        HStack(spacing: 5) {
                            Button {
                                model.selectedSpotID = s.id
                                if isSelectedSpotInAnalyzedRun {
                                    model.selectedSpotRunID = currentTableRunID
                                }
                                model.showSpotiflowOverlay = true
                                model.bringMainWindowToFront()
                                model.focus(onImage: CGPoint(x: s.xPx, y: s.yPx), atScale: 8.0)
                                model.flashStatus(String(format: "Spot #%d · p=%.3f · (%.1f, %.1f)", s.id, s.probability, s.xPx, s.yPx))
                            } label: {
                                Label("Zoom 8×", systemImage: "scope")
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true))
                            .fixedSize()
                            .help(Text(verbatim: "Center the main image on Spot #\(s.id) at 800%"))

                            if let cid = s.cellID {
                                let cid32 = UInt32(cid)
                                Button {
                                    scopeToCell(cid32)
                                } label: {
                                    Label { Text(verbatim: "Cell #\(cid32)") } icon: { Image(systemName: "circle.dotted") }
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true))
                                .fixedSize()
                                .help(Text(verbatim: "Scope Investigator to Cell #\(cid32)"))
                            }

                            if model.canOpenZOrtho {
                                Button {
                                    model.openZOrthoForScope(.spotNeighborhood(spotID: s.id, centerX: s.xPx, centerY: s.yPx, radiusPx: 64))
                                } label: {
                                    Label("3D Z", systemImage: "cube")
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true))
                                .fixedSize()
                                .help("Inspect this spot's axial Z profile in 3D orthogonal view")
                            }
                            Spacer(minLength: 0)
                        }
                        .layoutPriority(1)
                    } else if let missingID = selectedSpotID {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(verbatim: "Spot #\(missingID) is no longer available in the loaded spot layers.")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(Darkroom.secondary)
                            Button("Clear Selection") {
                                selectedSpotID = nil
                                model.selectedSpotID = nil
                                model.selectedSpotRunID = nil
                                if isColocTab {
                                    updateClusterLoupe(for: selectedCluster)
                                } else {
                                    updateLoupe(for: selectedSpot)
                                    refreshPSFChannelVisuals()
                                }
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true))
                        }
                    } else {
                        Text(verbatim: isColocTab
                             ? "No multi-color overlap clusters found within \(String(format: "%.1f", model.spotOverlapRadiusPx)) px in the current scope."
                             : "No spots match the current scope and threshold.")
                            .foregroundStyle(Darkroom.secondary)
                    }
                }
                .frame(minWidth: 160, maxWidth: .infinity, minHeight: 224, alignment: .topLeading)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).fill(Darkroom.card))
            .overlay(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).strokeBorder(Darkroom.hairline))
            .background {
                GeometryReader { cardGeo in
                    Color.clear
                        .onAppear {
                            if cardGeo.size.width > 100 { topInspectorCardWidth = cardGeo.size.width }
                        }
                        .onChange(of: cardGeo.size.width) { _, w in
                            if w > 100 { topInspectorCardWidth = w }
                        }
                }
            }

            // Recessed DarkroomSegmentedSwitch (Spots | PSF Size | Overlap) cleanly separated from Channel Filter Pills
            let allPassingCount = summary?.perChannelPassing.values.reduce(0, +) ?? passingTotal
            let isSpotsView: Bool = {
                switch listTab {
                case .all, .channel: return true
                case .psfSize, .colocalization: return false
                }
            }()
            let activeViewMode: Int = {
                if listTab == .psfSize { return 1 }
                if listTab == .colocalization { return 2 }
                return 0
            }()
            let psfTitle: String = psfEnsemble.map {
                if let nm = $0.overallMedianFWHMNm, $0.totalReliable > 0 {
                    return String(format: "PSF Size (%.0f nm)", nm)
                }
                return $0.totalReliable > 0 ? String(format: "PSF Size (%.2f px)", $0.overallMedianFWHMPx) : "PSF Size"
            } ?? "PSF Size"
            let viewModeOptions: [(value: Int, title: String, systemImage: String?, dotColor: Color?)] = {
                var opts: [(value: Int, title: String, systemImage: String?, dotColor: Color?)] = [
                    (value: 0, title: "Spots (\(Fmt.grouped(allPassingCount)))", systemImage: nil, dotColor: nil),
                    (value: 1, title: psfTitle, systemImage: "waveform.path.ecg", dotColor: nil),
                ]
                if ds.channels.count >= 2 {
                    opts.append((
                        value: 2,
                        title: "Overlap (\(Fmt.grouped(overlap?.clusters.count ?? 0)))",
                        systemImage: "circle.lefthalf.filled.righthalf.striped.horizontal",
                        dotColor: nil
                    ))
                }
                return opts
            }()

            let viewModeSwitch = DarkroomSegmentedSwitch(
                richOptions: viewModeOptions,
                selection: activeViewMode,
                compact: true,
                helpText: "Switch between Spots list, 2D Gaussian PSF Size distribution, and multi-color Spot Overlap Finder"
            ) { nextMode in
                let prevTab = listTab
                switch nextMode {
                case 0:
                    if !isSpotsView {
                        listTab = .all
                        if let chosen = selectedSpot {
                            selectedSpotID = chosen.id
                            updateLoupe(for: chosen)
                        }
                        recomputeAnalytics()
                    }
                case 1:
                    listTab = .psfSize
                    selectedPSFChannelLabel = nil
                    if case .channel = prevTab {
                        recomputeAnalytics()
                    }
                    let chosen = (selectedSpotID != nil) ? selectedSpot : summary?.topSpots.first
                    if selectedSpotID == nil {
                        selectedSpotID = chosen?.id
                    }
                    updateLoupe(for: chosen)
                    refreshPSFChannelVisuals()
                case 2:
                    if ds.channels.count >= 2 {
                        listTab = .colocalization
                        selectedClusterID = nil
                        pendingFocusSelectedSpotInOverlap = (selectedSpotID ?? model.selectedSpotID) != nil
                        if case .spotNeighborhood(_, _, _, let rad) = activeScope, let sp = selectedSpot, isSelectedSpotInAnalyzedRun, !activeScope.contains(sp) {
                            model.spotInvestigationScope = .spotNeighborhood(spotID: sp.id, centerX: sp.xPx, centerY: sp.yPx, radiusPx: rad)
                        } else if case .channel = prevTab {
                            recomputeAnalytics()
                        } else if let existing = overlapAnalysis {
                            focusSelectedSpotInOverlap(from: existing, scrollToRow: true)
                            recomputeOverlapAnalysis(updateLoupeIfOverlapTab: true, immediate: true)
                        } else {
                            recomputeOverlapAnalysis(updateLoupeIfOverlapTab: true, immediate: true)
                        }
                    }
                default:
                    break
                }
            }
            .fixedSize()

            let channelPillsStrip = ScrollView(.horizontal) {
                HStack(spacing: 4) {
                    if listTab == .psfSize {
                        let inspectableChannels = allInspectablePSFChannels(ds: ds)
                        let activeLabel = selectedPSFChannelLabel ?? activePSFChannelLabel ?? currentSpot?.channelLabel
                        ForEach(inspectableChannels, id: \.label) { ch in
                            let tint = model.spotChannelColor(wavelengthNm: ch.wavelengthNm, label: ch.label)
                            let isPillActive = (activeLabel == ch.label)
                            Button {
                                selectedPSFChannelLabel = ch.label
                                refreshPSFChannelVisuals()
                            } label: {
                                HStack(spacing: 4) {
                                    Circle().fill(tint).frame(width: 6, height: 6)
                                    Text(verbatim: ch.wavelengthNm.map { "\($0) nm" } ?? ch.label)
                                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                }
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: isPillActive))
                            .fixedSize()
                            .help(ch.spotCount == 0
                                  ? "Inspect cross-channel pixel intensity & PSF fit on \(ch.label) (0 detected spots) at the selected spot's coordinates"
                                  : "Focus PSF histogram, Mean PSF, and cross-channel check on \(ch.label) (\(Fmt.grouped(ch.spotCount)) spots)")
                        }
                    } else {
                        Button("All") {
                            listTab = .all
                            recomputeAnalytics()
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: listTab == .all))
                        .fixedSize()

                        ForEach(ds.channels) { ch in
                            let cnt = summary?.perChannelPassing[ch.label] ?? 0
                            let tint = model.spotChannelColor(wavelengthNm: ch.wavelengthNm, label: ch.label)
                            let isPillActive = (listTab == .channel(ch.label))
                            Button {
                                listTab = .channel(ch.label)
                                recomputeAnalytics()
                            } label: {
                                HStack(spacing: 4) {
                                    Circle().fill(tint).frame(width: 6, height: 6)
                                    Text(verbatim: ch.wavelengthNm.map { "\($0) nm" } ?? ch.label)
                                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                }
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: isPillActive))
                            .fixedSize()
                            .help(Text(verbatim: "Filter spot list to \(ch.label) (\(Fmt.grouped(cnt)) spots)"))
                        }
                    }
                }
            }
            .scrollIndicators(.never)

            let sortSwitch = DarkroomSegmentedSwitch(
                options: [
                    (value: SpotiflowReader.SpotSortMode.probabilityDesc, title: "Prob ↓"),
                    (value: SpotiflowReader.SpotSortMode.peakIntensityDesc, title: "Peak ↓"),
                ],
                selection: sortMode,
                compact: true
            ) { next in
                sortMode = next
                recomputeAnalytics()
            }
            .fixedSize()

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    viewModeSwitch
                    if !isColocTab {
                        Divider().frame(height: 16).overlay(Darkroom.hairline)
                        channelPillsStrip
                            .frame(minWidth: 130, maxWidth: .infinity)
                    } else {
                        Spacer(minLength: 0)
                    }
                    if isSpotsView {
                        sortSwitch
                    }
                }
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        viewModeSwitch
                        Spacer(minLength: 0)
                    }
                    if !isColocTab {
                        HStack(spacing: 6) {
                            channelPillsStrip
                                .frame(minWidth: 0, maxWidth: .infinity)
                            if isSpotsView {
                                sortSwitch
                            }
                        }
                    }
                }
            }

            if listTab == .psfSize {
                psfSizeVisualizerPane(ds)
            } else if isColocTab, ds.channels.count >= 2 {
                overlapFinderControlsAndTable(ds)
            } else {
                let tabTotalCount: Int = {
                    if case .channel(let lbl) = listTab {
                        return summary?.perChannelPassing[lbl] ?? topSpots.count
                    }
                    return allPassingCount
                }()
                let displayedSpots: [SpotiflowSpot] = {
                    guard isSelectedSpotInAnalyzedRun,
                          let cur = currentSpot,
                          !topSpots.contains(where: { $0.id == cur.id }) else {
                        return topSpots
                    }
                    if case .channel(let lbl) = listTab, cur.channelLabel != lbl {
                        return topSpots
                    }
                    return [cur] + topSpots
                }()
                VStack(spacing: 0) {
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(displayedSpots) { spot in
                                let isSel = spot.id == currentSelID
                                let chCol = model.spotChannelColor(wavelengthNm: spot.wavelengthNm, label: spot.channelLabel)
                                let spotCluster = overlap?.clusterBySpotID[spot.id]
                                Button {
                                    selectedSpotID = spot.id
                                    model.selectedSpotID = spot.id
                                    model.selectedSpotRunID = currentTableRunID
                                    selectedPSFChannelLabel = nil
                                    if heatmapAlpha > 0.01, let ds = dataset {
                                        ensureHeatmapLoaded(for: spot, in: ds)
                                    }
                                    updateLoupe(for: spot)
                                    refreshPSFChannelVisuals()
                                    model.requestRedraw()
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
                                            .foregroundStyle(spot.probability < 0.50 ? Darkroom.tertiary : Darkroom.text)
                                        Text(verbatim: spot.peakIntensity.map { Fmt.grouped(Int($0)) } ?? "—")
                                            .frame(width: 58, alignment: .trailing)
                                            .foregroundStyle(Darkroom.text)
                                        Text(verbatim: spotCluster.map { "\($0.colorCount)c" } ?? "")
                                            .frame(width: 24, alignment: .center)
                                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                                            .foregroundStyle((spotCluster?.colorCount ?? 0) >= 3 ? WorkbenchPalette.gold : WorkbenchPalette.emerald)
                                            .help(Text(verbatim: spotCluster.map { "\($0.colorCount)-color overlap (\($0.shortSignature)) within \(String(format: "%.1f", model.spotOverlapRadiusPx)) px" } ?? ""))
                                        Spacer(minLength: 4)
                                        if let cid = spot.cellID {
                                            Text(verbatim: "Cell #\(cid)")
                                                .foregroundStyle(Darkroom.text)
                                                .fixedSize()
                                        } else {
                                            Text("bg").foregroundStyle(Darkroom.tertiary)
                                        }
                                    }
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .padding(.horizontal, 9).padding(.vertical, 4.5)
                                    .background(isSel ? Color.white.opacity(0.10) : Darkroom.card.opacity(0.45))
                                    .overlay(alignment: .leading) {
                                        if isSel {
                                            Rectangle().fill(chCol).frame(width: 2)
                                        }
                                    }
                                    .clipShape(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl))
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .frame(maxHeight: .infinity)

                    if tabTotalCount > topSpots.count {
                        HStack(spacing: 5) {
                            Image(systemName: "line.3.horizontal.decrease.circle")
                                .font(.system(size: 10))
                                .foregroundStyle(Darkroom.tertiary)
                            Text(verbatim: "Showing top \(Fmt.grouped(topSpots.count)) of \(Fmt.grouped(tabTotalCount)) spots — Copy / Export writes all \(Fmt.grouped(tabTotalCount)) spots.")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(Darkroom.tertiary)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 8)
                        .padding(.top, 5)
                    }
                }
            }
        }
        .padding(12)
    }

    // MARK: - Smart 2-Color / 3-Color / N-Color Spot Overlap Finder

    private nonisolated static func anisotropicDistanceNm(
        from a: SpotiflowSpot,
        to b: SpotiflowSpot,
        umX: Double?,
        umY: Double?
    ) -> Double? {
        guard let sx = umX, sx.isFinite, sx > 0 else { return nil }
        let sy: Double = {
            if let y = umY, y.isFinite, y > 0 { return y }
            return sx
        }()
        return hypot((b.xPx - a.xPx) * sx, (b.yPx - a.yPx) * sy) * 1000.0
    }

    @ViewBuilder
    private func overlapSoloSpotInspectorCard(spot s: SpotiflowSpot, ds: SpotiflowDataset) -> some View {
        let state = selectedSpotOverlapState(for: s, ds: ds)
        let calUm = model.bundle?.physicalSizeXUm
        let calUmY = model.bundle?.effectivePhysicalSizeYUm ?? calUm
        let chCol = model.spotChannelColor(wavelengthNm: s.wavelengthNm, label: s.channelLabel)
        let probColor: Color = s.probability < max(0.50, model.effectiveSpotThreshold(for: s.channelLabel))
            ? WorkbenchPalette.amber
            : Darkroom.text
        let radiusText: String = {
            if let um = calUm, um > 0 {
                return String(format: "≤ %.1f px (%.0f nm)", model.spotOverlapRadiusPx, model.spotOverlapRadiusPx * um * 1000.0)
            }
            return String(format: "≤ %.1f px", model.spotOverlapRadiusPx)
        }()

        let spotChannelPill = HStack(spacing: 4) {
            Circle().fill(chCol).frame(width: 6, height: 6)
            Text(verbatim: s.channelLabel)
        }
        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
        .padding(.horizontal, 6).padding(.vertical, 2)
        .background(Capsule().fill(chCol.opacity(0.16)))
        .lineLimit(1)
        .fixedSize()

        let statusPill: AnyView = {
            switch state {
            case .computing:
                return AnyView(
                    HStack(spacing: 4) {
                        ProgressView().controlSize(.mini).scaleEffect(0.75)
                        Text("Computing overlap…")
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundStyle(Darkroom.secondary)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Capsule().fill(Color.white.opacity(0.07)))
                    .fixedSize()
                )
            case .excludedFromAnalysis:
                return AnyView(
                    Text("Not analyzed")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Darkroom.amber)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(Darkroom.amber.opacity(0.14)))
                        .lineLimit(1)
                        .fixedSize()
                )
            case .inFilteredOutCluster(let cl):
                let col: Color = cl.colorCount >= 3 ? WorkbenchPalette.gold : WorkbenchPalette.emerald
                return AnyView(
                    Text(verbatim: "Cluster #\(cl.id) (filtered)")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(col)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(col.opacity(0.16)))
                        .lineLimit(1)
                        .fixedSize()
                )
            case .inVisibleCluster(let cl):
                let col: Color = cl.colorCount >= 3 ? WorkbenchPalette.gold : WorkbenchPalette.emerald
                return AnyView(
                    Text(verbatim: "Cluster #\(cl.id)")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(col)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(col.opacity(0.16)))
                        .lineLimit(1)
                        .fixedSize()
                )
            case .partnerPairedElsewhere:
                return AnyView(
                    Text("Paired elsewhere")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Darkroom.secondary)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(Color.white.opacity(0.07)))
                        .lineLimit(1)
                        .fixedSize()
                )
            case .partnerOutsideScope:
                return AnyView(
                    Text("Partner outside scope")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Darkroom.secondary)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(Color.white.opacity(0.07)))
                        .lineLimit(1)
                        .fixedSize()
                )
            case .noOverlap:
                return AnyView(
                    Text(verbatim: String(format: "No overlap ≤ %.1f px", model.spotOverlapRadiusPx))
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Darkroom.secondary)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(Color.white.opacity(0.07)))
                        .lineLimit(1)
                        .fixedSize()
                )
            }
        }()

        ViewThatFits(in: .horizontal) {
            HStack(spacing: 5) {
                Text(verbatim: "Spot #\(s.id)")
                    .font(.system(size: 13.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(WorkbenchPalette.gold)
                    .lineLimit(1)
                    .fixedSize()
                spotChannelPill
                statusPill
                if let cid = s.cellID { spotCellIDPill(UInt32(cid)) }
                Spacer(minLength: 0)
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 5) {
                    Text(verbatim: "Spot #\(s.id)")
                        .font(.system(size: 13.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(WorkbenchPalette.gold)
                        .lineLimit(1)
                        .fixedSize()
                    spotChannelPill
                    if let cid = s.cellID { spotCellIDPill(UInt32(cid)) }
                    Spacer(minLength: 0)
                }
                statusPill
            }
        }

        let soloScoreLabel: String = {
            let selectedRun = model.selectedSpotRunID.flatMap { runID in
                model.allSpotiflowRuns.first(where: { $0.id == runID })
            }
            let m = (selectedRun?.modelName ?? selectedRun?.dataset.modelName ?? dataset?.modelName ?? "").lowercased()
            return (m.contains("radialsymmetry") || m.contains("dog")) ? "SNR score" : "Probability"
        }()

        switch state {
        case .computing:
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text("Computing overlap…")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Darkroom.secondary)
            }
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                spotMetric("Overlap Radius", radiusText, color: Darkroom.text)
                spotMetric("Position", String(format: "(%.1f,%.1f) px", s.xPx, s.yPx), color: Darkroom.text)
                spotMetric(soloScoreLabel, String(format: "%.4f", s.probability), color: probColor)
            }

        case .excludedFromAnalysis(let reason, _, _):
            Text(verbatim: "Not included in current overlap analysis (\(reason))")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(Darkroom.amber)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                spotMetric("Position", String(format: "(%.1f,%.1f) px", s.xPx, s.yPx), color: Darkroom.text)
                spotMetric(soloScoreLabel, String(format: "%.4f", s.probability), color: probColor)
            }

        case .inFilteredOutCluster(let cl):
            let compactSig = compactWavelengthSignature(for: cl.channelsPresent, fallback: cl.shortSignature)
            let meanStr = cl.meanPairwiseDistanceNm.map { String(format: "%.2f px (%.0f nm)", cl.meanPairwiseDistancePx, $0) }
                ?? String(format: "%.2f px", cl.meanPairwiseDistancePx)
            Text(verbatim: "Spot #\(s.id) is in Cluster #\(cl.id) (\(cl.colorCount)-color · \(compactSig)) — hidden by active filter")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(Darkroom.text)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                spotMetric("Mean Dist", meanStr, color: Darkroom.text)
                spotMetric("Position", String(format: "(%.1f,%.1f) px", s.xPx, s.yPx), color: Darkroom.text)
            }

        case .inVisibleCluster(let cl):
            let compactSig = compactWavelengthSignature(for: cl.channelsPresent, fallback: cl.shortSignature)
            Text(verbatim: "Spot #\(s.id) is in Cluster #\(cl.id) (\(cl.colorCount)-color · \(compactSig))")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(Darkroom.text)
                .lineLimit(2)
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                spotMetric("Position", String(format: "(%.1f,%.1f) px", s.xPx, s.yPx), color: Darkroom.text)
                spotMetric(soloScoreLabel, String(format: "%.4f", s.probability), color: probColor)
            }

        case .partnerPairedElsewhere(let nearest):
            let nm = Self.anisotropicDistanceNm(from: s, to: nearest.spot, umX: calUm, umY: calUmY)
                .map { String(format: " (%.0f nm)", $0) } ?? ""
            let nearestText = String(format: "%.2f px%@ · %@ #%d", nearest.distancePx, nm, compactChannelToken(nearest.spot.channelLabel), nearest.spot.id)
            Text("Nearest partner already paired in another cluster")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(Darkroom.secondary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                spotMetric("Nearest Partner", nearestText, color: Darkroom.text)
                spotMetric("Overlap Radius", radiusText, color: Darkroom.text)
                spotMetric("Position", String(format: "(%.1f,%.1f) px", s.xPx, s.yPx), color: Darkroom.text)
                spotMetric(soloScoreLabel, String(format: "%.4f", s.probability), color: probColor)
            }

        case .partnerOutsideScope(let nearest):
            let nm = Self.anisotropicDistanceNm(from: s, to: nearest.spot, umX: calUm, umY: calUmY)
                .map { String(format: " (%.0f nm)", $0) } ?? ""
            let nearestText = String(format: "%.2f px%@ · %@ #%d", nearest.distancePx, nm, compactChannelToken(nearest.spot.channelLabel), nearest.spot.id)
            Text(verbatim: "Nearest partner lies outside \(honestScopeLabel(activeScope))")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(Darkroom.secondary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                spotMetric("Nearest Partner", nearestText, color: Darkroom.text)
                spotMetric("Overlap Radius", radiusText, color: Darkroom.text)
                spotMetric("Position", String(format: "(%.1f,%.1f) px", s.xPx, s.yPx), color: Darkroom.text)
                spotMetric(soloScoreLabel, String(format: "%.4f", s.probability), color: probColor)
            }

        case .noOverlap(let nearest):
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                let nearestText: String = {
                    if let nearest {
                        let nm = Self.anisotropicDistanceNm(from: s, to: nearest.spot, umX: calUm, umY: calUmY)
                            .map { String(format: " (%.0f nm)", $0) } ?? ""
                        return String(format: "%.2f px%@ · %@ #%d", nearest.distancePx, nm, compactChannelToken(nearest.spot.channelLabel), nearest.spot.id)
                    }
                    return String(format: "None ≤ %.0f px", max(20.0, model.spotOverlapRadiusPx * 4.0))
                }()
                spotMetric("Nearest Partner", nearestText, color: nearest != nil ? Darkroom.text : Darkroom.secondary)
                spotMetric("Overlap Radius", radiusText, color: Darkroom.text)
                spotMetric("Position", String(format: "(%.1f,%.1f) px", s.xPx, s.yPx), color: Darkroom.text)
                spotMetric(soloScoreLabel, String(format: "%.4f", s.probability), color: probColor)
            }
        }

        Spacer(minLength: 0)

        let primaryCTA: AnyView? = {
            switch state {
            case .inFilteredOutCluster(let cl):
                return AnyView(
                    Button("Clear Filter & Show") {
                        revealOverlapCluster(cl)
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                    .fixedSize()
                    .help(Text(verbatim: "Clear active cluster filter and focus Cluster #\(cl.id)"))
                )
            case .inVisibleCluster(let cl):
                return AnyView(
                    Button("Focus Cluster") {
                        revealOverlapCluster(cl)
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                    .fixedSize()
                    .help(Text(verbatim: "Focus Cluster #\(cl.id) in the overlap inspector and table"))
                )
            case .excludedFromAnalysis(_, let fixTitle, let fixAction):
                if let fixTitle, let fixAction {
                    return AnyView(
                        Button {
                            performOverlapFix(fixAction)
                        } label: {
                            Text(verbatim: fixTitle)
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                        .fixedSize()
                    )
                }
                return nil
            case .partnerOutsideScope:
                return AnyView(
                    Button("Scope Around Spot") {
                        performOverlapFix(.scopeAroundSpot(s))
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                    .fixedSize()
                )
            case .noOverlap(let nearest):
                if let nearest, nearest.distancePx > model.spotOverlapRadiusPx, nearest.distancePx <= 12.0 {
                    let targetRadius: Double = {
                        for preset in [1.5, 2.5, 4.0, 6.0] where preset >= nearest.distancePx + 0.05 {
                            return preset
                        }
                        return min(12.0, ceil((nearest.distancePx + 0.1) * 2.0) / 2.0)
                    }()
                    return AnyView(
                        Button {
                            pendingFocusSelectedSpotInOverlap = true
                            model.spotOverlapRadiusPx = targetRadius
                        } label: {
                            Label { Text(verbatim: String(format: "Expand r to %.1f px", targetRadius)) } icon: { Image(systemName: "arrow.up.left.and.arrow.down.right") }
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                        .fixedSize()
                        .help(Text(verbatim: "Increase overlap radius to include nearest cross-channel spot \(nearest.spot.channelLabel) #\(nearest.spot.id)"))
                    )
                }
                return nil
            case .computing, .partnerPairedElsewhere:
                return nil
            }
        }()

        let zoomButton = Button {
            model.selectedSpotID = s.id
            if isSelectedSpotInAnalyzedRun {
                model.selectedSpotRunID = currentTableRunID
            }
            model.showSpotiflowOverlay = true
            model.bringMainWindowToFront()
            model.focus(onImage: CGPoint(x: s.xPx, y: s.yPx), atScale: 8.0)
        } label: {
            Label("Zoom 8×", systemImage: "scope")
        }
        .buttonStyle(DarkroomButtonStyle(compact: true))
        .fixedSize()

        let zOrthoButton: AnyView? = model.canOpenZOrtho ? AnyView(
            Button {
                model.openZOrthoForScope(.spotNeighborhood(spotID: s.id, centerX: s.xPx, centerY: s.yPx, radiusPx: 64))
            } label: {
                Label("3D Z", systemImage: "cube")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .fixedSize()
        ) : nil

        ViewThatFits(in: .horizontal) {
            HStack(spacing: 5) {
                if let primaryCTA { primaryCTA }
                zoomButton
                if let zOrthoButton { zOrthoButton }
                Spacer(minLength: 0)
            }
            VStack(alignment: .leading, spacing: 5) {
                if let primaryCTA { primaryCTA }
                HStack(spacing: 5) {
                    zoomButton
                    if let zOrthoButton { zOrthoButton }
                    Spacer(minLength: 0)
                }
            }
        }
        .layoutPriority(1)
    }

    private func overlapFinderControlsAndTable(_ ds: SpotiflowDataset) -> some View {
        let analysis = overlapAnalysis
        let allClusters = analysis?.clusters ?? []
        let threePlusCount = allClusters.filter { $0.colorCount >= 3 }.count
        let twoOnlyCount = allClusters.filter { $0.colorCount == 2 }.count
        let visibleClusters = filteredOverlapClusters
        let hiddenLabels = model.effectiveHiddenSpotChannelLabels(for: ds)
        let calUm = model.bundle?.physicalSizeXUm
        let calUmY = model.bundle?.effectivePhysicalSizeYUm ?? calUm
        let selSpot = selectedSpot

        return VStack(alignment: .leading, spacing: 7) {
            // [P1 2.4] Inline warning pill whenever hidden channel(s) are excluded from overlap
            if !hiddenLabels.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "eye.slash.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(Darkroom.amber)
                    Text(verbatim: "Hidden channel(s) (\(hiddenLabels.sorted().joined(separator: ", "))) excluded from overlap")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Darkroom.text)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 4)
                    Button("Show All") {
                        model.showAllSpotChannels()
                        recomputeAnalytics()
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: true))
                    .fixedSize()
                }
                .padding(.horizontal, 9).padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl).fill(Darkroom.card))
                .overlay(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl).strokeBorder(Darkroom.hairlineStrong))
            }

            // Pinned "Selected Spot's Cluster" banner ONLY when the user clicked away from their selected spot's cluster
            if let selSpot, let activeCl = selectedCluster {
                let isSelSpotInActiveCluster = isSelectedSpotInAnalyzedRun
                    && activeCl.spots.contains(where: { $0.id == selSpot.id })
                if !isSelSpotInActiveCluster {
                    selectedSpotClusterBanner(spot: selSpot, ds: ds, calUm: calUm, calUmY: calUmY)
                }
            }

            // Filter bar: Any >=2 Colors · 3-Color+ · 2-Color · Radius · Highlight on Canvas
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    overlapColorFilterPills(total: allClusters.count, threePlus: threePlusCount, twoOnly: twoOnlyCount, showThreePlus: ds.channels.count >= 3 || threePlusCount > 0)
                    overlapRadiusPills(calUm: calUm)
                    if isComputingOverlap {
                        ProgressView().controlSize(.mini)
                    }
                    Spacer(minLength: 4)
                    overlapHighlightCanvasButton(visibleClusters: visibleClusters)
                }
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        overlapColorFilterPills(total: allClusters.count, threePlus: threePlusCount, twoOnly: twoOnlyCount, showThreePlus: ds.channels.count >= 3 || threePlusCount > 0)
                        if isComputingOverlap {
                            ProgressView().controlSize(.mini)
                        }
                        Spacer(minLength: 4)
                        overlapHighlightCanvasButton(visibleClusters: visibleClusters)
                    }
                    overlapRadiusPills(calUm: calUm)
                }
            }

            // Clickable Combination Chips (compact wavelength signature · count · Poisson CSR enrichment!)
            if let analysis, !analysis.combinations.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        ForEach(analysis.combinations) { combo in
                            let isSelected = (selectedComboSignature == combo.signature)
                            let compactName = compactWavelengthSignature(for: combo.channels, fallback: combo.shortSignature)
                            let enrichSuffix = combo.enrichmentRatio.map { " · \(formatEnrichmentRatio($0))" } ?? ""
                            let accentCol: Color = combo.colorCount >= 3 ? WorkbenchPalette.gold : WorkbenchPalette.emerald
                            Button {
                                if isSelected {
                                    selectedComboSignature = nil
                                } else {
                                    if (overlapColorFilter == .threePlus && combo.colorCount < 3)
                                        || (overlapColorFilter == .twoOnly && combo.colorCount != 2) {
                                        overlapColorFilter = .anyMulti
                                    }
                                    selectedComboSignature = combo.signature
                                }
                                syncCanvasOverlapHighlightIfActive()
                                let firstCluster = filteredOverlapClusters.first
                                selectedClusterID = firstCluster?.id
                                updateClusterLoupe(for: firstCluster)
                            } label: {
                                HStack(spacing: 4) {
                                    Circle().fill(accentCol).frame(width: 5.5, height: 5.5)
                                    Text(verbatim: "\(compactName) · \(Fmt.grouped(combo.clusterCount))\(enrichSuffix)")
                                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                }
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: isSelected))
                            .fixedSize()
                            .help(combinationChipHelp(combo))
                        }
                    }
                }
            }

            // Matching clusters in unified sortable ScientificDataTable (memoized in @ViewState!)
            let cols = overlapClusterTableColumns()
            let cacheHit = (cachedOverlapRowsKey == overlapRowsCacheKey)
            let rows = cacheHit
                ? cachedOverlapSortedRows
                : ScientificDataTableSorter.sort(buildOverlapClusterRows(visibleClusters), by: overlapSortSpec)
            let clusterByID = cacheHit
                ? cachedOverlapClusterByID
                : Dictionary(visibleClusters.map { ("\($0.id)", $0) }, uniquingKeysWith: { first, _ in first })
            let selRowID = selectedCluster.map { "\($0.id)" }

            ScientificDataTable(
                columns: cols,
                rows: rows,
                sortSpec: $overlapSortSpec,
                selectedRowID: selRowID,
                onSelectRow: { row in
                    guard let cluster = clusterByID[row.id] else { return }
                    selectedClusterID = cluster.id
                    updateClusterLoupe(for: cluster)
                    if let anchor = cluster.spots.first {
                        suppressNextOverlapAutoScrollSpotID = anchor.id
                        selectedSpotID = anchor.id
                        model.selectedSpotID = anchor.id
                        model.selectedSpotRunID = currentTableRunID
                        model.showSpotiflowOverlay = true
                        model.focus(onImage: CGPoint(x: cluster.centroidX, y: cluster.centroidY), atScale: max(model.scale, 4.0))
                        model.requestRedraw()
                    }
                },
                onDoubleClickRow: { row in
                    guard let cluster = clusterByID[row.id] else { return }
                    selectedClusterID = cluster.id
                    updateClusterLoupe(for: cluster)
                    if let anchor = cluster.spots.first {
                        suppressNextOverlapAutoScrollSpotID = anchor.id
                        selectedSpotID = anchor.id
                        model.selectedSpotID = anchor.id
                        model.selectedSpotRunID = currentTableRunID
                    }
                    model.showSpotiflowOverlay = true
                    model.bringMainWindowToFront()
                    model.focus(onImage: CGPoint(x: cluster.centroidX, y: cluster.centroidY), atScale: 8.0)
                },
                emptyTitle: "No overlapping clusters match the current filter",
                emptySubtitle: "Increase radius r or broaden scope / probability threshold to detect 2-color and 3-color clusters.",
                maxRenderedRows: 2_000,
                rowHeight: 25,
                preSorted: true,
                scrollToRowID: overlapScrollToRowID,
                scrollToRowToken: overlapScrollToRowToken
            ) { row in
                if let cluster = clusterByID[row.id] {
                    Button {
                        selectedClusterID = cluster.id
                        if let anchor = cluster.spots.first {
                            suppressNextOverlapAutoScrollSpotID = anchor.id
                            model.selectedSpotID = anchor.id
                            model.selectedSpotRunID = currentTableRunID
                        }
                        model.showSpotiflowOverlay = true
                        model.bringMainWindowToFront()
                        model.focus(onImage: CGPoint(x: cluster.centroidX, y: cluster.centroidY), atScale: 8.0)
                    } label: {
                        Text(verbatim: "Zoom 8× to Cluster #\(cluster.id)")
                    }
                    if let anchor = cluster.spots.first {
                        Button {
                            selectedSpotID = anchor.id
                            model.selectedSpotID = anchor.id
                            model.selectedSpotRunID = currentTableRunID
                            selectedPSFChannelLabel = nil
                            listTab = .psfSize
                            updateLoupe(for: anchor)
                            refreshPSFChannelVisuals()
                        } label: {
                            Text(verbatim: "Inspect Anchor Spot #\(anchor.id) PSF")
                        }
                    }
                    if model.canOpenZOrtho, let anchor = cluster.spots.first {
                        Button {
                            model.openZOrthoForScope(.spotNeighborhood(spotID: anchor.id, centerX: cluster.centroidX, centerY: cluster.centroidY, radiusPx: 64))
                        } label: {
                            Text(verbatim: "3D Z-View around Cluster #\(cluster.id)")
                        }
                    }
                }
            }
            .frame(maxHeight: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard))
            .overlay(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).strokeBorder(Darkroom.hairline))
        }
    }

    private func selectedSpotClusterBanner(
        spot: SpotiflowSpot,
        ds: SpotiflowDataset,
        calUm: Double?,
        calUmY: Double?
    ) -> some View {
        let state = selectedSpotOverlapState(for: spot, ds: ds)
        let hasCluster: Bool = {
            switch state {
            case .inVisibleCluster, .inFilteredOutCluster: return true
            default: return false
            }
        }()

        return HStack(spacing: 8) {
            switch state {
            case .computing:
                ProgressView().controlSize(.mini)
                Text(verbatim: "Spot #\(spot.id) (\(spot.channelLabel)): Computing overlap…")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Darkroom.secondary)
                    .lineLimit(1)
                Spacer(minLength: 0)

            case .excludedFromAnalysis(let reason, let fixTitle, let fixAction):
                Image(systemName: "info.circle")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Darkroom.amber)
                Text(verbatim: "Spot #\(spot.id) (\(spot.channelLabel)): Not included in current overlap analysis (\(reason))")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Darkroom.secondary)
                    .lineLimit(2)
                Spacer(minLength: 4)
                if let fixTitle, let fixAction {
                    Button {
                        performOverlapFix(fixAction)
                    } label: {
                        Text(verbatim: fixTitle)
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .fixedSize()
                }

            case .inFilteredOutCluster(let cluster):
                let accent: Color = cluster.colorCount >= 3 ? WorkbenchPalette.gold : WorkbenchPalette.emerald
                Image(systemName: "dot.scope")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(accent)
                Text(verbatim: "Spot #\(spot.id) is in Cluster #\(cluster.id) (\(cluster.colorCount)-color · \(compactWavelengthSignature(for: cluster.channelsPresent, fallback: cluster.shortSignature))) — hidden by active filter")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Darkroom.text)
                    .lineLimit(2)
                Spacer(minLength: 4)
                Button("Clear Filter & Show") {
                    revealOverlapCluster(cluster)
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .fixedSize()

            case .inVisibleCluster(let cluster):
                let accent: Color = cluster.colorCount >= 3 ? WorkbenchPalette.gold : WorkbenchPalette.emerald
                Image(systemName: "dot.scope")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(accent)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(verbatim: "Spot #\(spot.id) (\(spot.channelLabel)) → \(cluster.colorCount)-color Cluster #\(cluster.id) · \(compactWavelengthSignature(for: cluster.channelsPresent, fallback: cluster.shortSignature))")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundStyle(accent)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    let partners = cluster.spots.filter { $0.id != spot.id }.map { partner -> String in
                        let dPx = hypot(partner.xPx - spot.xPx, partner.yPx - spot.yPx)
                        if let dNm = Self.anisotropicDistanceNm(from: spot, to: partner, umX: calUm, umY: calUmY) {
                            return String(format: "%@ #%d (%.2f px / %.0f nm)", partner.channelLabel, partner.id, dPx, dNm)
                        }
                        return String(format: "%@ #%d (%.2f px)", partner.channelLabel, partner.id, dPx)
                    }
                    Text(verbatim: "Partners: " + partners.joined(separator: "  ·  "))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(Darkroom.text)
                        .lineLimit(2)
                }
                Spacer(minLength: 4)
                Button("Focus Cluster") {
                    revealOverlapCluster(cluster)
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .fixedSize()

            case .partnerPairedElsewhere(let nearest):
                let nmPart = Self.anisotropicDistanceNm(from: spot, to: nearest.spot, umX: calUm, umY: calUmY)
                    .map { String(format: " (%.0f nm)", $0) } ?? ""
                Image(systemName: "circle.dotted")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Darkroom.secondary)
                Text(verbatim: String(
                    format: "Spot #%d (%@): Nearest partner (%@ #%d, %.2f px%@) already paired in another cluster",
                    spot.id, spot.channelLabel, nearest.spot.channelLabel, nearest.spot.id, nearest.distancePx, nmPart
                ))
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(Darkroom.secondary)
                .lineLimit(2)
                Spacer(minLength: 0)

            case .partnerOutsideScope(let nearest):
                let nmPart = Self.anisotropicDistanceNm(from: spot, to: nearest.spot, umX: calUm, umY: calUmY)
                    .map { String(format: " (%.0f nm)", $0) } ?? ""
                Image(systemName: "circle.dotted")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Darkroom.secondary)
                Text(verbatim: String(
                    format: "Spot #%d (%@): Nearest partner (%@ #%d, %.2f px%@) lies outside %@",
                    spot.id, spot.channelLabel, nearest.spot.channelLabel, nearest.spot.id, nearest.distancePx, nmPart, honestScopeLabel(activeScope)
                ))
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(Darkroom.secondary)
                .lineLimit(2)
                Spacer(minLength: 4)
                Button("Scope Around Spot") {
                    performOverlapFix(.scopeAroundSpot(spot))
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .fixedSize()

            case .noOverlap(let nearest):
                Image(systemName: "circle.dotted")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Darkroom.secondary)
                if let nearest {
                    let nmPart = Self.anisotropicDistanceNm(from: spot, to: nearest.spot, umX: calUm, umY: calUmY)
                        .map { String(format: " (%.0f nm)", $0) } ?? ""
                    Text(verbatim: String(
                        format: "Spot #%d (%@): No other-channel partner within %.1f px — nearest is %.2f px%@ in %@ (#%d)",
                        spot.id, spot.channelLabel, model.spotOverlapRadiusPx, nearest.distancePx, nmPart,
                        nearest.spot.channelLabel, nearest.spot.id
                    ))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Darkroom.secondary)
                    .lineLimit(2)
                } else {
                    let searchRadius = max(20.0, model.spotOverlapRadiusPx * 4.0)
                    Text(verbatim: String(
                        format: "Spot #%d (%@): No other-channel partner within %.1f px (none within %.0f px)",
                        spot.id, spot.channelLabel, model.spotOverlapRadiusPx, searchRadius
                    ))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Darkroom.secondary)
                    .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 9).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl).fill(hasCluster ? Darkroom.card : Darkroom.sidebar.opacity(0.65)))
    }

    private func refreshNearestOtherChannelPartner() {
        guard listTab == .colocalization,
              let ds = dataset,
              let spot = selectedSpot,
              isSelectedSpotInAnalyzedRun,
              let analysis = overlapAnalysis,
              analysis.clusterBySpotID[spot.id] == nil else {
            cachedNearestOtherChannelPartner = nil
            return
        }
        if let hit = nearestOtherChannelSpot(to: spot, in: ds) {
            cachedNearestOtherChannelPartner = NearestOtherChannelPartner(
                forSpotID: spot.id,
                spot: hit.spot,
                distancePx: hit.distancePx
            )
        } else {
            cachedNearestOtherChannelPartner = nil
        }
    }

    private func nearestOtherChannelSpot(to spot: SpotiflowSpot, in ds: SpotiflowDataset) -> (spot: SpotiflowSpot, distancePx: Double)? {
        let cmp = scopedComparison
        let cmpFilter = model.spotCompareFilter
        let targetRunB = (cmp != nil && cmpFilter == .onlyB) ? model.compareSpotiflowRun : nil
        guard let index: SpotiflowSpatialIndex = {
            if let runB = targetRunB {
                return model.spotSpatialIndex(for: runB)
            }
            return model.activeSpotSpatialIndex()
        }() else { return nil }
        let searchRadius = max(20.0, model.spotOverlapRadiusPx * 4.0)
        let thresh = model.spotProbThreshold
        let perCh = model.spotChannelThresholds
        let hasOverrides = !perCh.isEmpty
        let hidden = model.effectiveHiddenSpotChannelLabels(for: targetRunB?.dataset ?? ds)
        let cellFilter = model.spotCellFilter

        // Search across all visible passing spots without hard-clipping at the active scope boundary
        guard let hit = index.nearestSpot(
            toX: spot.xPx,
            y: spot.yPx,
            maxRadiusPx: searchRadius,
            matching: { cand in
                guard cand.channelLabel != spot.channelLabel && cand.id != spot.id else { return false }
                let minP = hasOverrides ? (perCh[cand.channelLabel] ?? thresh) : thresh
                guard cand.probability >= minP,
                      !hidden.contains(cand.channelLabel) else { return false }
                if let cmp {
                    switch cmpFilter {
                    case .all: break
                    case .consensus:
                        guard cmp.sharedIDsA.contains(cand.id) else { return false }
                    case .onlyA:
                        guard !cmp.sharedIDsA.contains(cand.id) else { return false }
                    case .onlyB:
                        guard !cmp.sharedIDsB.contains(cand.id) else { return false }
                    }
                }
                switch cellFilter {
                case .all: return true
                case .inCell: return cand.isInsideCell
                case .outsideCell: return !cand.isInsideCell
                }
            }
        ) else { return nil }
        return (hit, hypot(hit.xPx - spot.xPx, hit.yPx - spot.yPx))
    }

    private func overlapColorFilterPills(total: Int, threePlus: Int, twoOnly: Int, showThreePlus: Bool) -> some View {
        HStack(spacing: 3) {
            Button {
                overlapColorFilter = .anyMulti
                selectedComboSignature = nil
                syncCanvasOverlapHighlightIfActive()
                updateClusterLoupe(for: selectedCluster)
            } label: {
                Text(verbatim: "Any ≥2 Colors (\(Fmt.grouped(total)))")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, active: overlapColorFilter == .anyMulti && selectedComboSignature == nil))
            .fixedSize()

            if showThreePlus {
                Button {
                    overlapColorFilter = .threePlus
                    selectedComboSignature = nil
                    syncCanvasOverlapHighlightIfActive()
                    updateClusterLoupe(for: selectedCluster)
                } label: {
                    Text(verbatim: "3-Color+ (\(Fmt.grouped(threePlus)))")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: overlapColorFilter == .threePlus && selectedComboSignature == nil))
                .fixedSize()
            }

            Button {
                overlapColorFilter = .twoOnly
                selectedComboSignature = nil
                syncCanvasOverlapHighlightIfActive()
                updateClusterLoupe(for: selectedCluster)
            } label: {
                Text(verbatim: "2-Color (\(Fmt.grouped(twoOnly)))")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, active: overlapColorFilter == .twoOnly && selectedComboSignature == nil))
            .fixedSize()
        }
    }

    private func overlapRadiusPills(calUm: Double?) -> some View {
        HStack(spacing: 3) {
            Text("r:").font(.system(size: 10, weight: .semibold)).foregroundStyle(Darkroom.tertiary)
            ForEach([1.5, 2.5, 4.0, 6.0], id: \.self) { r in
                Button(String(format: "%.1fpx", r)) {
                    if abs(model.spotOverlapRadiusPx - r) >= 0.001 {
                        model.spotOverlapRadiusPx = r
                    } else {
                        recomputeOverlapAnalysis(updateLoupeIfOverlapTab: true, immediate: true)
                    }
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: abs(model.spotOverlapRadiusPx - r) < 0.05))
                .fixedSize()
                .help(Text(verbatim: calUm.flatMap { $0 > 0 ? String(format: "Max cross-channel distance %.1f px (%.0f nm)", r, r * $0 * 1000.0) : nil } ?? "Max cross-channel distance \(String(format: "%.1f", r)) px"))
            }
        }
    }

    private func overlapHighlightCanvasButton(visibleClusters: [SpotOverlapCluster]) -> some View {
        DarkroomTogglePill(
            "Highlight on Canvas",
            systemImage: "dot.scope",
            isOn: model.spotColocOnlyOverlay,
            helpText: model.spotColocOnlyOverlay
                ? "Showing only highlighted overlap clusters on canvas — click to show all spots"
                : "Highlight only spots belonging to the currently filtered overlap clusters on the main canvas"
        ) {
            if model.spotColocOnlyOverlay {
                model.clearSpotColocHighlight()
            } else {
                applyCanvasOverlapHighlight(clusters: visibleClusters)
            }
            model.invalidateSpotCaches()
            model.requestRedraw()
        }
        .fixedSize()
        .disabled(!model.spotColocOnlyOverlay && visibleClusters.isEmpty)
    }

    @discardableResult
    private func applyCanvasOverlapHighlight(clusters: [SpotOverlapCluster]) -> Bool {
        let spotIDs = Set(clusters.flatMap { $0.spots.map(\.id) })
        let tag: String = {
            if let sig = selectedComboSignature {
                return sig.replacingOccurrences(of: " + ", with: "+")
            }
            return overlapColorFilter.shortTag
        }()
        let nextLabels = (tag, "\(clusters.count) clusters")
        let changed = model.spotColocHighlightIDs != spotIDs
            || model.spotColocPairLabels?.0 != nextLabels.0
            || model.spotColocPairLabels?.1 != nextLabels.1
            || !model.spotColocOnlyOverlay
            || !model.showSpotiflowOverlay
        guard changed else { return false }
        model.spotColocHighlightIDs = spotIDs
        model.spotColocPairLabels = nextLabels
        model.spotColocOnlyOverlay = true
        model.showSpotiflowOverlay = true
        return true
    }

    private func syncCanvasOverlapHighlightIfActive() {
        guard model.spotColocOnlyOverlay else { return }
        if applyCanvasOverlapHighlight(clusters: filteredOverlapClusters) {
            model.invalidateSpotCaches()
            model.requestRedraw()
        }
    }

    private func formatEnrichmentRatio(_ ratio: Double) -> String {
        guard ratio.isFinite && ratio >= 0 else { return "—" }
        if ratio >= 999.5 {
            var exp = Int(floor(log10(ratio)))
            var mantissa = (ratio / pow(10.0, Double(exp)) * 10.0).rounded() / 10.0
            if mantissa >= 10.0 {
                mantissa /= 10.0
                exp += 1
            }
            return String(format: "%.1fe%d×", mantissa, exp)
        }
        if ratio >= 100.0 {
            return String(format: "%.0f×", ratio)
        }
        return String(format: "%.1f×", ratio)
    }

    private func compactChannelToken(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let leadingDigits = trimmed.prefix { $0.isNumber }
        if leadingDigits.count == 3 {
            return String(leadingDigits)
        }
        // Check for embedded 3-digit laser wavelength (e.g. "AF488", "Ch 561 nm", "637-FISH")
        let chars = Array(trimmed)
        var runStart: Int? = nil
        for i in 0...chars.count {
            let isDigit = i < chars.count && chars[i].isNumber
            if isDigit {
                if runStart == nil { runStart = i }
            } else if let start = runStart {
                if i - start == 3 {
                    let candidate = String(chars[start..<i])
                    if let nm = Int(candidate), nm >= 350 && nm <= 850 {
                        return candidate
                    }
                }
                runStart = nil
            }
        }
        if let range = trimmed.range(of: "·") {
            let after = trimmed[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            if !after.isEmpty { return after }
        }
        return SpotOverlapClusterEngine.shortChannelName(trimmed)
    }

    private func compactWavelengthSignature(for channels: [String], fallback: String) -> String {
        guard !channels.isEmpty else {
            return fallback.replacingOccurrences(of: " + ", with: "+")
        }
        return channels.map { compactChannelToken($0) }.joined(separator: "+")
    }

    private func combinationChipHelp(_ combo: SpotCombinationSummary) -> String {
        var parts = ["\(combo.signature): \(Fmt.grouped(combo.clusterCount)) clusters"]
        if let exp = combo.expectedRandomCount, let enr = combo.enrichmentRatio {
            parts.append("Poisson CSR expected \(String(format: "%.1f", exp)) (\(formatEnrichmentRatio(enr)) enrichment)")
        }
        if let nm = combo.medianDistanceNm {
            parts.append(String(format: "median Δ %.2f px (%.0f nm)", combo.medianDistancePx, nm))
        } else {
            parts.append(String(format: "median Δ %.2f px", combo.medianDistancePx))
        }
        return parts.joined(separator: " · ")
    }

    private func overlapClusterTableColumns() -> [ScientificTableColumn] {
        [
            ScientificTableColumn(id: "id", title: "Cluster #", width: .fixed(64), alignment: .leading),
            ScientificTableColumn(id: "colors", title: "Colors", width: .fixed(72), alignment: .leading),
            ScientificTableColumn(id: "combination", title: "Combination", width: .flexible(min: 98, ideal: 118, max: 170), alignment: .leading),
            ScientificTableColumn(id: "cell", title: "Cell", width: .fixed(58), alignment: .trailing),
            ScientificTableColumn(id: "meanDist", title: "Mean Dist", width: .fixed(114), alignment: .trailing),
            ScientificTableColumn(id: "maxDist", title: "Max Dist", width: .fixed(114), alignment: .trailing),
            ScientificTableColumn(id: "centroid", title: "Centroid", width: .fixed(134), alignment: .trailing),
            ScientificTableColumn(id: "spots", title: "Spots", width: .flexible(min: 170, ideal: 220, max: 340), alignment: .leading),
        ]
    }

    private func buildOverlapClusterRows(_ clusters: [SpotOverlapCluster]) -> [ScientificTableRow] {
        clusters.map { cl in
            let badgeCol: Color = cl.colorCount >= 3 ? WorkbenchPalette.gold : WorkbenchPalette.emerald
            let meanSec = cl.meanPairwiseDistanceNm.map { String(format: "(%.0fnm)", $0) }
            let maxSec = cl.maxPairwiseDistanceNm.map { String(format: "(%.0fnm)", $0) }
            let compactCombo = compactWavelengthSignature(for: cl.channelsPresent, fallback: cl.shortSignature)
            let spotList = cl.spots.map { "\(compactChannelToken($0.channelLabel)):#\($0.id)" }.joined(separator: " · ")

            return ScientificTableRow(
                id: "\(cl.id)",
                cells: [
                    "id": ScientificCellContent("#\(cl.id)", textColor: Darkroom.text, isMonospaced: true, isBold: true, sortNumber: Double(cl.id)),
                    "colors": ScientificCellContent(
                        "",
                        badge: ScientificCellBadge("\(cl.colorCount)-color", color: badgeCol),
                        isMonospaced: true,
                        sortNumber: Double(cl.colorCount)
                    ),
                    "combination": ScientificCellContent(
                        compactCombo,
                        textColor: Darkroom.text,
                        isMonospaced: true,
                        sortText: compactCombo
                    ),
                    "cell": ScientificCellContent(
                        cl.cellID.map { "#\($0)" } ?? "bg",
                        textColor: cl.cellID != nil ? Darkroom.text : Darkroom.tertiary,
                        isMonospaced: true,
                        sortNumber: cl.cellID.map(Double.init)
                    ),
                    "meanDist": ScientificCellContent(
                        String(format: "%.2f px", cl.meanPairwiseDistancePx),
                        secondaryText: meanSec,
                        textColor: Darkroom.text,
                        isMonospaced: true,
                        sortNumber: cl.meanPairwiseDistancePx
                    ),
                    "maxDist": ScientificCellContent(
                        String(format: "%.2f px", cl.maxPairwiseDistancePx),
                        secondaryText: maxSec,
                        textColor: Darkroom.secondary,
                        isMonospaced: true,
                        sortNumber: cl.maxPairwiseDistancePx
                    ),
                    "centroid": ScientificCellContent(
                        String(format: "(%.1f, %.1f)", cl.centroidX, cl.centroidY),
                        textColor: Darkroom.secondary,
                        isMonospaced: true,
                        sortNumber: cl.centroidX
                    ),
                    "spots": ScientificCellContent(
                        spotList,
                        textColor: Darkroom.secondary,
                        isMonospaced: true,
                        sortText: spotList
                    ),
                ]
            )
        }
    }

    /// Live cropped fluorescence map strictly focused on the active ROI / Cell / Viewport / Spot scope.
    /// Click any spot or cluster inside the cropped map to focus its 8× subpixel PSF loupe immediately!
    private func scopeROIMapView(
        ds: SpotiflowDataset,
        topSpots: [SpotiflowSpot],
        currentSpot: SpotiflowSpot?,
        activeCluster: SpotOverlapCluster?,
        clusters: [SpotOverlapCluster],
        isColocTab: Bool,
        compactChrome: Bool = false
    ) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard)
                .fill(Darkroom.canvas)
                .overlay(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).strokeBorder(Darkroom.hairline))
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
                                if isColocTab, let cl = activeCluster {
                                    let px = ox + CGFloat(cl.centroidX + 0.5 - Double(crop.x)) * sx
                                    let py = oy + CGFloat(cl.centroidY + 0.5 - Double(crop.y)) * sy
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
                            if isColocTab {
                                for cl in clusters.prefix(800) {
                                    if cl.id == activeCluster?.id { continue }
                                    let px = ox + CGFloat(cl.centroidX + 0.5 - Double(crop.x)) * sx
                                    let py = oy + CGFloat(cl.centroidY + 0.5 - Double(crop.y)) * sy
                                    let r: CGFloat = cl.colorCount >= 3 ? 4.0 : 3.2
                                    let col: Color = cl.colorCount >= 3 ? WorkbenchPalette.gold.opacity(0.88) : WorkbenchPalette.emerald.opacity(0.88)
                                    ctx.stroke(Path(ellipseIn: CGRect(x: px - r, y: py - r, width: r * 2, height: r * 2)),
                                               with: .color(col),
                                               lineWidth: 1.15)
                                }
                                if let cl = activeCluster {
                                    let px = ox + CGFloat(cl.centroidX + 0.5 - Double(crop.x)) * sx
                                    let py = oy + CGFloat(cl.centroidY + 0.5 - Double(crop.y)) * sy
                                    let r: CGFloat = 6.5
                                    ctx.stroke(Path(ellipseIn: CGRect(x: px - r, y: py - r, width: r * 2, height: r * 2)),
                                               with: .color(WorkbenchPalette.gold),
                                               lineWidth: 2.0)
                                } else if let sp = currentSpot {
                                    let px = ox + CGFloat(sp.xPx + 0.5 - Double(crop.x)) * sx
                                    let py = oy + CGFloat(sp.yPx + 0.5 - Double(crop.y)) * sy
                                    let r: CGFloat = 6.5
                                    ctx.stroke(Path(ellipseIn: CGRect(x: px - r, y: py - r, width: r * 2, height: r * 2)),
                                               with: .color(WorkbenchPalette.gold),
                                               lineWidth: 2.0)
                                }
                            } else {
                                for sp in topSpots {
                                    if sp.id == currentSpot?.id { continue }
                                    let px = ox + CGFloat(sp.xPx + 0.5 - Double(crop.x)) * sx
                                    let py = oy + CGFloat(sp.yPx + 0.5 - Double(crop.y)) * sy
                                    let r: CGFloat = 3.0
                                    let col = model.spotChannelColor(wavelengthNm: sp.wavelengthNm, label: sp.channelLabel).opacity(0.88)
                                    ctx.stroke(Path(ellipseIn: CGRect(x: px - r, y: py - r, width: r * 2, height: r * 2)),
                                               with: .color(col), lineWidth: 1.0)
                                }
                                if let sp = currentSpot {
                                    let px = ox + CGFloat(sp.xPx + 0.5 - Double(crop.x)) * sx
                                    let py = oy + CGFloat(sp.yPx + 0.5 - Double(crop.y)) * sy
                                    let r: CGFloat = 6.5
                                    ctx.stroke(Path(ellipseIn: CGRect(x: px - r, y: py - r, width: r * 2, height: r * 2)),
                                               with: .color(WorkbenchPalette.gold), lineWidth: 2.0)
                                }
                            }
                        }
                        .allowsHitTesting(false)
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { loc in
                        let imgX = Double(crop.x) + Double((loc.x - ox) / max(0.001, sx)) - 0.5
                        let imgY = Double(crop.y) + Double((loc.y - oy) / max(0.001, sy)) - 0.5
                        if isColocTab {
                            if let best = clusters.min(by: {
                                hypot($0.centroidX - imgX, $0.centroidY - imgY) < hypot($1.centroidX - imgX, $1.centroidY - imgY)
                            }) {
                                selectedClusterID = best.id
                                if let anchor = best.spots.first {
                                    selectedSpotID = anchor.id
                                    model.selectedSpotID = anchor.id
                                    model.selectedSpotRunID = currentTableRunID
                                }
                                updateClusterLoupe(for: best)
                            }
                        } else if let best = topSpots.min(by: { hypot($0.xPx - imgX, $0.yPx - imgY) < hypot($1.xPx - imgX, $1.yPx - imgY) }) {
                            selectedSpotID = best.id
                            model.selectedSpotID = best.id
                            model.selectedSpotRunID = currentTableRunID
                            selectedPSFChannelLabel = nil
                            if heatmapAlpha > 0.01 { ensureHeatmapLoaded(for: best, in: ds) }
                            updateLoupe(for: best)
                            refreshPSFChannelVisuals()
                        }
                    }
                }
            } else {
                ProgressView().controlSize(.small)
            }

            VStack {
                HStack(spacing: 4) {
                    Text(verbatim: honestScopeLabel(activeScope))
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Darkroom.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(Color.black.opacity(0.76)))
                        .allowsHitTesting(false)
                    Spacer(minLength: 2)
                    Button {
                        showScopeRings.toggle()
                    } label: {
                        HStack(spacing: 3.5) {
                            Image(systemName: showScopeRings ? "eye" : "eye.slash")
                                .font(.system(size: 10, weight: .semibold))
                            if !compactChrome {
                                Text("Rings")
                                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                                    .lineLimit(1)
                            }
                        }
                        .fixedSize()
                        .foregroundStyle(showScopeRings ? Darkroom.text : Darkroom.tertiary)
                        .padding(.horizontal, compactChrome ? 6 : 7).padding(.vertical, 2.5)
                        .background(Capsule().fill(Color.black.opacity(0.76)))
                        .overlay(Capsule().strokeBorder(Color.white.opacity(showScopeRings ? 0.28 : 0.12), lineWidth: 0.8))
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .layoutPriority(1)
                    .accessibilityLabel(showScopeRings ? "Hide spot rings" : "Show spot rings")
                    .help("Show or hide spot rings over the cropped fluorescence map")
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
            if let mask32 = model.activeMask32Plane(for: bundle),
               let r = mask32.boundingRect(of: cid, padPx: 24) {
                return ExportCropRect(x: Int(r.minX), y: Int(r.minY), width: max(16, Int(r.width)), height: max(16, Int(r.height)))
                    .clamped(toWidth: bundle.width, height: bundle.height)
            }
            if cid <= UInt32(UInt16.max),
               let mask = model.activeMaskLayer?.effectivePlane() ?? (bundle.isLabelMask ? bundle.channels.first?.plane : bundle.maskPlane),
               let r = ZOrthoExtractor.cellBoundingRect(in: mask, cellID: UInt16(cid), padPx: 24) {
                return ExportCropRect(x: Int(r.minX), y: Int(r.minY), width: max(16, Int(r.width)), height: max(16, Int(r.height)))
                    .clamped(toWidth: bundle.width, height: bundle.height)
            }
            if cid <= UInt32(UInt16.max),
               let st = bundle.cellTable?.cellsByID[UInt16(cid)], let cx = st.centroidX, let cy = st.centroidY {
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
            showRaw: raw, showMasks: masks, showScaleBar: false,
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
            Text(verbatim: title)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(Darkroom.tertiary)
                .lineLimit(1)
            Text(verbatim: value)
                .font(.system(size: 12, weight: .bold, design: .monospaced))
                .foregroundStyle(color)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 8).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl).fill(Color.white.opacity(0.035)))
    }

    // MARK: - Single-Pass O(N) Analytics + Lazy Heatmap + O(1) Loupe + PSF & Multi-Color Overlap

    private func normalizeListTab(for ds: SpotiflowDataset) {
        switch listTab {
        case .colocalization:
            if ds.channels.count < 2 {
                listTab = .all
                selectedClusterID = nil
            }
        case .channel(let lbl):
            if !ds.channels.contains(where: { $0.label == lbl }) {
                listTab = .all
                selectedClusterID = nil
            }
        case .all, .psfSize:
            break
        }
    }

    private func scopedPassingSpots(for ds: SpotiflowDataset) -> [SpotiflowSpot] {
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
        return sourceSpots.filter { s in
            guard scope.contains(s),
                  s.probability >= (perCh[s.channelLabel] ?? thresh),
                  !effectiveHidden.contains(s.channelLabel) else { return false }
            if let allowedIDs, !allowedIDs.contains(s.id) { return false }
            switch cellFilter {
            case .all: return true
            case .inCell: return s.isInsideCell
            case .outsideCell: return !s.isInsideCell
            }
        }
    }

    private func computeScopeAreaPx2(for bundle: ChannelBundle) -> Double? {
        switch activeScope {
        case .fullImage:
            return Double(bundle.width * bundle.height)
        case .viewport(let x0, let y0, let x1, let y1), .region(let x0, let y0, let x1, let y1):
            let w = max(1.0, x1 - x0)
            let h = max(1.0, y1 - y0)
            return w * h
        case .spotNeighborhood(_, _, _, let rad):
            let r = max(1.0, rad)
            return Double.pi * r * r
        case .cell(let cid):
            if let mask32 = model.activeMask32Plane(for: bundle) {
                let count = mask32.labels.reduce(0) { $0 + ($1 == cid ? 1 : 0) }
                if count > 0 { return Double(count) }
            }
            if cid <= UInt32(UInt16.max),
               let mask = model.activeMaskLayer?.effectivePlane() ?? bundle.maskPlane {
                let target16 = UInt16(cid)
                let count = mask.pixels.reduce(0) { $0 + ($1 == target16 ? 1 : 0) }
                if count > 0 { return Double(count) }
            }
            if cid <= UInt32(UInt16.max),
               let st = bundle.cellTable?.cellsByID[UInt16(cid)], let area = st.areaPx, area > 0 {
                return area
            }
            return nil
        }
    }

    private func allInspectablePSFChannels(ds: SpotiflowDataset) -> [(label: String, wavelengthNm: Int?, spotCount: Int)] {
        var out: [(label: String, wavelengthNm: Int?, spotCount: Int)] = []
        var seenSpotLabels = Set<String>()
        if let b = model.bundle {
            for imgCh in b.channels {
                let matchingDS = ds.channels.filter { SpotiflowReader.summaryMatchesChannel($0, channel: imgCh) }
                let count = matchingDS.reduce(0) { $0 + (summary?.perChannelPassing[$1.label] ?? 0) }
                for m in matchingDS { seenSpotLabels.insert(m.label) }
                let label = matchingDS.first?.label ?? imgCh.label
                out.append((label: label, wavelengthNm: imgCh.wavelengthNm, spotCount: count))
            }
        }
        for dsCh in ds.channels where !seenSpotLabels.contains(dsCh.label) {
            let count = summary?.perChannelPassing[dsCh.label] ?? 0
            out.append((label: dsCh.label, wavelengthNm: dsCh.wavelengthNm, spotCount: count))
        }
        return out
    }

    private var calibrationSignature: String {
        let calX = model.bundle?.physicalSizeXUm.map { String(format: "%.6g", $0) } ?? "none"
        let calY = model.bundle?.physicalSizeYUm.map { String(format: "%.6g", $0) } ?? "none"
        return "\(calX)|\(calY)"
    }

    private func currentAnalyticsSignature(for ds: SpotiflowDataset) -> String {
        let runID = model.activeSpotiflowRun?.id ?? "none"
        let cmpID = model.compareSpotiflowRunID ?? "none"
        let focus: String = {
            if case .channel(let lbl) = listTab { return lbl }
            return ""
        }()
        let perCh = model.spotChannelThresholds.keys.sorted().map {
            "\($0)=\(String(format: "%.3f", model.spotChannelThresholds[$0] ?? model.spotProbThreshold))"
        }.joined(separator: ";")
        let hidden = model.hiddenSpotChannels.sorted().joined(separator: ",")
        let visImg = model.spotSyncWithImageChannels
            ? (model.bundle?.channels.map { $0.display.isVisible ? "1" : "0" }.joined() ?? "")
            : "indep"
        return "\(runID)|\(ds.totalCount)|\(model.allSpotiflowRuns.count)|\(activeScope)|\(String(format: "%.4f", model.spotProbThreshold))|\(perCh)|\(hidden)|\(model.spotSyncWithImageChannels)|\(visImg)|\(model.spotCellFilter.rawValue)|\(cmpID)|\(model.spotCompareFilter.rawValue)|\(focus)|\(sortMode)|\(model.imagePixelGeneration)|\(model.showRaw ? 1 : 0)|\(calibrationSignature)|\(model.maskLayerVersionToken)|\(model.spotCurationVersion)|\(model.spotRevisionToken)"
    }

    private struct AnalyticsCompareSnapshot: Sendable {
        let runAName: String
        let runASpots: [SpotiflowSpot]
        let runBName: String
        let runBSpots: [SpotiflowSpot]
        let hiddenB: Set<String>
        let matchRadiusPx: Double
        let compareFilter: SpotCompareFilter
    }

    nonisolated private static func computeAnalyticsSnapshot(
        baseSpots: [SpotiflowSpot],
        scope: SpotInvestigationScope,
        threshold: Double,
        perChannelThresholds: [String: Double],
        hiddenChannelLabels: Set<String>,
        cellFilterMode: Int,
        focusChannelLabel: String?,
        sortMode: SpotiflowReader.SpotSortMode,
        compare: AnalyticsCompareSnapshot?
    ) -> (summary: SpotiflowAnalyticsSummary, comparison: SpotiflowComparison?) {
        var sourceSpots = baseSpots
        var effectiveHidden = hiddenChannelLabels
        var allowedIDs: Set<Int>? = nil
        var computedComparison: SpotiflowComparison? = nil

        if let compare {
            let spotsA = compare.runASpots.filter { s in
                scope.contains(s)
                    && s.probability >= (perChannelThresholds[s.channelLabel] ?? threshold)
                    && !hiddenChannelLabels.contains(s.channelLabel)
                    && (cellFilterMode == 0 || (cellFilterMode == 1 ? s.isInsideCell : !s.isInsideCell))
            }
            let spotsB = compare.runBSpots.filter { s in
                scope.contains(s)
                    && s.probability >= (perChannelThresholds[s.channelLabel] ?? threshold)
                    && !compare.hiddenB.contains(s.channelLabel)
                    && (cellFilterMode == 0 || (cellFilterMode == 1 ? s.isInsideCell : !s.isInsideCell))
            }
            let cmp = SpotiflowReader.compare(
                runAName: compare.runAName,
                spotsA: spotsA,
                runBName: compare.runBName,
                spotsB: spotsB,
                matchRadiusPx: compare.matchRadiusPx
            )
            computedComparison = cmp
            switch compare.compareFilter {
            case .all: break
            case .consensus: allowedIDs = cmp.sharedIDsA
            case .onlyA: allowedIDs = Set(cmp.onlyInA.map(\.id))
            case .onlyB:
                sourceSpots = cmp.onlyInB
                effectiveHidden = compare.hiddenB
            }
        }

        let result = SpotiflowReader.analyze(
            spots: sourceSpots,
            scope: scope,
            threshold: threshold,
            perChannelThresholds: perChannelThresholds,
            hiddenChannelLabels: effectiveHidden,
            cellFilterMode: cellFilterMode,
            allowedIDs: allowedIDs,
            focusChannelLabel: focusChannelLabel,
            sortMode: sortMode,
            topK: 300
        )
        return (result, computedComparison)
    }

    private func applyAnalyticsResult(
        _ result: SpotiflowAnalyticsSummary,
        comparison: SpotiflowComparison?,
        for ds: SpotiflowDataset
    ) {
        scopedComparison = comparison
        summary = result
        refreshScopeCropPreview()
        recomputeOverlapAnalysis(updateLoupeIfOverlapTab: listTab == .colocalization, immediate: false)
        if case .colocalization = listTab {
            updateClusterLoupe(for: selectedCluster)
        } else {
            let chosen: SpotiflowSpot?
            if selectedSpotID != nil {
                chosen = selectedSpot
            } else {
                chosen = result.topSpots.first
                selectedSpotID = chosen?.id
            }
            if let chosen, heatmapAlpha > 0.01 { ensureHeatmapLoaded(for: chosen, in: ds) }
            updateLoupe(for: chosen)
        }
        // Lazy PSF ensemble: compute ONLY while PSF Size sub-tab is active!
        if listTab == .psfSize {
            psfEnsembleNeedsRefresh = false
            recomputePSFEnsemble()
        } else {
            psfEnsembleToken &+= 1
            isComputingPSFEnsemble = false
            psfEnsembleNeedsRefresh = true
        }
    }

    private func recomputeAnalytics(force: Bool = false) {
        guard let ds = dataset else {
            analyticsTask?.cancel()
            analyticsTask = nil
            analyticsToken &+= 1
            overlapTask?.cancel()
            overlapTask = nil
            overlapToken &+= 1
            isComputingOverlap = false
            psfEnsembleToken &+= 1
            isComputingPSFEnsemble = false
            summary = nil
            scopedComparison = nil
            overlapAnalysis = nil
            overlapAnalysisRevision &+= 1
            cachedOverlapRowsKey = ""
            cachedOverlapSortedRows = []
            cachedOverlapClusterByID = [:]
            loupeImage = nil
            selectedSpotPSF = nil
            unmatchedSpotChannelLabel = nil
            clearCrossChannelPSFCheck()
            cachedNearestOtherChannelPartner = nil
            psfEnsemble = nil
            ensembleMeanPSFImage = nil
            psfEnsembleNeedsRefresh = true
            lastAnalyticsSignature = ""
            listTab = .all
            selectedClusterID = nil
            return
        }
        normalizeListTab(for: ds)
        let sig = currentAnalyticsSignature(for: ds)
        if !force && sig == lastAnalyticsSignature && summary != nil {
            return
        }
        lastAnalyticsSignature = sig
        lastObservedVisMask = currentChannelVisMask

        let hidden = model.effectiveHiddenSpotChannelLabels(for: ds)
        let cellFilterMode: Int = switch model.spotCellFilter {
        case .all: 0
        case .inCell: 1
        case .outsideCell: 2
        }
        let scope = activeScope
        let thresh = model.spotProbThreshold
        let perCh = model.spotChannelThresholds
        let focusLabel: String? = {
            if case .channel(let onlyLabel) = listTab { return onlyLabel }
            return nil
        }()
        let currentSortMode = sortMode
        let baseSpots = ds.spots
        let compareSnap: AnalyticsCompareSnapshot? = {
            guard let runA = model.activeSpotiflowRun, let runB = model.compareSpotiflowRun else { return nil }
            return AnalyticsCompareSnapshot(
                runAName: model.spotLayerDisplayName(runA),
                runASpots: runA.dataset.spots,
                runBName: model.spotLayerDisplayName(runB),
                runBSpots: runB.dataset.spots,
                hiddenB: model.effectiveHiddenSpotChannelLabels(for: runB.dataset),
                matchRadiusPx: model.spotMatchRadiusPx,
                compareFilter: model.spotCompareFilter
            )
        }()

        analyticsTask?.cancel()
        analyticsTask = nil
        analyticsToken &+= 1
        let token = analyticsToken

        let maxSpotCount = max(ds.totalCount, compareSnap?.runBSpots.count ?? 0)
        if maxSpotCount <= 5_000 {
            let computed = Self.computeAnalyticsSnapshot(
                baseSpots: baseSpots,
                scope: scope,
                threshold: thresh,
                perChannelThresholds: perCh,
                hiddenChannelLabels: hidden,
                cellFilterMode: cellFilterMode,
                focusChannelLabel: focusLabel,
                sortMode: currentSortMode,
                compare: compareSnap
            )
            applyAnalyticsResult(computed.summary, comparison: computed.comparison, for: ds)
        } else {
            analyticsTask = Task {
                let computed = await Task.detached(priority: .userInitiated) {
                    Self.computeAnalyticsSnapshot(
                        baseSpots: baseSpots,
                        scope: scope,
                        threshold: thresh,
                        perChannelThresholds: perCh,
                        hiddenChannelLabels: hidden,
                        cellFilterMode: cellFilterMode,
                        focusChannelLabel: focusLabel,
                        sortMode: currentSortMode,
                        compare: compareSnap
                    )
                }.value
                await MainActor.run {
                    guard token == analyticsToken, !Task.isCancelled, let curDS = dataset else { return }
                    analyticsTask = nil
                    applyAnalyticsResult(computed.summary, comparison: computed.comparison, for: curDS)
                }
            }
        }
    }

    private func recomputePSFEnsemble() {
        guard let ds = dataset, let b = model.bundle else {
            psfEnsembleToken &+= 1
            psfEnsemble = nil
            ensembleMeanPSFImage = nil
            clearCrossChannelPSFCheck()
            isComputingPSFEnsemble = false
            return
        }
        let filtered = scopedPassingSpots(for: ds)
        let useRaw = model.showRaw
        // Always fit the actively displayed plane (`showRaw ? ch.rawPlane : ch.plane`)!
        let effectiveChannels: [LoadedChannel] = b.channels.map { ch in
            let p = (useRaw ? ch.rawPlane : nil) ?? ch.plane
            return LoadedChannel(
                id: ch.id, index: ch.index, label: ch.label, wavelengthNm: ch.wavelengthNm,
                plane: p, stats: ch.stats, rawSiblingURL: ch.rawSiblingURL, rawPlane: ch.rawPlane, display: ch.display
            )
        }
        let um = b.physicalSizeXUm
        let umY = b.physicalSizeYUm
        psfEnsembleToken &+= 1
        let token = psfEnsembleToken
        isComputingPSFEnsemble = true
        Task.detached(priority: .userInitiated) {
            let ensemble = SpotPSFAnalyzer.analyzeEnsemble(
                spots: filtered,
                channels: effectiveChannels,
                physicalSizeXUm: um,
                physicalSizeYUm: umY,
                maxSpotsPerChannel: 200,
                halfRadiusPx: 7
            )
            await MainActor.run {
                guard token == psfEnsembleToken else { return }
                psfEnsemble = ensemble
                isComputingPSFEnsemble = false
                // Preserve selectedPSFChannelLabel even for 0-spot loaded image channels!
                if let sel = selectedPSFChannelLabel {
                    let inEnsemble = ensemble.channels.contains(where: { $0.channelLabel == sel })
                    let inLoadedChannels = b.channels.contains(where: {
                        $0.label.caseInsensitiveCompare(sel) == .orderedSame
                            || ($0.wavelengthNm != nil && sel.contains("\($0.wavelengthNm!)"))
                    })
                    if !inEnsemble && !inLoadedChannels {
                        selectedPSFChannelLabel = nil
                    }
                }
                refreshPSFChannelVisuals()
            }
        }
    }

    private func refreshPSFChannelVisuals() {
        refreshEnsembleMeanPSFImage()
        updateCrossChannelPSFCheck()
    }

    private func refreshEnsembleMeanPSFImage() {
        guard let ensemble = psfEnsemble, let b = model.bundle else {
            ensembleMeanPSFImage = nil
            return
        }
        // If user explicitly focused a 0-spot loaded image channel, do not display a different channel's Mean PSF.
        if let explicit = selectedPSFChannelLabel,
           !ensemble.channels.contains(where: { $0.channelLabel == explicit }) {
            ensembleMeanPSFImage = nil
            return
        }
        guard let chSum = effectivePSFChannelSummary(from: ensemble), !chSum.meanPatch.isEmpty else {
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

    private func clearCrossChannelPSFCheck() {
        crossChannelPSFTask?.cancel()
        crossChannelPSFTask = nil
        crossChannelPSFToken &+= 1
        crossChannelPSFCheck = nil
    }

    private func updateCrossChannelPSFCheck() {
        crossChannelPSFTask?.cancel()
        crossChannelPSFTask = nil
        crossChannelPSFToken &+= 1
        let token = crossChannelPSFToken

        guard let selSpot = selectedSpot,
              let b = model.bundle,
              let ds = dataset else {
            crossChannelPSFCheck = nil
            return
        }

        // Resolve target channel from explicit selection (including 0-spot loaded channels!) or active ensemble summary.
        let targetLabel: String
        let targetNm: Int?
        if let explicit = selectedPSFChannelLabel {
            if let ensMatch = psfEnsemble?.channels.first(where: { $0.channelLabel == explicit }) {
                targetLabel = ensMatch.channelLabel
                targetNm = ensMatch.wavelengthNm
            } else if let dsMatch = ds.channels.first(where: { $0.label == explicit }) {
                targetLabel = dsMatch.label
                targetNm = dsMatch.wavelengthNm
            } else if let imgMatch = b.channels.first(where: { $0.label.caseInsensitiveCompare(explicit) == .orderedSame }) {
                targetLabel = imgMatch.label
                targetNm = imgMatch.wavelengthNm
            } else {
                targetLabel = explicit
                targetNm = nil
            }
        } else if let activeChSum = effectivePSFChannelSummary(from: psfEnsemble) {
            targetLabel = activeChSum.channelLabel
            targetNm = activeChSum.wavelengthNm
        } else {
            crossChannelPSFCheck = nil
            return
        }

        guard targetLabel.caseInsensitiveCompare(selSpot.channelLabel) != .orderedSame else {
            crossChannelPSFCheck = nil
            return
        }

        let targetImgCh = b.channels.first { ch in
            (targetNm != nil && ch.wavelengthNm == targetNm)
            || ch.label.caseInsensitiveCompare(targetLabel) == .orderedSame
        }
        guard let targetImgCh else {
            crossChannelPSFCheck = nil
            return
        }

        let targetPlane = displayedPlane(for: targetImgCh)
        let calUm = b.physicalSizeXUm
        let calUmY = b.effectivePhysicalSizeYUm ?? calUm
        let nativeFit = selectedSpotPSF
        let overlapRadiusPx = max(0.5, model.spotOverlapRadiusPx)
        let globalThresh = model.spotProbThreshold
        let perChThresholds = model.spotChannelThresholds
        let hasPerChOverrides = !perChThresholds.isEmpty
        let cmp = scopedComparison
        let cmpFilter = model.spotCompareFilter
        let sharedIDsA = cmp?.sharedIDsA
        let sharedIDsB = cmp?.sharedIDsB
        let spatialIndex: SpotiflowSpatialIndex? = {
            if cmp != nil && cmpFilter == .onlyB, let runB = model.compareSpotiflowRun {
                return model.spotSpatialIndex(for: runB)
            }
            if let selRunID = model.selectedSpotRunID,
               selRunID != model.activeSpotiflowRun?.id,
               let otherRun = model.allSpotiflowRuns.first(where: { $0.id == selRunID }) {
                return model.spotSpatialIndex(for: otherRun)
            }
            return model.activeSpotSpatialIndex()
        }()

        crossChannelPSFTask = Task {
            let computed: CrossChannelPSFCheck = await Task.detached(priority: .userInitiated) {
                let targetFit = SpotPSFAnalyzer.fitPatch(
                    plane: targetPlane,
                    spotID: selSpot.id,
                    channelLabel: targetLabel,
                    wavelengthNm: targetImgCh.wavelengthNm,
                    seedX: selSpot.xPx,
                    seedY: selSpot.yPx,
                    physicalSizeXUm: calUm,
                    physicalSizeYUm: calUmY,
                    halfRadiusPx: 7
                )

                // Sample 3×3 local peak at selected spot (x, y) in target channel
                let cx = min(max(Int(selSpot.xPx.rounded()), 0), max(0, targetPlane.width - 1))
                let cy = min(max(Int(selSpot.yPx.rounded()), 0), max(0, targetPlane.height - 1))
                var peak3x3: UInt16 = 0
                if targetPlane.width > 0 && targetPlane.height > 0 {
                    for dy in -1...1 {
                        let py = min(max(cy + dy, 0), targetPlane.height - 1)
                        for dx in -1...1 {
                            let px = min(max(cx + dx, 0), targetPlane.width - 1)
                            if let v = targetPlane.sample(x: px, y: py), v > peak3x3 {
                                peak3x3 = v
                            }
                        }
                    }
                }

                // O(1) spatial-index partner lookup in target channel within `overlapRadiusPx`
                let bestPartner: SpotiflowSpot? = spatialIndex?.nearestSpot(
                    toX: selSpot.xPx,
                    y: selSpot.yPx,
                    maxRadiusPx: overlapRadiusPx,
                    matching: { sp in
                        guard sp.id != selSpot.id,
                              SpotiflowReader.spotMatchesChannel(sp, channel: targetImgCh) else { return false }
                        let effThresh = hasPerChOverrides ? (perChThresholds[sp.channelLabel] ?? globalThresh) : globalThresh
                        guard sp.probability >= effThresh else { return false }
                        switch cmpFilter {
                        case .all: break
                        case .consensus:
                            if let sharedIDsA, !sharedIDsA.contains(sp.id) { return false }
                        case .onlyA:
                            if let sharedIDsA, sharedIDsA.contains(sp.id) { return false }
                        case .onlyB:
                            if let sharedIDsB, sharedIDsB.contains(sp.id) { return false }
                        }
                        return true
                    }
                )
                let partnerDistPx = bestPartner.map { hypot($0.xPx - selSpot.xPx, $0.yPx - selSpot.yPx) }
                let partnerDistNm = bestPartner.flatMap {
                    Self.anisotropicDistanceNm(from: selSpot, to: $0, umX: calUm, umY: calUmY)
                }

                return CrossChannelPSFCheck(
                    nativeSpot: selSpot,
                    nativeFit: nativeFit,
                    targetChannelLabel: targetLabel,
                    targetWavelengthNm: targetImgCh.wavelengthNm,
                    radiusPx: overlapRadiusPx,
                    nearestPartner: bestPartner,
                    partnerDistancePx: partnerDistPx,
                    partnerDistanceNm: partnerDistNm,
                    targetFit: targetFit,
                    localPeak3x3: peak3x3
                )
            }.value

            await MainActor.run {
                guard token == crossChannelPSFToken, !Task.isCancelled else { return }
                crossChannelPSFTask = nil
                crossChannelPSFCheck = computed
            }
        }
    }

    private func psfSizeVisualizerPane(_ ds: SpotiflowDataset) -> some View {
        let ensemble = psfEnsemble
        let fit = selectedSpotPSF
        let activeChSum = effectivePSFChannelSummary(from: ensemble)
        let calUm = model.bundle?.physicalSizeXUm

        return GeometryReader { geo in
            let stackVertically = geo.size.width < 640
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if stackVertically {
                        VStack(alignment: .leading, spacing: 10) {
                            selectedSpotPSFCard(fit: fit)
                            populationPSFCard(ds: ds, ensemble: ensemble, activeChSum: activeChSum)
                        }
                    } else {
                        HStack(alignment: .top, spacing: 10) {
                            selectedSpotPSFCard(fit: fit)
                            populationPSFCard(ds: ds, ensemble: ensemble, activeChSum: activeChSum)
                        }
                    }

                    // Cross-Channel Check at Selected Spot (x, y) when user inspects a different wavelength while on PSF Size
                    if let check = crossChannelPSFCheck {
                        crossChannelPSFCheckCard(check, stackVertically: stackVertically)
                    }

                    // Per-Channel PSF Summary Table using unified sortable ScientificDataTable
                    if let ensemble, !ensemble.channels.isEmpty {
                        psfChannelSummaryTable(
                            ensemble: ensemble,
                            activeChSum: activeChSum,
                            calUm: calUm
                        )
                    }
                }
                .padding(.bottom, 10)
                .frame(width: geo.size.width, alignment: .leading)
            }
        }
        .frame(maxHeight: .infinity)
    }

    private func selectedSpotPSFCard(fit: SpotPSFFit?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(verbatim: fit.map { "Spot #\($0.spotID) (\($0.channelLabel)) PSF Fit" } ?? "Selected Spot PSF Fit")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Darkroom.text)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                HStack(spacing: 2) {
                    Button("X / Y") { psfProfileMode = 0 }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: psfProfileMode == 0))
                    Button("Radial") { psfProfileMode = 1 }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: psfProfileMode == 1))
                }
                .fixedSize()
            }

            if let fit {
                PSFProfilePlotCanvas(fit: fit, mode: psfProfileMode)
                    .frame(height: 152)
                    .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl).fill(Darkroom.canvas))

                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                    let majMinStr: String = {
                        if let sx = fit.physicalSizeXUm, sx > 0 {
                            let sy = (fit.effectivePhysicalSizeYUm ?? sx) > 0 ? (fit.effectivePhysicalSizeYUm ?? sx) : sx
                            let geoUm = sqrt(sx * sy)
                            return String(format: "%.0f × %.0f nm", fit.fwhmMajorPx * geoUm * 1000.0, fit.fwhmMinorPx * geoUm * 1000.0)
                        }
                        return String(format: "%.2f × %.2f px", fit.fwhmMajorPx, fit.fwhmMinorPx)
                    }()
                    let xyStr: String = {
                        if let fxNm = fit.fwhmXNm, let fyNm = fit.fwhmYNm {
                            return String(format: "%.0f / %.0f nm", fxNm, fyNm)
                        }
                        return String(format: "%.2f / %.2f px", fit.fwhmXPx, fit.fwhmYPx)
                    }()
                    let sigStr = fit.sigmaXYNm.map { String(format: "%.2f px · %.0f nm", fit.sigmaXYPx, $0) }
                        ?? String(format: "%.2f px", fit.sigmaXYPx)

                    // Row 1: 3 key headline metrics (FWHM, SNR, Fit R²)
                    psfMiniStat("FWHM", majMinStr, color: fit.rSquared < 0.55 ? WorkbenchPalette.amber : Darkroom.text, headline: true)
                        .help(Text(verbatim: "Principal-axis FWHM (Major × Minor); Ellipticity = Major / Minor = \(String(format: "%.2f×", fit.ellipticity))"))
                    psfMiniStat("SNR", String(format: "%.1f", fit.snr), color: Darkroom.text, headline: true)
                    psfMiniStat("Fit R²", String(format: "%.3f", fit.rSquared), color: fit.rSquared < 0.55 ? WorkbenchPalette.red : Darkroom.text, headline: true)

                    if showExtraPSFMetrics {
                        // Row 2: Geometry details
                        psfMiniStat("FWHM X / Y", xyStr, color: Darkroom.text)
                            .help("Axis-aligned FWHM along image X and Y")
                        psfMiniStat("σ (iso)", sigStr, color: Darkroom.text)
                        psfMiniStat("Ellipticity", String(format: "%.2f×", fit.ellipticity), color: fit.ellipticity <= 1.35 ? Darkroom.text : WorkbenchPalette.amber)
                            .help("Ratio of Major to Minor principal Gaussian axes (1.00× = circular)")

                        // Row 3: Photometry details
                        psfMiniStat("Amplitude", "\(Fmt.grouped(Int(fit.amplitude.rounded()))) ADU", color: Darkroom.text)
                        psfMiniStat("Background", "\(Fmt.grouped(Int(fit.background.rounded()))) ADU", color: Darkroom.secondary)
                        psfMiniStat("Flux", Fmt.grouped(Int(fit.integratedFlux.rounded())), color: Darkroom.text)
                    }
                }

                Button {
                    showExtraPSFMetrics.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: showExtraPSFMetrics ? "chevron.up" : "chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                        Text(showExtraPSFMetrics ? "Hide geometry & photometry" : "Geometry & photometry details")
                            .font(.system(size: 10, weight: .medium))
                        Spacer(minLength: 0)
                    }
                    .foregroundStyle(Darkroom.tertiary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } else if let unmatched = unmatchedSpotChannelLabel {
                VStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 18))
                        .foregroundStyle(WorkbenchPalette.amber)
                    Text(verbatim: "Channel '\(unmatched)' unmatched")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(WorkbenchPalette.amber)
                    Text("No loaded image channel matches this spot's wavelength or label, so PSF fitting was skipped instead of fitting an unrelated channel.")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Darkroom.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, minHeight: 170, alignment: .center)
                .padding(12)
            } else {
                VStack(spacing: 8) {
                    Text("Select a spot in the Spots list (All or a wavelength pill) to inspect its 2D Gaussian PSF fit and cross-section.")
                        .font(.system(size: 11))
                        .foregroundStyle(Darkroom.tertiary)
                        .multilineTextAlignment(.center)
                    if summary?.topSpots.first != nil {
                        Button("Inspect Top Spot") {
                            if let top = summary?.topSpots.first {
                                selectedSpotID = top.id
                                model.selectedSpotID = top.id
                                selectedPSFChannelLabel = nil
                                updateLoupe(for: top)
                                refreshPSFChannelVisuals()
                            }
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: true))
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 170, alignment: .center)
                .padding(12)
            }
        }
        .padding(10)
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).fill(Darkroom.card))
        .overlay(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).strokeBorder(Darkroom.hairline))
    }

    private func populationPSFCard(
        ds: SpotiflowDataset,
        ensemble: SpotPSFEnsembleSummary?,
        activeChSum: SpotPSFChannelSummary?
    ) -> some View {
        let totalAttempted = ensemble?.channels.reduce(0) { $0 + $1.attemptedCount } ?? 0
        let zeroSpotFocusedLabel: String? = {
            guard let sel = selectedPSFChannelLabel else { return nil }
            if ensemble?.channels.contains(where: { $0.channelLabel == sel }) == true { return nil }
            return sel
        }()
        let neighborhoodNote: String? = {
            guard case .spotNeighborhood(_, _, _, let rad) = activeScope else { return nil }
            let countInNeighborhood = summary?.passingCount ?? 0
            return "\(Fmt.grouped(countInNeighborhood)) spots in ±\(Int(rad.rounded())) px neighborhood"
        }()

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                VStack(alignment: .leading, spacing: 1.5) {
                    Text(verbatim: isComputingPSFEnsemble
                         ? "Fitting distribution…"
                         : (zeroSpotFocusedLabel.map { "FWHM Distribution · \($0)" }
                            ?? activeChSum.map { "FWHM Distribution · \($0.channelLabel)" }
                            ?? "Spot Size Distribution (FWHM)"))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Darkroom.text)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if let neighborhoodNote {
                        Text(verbatim: neighborhoodNote)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(Darkroom.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
                if isComputingPSFEnsemble {
                    ProgressView().controlSize(.mini)
                }
                Button {
                    copyPSFSummaryTSV()
                } label: {
                    Label("Copy TSV", systemImage: "doc.on.doc")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .fixedSize()
                .disabled(ensemble == nil || (ensemble?.totalReliable ?? 0) == 0)
            }

            if let zeroLabel = zeroSpotFocusedLabel {
                VStack(spacing: 6) {
                    Text(verbatim: "0 spots detected in \(zeroLabel)")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(WorkbenchPalette.amber)
                    if crossChannelPSFCheck != nil {
                        Text("Cross-channel pixel intensity and 2D Gaussian PSF fit at the selected spot's coordinates are shown below.")
                            .font(.system(size: 10))
                            .foregroundStyle(Darkroom.secondary)
                            .multilineTextAlignment(.center)
                    } else {
                        Text("Select a spot in another channel to inspect cross-channel pixel intensity and 2D Gaussian PSF fit at its coordinates.")
                            .font(.system(size: 10))
                            .foregroundStyle(Darkroom.secondary)
                            .multilineTextAlignment(.center)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 170, alignment: .center)
                .padding(10)
            } else {
                if let ensemble, let chSum = activeChSum {
                    let badgeText = "\(chSum.reliableCount)/\(chSum.attemptedCount) reliable · R² ≥ 0.55 · \(ensemble.totalReliable)/\(totalAttempted) all ch"
                    Text(verbatim: badgeText)
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(chSum.reliableCount > 0 ? Darkroom.secondary : WorkbenchPalette.amber)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help("Spots whose 2D Gaussian fit passed R² ≥ 0.55 and physical width bounds (excluded spots are low-SNR, overlapping, or edge detections)")
                }

                if let ensemble, ensemble.totalReliable > 0 {
                PSFSizeHistogramCanvas(
                    ensemble: ensemble,
                    focusedChannel: activeChSum?.channelLabel,
                    channelColor: { lbl in
                        let nm = ds.channels.first(where: { $0.label == lbl })?.wavelengthNm
                        return model.spotChannelColor(wavelengthNm: nm, label: lbl)
                    }
                )
                .frame(height: 114)
                .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl).fill(Darkroom.well))

                HStack(spacing: 8) {
                    if let meanImg = ensembleMeanPSFImage, let chSum = activeChSum {
                        ZStack {
                            RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl).fill(Darkroom.well)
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
                                .foregroundStyle(Darkroom.text)
                            Text(verbatim: String(format: "%.2f px · σ %.2f px · ellip %.2f× · SNR %.1f · R² %.2f",
                                                  chSum.medianFWHMPx, chSum.medianSigmaPx, chSum.medianEllipticity, chSum.medianSNR, chSum.medianRSquared))
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(Darkroom.secondary)
                            if let eFit = chSum.ensemblePatchFit, eFit.isReliable {
                                let ensText = eFit.fwhmXYNm.map { String(format: "Aligned mean PSF: %.2f px (%.0f nm)", eFit.fwhmXYPx, $0) }
                                    ?? String(format: "Aligned mean PSF: %.2f px", eFit.fwhmXYPx)
                                Text(verbatim: ensText)
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(Darkroom.tertiary)
                            }
                        }
                    }
                    Spacer(minLength: 0)
                }
            } else if !isComputingPSFEnsemble {
                VStack(spacing: 8) {
                    Text("No reliable Gaussian spot fits in the current scope or threshold.")
                        .font(.system(size: 11))
                        .foregroundStyle(Darkroom.tertiary)
                        .multilineTextAlignment(.center)
                    HStack(spacing: 6) {
                        if activeScope != .fullImage {
                            Button("Use Full Image") {
                                model.spotInvestigationScope = .fullImage
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: true))
                        }
                        if model.spotProbThreshold > 0.35 {
                            Button("Lower prob ≥ 0.30") {
                                model.setSpotProbThreshold(0.30)
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true))
                        }
                    }
                }
                    .frame(maxWidth: .infinity, minHeight: 170, alignment: .center)
                    .padding(10)
                } else {
                    VStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Fitting 2D Gaussian PSFs…")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Darkroom.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 196, alignment: .center)
                    .padding(10)
                }
            }
        }
        .padding(10)
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).fill(Darkroom.card))
        .overlay(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).strokeBorder(Darkroom.hairline))
    }

    private func crossChannelPSFCheckCard(_ check: CrossChannelPSFCheck, stackVertically: Bool) -> some View {
        let nativeCol = model.spotChannelColor(wavelengthNm: check.nativeSpot.wavelengthNm, label: check.nativeSpot.channelLabel)
        let targetCol = model.spotChannelColor(wavelengthNm: check.targetWavelengthNm, label: check.targetChannelLabel)

        let nativeSummary: String = {
            if let f = check.nativeFit {
                let w = f.fwhmXYNm.map { String(format: "%.0f nm", $0) } ?? String(format: "%.2f px", f.fwhmXYPx)
                return String(format: "FWHM %@ · SNR %.1f · R² %.2f", w, f.snr, f.rSquared)
            }
            return "No fit"
        }()

        let radiusText = String(format: "%.1f px", check.radiusPx)
        let targetSummary: String = {
            if let partner = check.nearestPartner, let dPx = check.partnerDistancePx {
                let dStr = check.partnerDistanceNm.map { String(format: "%.2f px (%.0f nm)", dPx, $0) }
                    ?? String(format: "%.2f px", dPx)
                if let tf = check.targetFit, tf.isReliable {
                    let w = tf.fwhmXYNm.map { String(format: "%.0f nm", $0) } ?? String(format: "%.2f px", tf.fwhmXYPx)
                    return "Partner #\(partner.id) detected at Δ\(dStr) · FWHM \(w) · SNR \(String(format: "%.1f", tf.snr)) · R² \(String(format: "%.2f", tf.rSquared))"
                }
                return "Partner #\(partner.id) detected at Δ\(dStr) (p \(String(format: "%.2f", partner.probability))) · local peak \(Fmt.grouped(Int(check.localPeak3x3))) ADU"
            }
            if let tf = check.targetFit {
                if tf.isReliable {
                    let w = tf.fwhmXYNm.map { String(format: "%.0f nm", $0) } ?? String(format: "%.2f px", tf.fwhmXYPx)
                    return "No \(check.targetChannelLabel) spot detected within \(radiusText) — sub-threshold local signal: FWHM \(w) · SNR \(String(format: "%.1f", tf.snr)) · R² \(String(format: "%.2f", tf.rSquared))"
                }
                return "No \(check.targetChannelLabel) spot detected within \(radiusText) — local peak \(Fmt.grouped(Int(check.localPeak3x3))) ADU · SNR \(String(format: "%.1f", tf.snr)) · R² \(String(format: "%.2f", tf.rSquared)) (background)"
            }
            return "No \(check.targetChannelLabel) spot detected within \(radiusText) — local peak \(Fmt.grouped(Int(check.localPeak3x3))) ADU"
        }()

        let nativeSummaryRow = HStack(spacing: 5) {
            Circle().fill(nativeCol).frame(width: 6.5, height: 6.5)
            Text(verbatim: "\(check.nativeSpot.channelLabel) (native): \(nativeSummary)")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(Darkroom.secondary)
        }
        .fixedSize(horizontal: false, vertical: true)

        let targetSummaryRow = HStack(spacing: 5) {
            Circle().fill(targetCol).frame(width: 6.5, height: 6.5)
            Text(verbatim: "\(check.targetChannelLabel): \(targetSummary)")
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundStyle(check.nearestPartner != nil ? WorkbenchPalette.emerald : Darkroom.text)
        }
        .fixedSize(horizontal: false, vertical: true)

        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.left.arrow.right.circle.fill")
                    .font(.system(size: 10.5))
                    .foregroundStyle(check.nearestPartner != nil ? WorkbenchPalette.emerald : Darkroom.amber)
                Text(verbatim: String(format: "Cross-Channel Check at Selected Spot #%d (%.1f, %.1f)", check.nativeSpot.id, check.nativeSpot.xPx, check.nativeSpot.yPx))
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Darkroom.text)
                Spacer(minLength: 4)
                Button {
                    selectedPSFChannelLabel = nil
                    refreshPSFChannelVisuals()
                } label: {
                    Text(verbatim: "Reset to \(check.nativeSpot.channelLabel)")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .fixedSize()
            }

            if stackVertically {
                VStack(alignment: .leading, spacing: 5) {
                    nativeSummaryRow
                    targetSummaryRow
                }
            } else {
                HStack(alignment: .top, spacing: 12) {
                    nativeSummaryRow
                    targetSummaryRow
                }
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Darkroom.sidebar.opacity(0.75)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(
            (check.nearestPartner != nil ? WorkbenchPalette.emerald : Darkroom.amber).opacity(0.42)
        ))
    }

    private func psfChannelSummaryTable(
        ensemble: SpotPSFEnsembleSummary,
        activeChSum: SpotPSFChannelSummary?,
        calUm: Double?
    ) -> some View {
        let hasCal = (calUm ?? 0) > 0
        let columns: [ScientificTableColumn] = [
            ScientificTableColumn(id: "channel", title: "Channel", width: .flexible(min: 92, ideal: 112, max: 160), alignment: .leading),
            ScientificTableColumn(id: "reliable", title: "Reliable / Total", width: .fixed(118), alignment: .trailing),
            ScientificTableColumn(id: "medFwhm", title: hasCal ? "Med FWHM (nm)" : "Med FWHM (px)", width: .fixed(108), alignment: .trailing),
            ScientificTableColumn(id: "fwhmPx", title: "FWHM (px)", width: .fixed(76), alignment: .trailing),
            ScientificTableColumn(id: "iqr", title: hasCal ? "IQR (nm)" : "IQR (px)", width: .fixed(92), alignment: .trailing),
            ScientificTableColumn(id: "ellip", title: "Ellip.", width: .fixed(56), alignment: .trailing),
            ScientificTableColumn(id: "snr", title: "Med SNR", width: .fixed(66), alignment: .trailing),
            ScientificTableColumn(id: "r2", title: "Med R²", width: .fixed(58), alignment: .trailing),
        ]

        let rows: [ScientificTableRow] = ensemble.channels.map { chSum in
            let chCol = model.spotChannelColor(wavelengthNm: chSum.wavelengthNm, label: chSum.channelLabel)
            let medPrimaryText = chSum.medianFWHMNm.map { String(format: "%.0f nm", $0) }
                ?? String(format: "%.2f px", chSum.medianFWHMPx)
            let medPrimarySort = chSum.medianFWHMNm ?? chSum.medianFWHMPx
            let iqrText: String = {
                if let lo = chSum.iqrLowFWHMNm, let hi = chSum.iqrHighFWHMNm {
                    return String(format: "%.0f–%.0f", lo, hi)
                }
                return String(format: "%.2f–%.2f", chSum.iqrLowFWHMPx, chSum.iqrHighFWHMPx)
            }()
            let iqrSpan = (chSum.iqrHighFWHMNm ?? chSum.iqrHighFWHMPx) - (chSum.iqrLowFWHMNm ?? chSum.iqrLowFWHMPx)

            return ScientificTableRow(
                id: chSum.channelLabel,
                cells: [
                    "channel": ScientificCellContent(chSum.channelLabel, dotColor: chCol, textColor: Darkroom.text, isMonospaced: true, isBold: true, sortText: chSum.channelLabel),
                    "reliable": ScientificCellContent(
                        "\(chSum.reliableCount) / \(chSum.attemptedCount)",
                        textColor: chSum.reliableCount > 0 ? Darkroom.text : Darkroom.tertiary,
                        isMonospaced: true,
                        sortNumber: Double(chSum.reliableCount)
                    ),
                    "medFwhm": ScientificCellContent(medPrimaryText, textColor: Darkroom.text, isMonospaced: true, isBold: true, sortNumber: medPrimarySort),
                    "fwhmPx": ScientificCellContent(String(format: "%.2f", chSum.medianFWHMPx), textColor: Darkroom.text, isMonospaced: true, sortNumber: chSum.medianFWHMPx),
                    "iqr": ScientificCellContent(iqrText, textColor: Darkroom.secondary, isMonospaced: true, sortNumber: iqrSpan),
                    "ellip": ScientificCellContent(
                        String(format: "%.2f×", chSum.medianEllipticity),
                        textColor: chSum.medianEllipticity > 1.50 ? WorkbenchPalette.amber : Darkroom.text,
                        isMonospaced: true,
                        sortNumber: chSum.medianEllipticity
                    ),
                    "snr": ScientificCellContent(
                        String(format: "%.1f", chSum.medianSNR),
                        textColor: Darkroom.text,
                        isMonospaced: true,
                        sortNumber: chSum.medianSNR
                    ),
                    "r2": ScientificCellContent(
                        String(format: "%.2f", chSum.medianRSquared),
                        textColor: chSum.medianRSquared < 0.55 ? WorkbenchPalette.amber : Darkroom.text,
                        isMonospaced: true,
                        sortNumber: chSum.medianRSquared
                    ),
                ]
            )
        }

        let tableHeight = max(124, CGFloat(ensemble.channels.count) * 28 + 38)
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Per-Channel PSF Breakdown")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Darkroom.tertiary)
                Spacer()
                Text("Click row to focus")
                    .font(.system(size: 10))
                    .foregroundStyle(Darkroom.tertiary)
            }
            .padding(.horizontal, 4)

            ScientificDataTable(
                columns: columns,
                rows: rows,
                sortSpec: $psfTableSortSpec,
                selectedRowID: activeChSum?.channelLabel,
                onSelectRow: { row in
                    selectedPSFChannelLabel = row.id
                    refreshPSFChannelVisuals()
                },
                emptyTitle: "No per-channel PSF fits",
                rowHeight: 26
            )
            .frame(height: tableHeight)
            .clipShape(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard))
            .overlay(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).strokeBorder(Darkroom.hairline))
        }
    }

    private func psfMiniStat(_ label: String, _ value: String, color: Color, headline: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: label)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(Darkroom.tertiary)
                .lineLimit(1)
            Text(verbatim: value)
                .font(.system(size: headline ? 11.5 : 10.5, weight: headline ? .bold : .semibold, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(color)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .padding(.horizontal, 7).padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(0.035)))
    }

    private static func escapeDelimitedCell(_ raw: String, delimiter: String) -> String {
        if delimiter == "," {
            if raw.contains(",") || raw.contains("\"") || raw.contains("\n") || raw.contains("\r") {
                return "\"\(raw.replacingOccurrences(of: "\"", with: "\"\""))\""
            }
            return raw
        }
        return raw
            .replacingOccurrences(of: "\t", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
    }

    private func copyPSFSummaryTSV() {
        guard let ensemble = psfEnsemble, ensemble.totalReliable > 0 else {
            model.flashStatus("No reliable PSF fits available to copy")
            return
        }
        var lines = ["channel\treliable\ttotal_attempted\tmedian_fwhm_px\tiqr_low_px\tiqr_high_px\tmedian_fwhm_nm\tmedian_sigma_px\tmedian_ellipticity\tmedian_r2\tmedian_snr"]
        for ch in ensemble.channels {
            let nm = ch.medianFWHMNm.map { String(format: "%.1f", $0) } ?? ""
            let safeCh = Self.escapeDelimitedCell(ch.channelLabel, delimiter: "\t")
            lines.append(String(format: "%@\t%d\t%d\t%.3f\t%.3f\t%.3f\t%@\t%.3f\t%.3f\t%.3f\t%.2f",
                                safeCh, ch.reliableCount, ch.attemptedCount,
                                ch.medianFWHMPx, ch.iqrLowFWHMPx, ch.iqrHighFWHMPx,
                                nm, ch.medianSigmaPx, ch.medianEllipticity, ch.medianRSquared, ch.medianSNR))
        }
        ClipboardAndSaveHelper.copyText(
            lines.joined(separator: "\n") + "\n",
            status: "Copied PSF summary (\(ensemble.channels.count) channel(s)) as TSV",
            model: model
        )
    }

    private func recomputeOverlapAnalysis(updateLoupeIfOverlapTab: Bool = true, immediate: Bool = false) {
        overlapTask?.cancel()
        overlapTask = nil
        overlapToken &+= 1
        guard let ds = dataset, ds.channels.count >= 2, let b = model.bundle else {
            overlapAnalysis = nil
            overlapAnalysisRevision &+= 1
            cachedNearestOtherChannelPartner = nil
            rebuildOverlapRowsCache()
            isComputingOverlap = false
            return
        }

        // Snapshot all Sendable inputs on MainActor in O(1) before running filtering + clustering off-main-thread
        let scope = activeScope
        let thresh = model.spotProbThreshold
        let perCh = model.spotChannelThresholds
        let cellFilter = model.spotCellFilter
        var sourceSpots = ds.spots
        var effectiveHidden = model.effectiveHiddenSpotChannelLabels(for: ds)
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
        let radiusPx = model.spotOverlapRadiusPx
        let physicalSizeXUm = b.physicalSizeXUm
        let physicalSizeYUm = b.physicalSizeYUm
        let channelOrder = b.channels.map(\.label)
        let bundleW = b.width
        let bundleH = b.height
        let needsMaskForCSR: Bool = {
            if case .cell = scope { return true }
            return cellFilter != .all
        }()
        let cachedFullMaskAreaPx: Int? = (model.maskStatsScope == .fullImage) ? model.lastMaskStats?.totalAreaPx : nil
        let cellMaskPlane32: MaskPlane? = needsMaskForCSR ? model.activeMask32Plane(for: b) : nil
        let cellMaskPlane: TIFFPlane? = needsMaskForCSR ? (model.activeMaskLayer?.effectivePlane() ?? b.maskPlane) : nil
        let cellTableAreaFallback: Double? = {
            if case .cell(let cid) = scope, cid <= UInt32(UInt16.max), let area = b.cellTable?.cellsByID[UInt16(cid)]?.areaPx, area > 0 {
                return area
            }
            return nil
        }()

        let snapshotSpots = sourceSpots
        let snapshotHidden = effectiveHidden
        let snapshotAllowed = allowedIDs

        let token = overlapToken
        isComputingOverlap = true

        overlapTask = Task {
            if !immediate {
                try? await Task.sleep(for: .milliseconds(65))
            }
            guard !Task.isCancelled else { return }

            let result = await Task.detached(priority: .userInitiated) { () -> SpotOverlapAnalysisResult in
                let scoped = snapshotSpots.filter { s in
                    guard scope.contains(s),
                          s.probability >= (perCh[s.channelLabel] ?? thresh),
                          !snapshotHidden.contains(s.channelLabel) else { return false }
                    if let snapshotAllowed, !snapshotAllowed.contains(s.id) { return false }
                    switch cellFilter {
                    case .all: return true
                    case .inCell: return s.isInsideCell
                    case .outsideCell: return !s.isInsideCell
                    }
                }
                func maskCounts(inRectX0 x0: Int, y0: Int, x1: Int, y1: Int) -> (positive: Int, total: Int)? {
                    guard x1 > x0, y1 > y0 else { return nil }
                    let total = (x1 - x0) * (y1 - y0)
                    if let m32 = cellMaskPlane32, m32.width == bundleW, m32.height == bundleH {
                        var pos = 0
                        for y in y0..<y1 {
                            let row = y * bundleW
                            for x in x0..<x1 where m32.labels[row + x] > 0 { pos += 1 }
                        }
                        return (pos, total)
                    }
                    if let m16 = cellMaskPlane, m16.width == bundleW, m16.height == bundleH {
                        var pos = 0
                        for y in y0..<y1 {
                            let row = y * bundleW
                            for x in x0..<x1 where m16.pixels[row + x] > 0 { pos += 1 }
                        }
                        return (pos, total)
                    }
                    return nil
                }
                let areaPx2: Double? = {
                    switch scope {
                    case .fullImage:
                        let full = bundleW * bundleH
                        guard full > 0 else { return nil }
                        switch cellFilter {
                        case .all:
                            return Double(full)
                        case .inCell:
                            if let cached = cachedFullMaskAreaPx, cached > 0 { return Double(cached) }
                            guard let counts = maskCounts(inRectX0: 0, y0: 0, x1: bundleW, y1: bundleH) else { return nil }
                            return counts.positive > 0 ? Double(counts.positive) : nil
                        case .outsideCell:
                            if let cached = cachedFullMaskAreaPx, cached > 0 {
                                let out = max(0, full - cached)
                                return out > 0 ? Double(out) : nil
                            }
                            guard let counts = maskCounts(inRectX0: 0, y0: 0, x1: bundleW, y1: bundleH) else { return nil }
                            let out = max(0, counts.total - counts.positive)
                            return out > 0 ? Double(out) : nil
                        }
                    case .viewport(let x0, let y0, let x1, let y1), .region(let x0, let y0, let x1, let y1):
                        let rectArea = max(1.0, (x1 - x0) * (y1 - y0))
                        guard cellFilter != .all else { return rectArea }
                        let ix0 = max(0, min(bundleW, Int(floor(x0))))
                        let iy0 = max(0, min(bundleH, Int(floor(y0))))
                        let ix1 = max(ix0, min(bundleW, Int(ceil(x1))))
                        let iy1 = max(iy0, min(bundleH, Int(ceil(y1))))
                        guard let counts = maskCounts(inRectX0: ix0, y0: iy0, x1: ix1, y1: iy1) else { return nil }
                        if cellFilter == .inCell {
                            return counts.positive > 0 ? Double(counts.positive) : nil
                        }
                        let out = max(0, counts.total - counts.positive)
                        return out > 0 ? Double(out) : nil
                    case .spotNeighborhood(_, let cx, let cy, let rad):
                        let r = max(1.0, rad)
                        guard cellFilter != .all else { return Double.pi * r * r }
                        let r2 = r * r
                        let ix0 = max(0, min(bundleW, Int(floor(cx - r))))
                        let iy0 = max(0, min(bundleH, Int(floor(cy - r))))
                        let ix1 = max(ix0, min(bundleW, Int(ceil(cx + r))))
                        let iy1 = max(iy0, min(bundleH, Int(ceil(cy + r))))
                        guard cellMaskPlane32 != nil || cellMaskPlane != nil else { return nil }
                        var pos = 0, tot = 0
                        for y in iy0..<iy1 {
                            let dy = (Double(y) + 0.5) - cy
                            let row = y * bundleW
                            for x in ix0..<ix1 {
                                let dx = (Double(x) + 0.5) - cx
                                guard dx * dx + dy * dy <= r2 else { continue }
                                tot += 1
                                let isInCell: Bool = {
                                    if let m32 = cellMaskPlane32, m32.width == bundleW, m32.height == bundleH {
                                        return m32.labels[row + x] > 0
                                    }
                                    if let m16 = cellMaskPlane, m16.width == bundleW, m16.height == bundleH {
                                        return m16.pixels[row + x] > 0
                                    }
                                    return false
                                }()
                                if isInCell { pos += 1 }
                            }
                        }
                        if cellFilter == .inCell {
                            return pos > 0 ? Double(pos) : nil
                        }
                        let out = max(0, tot - pos)
                        return out > 0 ? Double(out) : nil
                    case .cell(let cid):
                        if cellFilter == .outsideCell { return nil }
                        if let mask32 = cellMaskPlane32 {
                            let count = mask32.labels.reduce(0) { $0 + ($1 == cid ? 1 : 0) }
                            if count > 0 { return Double(count) }
                        }
                        if cid <= UInt32(UInt16.max), let mask = cellMaskPlane {
                            let target16 = UInt16(cid)
                            let count = mask.pixels.reduce(0) { $0 + ($1 == target16 ? 1 : 0) }
                            if count > 0 { return Double(count) }
                        }
                        return cellTableAreaFallback
                    }
                }()
                return SpotOverlapClusterEngine.analyze(
                    spots: scoped,
                    maxDistancePx: radiusPx,
                    physicalSizeXUm: physicalSizeXUm,
                    physicalSizeYUm: physicalSizeYUm,
                    scopeAreaPx2: areaPx2,
                    channelOrder: channelOrder
                )
            }.value

            await MainActor.run {
                guard token == overlapToken, !Task.isCancelled else { return }
                overlapTask = nil
                overlapAnalysis = result
                overlapAnalysisRevision &+= 1
                isComputingOverlap = false
                if let sig = selectedComboSignature,
                   !result.combinations.contains(where: { $0.signature == sig || $0.shortSignature == sig }) {
                    selectedComboSignature = nil
                }
                rebuildOverlapRowsCache()
                refreshNearestOtherChannelPartner()
                if model.spotColocOnlyOverlay {
                    if applyCanvasOverlapHighlight(clusters: filteredOverlapClusters) {
                        model.invalidateSpotCaches()
                        model.requestRedraw()
                    }
                }
                if let sid = selectedSpotID,
                   isSelectedSpotInAnalyzedRun,
                   let match = result.clusterBySpotID[sid] {
                    selectedClusterID = match.id
                }
                if updateLoupeIfOverlapTab, case .colocalization = listTab {
                    let visible = filteredOverlapClusters
                    if pendingFocusSelectedSpotInOverlap {
                        pendingFocusSelectedSpotInOverlap = false
                        focusSelectedSpotInOverlap(from: result, scrollToRow: true)
                    } else if let sid = selectedSpotID, isSelectedSpotInAnalyzedRun {
                        if let match = result.clusterBySpotID[sid] {
                            selectedClusterID = match.id
                            if visible.contains(where: { $0.id == match.id }) {
                                updateClusterLoupe(for: match)
                            } else if let sp = selectedSpot {
                                updateSpotCompositeOverlapLoupe(for: sp)
                            } else {
                                updateClusterLoupe(for: nil)
                            }
                        } else {
                            selectedClusterID = nil
                            if let sp = selectedSpot {
                                updateSpotCompositeOverlapLoupe(for: sp)
                            } else {
                                updateClusterLoupe(for: nil)
                            }
                        }
                    } else if selectedSpotID != nil {
                        selectedClusterID = nil
                        if let sp = selectedSpot {
                            updateSpotCompositeOverlapLoupe(for: sp)
                        } else {
                            updateClusterLoupe(for: nil)
                        }
                    } else if let curID = selectedClusterID, visible.contains(where: { $0.id == curID }) {
                        updateClusterLoupe(for: selectedCluster)
                    } else {
                        selectedClusterID = visible.first?.id
                        updateClusterLoupe(for: selectedCluster)
                    }
                }
            }
        }
    }

    private func filteredOverlapResultForExport() -> SpotOverlapAnalysisResult? {
        guard let base = overlapAnalysis else { return nil }
        let visible = filteredOverlapClusters
        var bySpot: [Int: SpotOverlapCluster] = [:]
        for cl in visible {
            for sp in cl.spots { bySpot[sp.id] = cl }
        }
        return SpotOverlapAnalysisResult(
            radiusPx: base.radiusPx,
            radiusNm: base.radiusNm,
            channelLabels: base.channelLabels,
            totalSpotsConsidered: base.totalSpotsConsidered,
            clusters: visible,
            combinations: base.combinations,
            singleSpotCountsByChannel: base.singleSpotCountsByChannel,
            clusterBySpotID: bySpot
        )
    }

    private func updateClusterLoupe(for cluster: SpotOverlapCluster?) {
        guard let cluster, let b = model.bundle, !cluster.spots.isEmpty else {
            if case .colocalization = listTab, let sp = selectedSpot {
                updateSpotCompositeOverlapLoupe(for: sp)
            } else {
                loupeImage = nil
            }
            return
        }
        if cluster.spots.count == 2 {
            let sA = cluster.spots[0]
            let sB = cluster.spots[1]
            let chA = SpotPSFAnalyzer.matchingChannel(for: sA, in: b.channels)
            let chB = SpotPSFAnalyzer.matchingChannel(for: sB, in: b.channels)
            if let chA, let chB {
                let planeA = displayedPlane(for: chA)
                let planeB = displayedPlane(for: chB)
                let pair = SpotiflowColocalizedPair(
                    id: cluster.id,
                    spotA: sA,
                    spotB: sB,
                    distancePx: cluster.meanPairwiseDistancePx,
                    distanceNm: cluster.meanPairwiseDistanceNm,
                    cellID: cluster.cellID
                )
                if let cg = SpotiflowReader.renderDualChannelSpotLoupe(
                    planeA: planeA, blackA: Float(chA.display.blackPoint),
                    whiteA: Float(max(chA.display.whitePoint, chA.display.blackPoint + 1)), tintA: chA.display.tint,
                    planeB: planeB, blackB: Float(chB.display.blackPoint),
                    whiteB: Float(max(chB.display.whitePoint, chB.display.blackPoint + 1)), tintB: chB.display.tint,
                    pair: pair, halfSizePx: 18, pixelScale: 8
                ) {
                    loupeImage = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                    return
                }
            }
        }
        if let cg = renderMultiChannelClusterLoupe(bundle: b, cluster: cluster, halfSizePx: 18, pixelScale: 8) {
            loupeImage = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        } else {
            loupeImage = nil
        }
    }

    /// Multi-channel 8× composite loupe centered on a solo selected spot (no overlap cluster within r)
    /// so switching to Overlap ALWAYS shows the selected spot across all visible fluorescence channels!
    private func updateSpotCompositeOverlapLoupe(for spot: SpotiflowSpot) {
        guard let b = model.bundle else {
            loupeImage = nil
            return
        }
        let halfSizePx = 18
        let pixelScale = 8
        let side = halfSizePx * 2 + 1
        let outSide = side * pixelScale
        var rAccum = [Float](repeating: 0, count: side * side)
        var gAccum = [Float](repeating: 0, count: side * side)
        var bAccum = [Float](repeating: 0, count: side * side)

        let cx0 = Int(spot.xPx.rounded(.down))
        let cy0 = Int(spot.yPx.rounded(.down))
        let hidden = dataset.map { model.effectiveHiddenSpotChannelLabels(for: $0) } ?? []
        let hiddenSummaries = dataset?.channels.filter { hidden.contains($0.label) } ?? []
        var activeChannels = b.channels.filter { ch in
            if SpotiflowReader.spotMatchesChannel(spot, channel: ch) {
                return true
            }
            let isHiddenSpotCh = hiddenSummaries.contains { SpotiflowReader.summaryMatchesChannel($0, channel: ch) }
            return ch.display.isVisible && !isHiddenSpotCh
        }
        if activeChannels.isEmpty {
            activeChannels = b.channels
        }
        for ch in activeChannels {
            let plane = displayedPlane(for: ch)
            let lo = Float(ch.display.blackPoint)
            let hi = Float(max(ch.display.whitePoint, ch.display.blackPoint + 1))
            let invSpan = 1.0 / max(1.0, hi - lo)
            let tr = ch.display.tint.r
            let tg = ch.display.tint.g
            let tb = ch.display.tint.b
            for dy in -halfSizePx...halfSizePx {
                let py = cy0 + dy
                guard py >= 0, py < plane.height else { continue }
                let rowOff = (dy + halfSizePx) * side
                for dx in -halfSizePx...halfSizePx {
                    let px = cx0 + dx
                    guard px >= 0, px < plane.width else { continue }
                    let raw = Float(plane.sample(x: px, y: py) ?? 0)
                    let norm = min(1.0, max(0.0, (raw - lo) * invSpan))
                    let idx = rowOff + (dx + halfSizePx)
                    rAccum[idx] = min(1.0, rAccum[idx] + norm * tr)
                    gAccum[idx] = min(1.0, gAccum[idx] + norm * tg)
                    bAccum[idx] = min(1.0, bAccum[idx] + norm * tb)
                }
            }
        }

        var rgba = [UInt8](repeating: 255, count: outSide * outSide * 4)
        for py in 0..<side {
            for px in 0..<side {
                let idx = py * side + px
                let r8 = UInt8(min(255, max(0, Int((rAccum[idx] * 255.0).rounded()))))
                let g8 = UInt8(min(255, max(0, Int((gAccum[idx] * 255.0).rounded()))))
                let b8 = UInt8(min(255, max(0, Int((bAccum[idx] * 255.0).rounded()))))
                for sy in 0..<pixelScale {
                    let rowBase = ((py * pixelScale + sy) * outSide + px * pixelScale) * 4
                    for sx in 0..<pixelScale {
                        let o = rowBase + sx * 4
                        rgba[o] = r8
                        rgba[o + 1] = g8
                        rgba[o + 2] = b8
                        rgba[o + 3] = 255
                    }
                }
            }
        }

        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &rgba,
            width: outSide,
            height: outSide,
            bitsPerComponent: 8,
            bytesPerRow: outSide * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            loupeImage = nil
            return
        }

        // Draw subtle dashed overlap radius circle around the selected spot
        let sx = (spot.xPx - Double(cx0) + Double(halfSizePx) + 0.5) * Double(pixelScale)
        let sy = Double(outSide) - (spot.yPx - Double(cy0) + Double(halfSizePx) + 0.5) * Double(pixelScale)
        let rPt = CGFloat(model.spotOverlapRadiusPx * Double(pixelScale))
        ctx.saveGState()
        ctx.setLineWidth(1.2)
        ctx.setLineDash(phase: 0, lengths: [3, 3])
        ctx.setStrokeColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.55)
        ctx.strokeEllipse(in: CGRect(x: sx - Double(rPt), y: sy - Double(rPt), width: Double(rPt * 2), height: Double(rPt * 2)))
        ctx.restoreGState()

        // Draw crisp gold reticle on selected spot
        ctx.setLineWidth(1.8)
        ctx.setStrokeColor(red: 1.0, green: 0.84, blue: 0.25, alpha: 0.96)
        ctx.strokeEllipse(in: CGRect(x: sx - 8, y: sy - 8, width: 16, height: 16))

        // If nearest cross-channel partner lies inside the 18 px loupe, ring it in its channel color
        if let nearest = cachedNearestOtherChannelPartner, nearest.forSpotID == spot.id {
            let p = nearest.spot
            if abs(p.xPx - spot.xPx) <= Double(halfSizePx), abs(p.yPx - spot.yPx) <= Double(halfSizePx) {
                let px = (p.xPx - Double(cx0) + Double(halfSizePx) + 0.5) * Double(pixelScale)
                let py = Double(outSide) - (p.yPx - Double(cy0) + Double(halfSizePx) + 0.5) * Double(pixelScale)
                let tint = b.channels.first(where: { SpotiflowReader.spotMatchesChannel(p, channel: $0) })?.display.tint
                    ?? ChannelTint(name: "Emerald", r: 0.18, g: 0.66, b: 0.47)
                ctx.setLineWidth(1.5)
                ctx.setStrokeColor(red: CGFloat(tint.r), green: CGFloat(tint.g), blue: CGFloat(tint.b), alpha: 0.95)
                ctx.strokeEllipse(in: CGRect(x: px - 7, y: py - 7, width: 14, height: 14))
            }
        }

        if let cg = ctx.makeImage() {
            loupeImage = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        } else {
            loupeImage = nil
        }
    }

    private func renderMultiChannelClusterLoupe(
        bundle b: ChannelBundle,
        cluster: SpotOverlapCluster,
        halfSizePx: Int,
        pixelScale: Int
    ) -> CGImage? {
        let side = halfSizePx * 2 + 1
        let outSide = side * pixelScale
        var rAccum = [Float](repeating: 0, count: side * side)
        var gAccum = [Float](repeating: 0, count: side * side)
        var bAccum = [Float](repeating: 0, count: side * side)

        let cx0 = Int(cluster.centroidX.rounded(.down))
        let cy0 = Int(cluster.centroidY.rounded(.down))
        var matchedChannels: [LoadedChannel] = []
        var seenIndices = Set<Int>()
        for sp in cluster.spots {
            if let ch = SpotPSFAnalyzer.matchingChannel(for: sp, in: b.channels),
               seenIndices.insert(ch.index).inserted {
                matchedChannels.append(ch)
            }
        }
        guard !matchedChannels.isEmpty else { return nil }

        for ch in matchedChannels {
            let plane = displayedPlane(for: ch)
            let lo = Float(ch.display.blackPoint)
            let hi = Float(max(ch.display.whitePoint, ch.display.blackPoint + 1))
            let invSpan = 1.0 / max(1.0, hi - lo)
            let tr = ch.display.tint.r
            let tg = ch.display.tint.g
            let tb = ch.display.tint.b
            for dy in -halfSizePx...halfSizePx {
                let py = cy0 + dy
                guard py >= 0, py < plane.height else { continue }
                let rowOff = (dy + halfSizePx) * side
                for dx in -halfSizePx...halfSizePx {
                    let px = cx0 + dx
                    guard px >= 0, px < plane.width else { continue }
                    let raw = Float(plane.sample(x: px, y: py) ?? 0)
                    let norm = min(1.0, max(0.0, (raw - lo) * invSpan))
                    let idx = rowOff + (dx + halfSizePx)
                    rAccum[idx] = min(1.0, rAccum[idx] + norm * tr)
                    gAccum[idx] = min(1.0, gAccum[idx] + norm * tg)
                    bAccum[idx] = min(1.0, bAccum[idx] + norm * tb)
                }
            }
        }

        var rgba = [UInt8](repeating: 255, count: outSide * outSide * 4)
        for py in 0..<side {
            for px in 0..<side {
                let idx = py * side + px
                let r8 = UInt8(min(255, max(0, Int((rAccum[idx] * 255.0).rounded()))))
                let g8 = UInt8(min(255, max(0, Int((gAccum[idx] * 255.0).rounded()))))
                let b8 = UInt8(min(255, max(0, Int((bAccum[idx] * 255.0).rounded()))))
                for sy in 0..<pixelScale {
                    let rowBase = ((py * pixelScale + sy) * outSide + px * pixelScale) * 4
                    for sx in 0..<pixelScale {
                        let o = rowBase + sx * 4
                        rgba[o] = r8
                        rgba[o + 1] = g8
                        rgba[o + 2] = b8
                        rgba[o + 3] = 255
                    }
                }
            }
        }

        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &rgba,
            width: outSide,
            height: outSide,
            bitsPerComponent: 8,
            bytesPerRow: outSide * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        // Draw crisp subpixel rings for every member spot in its channel tint
        ctx.setLineWidth(1.6)
        for sp in cluster.spots {
            let sx = (sp.xPx - Double(cx0) + Double(halfSizePx) + 0.5) * Double(pixelScale)
            let sy = Double(outSide) - (sp.yPx - Double(cy0) + Double(halfSizePx) + 0.5) * Double(pixelScale)
            let tint = b.channels.first(where: { SpotiflowReader.spotMatchesChannel(sp, channel: $0) })?.display.tint
                ?? ChannelTint(name: "Gold", r: 1.0, g: 0.85, b: 0.2)
            ctx.setStrokeColor(red: CGFloat(tint.r), green: CGFloat(tint.g), blue: CGFloat(tint.b), alpha: 0.95)
            ctx.strokeEllipse(in: CGRect(x: sx - 8, y: sy - 8, width: 16, height: 16))
        }
        return ctx.makeImage()
    }

    private func heatmapURL(for spot: SpotiflowSpot, in ds: SpotiflowDataset) -> URL? {
        ds.channels.first(where: { $0.label == spot.channelLabel })?.heatmapURL
            ?? spot.wavelengthNm.flatMap({ nm in ds.channels.first(where: { $0.wavelengthNm == nm })?.heatmapURL })
    }

    private func ensureHeatmapLoaded(for spot: SpotiflowSpot, in ds: SpotiflowDataset) {
        guard let url = heatmapURL(for: spot, in: ds) else { return }
        let key = url.standardizedFileURL.path
        guard loadedHeatmaps[key] == nil, !loadingHeatmapKeys.contains(key) else { return }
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
            unmatchedSpotChannelLabel = nil
            clearCrossChannelPSFCheck()
            return
        }
        guard let ch = SpotPSFAnalyzer.matchingChannel(for: spot, in: b.channels) else {
            unmatchedSpotChannelLabel = spot.channelLabel
            loupeImage = nil
            selectedSpotPSF = nil
            clearCrossChannelPSFCheck()
            return
        }
        unmatchedSpotChannelLabel = nil
        let activePlane = displayedPlane(for: ch)
        selectedSpotPSF = SpotPSFAnalyzer.fitSpot(
            plane: activePlane,
            spot: spot,
            physicalSizeXUm: b.physicalSizeXUm,
            physicalSizeYUm: b.physicalSizeYUm,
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
        let hm: TIFFPlane? = dataset
            .flatMap { heatmapURL(for: spot, in: $0) }
            .flatMap { loadedHeatmaps[$0.standardizedFileURL.path] }
        if let cg = SpotiflowReader.renderSpotLoupe(
            plane: activePlane,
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
        let scopeSlug = FilenameSlugifier.slug(from: honestScopeLabel(activeScope).lowercased(), fallback: "scope")
        let exportDir = model.bundle?.sourceDirectory

        if case .psfSize = listTab {
            guard let ensemble = psfEnsemble, ensemble.totalReliable > 0 else {
                model.flashStatus("No reliable PSF fits to export in current scope")
                return
            }
            var lines = ["channel,reliable,total_attempted,median_fwhm_px,iqr_low_px,iqr_high_px,median_fwhm_nm,median_sigma_px,median_ellipticity,median_r2,median_snr"]
            for ch in ensemble.channels {
                let nm = ch.medianFWHMNm.map { String(format: "%.1f", $0) } ?? ""
                let quotedLabel = Self.escapeDelimitedCell(ch.channelLabel, delimiter: ",")
                lines.append(String(format: "%@,%d,%d,%.3f,%.3f,%.3f,%@,%.3f,%.3f,%.3f,%.2f",
                                    quotedLabel, ch.reliableCount, ch.attemptedCount,
                                    ch.medianFWHMPx, ch.iqrLowFWHMPx, ch.iqrHighFWHMPx,
                                    nm, ch.medianSigmaPx, ch.medianEllipticity, ch.medianRSquared, ch.medianSNR))
            }
            ClipboardAndSaveHelper.presentTextSavePanel(
                title: "Export PSF & Spot Size Summary CSV",
                defaultFilename: "spot_psf_summary_\(scopeSlug).csv",
                allowedContentTypes: [.commaSeparatedText],
                content: lines.joined(separator: "\n") + "\n",
                directoryURL: exportDir,
                successStatus: { url in "Exported PSF summary to \(url.lastPathComponent)" },
                model: model
            )
            return
        }

        if case .colocalization = listTab {
            guard let filteredOverlap = filteredOverlapResultForExport(), !filteredOverlap.clusters.isEmpty else {
                model.flashStatus("No overlap clusters to export in current scope")
                return
            }
            ClipboardAndSaveHelper.presentTextSavePanel(
                title: "Export Multi-Color Overlap Clusters CSV",
                defaultFilename: "spot_overlap_clusters_\(scopeSlug)_r\(String(format: "%.1f", filteredOverlap.radiusPx))px.csv",
                allowedContentTypes: [.commaSeparatedText],
                content: filteredOverlap.formatTable(delimiter: ","),
                directoryURL: exportDir,
                successStatus: { url in "Exported \(Fmt.grouped(filteredOverlap.clusters.count)) overlap clusters to \(url.lastPathComponent)" },
                model: model
            )
            return
        }

        let focusChannel: String? = { if case .channel(let lbl) = listTab { return lbl }; return nil }()
        let exportSpots = scopedPassingSpots(for: ds).filter { s in
            if let focusChannel, s.channelLabel != focusChannel { return false }
            return true
        }
        guard !exportSpots.isEmpty else {
            model.flashStatus("No spots passing current filter in scope to export")
            return
        }
        let tabTag: String = {
            if case .channel(let lbl) = listTab {
                return "_\(FilenameSlugifier.slug(from: lbl.lowercased(), fallback: "channel"))"
            }
            return ""
        }()
        var lines = ["spot_id,channel,wavelength_nm,x_px,y_px,z_px,probability,cell_id,peak_uint16"]
        lines.reserveCapacity(exportSpots.count + 1)
        let sx: Double = model.bundle.map { Double($0.originalWidth ?? $0.width) / Double(max(1, $0.width)) } ?? 1.0
        let sy: Double = model.bundle.map { Double($0.originalHeight ?? $0.height) / Double(max(1, $0.height)) } ?? 1.0
        for s in exportSpots {
            let chQuoted = Self.escapeDelimitedCell(s.channelLabel, delimiter: ",")
            let nm = s.wavelengthNm.map(String.init) ?? ""
            let z = s.zPx.map { String(format: "%.3f", $0) } ?? ""
            let cid = s.cellID.map(String.init) ?? ""
            let peak = s.peakIntensity.map(String.init) ?? ""
            let xOut = sx == 1.0 ? s.xPx : ((s.xPx + 0.5) * sx - 0.5)
            let yOut = sy == 1.0 ? s.yPx : ((s.yPx + 0.5) * sy - 0.5)
            lines.append(String(format: "%d,%@,%@,%.3f,%.3f,%@,%.5f,%@,%@",
                                s.id, chQuoted, nm, xOut, yOut, z, s.probability, cid, peak))
        }
        ClipboardAndSaveHelper.presentTextSavePanel(
            title: "Export Scoped Spotiflow CSV",
            defaultFilename: "spotiflow_\(scopeSlug)\(tabTag)_p\(Int((model.spotProbThreshold * 100).rounded())).csv",
            allowedContentTypes: [.commaSeparatedText],
            content: lines.joined(separator: "\n") + "\n",
            directoryURL: exportDir,
            successStatus: { url in "Exported \(Fmt.grouped(exportSpots.count)) spots to \(url.lastPathComponent)" },
            model: model
        )
    }

    private func copyFilteredSpotsTSV() {
        if case .psfSize = listTab {
            copyPSFSummaryTSV()
            return
        }
        if case .colocalization = listTab {
            guard let filteredOverlap = filteredOverlapResultForExport(), !filteredOverlap.clusters.isEmpty else {
                model.flashStatus("No overlapping spot clusters in scope to copy")
                return
            }
            ClipboardAndSaveHelper.copyText(
                filteredOverlap.formatTable(delimiter: "\t"),
                status: "Copied \(Fmt.grouped(filteredOverlap.clusters.count)) overlap clusters (TSV) to clipboard",
                model: model
            )
            return
        }
        guard let ds = dataset else { return }
        let focusChannel: String? = { if case .channel(let lbl) = listTab { return lbl }; return nil }()
        let filtered = scopedPassingSpots(for: ds).filter { s in
            if let focusChannel, s.channelLabel != focusChannel { return false }
            return true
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
            let safeCh = Self.escapeDelimitedCell(s.channelLabel, delimiter: "\t")
            lines.append(String(format: "%d\t%.3f\t%.3f\t%.5f\t%@\t%@\t%@",
                                s.id, s.xPx, s.yPx, s.probability, peak, safeCh, cid))
        }
        ClipboardAndSaveHelper.copyText(
            lines.joined(separator: "\n") + "\n",
            status: "Copied \(Fmt.grouped(filtered.count)) filtered spots (TSV) to clipboard",
            model: model
        )
    }
}

private struct ProbabilityHistogramView: View {
    let bins: [Int]
    let threshold: Double
    var onScrubThreshold: ((Double) -> Void)? = nil

    var body: some View {
        GeometryReader { geo in
            let padX: CGFloat = 8
            let padT: CGFloat = 8
            let padB: CGFloat = 18
            let chartW = max(1, geo.size.width - padX * 2)

            Canvas { ctx, size in
                let binCount = max(1, bins.count)
                let maxCount = max(1, bins.max() ?? 1)
                let logMax = max(1e-6, log(Double(maxCount) + 1.0))
                let chartH = max(1, size.height - padT - padB)
                let barW = chartW / CGFloat(binCount)
                let baseY = padT + chartH

                for i in 0..<binCount {
                    let c = bins[i]
                    guard c > 0 else { continue }
                    let binCenter = (Double(i) + 0.5) / Double(binCount)
                    let active = binCenter >= threshold
                    let bx = padX + CGFloat(i) * barW + 1
                    let bw = max(1, barW - 2)

                    // Subtle log-scale ghost silhouette behind linear bars so skewed high-p runs stay legible
                    let logFrac = CGFloat(log(Double(c) + 1.0) / logMax)
                    let logH = max(2, logFrac * chartH)
                    let ghostRect = CGRect(x: bx, y: baseY - logH, width: bw, height: logH)
                    ctx.fill(
                        Path(roundedRect: ghostRect, cornerRadius: 1.5),
                        with: .color(active ? WorkbenchPalette.emerald.opacity(0.18) : Color.white.opacity(0.08))
                    )

                    let frac = CGFloat(c) / CGFloat(maxCount)
                    let h = max(2, frac * chartH)
                    let rect = CGRect(x: bx, y: baseY - h, width: bw, height: h)
                    ctx.fill(
                        Path(roundedRect: rect, cornerRadius: 1.5),
                        with: .color(active ? WorkbenchPalette.emerald.opacity(0.84) : Color.white.opacity(0.20))
                    )
                }

                // Baseline + 0.5 center tick mark & label
                var baseLine = Path()
                baseLine.move(to: CGPoint(x: padX, y: baseY))
                baseLine.addLine(to: CGPoint(x: padX + chartW, y: baseY))
                let midX = padX + chartW * 0.5
                baseLine.move(to: CGPoint(x: midX, y: baseY))
                baseLine.addLine(to: CGPoint(x: midX, y: baseY + 3.5))
                ctx.stroke(baseLine, with: .color(Color.white.opacity(0.22)), lineWidth: 0.9)
                ctx.draw(
                    Text("0.5").font(.system(size: 10, design: .monospaced)).foregroundStyle(Darkroom.tertiary),
                    at: CGPoint(x: midX, y: baseY + 4),
                    anchor: .top
                )

                // Scrubbable gold threshold line + subtle top grip cap
                let tx = padX + CGFloat(min(max(threshold, 0), 1)) * chartW
                var line = Path()
                line.move(to: CGPoint(x: tx, y: 4))
                line.addLine(to: CGPoint(x: tx, y: baseY))
                ctx.stroke(line, with: .color(WorkbenchPalette.gold), lineWidth: 1.7)
                let grip = CGRect(x: min(max(padX, tx - 3.5), padX + chartW - 7), y: 2, width: 7, height: 6)
                ctx.fill(Path(roundedRect: grip, cornerRadius: 1.5), with: .color(WorkbenchPalette.gold))
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { val in
                        guard let onScrubThreshold else { return }
                        let norm = Double((val.location.x - padX) / chartW)
                        let clamped = min(0.99, max(0.0, (norm * 100.0).rounded() / 100.0))
                        onScrubThreshold(clamped)
                    }
            )
        }
    }
}

private struct ClusterLoupeOverlayCanvas: View {
    let cluster: SpotOverlapCluster
    let halfSizePx: Int
    let physicalSizeXUm: Double?

    var body: some View {
        Canvas { ctx, size in
            let spanPx = CGFloat(2 * halfSizePx + 1)
            let pxToPtX = size.width / spanPx
            let pxToPtY = size.height / spanPx
            let x0 = Int(cluster.centroidX.rounded(.down)) - halfSizePx
            let y0 = Int(cluster.centroidY.rounded(.down)) - halfSizePx

            // Subtle dotted centroid-to-centroid displacement lines connecting member spots
            if cluster.spots.count >= 2 {
                var dispPath = Path()
                let pts: [CGPoint] = cluster.spots.map { sp in
                    CGPoint(
                        x: CGFloat(sp.xPx - Double(x0) + 0.5) * pxToPtX,
                        y: CGFloat(sp.yPx - Double(y0) + 0.5) * pxToPtY
                    )
                }
                for i in 0..<pts.count {
                    for j in (i + 1)..<pts.count {
                        dispPath.move(to: pts[i])
                        dispPath.addLine(to: pts[j])
                    }
                }
                ctx.stroke(
                    dispPath,
                    with: .color(Color.black.opacity(0.65)),
                    style: StrokeStyle(lineWidth: 2.4, lineCap: .round, dash: [2.5, 3.0])
                )
                ctx.stroke(
                    dispPath,
                    with: .color(Color.white.opacity(0.82)),
                    style: StrokeStyle(lineWidth: 1.1, lineCap: .round, dash: [2.5, 3.0])
                )
            }

            // Crisp calibrated scale bar (500 nm / 1 µm / etc.) in bottom-right corner
            let barPx: CGFloat
            let barLabel: String
            if let umPerPx = physicalSizeXUm, umPerPx > 0 {
                let fieldUm = Double(spanPx) * umPerPx
                let targetUm = fieldUm * 0.24
                let candidates: [Double] = [0.2, 0.5, 1.0, 2.0, 5.0, 10.0]
                let chosenUm = candidates.min(by: { abs($0 - targetUm) < abs($1 - targetUm) }) ?? 1.0
                barPx = CGFloat(chosenUm / umPerPx) * pxToPtX
                barLabel = chosenUm < 1.0
                    ? String(format: "%.0f nm", chosenUm * 1000.0)
                    : (abs(chosenUm - chosenUm.rounded()) < 0.01 ? String(format: "%.0f µm", chosenUm) : String(format: "%.1f µm", chosenUm))
            } else {
                barPx = 5.0 * pxToPtX
                barLabel = "5 px"
            }

            guard barPx >= 12, barPx <= size.width * 0.6 else { return }
            let resolved = ctx.resolve(
                Text(verbatim: barLabel)
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundColor(Color.white.opacity(0.95))
            )
            let ts = resolved.measure(in: size)
            let padX: CGFloat = 5
            let pillW = max(barPx, ts.width) + padX * 2
            let pillH = ts.height + 10
            let pillRect = CGRect(
                x: size.width - pillW - 5,
                y: size.height - pillH - 5,
                width: pillW,
                height: pillH
            )
            let pillPath = Path(roundedRect: pillRect, cornerRadius: 4)
            ctx.fill(pillPath, with: .color(Color.black.opacity(0.74)))
            ctx.stroke(pillPath, with: .color(Color.white.opacity(0.18)), lineWidth: 0.6)
            ctx.draw(resolved, at: CGPoint(x: pillRect.midX, y: pillRect.minY + 2.5), anchor: .top)
            let barY = pillRect.maxY - 4.2
            let barX = pillRect.midX - barPx * 0.5
            ctx.fill(Path(CGRect(x: barX - 0.5, y: barY - 1.4, width: barPx + 1, height: 3.4)), with: .color(Color.black.opacity(0.85)))
            ctx.fill(Path(CGRect(x: barX, y: barY - 0.9, width: barPx, height: 2.0)), with: .color(Color.white.opacity(0.96)))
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
            let x0 = Int(spot.xPx.rounded(.down)) - halfSizePx
            let y0 = Int(spot.yPx.rounded(.down)) - halfSizePx
            let cx = CGFloat(fit.centerX - Double(x0) + 0.5) * pxToPtX
            let cy = CGFloat(fit.centerY - Double(y0) + 0.5) * pxToPtY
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

    private func compactADU(_ value: Double) -> String {
        let rounded = Int(value.rounded())
        if abs(rounded) >= 10_000 {
            return String(format: "%.1fk", Double(rounded) / 1000.0)
        }
        return "\(rounded)"
    }

    var body: some View {
        Canvas { ctx, size in
            let padL: CGFloat = 44
            let padR: CGFloat = 10
            let padT: CGFloat = 20
            let padB: CGFloat = 22
            let w = max(1, size.width - padL - padR)
            let h = max(1, size.height - padT - padB)

            let allY: [Double] = mode == 0
                ? (fit.xProfileRaw + fit.yProfileRaw + fit.xProfileFit + fit.yProfileFit)
                : (fit.radialRaw + fit.radialFit)
            let minY = min(fit.background, allY.min() ?? 0)
            let peakVal = fit.background + fit.amplitude
            let halfMaxVal = fit.background + 0.5 * fit.amplitude
            let maxY = max(minY + 1.0, max(peakVal, allY.max() ?? peakVal) * 1.04)
            let spanY = max(1e-6, maxY - minY)

            func yPt(_ v: Double) -> CGFloat {
                padT + h * CGFloat(1.0 - max(0.0, min(1.0, (v - minY) / spanY)))
            }

            // Subtle horizontal gridlines, Y-axis spine, and background baseline
            for frac in [0.25, 0.5, 0.75] {
                let gy = padT + h * CGFloat(frac)
                var gPath = Path()
                gPath.move(to: CGPoint(x: padL, y: gy))
                gPath.addLine(to: CGPoint(x: padL + w, y: gy))
                ctx.stroke(gPath, with: .color(Color.white.opacity(0.06)), lineWidth: 0.7)
            }
            var axisSpine = Path()
            axisSpine.move(to: CGPoint(x: padL, y: padT))
            axisSpine.addLine(to: CGPoint(x: padL, y: padT + h))
            axisSpine.addLine(to: CGPoint(x: padL + w, y: padT + h))
            ctx.stroke(axisSpine, with: .color(Color.white.opacity(0.16)), lineWidth: 0.8)

            let bgY = yPt(fit.background)
            var bgLine = Path()
            bgLine.move(to: CGPoint(x: padL, y: bgY))
            bgLine.addLine(to: CGPoint(x: padL + w, y: bgY))
            ctx.stroke(bgLine, with: .color(Color.white.opacity(0.18)), style: StrokeStyle(lineWidth: 0.8, dash: [3, 3]))

            // Clean Y-axis ADU intensity ticks (Peak, 1/2 Max, Bg) with non-overlap guard
            let tickFont = Font.system(size: 10, design: .monospaced)
            let peakY = yPt(peakVal)
            let halfMaxY = yPt(halfMaxVal)
            let yEntries: [(CGFloat, String, Color)] = [
                (peakY, compactADU(peakVal), Darkroom.secondary),
                (halfMaxY, compactADU(halfMaxVal), Darkroom.tertiary),
                (bgY, compactADU(fit.background), Darkroom.tertiary),
            ]
            var drawnYs: [CGFloat] = []
            for (ty, lbl, col) in yEntries {
                let clampedY = min(padT + h - 4, max(padT + 4, ty))
                if drawnYs.contains(where: { abs($0 - clampedY) < 12 }) { continue }
                drawnYs.append(clampedY)
                var tick = Path()
                tick.move(to: CGPoint(x: padL - 3.5, y: ty))
                tick.addLine(to: CGPoint(x: padL, y: ty))
                ctx.stroke(tick, with: .color(Color.white.opacity(0.32)), lineWidth: 0.8)
                ctx.draw(
                    Text(verbatim: lbl).font(tickFont).foregroundStyle(col),
                    at: CGPoint(x: padL - 5, y: clampedY),
                    anchor: .trailing
                )
            }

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

                // Annotated FWHM span bar at half maximum (B + 0.5 * A) + crisp 50% tag
                let xLeft = xPt(-fit.fwhmXPx * 0.5)
                let xRight = xPt(fit.fwhmXPx * 0.5)
                var fwhmBar = Path()
                fwhmBar.move(to: CGPoint(x: xLeft, y: halfMaxY))
                fwhmBar.addLine(to: CGPoint(x: xRight, y: halfMaxY))
                fwhmBar.move(to: CGPoint(x: xLeft, y: halfMaxY - 3.5))
                fwhmBar.addLine(to: CGPoint(x: xLeft, y: halfMaxY + 3.5))
                fwhmBar.move(to: CGPoint(x: xRight, y: halfMaxY - 3.5))
                fwhmBar.addLine(to: CGPoint(x: xRight, y: halfMaxY + 3.5))
                ctx.stroke(fwhmBar, with: .color(Color.white.opacity(0.90)), lineWidth: 1.2)

                let tag50 = ctx.resolve(
                    Text("50%").font(.system(size: 10, weight: .bold, design: .monospaced)).foregroundStyle(Color.white.opacity(0.90))
                )
                let tag50Sz = tag50.measure(in: size)
                if xRight + 5 + tag50Sz.width <= size.width - padR {
                    ctx.draw(tag50, at: CGPoint(x: xRight + 5, y: halfMaxY), anchor: .leading)
                } else if xLeft - 5 - tag50Sz.width >= padL {
                    ctx.draw(tag50, at: CGPoint(x: xLeft - 5, y: halfMaxY), anchor: .trailing)
                }

                // Colored legend chips flush .leading at padL: — X (psfCyan)  — Y (amber)
                let legY: CGFloat = 10
                var xLegStroke = Path()
                xLegStroke.move(to: CGPoint(x: padL, y: legY))
                xLegStroke.addLine(to: CGPoint(x: padL + 10, y: legY))
                ctx.stroke(xLegStroke, with: .color(psfCyan), lineWidth: 2.0)
                let xLbl = ctx.resolve(Text("X").font(.system(size: 10, weight: .bold, design: .monospaced)).foregroundStyle(psfCyan))
                let xLblSz = xLbl.measure(in: size)
                ctx.draw(xLbl, at: CGPoint(x: padL + 13, y: legY), anchor: .leading)

                let yLegStart = padL + 13 + xLblSz.width + 10
                var yLegStroke = Path()
                yLegStroke.move(to: CGPoint(x: yLegStart, y: legY))
                yLegStroke.addLine(to: CGPoint(x: yLegStart + 10, y: legY))
                ctx.stroke(yLegStroke, with: .color(WorkbenchPalette.amber), lineWidth: 2.0)
                let yLbl = ctx.resolve(Text("Y").font(.system(size: 10, weight: .bold, design: .monospaced)).foregroundStyle(WorkbenchPalette.amber))
                ctx.draw(yLbl, at: CGPoint(x: yLegStart + 13, y: legY), anchor: .leading)

                // Flush .trailing FWHM badge at size.width - padR (never clips!)
                let fwhmBadge = fit.fwhmXYNm.map { String(format: "FWHM %.2f px (%.0f nm)", fit.fwhmXYPx, $0) }
                    ?? String(format: "FWHM %.2f px", fit.fwhmXYPx)
                ctx.draw(
                    Text(verbatim: fwhmBadge).font(.system(size: 10, weight: .bold, design: .monospaced)).foregroundStyle(psfCyan),
                    at: CGPoint(x: size.width - padR, y: legY),
                    anchor: .trailing
                )

                // Flush .leading / .center / .trailing X-axis ticks (10 pt)
                let xAxisY = size.height - 4
                ctx.draw(Text(verbatim: "-\(fit.halfRadiusPx) px").font(tickFont).foregroundStyle(Darkroom.tertiary),
                         at: CGPoint(x: padL, y: xAxisY), anchor: .bottomLeading)
                ctx.draw(Text("0").font(tickFont).foregroundStyle(Darkroom.tertiary),
                         at: CGPoint(x: cx, y: xAxisY), anchor: .bottom)
                ctx.draw(Text(verbatim: "+\(fit.halfRadiusPx) px").font(tickFont).foregroundStyle(Darkroom.tertiary),
                         at: CGPoint(x: size.width - padR, y: xAxisY), anchor: .bottomTrailing)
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
                // Half-width at half-maximum marker (r = FWHM / 2) + 50% tag
                let hwhmX = xPt(fit.fwhmXYPx * 0.5)
                var hwhmPath = Path()
                hwhmPath.move(to: CGPoint(x: padL, y: halfMaxY))
                hwhmPath.addLine(to: CGPoint(x: hwhmX, y: halfMaxY))
                hwhmPath.addLine(to: CGPoint(x: hwhmX, y: padT + h))
                ctx.stroke(hwhmPath, with: .color(Color.white.opacity(0.78)), style: StrokeStyle(lineWidth: 1.0, dash: [3, 2]))

                let tag50 = ctx.resolve(
                    Text("50%").font(.system(size: 10, weight: .bold, design: .monospaced)).foregroundStyle(Color.white.opacity(0.88))
                )
                let tag50Sz = tag50.measure(in: size)
                if hwhmX + 5 + tag50Sz.width <= size.width - padR {
                    ctx.draw(tag50, at: CGPoint(x: hwhmX + 5, y: halfMaxY), anchor: .leading)
                }

                let legY: CGFloat = 10
                ctx.draw(
                    Text("Radial I(r) + Fit").font(.system(size: 10, weight: .bold, design: .monospaced)).foregroundStyle(WorkbenchPalette.emerald),
                    at: CGPoint(x: padL, y: legY),
                    anchor: .leading
                )
                let hwhmLabel = fit.fwhmXYNm.map { String(format: "r½ = %.2f px (%.0f nm)", fit.fwhmXYPx * 0.5, $0 * 0.5) }
                    ?? String(format: "r½ = %.2f px", fit.fwhmXYPx * 0.5)
                ctx.draw(
                    Text(verbatim: hwhmLabel).font(.system(size: 10, weight: .bold, design: .monospaced)).foregroundStyle(psfCyan),
                    at: CGPoint(x: size.width - padR, y: legY),
                    anchor: .trailing
                )
                let xAxisY = size.height - 4
                ctx.draw(Text("0 px").font(tickFont).foregroundStyle(Darkroom.tertiary),
                         at: CGPoint(x: padL, y: xAxisY), anchor: .bottomLeading)
                ctx.draw(Text(verbatim: String(format: "%.1f px", maxR)).font(tickFont).foregroundStyle(Darkroom.tertiary),
                         at: CGPoint(x: size.width - padR, y: xAxisY), anchor: .bottomTrailing)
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
            let padL: CGFloat = 30
            let padR: CGFloat = 10
            let padT: CGFloat = 20
            let padB: CGFloat = 22
            let chartW = max(1, size.width - padL - padR)
            let chartH = max(1, size.height - padT - padB)
            let span = max(1e-6, ensemble.histMaxPx - ensemble.histMinPx)
            let tickFont = Font.system(size: 10, design: .monospaced)

            func xForPx(_ v: Double) -> CGFloat {
                padL + CGFloat(max(0.0, min(1.0, (v - ensemble.histMinPx) / span))) * chartW
            }

            // Y-axis spine + count ticks (0, mid, max)
            var axisPath = Path()
            axisPath.move(to: CGPoint(x: padL, y: padT))
            axisPath.addLine(to: CGPoint(x: padL, y: padT + chartH))
            axisPath.addLine(to: CGPoint(x: padL + chartW, y: padT + chartH))
            ctx.stroke(axisPath, with: .color(Color.white.opacity(0.16)), lineWidth: 0.8)

            let midCount = maxCount / 2
            var yTicks: [(CGFloat, String)] = [
                (padT, "\(maxCount)"),
                (padT + chartH, "0"),
            ]
            if maxCount >= 4 && chartH >= 48 {
                yTicks.append((padT + chartH * 0.5, "\(midCount)"))
            }
            for (ty, lbl) in yTicks {
                var tMark = Path()
                tMark.move(to: CGPoint(x: padL - 3, y: ty))
                tMark.addLine(to: CGPoint(x: padL, y: ty))
                ctx.stroke(tMark, with: .color(Color.white.opacity(0.30)), lineWidth: 0.8)
                let anchor: UnitPoint = ty == padT ? .topTrailing : (ty == padT + chartH ? .bottomTrailing : .trailing)
                ctx.draw(Text(verbatim: lbl).font(tickFont).foregroundStyle(Darkroom.tertiary),
                         at: CGPoint(x: padL - 4, y: ty), anchor: anchor)
            }

            // IQR shading band
            let xLo = xForPx(iqrLowPx)
            let xHi = xForPx(iqrHighPx)
            if xHi > xLo {
                ctx.fill(
                    Path(CGRect(x: xLo, y: padT, width: xHi - xLo, height: chartH)),
                    with: .color(barColor.opacity(0.16))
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
            if let sx = ensemble.physicalSizeXUm, sx > 0 {
                let sy = (ensemble.effectivePhysicalSizeYUm ?? sx) > 0 ? (ensemble.effectivePhysicalSizeYUm ?? sx) : sx
                let geoUm = sqrt(sx * sy)
                minLabel = String(format: "%.0f nm", ensemble.histMinPx * geoUm * 1000.0)
                medLabel = String(format: "Med %.0f nm", medPx * geoUm * 1000.0)
                maxLabel = String(format: "%.0f nm", ensemble.histMaxPx * geoUm * 1000.0)
            } else {
                minLabel = String(format: "%.1f px", ensemble.histMinPx)
                medLabel = String(format: "Med %.2f px", medPx)
                maxLabel = String(format: "%.1f px", ensemble.histMaxPx)
            }

            // Subtle top-right IQR + Med micro-legend
            let topY: CGFloat = 10
            let medLegText = ctx.resolve(Text("Med").font(.system(size: 10, weight: .semibold, design: .monospaced)).foregroundStyle(WorkbenchPalette.gold))
            let medLegSz = medLegText.measure(in: size)
            let iqrLegText = ctx.resolve(Text("IQR").font(.system(size: 10, weight: .medium, design: .monospaced)).foregroundStyle(Darkroom.secondary))
            let iqrLegSz = iqrLegText.measure(in: size)

            let medTextRight = size.width - padR
            let medLineX = medTextRight - medLegSz.width - 6
            let iqrTextRight = medLineX - 9
            let iqrBoxX = iqrTextRight - iqrLegSz.width - 11
            let legendLeftEdge = iqrBoxX - 6

            ctx.fill(Path(roundedRect: CGRect(x: iqrBoxX, y: topY - 4, width: 8, height: 8), cornerRadius: 1.5), with: .color(barColor.opacity(0.32)))
            ctx.stroke(Path(roundedRect: CGRect(x: iqrBoxX, y: topY - 4, width: 8, height: 8), cornerRadius: 1.5), with: .color(barColor.opacity(0.65)), lineWidth: 0.7)
            ctx.draw(iqrLegText, at: CGPoint(x: iqrTextRight, y: topY), anchor: .trailing)

            var legMedLine = Path()
            legMedLine.move(to: CGPoint(x: medLineX, y: topY - 5))
            legMedLine.addLine(to: CGPoint(x: medLineX, y: topY + 5))
            ctx.stroke(legMedLine, with: .color(WorkbenchPalette.gold), lineWidth: 1.6)
            ctx.draw(medLegText, at: CGPoint(x: medTextRight, y: topY), anchor: .trailing)

            // Median value readout clamped left of the IQR+Med micro-legend
            let resolvedMed = ctx.resolve(Text(verbatim: medLabel).font(.system(size: 10, weight: .bold, design: .monospaced)).foregroundStyle(WorkbenchPalette.gold))
            let medW = resolvedMed.measure(in: size).width
            let maxMedCenterX = max(padL + medW * 0.5, legendLeftEdge - medW * 0.5)
            let clampedMedX = min(max(xMed, padL + medW * 0.5), maxMedCenterX)
            ctx.draw(resolvedMed, at: CGPoint(x: clampedMedX, y: topY), anchor: .center)

            // Flush .leading and .trailing X ticks (10 pt)
            let xAxisY = size.height - 4
            ctx.draw(Text(verbatim: minLabel).font(tickFont).foregroundStyle(Darkroom.tertiary),
                     at: CGPoint(x: padL, y: xAxisY), anchor: .bottomLeading)
            ctx.draw(Text(verbatim: maxLabel).font(tickFont).foregroundStyle(Darkroom.tertiary),
                     at: CGPoint(x: size.width - padR, y: xAxisY), anchor: .bottomTrailing)
        }
    }
}
