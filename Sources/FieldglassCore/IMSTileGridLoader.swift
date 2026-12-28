import CoreGraphics
import Foundation
import simd

/// Decoded fast-pyramid preview of a single raw Imaris `.ims` FOV tile plus its physical stage coordinates.
public struct IMSTilePreview: Identifiable, Sendable, Equatable {
    public let id: Int
    public let url: URL
    public let fileName: String
    public let fileSizeBytes: Int64
    public let widthPx: Int
    public let heightPx: Int
    public let sizeZ: Int
    public let channelCount: Int
    public let wavelengthsNm: [Int?]
    public let channelLabels: [String]
    public let channelTints: [ChannelTint]
    public let physicalSizeXUm: Double?
    public let extMinXUm: Double?
    public let extMaxXUm: Double?
    public let extMinYUm: Double?
    public let extMaxYUm: Double?
    public let gridCol: Int
    public let gridRow: Int
    public let thumbWidth: Int
    public let thumbHeight: Int
    /// Fast pyramid (e.g. ResolutionLevel 2, 256×256) uint16 planes, one per channel.
    public let channelPlanes: [[UInt16]]
    public let channelBlack: [Float]
    public let channelWhite: [Float]

    public var tileWidthUm: Double? {
        guard let a = extMinXUm, let b = extMaxXUm, b > a else { return nil }
        return b - a
    }

    public var tileHeightUm: Double? {
        guard let a = extMinYUm, let b = extMaxYUm, b > a else { return nil }
        return b - a
    }
}

/// Complete pre-stitch grid of stitchable raw `.ims` FOV tiles arranged by exact microscope stage extents.
public struct IMSTileGrid: Sendable, Equatable {
    public let directory: URL
    public let experimentName: String
    public let tiles: [IMSTilePreview]
    public let gridCols: Int
    public let gridRows: Int
    public let hasStageCoordinates: Bool
    public let estimatedOverlapPercent: Double
    public let totalSizeBytes: Int64
    public let channelLabels: [String]
    public let channelTints: [ChannelTint]
    public let isMIP: Bool

    public var totalSizeGB: Double { Double(totalSizeBytes) / 1_073_741_824.0 }
}

/// Reads Imaris `.ims` pyramid levels (`ResolutionLevel 2`, 256×256) and physical stage extents
/// (`ExtMin0/ExtMax0/ExtMin1/ExtMax1`) across a multi-tile acquisition in ~80 ms total, enabling
/// instant pre-stitch stage-grid visualization before running `dips process` or `dips stitch`.
public enum IMSTileGridLoader {

    /// Returns stitchable `.ims` tile URLs sorted by field index when `>= 2` `.ims` files exist.
    public static func discoverStitchableTiles(from urls: [URL]) -> [URL] {
        let ims = urls.filter { $0.pathExtension.lowercased() == "ims" && !$0.lastPathComponent.hasPrefix("._") }
        guard ims.count >= 2 else { return [] }
        return ims.sorted { a, b in
            let fa = fieldIndex(from: a) ?? Int.max
            let fb = fieldIndex(from: b) ?? Int.max
            if fa != fb { return fa < fb }
            return a.lastPathComponent.localizedStandardCompare(b.lastPathComponent) == .orderedAscending
        }
    }

    /// Loads fast multichannel pyramid previews (`ResolutionLevel 2`, fallback 1/0) and exact stage coordinates
    /// for all raw `.ims` tiles in `urls`.
    public static func loadGrid(urls: [URL], useMIP: Bool = false) throws -> IMSTileGrid {
        let sorted = discoverStitchableTiles(from: urls)
        guard !sorted.isEmpty else { throw FieldglassError.emptyInput }

        struct RawTile {
            let fieldID: Int
            let url: URL
            let fileSize: Int64
            let widthPx: Int
            let heightPx: Int
            let sizeZ: Int
            let physicalX: Double?
            let extMinX: Double?
            let extMaxX: Double?
            let extMinY: Double?
            let extMaxY: Double?
            let wavelengths: [Int?]
            let labels: [String]
            let tints: [ChannelTint]
            let thumbW: Int
            let thumbH: Int
            let planes: [[UInt16]]
            let blacks: [Float]
            let whites: [Float]
        }

        var rawTiles: [RawTile] = []
        rawTiles.reserveCapacity(sorted.count)
        var totalBytes: Int64 = 0

        for (fallbackIdx, url) in sorted.enumerated() {
            let fID = fieldIndex(from: url) ?? fallbackIdx
            let fSize = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            totalBytes += fSize

            let tileData = try readFastTile(url: url, fieldID: fID, fileSize: fSize, useMIP: useMIP)
            rawTiles.append(RawTile(
                fieldID: tileData.fieldID, url: url, fileSize: fSize,
                widthPx: tileData.widthPx, heightPx: tileData.heightPx, sizeZ: tileData.sizeZ,
                physicalX: tileData.physicalX,
                extMinX: tileData.extMinX, extMaxX: tileData.extMaxX,
                extMinY: tileData.extMinY, extMaxY: tileData.extMaxY,
                wavelengths: tileData.wavelengths, labels: tileData.labels, tints: tileData.tints,
                thumbW: tileData.thumbW, thumbH: tileData.thumbH,
                planes: tileData.planes, blacks: tileData.blacks, whites: tileData.whites
            ))
        }

        // Determine grid positions from exact physical stage coordinates when available
        let hasStage = rawTiles.allSatisfy { $0.extMinX != nil && $0.extMaxX != nil && $0.extMinY != nil && $0.extMaxY != nil }
        var gridCols = max(1, Int(ceil(Double(rawTiles.count).squareRoot())))
        var gridRows = max(1, Int(ceil(Double(rawTiles.count) / Double(gridCols))))
        var overlapPct = 10.0

        var colByID: [Int: Int] = [:]
        var rowByID: [Int: Int] = [:]

        if hasStage {
            let xs = clusterValues(rawTiles.compactMap(\.extMinX), tolerance: 15.0)
            let ys = clusterValues(rawTiles.compactMap(\.extMinY), tolerance: 15.0)
            gridCols = max(1, xs.count)
            gridRows = max(1, ys.count)

            for t in rawTiles {
                let c = nearestClusterIndex(t.extMinX!, in: xs)
                let r = nearestClusterIndex(t.extMinY!, in: ys)
                colByID[t.fieldID] = c
                rowByID[t.fieldID] = r
            }

            // Compute exact nominal overlap from physical stage step vs tile extent in µm
            var overlaps: [Double] = []
            if xs.count >= 2, let tw = rawTiles.first.flatMap({ $0.extMaxX! - $0.extMinX! }), tw > 0 {
                let stepX = xs[1] - xs[0]
                overlaps.append(max(0, min(50, (1.0 - stepX / tw) * 100.0)))
            }
            if ys.count >= 2, let th = rawTiles.first.flatMap({ $0.extMaxY! - $0.extMinY! }), th > 0 {
                let stepY = ys[1] - ys[0]
                overlaps.append(max(0, min(50, (1.0 - stepY / th) * 100.0)))
            }
            if !overlaps.isEmpty {
                overlapPct = overlaps.reduce(0, +) / Double(overlaps.count)
            }
        } else {
            // Fallback: DIPS column-snake starting bottom-left (F0 bottom-left, F2 top-left)
            for (idx, t) in rawTiles.enumerated() {
                let col = idx / gridRows
                let posInCol = idx % gridRows
                let row = (col % 2 == 0) ? (gridRows - 1 - posInCol) : posInCol
                colByID[t.fieldID] = col
                rowByID[t.fieldID] = row
            }
        }

        let tiles = rawTiles.map { t in
            IMSTilePreview(
                id: t.fieldID,
                url: t.url,
                fileName: t.url.lastPathComponent,
                fileSizeBytes: t.fileSize,
                widthPx: t.widthPx,
                heightPx: t.heightPx,
                sizeZ: t.sizeZ,
                channelCount: t.planes.count,
                wavelengthsNm: t.wavelengths,
                channelLabels: t.labels,
                channelTints: t.tints,
                physicalSizeXUm: t.physicalX,
                extMinXUm: t.extMinX,
                extMaxXUm: t.extMaxX,
                extMinYUm: t.extMinY,
                extMaxYUm: t.extMaxY,
                gridCol: colByID[t.fieldID] ?? 0,
                gridRow: rowByID[t.fieldID] ?? 0,
                thumbWidth: t.thumbW,
                thumbHeight: t.thumbH,
                channelPlanes: t.planes,
                channelBlack: t.blacks,
                channelWhite: t.whites
            )
        }

        let dir = sorted[0].deletingLastPathComponent()
        return IMSTileGrid(
            directory: dir,
            experimentName: dir.lastPathComponent,
            tiles: tiles,
            gridCols: gridCols,
            gridRows: gridRows,
            hasStageCoordinates: hasStage,
            estimatedOverlapPercent: overlapPct,
            totalSizeBytes: totalBytes,
            channelLabels: tiles.first?.channelLabels ?? [],
            channelTints: tiles.first?.channelTints ?? [],
            isMIP: useMIP
        )
    }

    // MARK: - Rendering (Per-Tile & Stage-Positioned Pre-Stitch Mosaic)

    public static func renderTileImage(_ tile: IMSTilePreview, visibleChannels: [Bool]) -> CGImage? {
        let w = tile.thumbWidth, h = tile.thumbHeight
        guard w > 0, h > 0, !tile.channelPlanes.isEmpty else { return nil }
        let count = w * h
        var data = Data(count: count * 4)
        data.withUnsafeMutableBytes { raw in
            let out = raw.bindMemory(to: SIMD4<UInt8>.self).baseAddress!
            let bg = SIMD3<Float>(0.0431, 0.0549, 0.0745)
            let activeIndices = tile.channelPlanes.indices.filter {
                $0 < visibleChannels.count ? visibleChannels[$0] : true
            }
            for idx in 0..<count {
                var acc = SIMD3<Float>.zero
                for c in activeIndices {
                    let v = Float(tile.channelPlanes[c][idx])
                    let b = tile.channelBlack[c]
                    let inv = 1.0 / max(1, tile.channelWhite[c] - b)
                    let t = min(1, max(0, (v - b) * inv))
                    let tint = tile.channelTints[c]
                    acc += SIMD3<Float>(tint.r, tint.g, tint.b) * t
                }
                let rgb = simd_clamp(max(acc, bg), .zero, SIMD3(repeating: 1))
                out[idx] = SIMD4(SIMD3<UInt8>(rgb * 255 + 0.5), 255)
            }
        }
        guard let provider = CGDataProvider(data: data as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return CGImage(
            width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
            space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )
    }

    /// Composites all raw `.ims` tiles at their EXACT stage coordinates (max-blended in overlaps) so the
    /// microscopist can preview the full tiled acquisition BEFORE running `dips process` or `dips stitch`.
    public static func renderStageMosaicImage(
        _ grid: IMSTileGrid,
        visibleChannels: [Bool],
        overlapPercentOverride: Double? = nil,
        maxEdge: Int = 820
    ) -> CGImage? {
        guard !grid.tiles.isEmpty else { return nil }

        // Compute normalized tile bounding rects in stage/canvas space
        struct Placed {
            let tile: IMSTilePreview
            let minX: Double
            let minY: Double
            let w: Double
            let h: Double
        }

        let placed: [Placed]
        if grid.hasStageCoordinates && overlapPercentOverride == nil {
            placed = grid.tiles.map { t in
                Placed(tile: t, minX: t.extMinXUm!, minY: t.extMinYUm!,
                       w: max(1e-3, t.extMaxXUm! - t.extMinXUm!),
                       h: max(1e-3, t.extMaxYUm! - t.extMinYUm!))
            }
        } else {
            let ov = (overlapPercentOverride ?? grid.estimatedOverlapPercent) / 100.0
            let step = max(0.5, 1.0 - ov)
            placed = grid.tiles.map { t in
                Placed(tile: t, minX: Double(t.gridCol) * step, minY: Double(t.gridRow) * step, w: 1.0, h: 1.0)
            }
        }

        let gMinX = placed.map(\.minX).min() ?? 0
        let gMinY = placed.map(\.minY).min() ?? 0
        let gMaxX = placed.map { $0.minX + $0.w }.max() ?? 1
        let gMaxY = placed.map { $0.minY + $0.h }.max() ?? 1
        let spanX = max(1e-6, gMaxX - gMinX)
        let spanY = max(1e-6, gMaxY - gMinY)

        let scale = Double(maxEdge) / max(spanX, spanY)
        let outW = max(64, Int((spanX * scale).rounded()))
        let outH = max(64, Int((spanY * scale).rounded()))

        var accum = [SIMD3<Float>](repeating: SIMD3<Float>(0.0431, 0.0549, 0.0745), count: outW * outH)

        for p in placed {
            let t = p.tile
            let tw = t.thumbWidth, th = t.thumbHeight
            guard tw > 0, th > 0 else { continue }
            let activeIndices = t.channelPlanes.indices.filter {
                $0 < visibleChannels.count ? visibleChannels[$0] : true
            }

            let px0 = max(0, Int(((p.minX - gMinX) * scale).rounded(.down)))
            let py0 = max(0, Int(((p.minY - gMinY) * scale).rounded(.down)))
            let px1 = min(outW, Int(((p.minX + p.w - gMinX) * scale).rounded(.up)))
            let py1 = min(outH, Int(((p.minY + p.h - gMinY) * scale).rounded(.up)))
            let dstW = max(1, Double(px1 - px0))
            let dstH = max(1, Double(py1 - py0))

            for py in py0..<py1 {
                let sy = min(th - 1, max(0, Int((Double(py - py0) + 0.5) / dstH * Double(th))))
                let sRow = sy * tw
                let dRow = py * outW
                for px in px0..<px1 {
                    let sx = min(tw - 1, max(0, Int((Double(px - px0) + 0.5) / dstW * Double(tw))))
                    let sIdx = sRow + sx
                    var rgb = SIMD3<Float>.zero
                    for c in activeIndices {
                        let v = Float(t.channelPlanes[c][sIdx])
                        let b = t.channelBlack[c]
                        let inv = 1.0 / max(1, t.channelWhite[c] - b)
                        let val = min(1, max(0, (v - b) * inv))
                        let tint = t.channelTints[c]
                        rgb += SIMD3<Float>(tint.r, tint.g, tint.b) * val
                    }
                    accum[dRow + px] = max(accum[dRow + px], rgb)
                }
            }
        }

        var data = Data(count: outW * outH * 4)
        data.withUnsafeMutableBytes { raw in
            let out = raw.bindMemory(to: SIMD4<UInt8>.self).baseAddress!
            for i in 0..<(outW * outH) {
                let clamped = simd_clamp(accum[i], .zero, SIMD3(repeating: 1))
                out[i] = SIMD4(SIMD3<UInt8>(clamped * 255 + 0.5), 255)
            }
        }
        guard let provider = CGDataProvider(data: data as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return CGImage(
            width: outW, height: outH, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: outW * 4,
            space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
        )
    }

    // MARK: - Private Native HDF5 Fast-Pyramid Reader

    private struct FastTileResult {
        let fieldID: Int
        let widthPx: Int
        let heightPx: Int
        let sizeZ: Int
        let physicalX: Double?
        let extMinX: Double?
        let extMaxX: Double?
        let extMinY: Double?
        let extMaxY: Double?
        let wavelengths: [Int?]
        let labels: [String]
        let tints: [ChannelTint]
        let thumbW: Int
        let thumbH: Int
        let planes: [[UInt16]]
        let blacks: [Float]
        let whites: [Float]
    }

    private static func readFastTile(url: URL, fieldID: Int, fileSize: Int64, useMIP: Bool) throws -> FastTileResult {
        let index = try IMSReader.inspectStack(url: url)

        return try HDF5Bindings.withLibrary(url) { h in
            let file = h.fileOpen(url.path, 0, 0)
            guard file >= 0 else { throw FieldglassError.fileUnreadable(url, "Cannot open Imaris file.") }
            defer { _ = h.fileClose(file) }

            // Read exact physical stage coordinates from /DataSetInfo/Image
            let imgGroup = h.linkExists(file, "/DataSetInfo/Image", 0) > 0 ? h.groupOpen(file, "/DataSetInfo/Image", 0) : -1
            defer { if imgGroup >= 0 { _ = h.groupClose(imgGroup) } }
            let unit = h.attribute(imgGroup, "Unit")?.lowercased() ?? "um"
            let unitScale: Double = switch unit {
            case "nm": 0.001
            case "mm": 1000
            case "m": 1_000_000
            default: 1.0
            }
            let extMinX = h.attribute(imgGroup, "ExtMin0").flatMap(Double.init).map { $0 * unitScale }
            let extMaxX = h.attribute(imgGroup, "ExtMax0").flatMap(Double.init).map { $0 * unitScale }
            let extMinY = h.attribute(imgGroup, "ExtMin1").flatMap(Double.init).map { $0 * unitScale }
            let extMaxY = h.attribute(imgGroup, "ExtMax1").flatMap(Double.init).map { $0 * unitScale }

            // Choose fastest crisp pyramid level (prefer ResolutionLevel 2 ~256×256, fallback 1, then 0)
            let timeID = index.times.first ?? 0
            let preferredLevels = [2, 1, 0]
            var chosenRoot = "/DataSet/ResolutionLevel 0"
            for lvl in preferredLevels {
                let candidate = "/DataSet/ResolutionLevel \(lvl)"
                if h.linkExists(file, candidate, 0) > 0 {
                    chosenRoot = candidate
                    break
                }
            }

            let wavelengths = index.channels.map { $0.excitation ?? $0.name.flatMap(ChannelLoader.parseWavelengthNm) }
            let presentNm = Set(wavelengths.compactMap { $0 })
            let farRedPrefersMagenta = presentNm.contains(405) && presentNm.contains(488)
                && !presentNm.contains(561) && !presentNm.contains(594)

            var labels: [String] = []
            var tints: [ChannelTint] = []
            var usedTints = Set<ChannelTint>()
            var planes: [[UInt16]] = []
            var blacks: [Float] = []
            var whites: [Float] = []
            var thumbW = 0, thumbH = 0

            for (ci, ch) in index.channels.enumerated() {
                let dsPath = "\(chosenRoot)/TimePoint \(timeID)/Channel \(ch.number)/Data"
                let ds = h.datasetOpen(file, dsPath, 0)
                guard ds >= 0 else { throw FieldglassError.fileUnreadable(url, "Missing \(dsPath)") }
                defer { _ = h.datasetClose(ds) }

                let space = h.datasetSpace(ds)
                guard space >= 0 else { throw FieldglassError.fileUnreadable(url, "Missing dataspace.") }
                defer { _ = h.spaceClose(space) }
                var dims = [UInt64](repeating: 0, count: 3)
                guard h.rank(space) == 3, h.dimensions(space, &dims, nil) == 3 else {
                    throw FieldglassError.fileUnreadable(url, "Expected 3D IMS pyramid.")
                }
                let pZ = max(1, Int(dims[0]))
                let pH = max(1, Int(dims[1]))
                let pW = max(1, Int(dims[2]))
                thumbW = pW; thumbH = pH

                let type = h.datasetType(ds)
                defer { if type >= 0 { _ = h.typeClose(type) } }
                let bytes = type >= 0 ? h.typeSize(type) : 2
                let isFloat = type >= 0 && h.typeClass(type) == 1 && bytes == 4

                let logicalZ = min(pZ, max(1, index.sizeZ))
                let readDepth = useMIP ? logicalZ : 1
                let startZ = useMIP ? 0 : min(logicalZ / 2, pZ - 1)
                let sliceCount = pW * pH

                let extent = [UInt64(readDepth), UInt64(pH), UInt64(pW)]
                let memSpace = h.createSpace(3, extent, nil)
                guard memSpace >= 0 else { throw FieldglassError.fileUnreadable(url, "Invalid memory space.") }
                defer { _ = h.spaceClose(memSpace) }
                guard h.select(space, 0, [UInt64(startZ), 0, 0], nil, extent, nil) >= 0 else {
                    throw FieldglassError.fileUnreadable(url, "Hyperslab select failed.")
                }

                var planePixels = [UInt16](repeating: 0, count: sliceCount)
                if isFloat {
                    var buf = [Float](repeating: 0, count: sliceCount * readDepth)
                    guard buf.withUnsafeMutableBytes({ h.read(ds, h.float32, memSpace, space, 0, $0.baseAddress!) }) >= 0 else {
                        throw FieldglassError.fileUnreadable(url, "IMS float read failed.")
                    }
                    var reduced = [Float](repeating: -.infinity, count: sliceCount)
                    for z in 0..<readDepth {
                        let base = z * sliceCount
                        for i in 0..<sliceCount {
                            let v = buf[base + i]
                            if v.isFinite && v > reduced[i] { reduced[i] = v }
                        }
                    }
                    planePixels = PixelReduction.normalize(reduced).0
                } else if bytes == 1 {
                    var buf = [UInt8](repeating: 0, count: sliceCount * readDepth)
                    guard buf.withUnsafeMutableBytes({ h.read(ds, h.uint8, memSpace, space, 0, $0.baseAddress!) }) >= 0 else {
                        throw FieldglassError.fileUnreadable(url, "IMS uint8 read failed.")
                    }
                    for z in 0..<readDepth {
                        let base = z * sliceCount
                        for i in 0..<sliceCount {
                            let v = UInt16(buf[base + i]) * 257
                            if v > planePixels[i] { planePixels[i] = v }
                        }
                    }
                } else {
                    var buf = [UInt16](repeating: 0, count: sliceCount * readDepth)
                    guard buf.withUnsafeMutableBytes({ h.read(ds, h.uint16, memSpace, space, 0, $0.baseAddress!) }) >= 0 else {
                        throw FieldglassError.fileUnreadable(url, "IMS uint16 read failed.")
                    }
                    if readDepth == 1 {
                        planePixels = buf
                    } else {
                        for z in 0..<readDepth {
                            let base = z * sliceCount
                            for i in 0..<sliceCount where buf[base + i] > planePixels[i] { planePixels[i] = buf[base + i] }
                        }
                    }
                }

                let stats = HistogramMath.computeStats(pixels: planePixels)
                let win = HistogramMath.defaultWindow(for: stats)
                planes.append(planePixels)
                blacks.append(Float(win.black))
                whites.append(Float(max(win.white, win.black + 1)))

                let nm = wavelengths[ci]
                labels.append(nm.map { "\($0) nm" } ?? ch.name ?? "Ch \(ci + 1)")
                var tint: ChannelTint
                if farRedPrefersMagenta, let nm, [637, 640, 647].contains(nm), !usedTints.contains(.magenta) {
                    tint = .magenta
                } else {
                    tint = ChannelLoader.defaultTint(forWavelengthNm: nm, fallbackIndex: ci)
                    if usedTints.contains(tint) { tint = ChannelTint.presets.first { !usedTints.contains($0) } ?? tint }
                }
                usedTints.insert(tint)
                tints.append(tint)
            }

            return FastTileResult(
                fieldID: fieldID, widthPx: index.width, heightPx: index.height, sizeZ: index.sizeZ,
                physicalX: index.physicalSizeXUm,
                extMinX: extMinX, extMaxX: extMaxX, extMinY: extMinY, extMaxY: extMaxY,
                wavelengths: wavelengths, labels: labels, tints: tints,
                thumbW: thumbW, thumbH: thumbH, planes: planes, blacks: blacks, whites: whites
            )
        }
    }

    private static func fieldIndex(from url: URL) -> Int? {
        let name = url.deletingPathExtension().lastPathComponent
        if let m = name.firstMatch(of: /(?:^|[_\-\s])F(\d+)(?:$|[_\-\s.])/) {
            return Int(m.output.1)
        }
        return nil
    }

    private static func clusterValues(_ values: [Double], tolerance: Double) -> [Double] {
        let sorted = values.sorted()
        var clusters: [Double] = []
        for v in sorted {
            if let last = clusters.last, abs(v - last) <= tolerance {
                continue
            }
            clusters.append(v)
        }
        return clusters
    }

    private static func nearestClusterIndex(_ value: Double, in clusters: [Double]) -> Int {
        var bestIdx = 0
        var bestDist = Double.infinity
        for (i, c) in clusters.enumerated() {
            let d = abs(value - c)
            if d < bestDist { bestDist = d; bestIdx = i }
        }
        return bestIdx
    }
}
