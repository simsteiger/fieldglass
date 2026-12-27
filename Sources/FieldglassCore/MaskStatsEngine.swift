import CoreGraphics
import Foundation

// MARK: - Multi-Layer Segmentation Masks & High-Speed Direct Mask Object Quantification
//
// Lets Fieldglass manage multiple simultaneous segmentation mask layers (e.g. DIPS Nuclei, CellposeSAM Cytoplasm,
// Multi-ROI SAM masks, GPU Threshold objects, imported *_mask.tif) and extract full per-object multi-channel
// intensity + morphology + spot statistics directly from the label map in O(W*H) — WITHOUT converting thousands
// of cells into canvas ROIs!

public enum MaskLayerSource: String, Sendable, Codable, CaseIterable {
    case dips = "DIPS"
    case cellposeSAM = "CellposeSAM"
    case cellpose = "Cellpose"
    case threshold = "Threshold"
    case imported = "Imported"
    case spatial = "Spatial"
}

public struct SegmentationMaskLayer: Identifiable, Sendable, Equatable {
    public let id: UUID
    public var name: String
    public var source: MaskLayerSource
    public var url: URL?
    public var plane: TIFFPlane
    public var objectCount: Int
    public var isVisible: Bool
    /// Accent color for layer legend, multi-layer contours, and ROI promotion.
    public var colorARGB: UInt32
    public var roiScopeLabel: String?
    public var modelLabel: String?
    /// Non-destructively hidden/excluded object IDs (omitted from display, stats, and exports until restored).
    public var excludedCellIDs: Set<UInt32>
    /// Flagged object IDs marked for review or downstream QC.
    public var flaggedCellIDs: Set<UInt32>
    public let createdAt: Date

    public var activeObjectCount: Int {
        max(0, objectCount - excludedCellIDs.count)
    }

    public init(
        id: UUID = UUID(),
        name: String,
        source: MaskLayerSource,
        url: URL? = nil,
        plane: TIFFPlane,
        objectCount: Int? = nil,
        isVisible: Bool = true,
        colorARGB: UInt32 = 0xFF34D399,
        roiScopeLabel: String? = nil,
        modelLabel: String? = nil,
        excludedCellIDs: Set<UInt32> = [],
        flaggedCellIDs: Set<UInt32> = [],
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.source = source
        self.url = url
        self.plane = plane
        self.objectCount = objectCount ?? DIPSInspector.countUniqueLabels(in: plane.pixels)
        self.isVisible = isVisible
        self.colorARGB = colorARGB
        self.roiScopeLabel = roiScopeLabel
        self.modelLabel = modelLabel
        self.excludedCellIDs = excludedCellIDs
        self.flaggedCellIDs = flaggedCellIDs
        self.createdAt = createdAt
    }

    /// Returns `plane` directly in O(1) when no cells are excluded, or a copy with excluded IDs zeroed out.
    public func effectivePlane() -> TIFFPlane {
        guard !excludedCellIDs.isEmpty else { return plane }
        var filtered = plane.pixels
        let excluded16 = Set(excludedCellIDs.compactMap { $0 <= UInt32(UInt16.max) ? UInt16($0) : nil })
        guard !excluded16.isEmpty else { return plane }
        filtered.withUnsafeMutableBufferPointer { buf in
            guard let ptr = buf.baseAddress else { return }
            for i in 0..<buf.count {
                let v = ptr[i]
                if v > 0 && excluded16.contains(v) {
                    ptr[i] = 0
                }
            }
        }
        return TIFFPlane(url: plane.url, metadata: plane.metadata, pixels: filtered)
    }

    /// Returns a 16-bit display plane honoring full 32-bit `excludedCellIDs` when `mask32` is provided
    /// so hidden cells with label ID > 65,535 are zeroed out cleanly instead of clamping to 65,535.
    public func effectivePlane(using mask32: MaskPlane?) -> TIFFPlane {
        guard let raw32 = mask32,
              raw32.width == plane.width,
              raw32.height == plane.height,
              raw32.labels.count == plane.width * plane.height else {
            return effectivePlane()
        }
        let filtered32 = raw32.applyingExclusions(excludedCellIDs)
        guard !excludedCellIDs.isEmpty else {
            return filtered32.toUInt16TIFFPlane()
        }
        let pixels16 = filtered32.toUInt16TIFFPlane().pixels
        return TIFFPlane(url: plane.url, metadata: plane.metadata, pixels: pixels16)
    }

    public static let defaultPaletteARGB: [UInt32] = [
        0xFF34D399, // Emerald
        0xFF38BDF8, // Sky Cyan
        0xFFFACC15, // Gold
        0xFFF472B6, // Rose Pink
        0xFFFB923C, // Amber Orange
        0xFFA78BFA, // Violet
        0xFF4ADE80, // Lime
        0xFF22D3EE, // Electric Cyan
    ]

    /// Merges `incoming` non-zero label IDs on top of `base`, automatically offsetting incoming IDs above `base`'s
    /// maximum label so every object retains a unique instance ID (e.g. progressive multi-ROI CellposeSAM!).
    public static func merge(base: TIFFPlane, incoming: TIFFPlane) -> (plane: TIFFPlane, objectCount: Int)? {
        guard base.width == incoming.width, base.height == incoming.height else { return nil }
        let count = base.width * base.height
        guard base.pixels.count == count, incoming.pixels.count == count else { return nil }
        var maxBase: UInt16 = 0
        for v in base.pixels where v > maxBase { maxBase = v }
        var merged = base.pixels
        let offset = UInt32(maxBase)
        for i in 0..<count {
            let inc = incoming.pixels[i]
            if inc > 0 {
                let shifted = min(UInt32(UInt16.max), UInt32(inc) + offset)
                merged[i] = UInt16(shifted)
            }
        }
        let plane = TIFFPlane(url: incoming.url, metadata: base.metadata, pixels: merged)
        return (plane, DIPSInspector.countUniqueLabels(in: merged))
    }
}

// MARK: - Per-Object Multi-Channel Mask Statistics (Direct GPU/CPU Extraction, Zero ROI Overhead)

public struct MaskObjectChannelStat: Identifiable, Sendable, Equatable {
    public var id: Int { channelIndex }
    public let channelIndex: Int
    public let channelLabel: String
    public let mean: Double
    public let stdDev: Double
    public let median: Double
    public let minValue: UInt16
    public let maxValue: UInt16
    public let intDen: Double
    public let spotCount: Int?

    public init(
        channelIndex: Int,
        channelLabel: String,
        mean: Double,
        stdDev: Double,
        median: Double,
        minValue: UInt16,
        maxValue: UInt16,
        intDen: Double,
        spotCount: Int? = nil
    ) {
        self.channelIndex = channelIndex
        self.channelLabel = channelLabel
        self.mean = mean
        self.stdDev = stdDev
        self.median = median
        self.minValue = minValue
        self.maxValue = maxValue
        self.intDen = intDen
        self.spotCount = spotCount
    }
}

public struct MaskObjectStat: Identifiable, Sendable, Equatable {
    public let id: UInt32
    public let layerName: String
    public let roiName: String?
    public let areaPx: Int
    public let areaUm2: Double?
    public let centroidX: Double
    public let centroidY: Double
    public let bbox: CGRect
    public let perimeterPx: Double
    public let circularity: Double
    public let spotCount: Int?
    public let channels: [MaskObjectChannelStat]
    public let isFlagged: Bool

    public init(
        id: UInt32,
        layerName: String,
        roiName: String?,
        areaPx: Int,
        areaUm2: Double?,
        centroidX: Double,
        centroidY: Double,
        bbox: CGRect,
        perimeterPx: Double,
        circularity: Double,
        spotCount: Int?,
        channels: [MaskObjectChannelStat],
        isFlagged: Bool = false
    ) {
        self.id = id
        self.layerName = layerName
        self.roiName = roiName
        self.areaPx = areaPx
        self.areaUm2 = areaUm2
        self.centroidX = centroidX
        self.centroidY = centroidY
        self.bbox = bbox
        self.perimeterPx = perimeterPx
        self.circularity = circularity
        self.spotCount = spotCount
        self.channels = channels
        self.isFlagged = isFlagged
    }
}

public struct MaskStatsSummary: Sendable, Equatable {
    public let layerName: String
    public let scopeLabel: String
    public let objectCount: Int
    public let totalAreaPx: Int
    public let totalAreaUm2: Double?
    public let objects: [MaskObjectStat]
    public let channelLabels: [String]
    public let elapsedMs: Double

    public init(
        layerName: String,
        scopeLabel: String,
        objectCount: Int,
        totalAreaPx: Int,
        totalAreaUm2: Double?,
        objects: [MaskObjectStat],
        channelLabels: [String],
        elapsedMs: Double
    ) {
        self.layerName = layerName
        self.scopeLabel = scopeLabel
        self.objectCount = objectCount
        self.totalAreaPx = totalAreaPx
        self.totalAreaUm2 = totalAreaUm2
        self.objects = objects
        self.channelLabels = channelLabels
        self.elapsedMs = elapsedMs
    }
}

public enum MaskStatsEngine {
    /// Extracts full morphology + per-channel raw 16-bit intensity + Spotiflow spot counts for EVERY segmented object
    /// in `maskPlane` in a single O(W × H) pass — handles 10,000+ objects in tens of milliseconds without touching ROIs!
    /// When `scopeROIs` is non-empty, only objects whose pixels intersect at least one ROI are measured (and tagged
    /// with the name of the ROI containing their majority pixel overlap).
    public static func extract(
        maskPlane: TIFFPlane,
        layerName: String,
        bundle: ChannelBundle,
        showRaw: Bool = false,
        scopeROIs: [ImageJROI] = [],
        scopeLabel: String = "Full Image",
        spots: [SpotiflowSpot]? = nil,
        excludedIDs: Set<UInt32> = [],
        flaggedIDs: Set<UInt32> = []
    ) -> MaskStatsSummary {
        extractGeneric(
            labels: maskPlane.pixels,
            width: maskPlane.width,
            height: maskPlane.height,
            layerName: layerName,
            bundle: bundle,
            showRaw: showRaw,
            scopeROIs: scopeROIs,
            scopeLabel: scopeLabel,
            spots: spots,
            excludedIDs: excludedIDs,
            flaggedIDs: flaggedIDs
        )
    }

    /// 32-bit `MaskPlane` overload supporting whole-slide segmentation masks with arbitrary `UInt32` object IDs
    /// (>65,535) without 16-bit clamping or label collision.
    public static func extract(
        maskPlane32: MaskPlane,
        layerName: String,
        bundle: ChannelBundle,
        showRaw: Bool = false,
        scopeROIs: [ImageJROI] = [],
        scopeLabel: String = "Full Image",
        spots: [SpotiflowSpot]? = nil,
        excludedIDs: Set<UInt32> = [],
        flaggedIDs: Set<UInt32> = []
    ) -> MaskStatsSummary {
        extractGeneric(
            labels: maskPlane32.labels,
            width: maskPlane32.width,
            height: maskPlane32.height,
            layerName: layerName,
            bundle: bundle,
            showRaw: showRaw,
            scopeROIs: scopeROIs,
            scopeLabel: scopeLabel,
            spots: spots,
            excludedIDs: excludedIDs,
            flaggedIDs: flaggedIDs
        )
    }

    private struct GeomAccum {
        var count: Int = 0
        var sumX: Double = 0
        var sumY: Double = 0
        var minX: Int = Int.max
        var minY: Int = Int.max
        var maxX: Int = Int.min
        var maxY: Int = Int.min
        var boundaryEdges: Int = 0
        var primaryROICode: UInt16 = 0
        var primaryROICount: Int = 0
        var roiVotes: [UInt16: Int]? = nil

        mutating func recordROI(_ code: UInt16) {
            guard code > 0 else { return }
            if roiVotes != nil {
                roiVotes![code, default: 0] += 1
            } else if primaryROICode == 0 || primaryROICode == code {
                primaryROICode = code
                primaryROICount += 1
            } else {
                roiVotes = [primaryROICode: primaryROICount, code: 1]
            }
        }

        var majorityROICode: UInt16 {
            guard let votes = roiVotes else { return primaryROICode }
            var bestCode: UInt16 = 0
            var bestCount = -1
            for (code, cnt) in votes {
                if cnt > bestCount || (cnt == bestCount && code < bestCode) {
                    bestCode = code
                    bestCount = cnt
                }
            }
            return bestCode
        }
    }

    private static func extractGeneric<Label: FixedWidthInteger & UnsignedInteger>(
        labels: [Label],
        width w: Int,
        height h: Int,
        layerName: String,
        bundle: ChannelBundle,
        showRaw: Bool,
        scopeROIs: [ImageJROI],
        scopeLabel: String,
        spots: [SpotiflowSpot]?,
        excludedIDs: Set<UInt32>,
        flaggedIDs: Set<UInt32>
    ) -> MaskStatsSummary {
        let t0 = Date()
        let pxCount = w * h
        let chLabels = bundle.channels.map(\.label)
        guard w > 0, h > 0, labels.count == pxCount else {
            return MaskStatsSummary(
                layerName: layerName, scopeLabel: scopeLabel, objectCount: 0,
                totalAreaPx: 0, totalAreaUm2: nil, objects: [], channelLabels: chLabels, elapsedMs: 0
            )
        }

        // Build optional ROI membership mask (0 = outside, 1..N = ROI index+1) for exact Polygon/Oval/Rect scoping
        var roiIndexGrid: [UInt16]? = nil
        if !scopeROIs.isEmpty {
            var grid = [UInt16](repeating: 0, count: pxCount)
            for (rIdx, roi) in scopeROIs.enumerated() {
                let code = UInt16(clamping: rIdx + 1)
                let indices = ROIMeasurementEngine.samplePixelIndices(for: roi, width: w, height: h)
                for idx in indices where grid[idx] == 0 { grid[idx] = code }
            }
            roiIndexGrid = grid
        }

        // Pass 1: discover active labels & accumulate geometry + ROI-clipped perimeter + majority-pixel ROI votes
        var geomByLabel: [UInt32: GeomAccum] = [:]
        geomByLabel.reserveCapacity(256)

        labels.withUnsafeBufferPointer { mbuf in
            guard let m = mbuf.baseAddress else { return }
            if let grid = roiIndexGrid {
                grid.withUnsafeBufferPointer { rbuf in
                    guard let r = rbuf.baseAddress else { return }
                    for y in 0..<h {
                        let row = y * w
                        for x in 0..<w {
                            let idx = row + x
                            let rCode = r[idx]
                            guard rCode > 0 else { continue }
                            let rawLbl = m[idx]
                            guard rawLbl > 0 else { continue }
                            let lbl = UInt32(rawLbl)
                            var g = geomByLabel[lbl] ?? GeomAccum()
                            g.count += 1
                            g.sumX += Double(x)
                            g.sumY += Double(y)
                            if x < g.minX { g.minX = x }; if x > g.maxX { g.maxX = x }
                            if y < g.minY { g.minY = y }; if y > g.maxY { g.maxY = y }
                            g.recordROI(rCode)
                            // ROI-clipped perimeter: edges adjacent to out-of-ROI pixels count as boundary edges.
                            if x == 0 || r[idx - 1] == 0 || m[idx - 1] != rawLbl { g.boundaryEdges += 1 }
                            if x + 1 == w || r[idx + 1] == 0 || m[idx + 1] != rawLbl { g.boundaryEdges += 1 }
                            if y == 0 || r[idx - w] == 0 || m[idx - w] != rawLbl { g.boundaryEdges += 1 }
                            if y + 1 == h || r[idx + w] == 0 || m[idx + w] != rawLbl { g.boundaryEdges += 1 }
                            geomByLabel[lbl] = g
                        }
                    }
                }
            } else {
                for y in 0..<h {
                    let row = y * w
                    for x in 0..<w {
                        let idx = row + x
                        let rawLbl = m[idx]
                        guard rawLbl > 0 else { continue }
                        let lbl = UInt32(rawLbl)
                        var g = geomByLabel[lbl] ?? GeomAccum()
                        g.count += 1
                        g.sumX += Double(x)
                        g.sumY += Double(y)
                        if x < g.minX { g.minX = x }; if x > g.maxX { g.maxX = x }
                        if y < g.minY { g.minY = y }; if y > g.maxY { g.maxY = y }
                        if x == 0 || m[idx - 1] != rawLbl { g.boundaryEdges += 1 }
                        if x + 1 == w || m[idx + 1] != rawLbl { g.boundaryEdges += 1 }
                        if y == 0 || m[idx - w] != rawLbl { g.boundaryEdges += 1 }
                        if y + 1 == h || m[idx + w] != rawLbl { g.boundaryEdges += 1 }
                        geomByLabel[lbl] = g
                    }
                }
            }
        }

        let sortedLabels = geomByLabel.keys.filter { !excludedIDs.contains($0) }.sorted()
        guard !sortedLabels.isEmpty else {
            return MaskStatsSummary(
                layerName: layerName, scopeLabel: scopeLabel, objectCount: 0,
                totalAreaPx: 0, totalAreaUm2: nil, objects: [], channelLabels: chLabels,
                elapsedMs: Date().timeIntervalSince(t0) * 1000.0
            )
        }

        // Dense O(1) lookup array when maxLabel <= 65535, falling back to hash map for >65,535 32-bit labels.
        let objN = sortedLabels.count
        let maxLabel = sortedLabels.last ?? 0
        let useDenseLookup = (maxLabel <= UInt32(UInt16.max))
        var labelToSlotDense: [Int] = useDenseLookup ? [Int](repeating: -1, count: Int(maxLabel) + 1) : []
        var labelToSlotDict: [UInt32: Int] = useDenseLookup ? [:] : Dictionary(minimumCapacity: objN)
        if useDenseLookup {
            for (slot, lbl) in sortedLabels.enumerated() { labelToSlotDense[Int(lbl)] = slot }
        } else {
            for (slot, lbl) in sortedLabels.enumerated() { labelToSlotDict[lbl] = slot }
        }

        @inline(__always)
        func slotForLabel(_ lbl: UInt32) -> Int {
            if useDenseLookup {
                let i = Int(lbl)
                return i < labelToSlotDense.count ? labelToSlotDense[i] : -1
            }
            return labelToSlotDict[lbl] ?? -1
        }

        // Pass 2: Optional Spotiflow spot counts (both object total and exact per-channel)
        let chCount = bundle.channels.count
        var spotCounts: [Int]? = nil
        var chSpotCounts: [[Int]]? = nil
        if let spots {
            var sc = [Int](repeating: 0, count: objN)
            var perCh = Array(repeating: [Int](repeating: 0, count: objN), count: chCount)
            let channels = bundle.channels
            labels.withUnsafeBufferPointer { mbuf in
                guard let m = mbuf.baseAddress else { return }
                for sp in spots {
                    let sx = Int(sp.xPx.rounded(.down))
                    let sy = Int(sp.yPx.rounded(.down))
                    guard sx >= 0 && sx < w && sy >= 0 && sy < h else { continue }
                    let idx = sy * w + sx
                    if let grid = roiIndexGrid, grid[idx] == 0 { continue }
                    let rawLbl = m[idx]
                    guard rawLbl > 0 else { continue }
                    let slot = slotForLabel(UInt32(rawLbl))
                    guard slot >= 0 else { continue }
                    sc[slot] += 1
                    for (cIdx, ch) in channels.enumerated() {
                        if SpotiflowSpot.spot(
                            sp,
                            matchesChannelIndex: ch.index,
                            label: ch.label,
                            wavelengthNm: ch.wavelengthNm,
                            totalChannelCount: chCount
                        ) {
                            perCh[cIdx][slot] += 1
                        }
                    }
                }
            }
            spotCounts = sc
            chSpotCounts = perCh
        }

        // Pass 3: Per-channel intensity stats via Welford's online algorithm (sample SD n - 1, zero cancellation)
        // plus exact median when objN <= 4000.
        let computeExactMedian = (objN <= 4000)
        var chStatsByObj: [[MaskObjectChannelStat]] = Array(repeating: [], count: objN)
        for slot in 0..<objN { chStatsByObj[slot].reserveCapacity(chCount) }

        for (cIdx, ch) in bundle.channels.enumerated() {
            let plane = (showRaw ? ch.rawPlane : nil) ?? ch.plane
            guard plane.width == w, plane.height == h, plane.pixels.count == pxCount else { continue }
            var counts = [Int](repeating: 0, count: objN)
            var sums = [Double](repeating: 0, count: objN)
            var means = [Double](repeating: 0, count: objN)
            var m2s = [Double](repeating: 0, count: objN)
            var mins = [UInt16](repeating: UInt16.max, count: objN)
            var maxs = [UInt16](repeating: 0, count: objN)
            var samples: [[UInt16]] = computeExactMedian ? Array(repeating: [], count: objN) : []
            if computeExactMedian {
                for (slot, lbl) in sortedLabels.enumerated() {
                    samples[slot].reserveCapacity(min(2048, geomByLabel[lbl]?.count ?? 32))
                }
            }

            labels.withUnsafeBufferPointer { mbuf in
                plane.pixels.withUnsafeBufferPointer { pbuf in
                    guard let m = mbuf.baseAddress, let p = pbuf.baseAddress else { return }
                    if let grid = roiIndexGrid {
                        grid.withUnsafeBufferPointer { rbuf in
                            guard let r = rbuf.baseAddress else { return }
                            for i in 0..<pxCount {
                                guard r[i] > 0 else { continue }
                                let rawLbl = m[i]
                                guard rawLbl > 0 else { continue }
                                let slot = slotForLabel(UInt32(rawLbl))
                                guard slot >= 0 else { continue }
                                let v = p[i]
                                let dv = Double(v)
                                let nextCount = counts[slot] + 1
                                counts[slot] = nextCount
                                sums[slot] += dv
                                let delta = dv - means[slot]
                                let updatedMean = means[slot] + delta / Double(nextCount)
                                means[slot] = updatedMean
                                m2s[slot] += delta * (dv - updatedMean)
                                if v < mins[slot] { mins[slot] = v }
                                if v > maxs[slot] { maxs[slot] = v }
                                if computeExactMedian { samples[slot].append(v) }
                            }
                        }
                    } else {
                        for i in 0..<pxCount {
                            let rawLbl = m[i]
                            guard rawLbl > 0 else { continue }
                            let slot = slotForLabel(UInt32(rawLbl))
                            guard slot >= 0 else { continue }
                            let v = p[i]
                            let dv = Double(v)
                            let nextCount = counts[slot] + 1
                            counts[slot] = nextCount
                            sums[slot] += dv
                            let delta = dv - means[slot]
                            let updatedMean = means[slot] + delta / Double(nextCount)
                            means[slot] = updatedMean
                            m2s[slot] += delta * (dv - updatedMean)
                            if v < mins[slot] { mins[slot] = v }
                            if v > maxs[slot] { maxs[slot] = v }
                            if computeExactMedian { samples[slot].append(v) }
                        }
                    }
                }
            }

            for slot in 0..<objN {
                let c = counts[slot]
                let mean = c > 0 ? means[slot] : 0.0
                let variance = c > 1 ? max(0.0, m2s[slot] / Double(c - 1)) : 0.0
                let med: Double
                if computeExactMedian, !samples[slot].isEmpty {
                    samples[slot].sort()
                    let mid = samples[slot].count / 2
                    if samples[slot].count % 2 == 1 {
                        med = Double(samples[slot][mid])
                    } else {
                        med = 0.5 * Double(Int(samples[slot][mid - 1]) + Int(samples[slot][mid]))
                    }
                } else {
                    med = mean
                }
                chStatsByObj[slot].append(MaskObjectChannelStat(
                    channelIndex: cIdx,
                    channelLabel: ch.label,
                    mean: mean,
                    stdDev: variance.squareRoot(),
                    median: med,
                    minValue: mins[slot] == UInt16.max ? 0 : mins[slot],
                    maxValue: maxs[slot],
                    intDen: sums[slot],
                    spotCount: chSpotCounts?[cIdx][slot]
                ))
            }
        }

        let pxAreaUm2: Double? = {
            guard bundle.hasValidCalibration, let sx = bundle.physicalSizeXUm, sx > 0 else { return nil }
            let sy = bundle.effectivePhysicalSizeYUm ?? sx
            return sx * sy
        }()

        var totalAreaPx = 0
        var results: [MaskObjectStat] = []
        results.reserveCapacity(objN)
        for (slot, lbl) in sortedLabels.enumerated() {
            guard let g = geomByLabel[lbl] else { continue }
            totalAreaPx += g.count
            let area = Double(g.count)
            // Crofton-adjusted pixel perimeter estimate (~0.7854 × 4-connected boundary edge count)
            let perim = max(1.0, Double(g.boundaryEdges) * 0.7854)
            let circ = min(1.0, max(0.0, (4.0 * Double.pi * area) / (perim * perim)))
            let winCode = g.majorityROICode
            let roiName: String? = (winCode > 0 && Int(winCode - 1) < scopeROIs.count)
                ? scopeROIs[Int(winCode - 1)].name
                : nil
            let bbox = CGRect(
                x: g.minX, y: g.minY,
                width: max(1, g.maxX - g.minX + 1),
                height: max(1, g.maxY - g.minY + 1)
            )
            results.append(MaskObjectStat(
                id: lbl,
                layerName: layerName,
                roiName: roiName,
                areaPx: g.count,
                areaUm2: pxAreaUm2.map { area * $0 },
                centroidX: g.sumX / area,
                centroidY: g.sumY / area,
                bbox: bbox,
                perimeterPx: perim,
                circularity: circ,
                spotCount: spotCounts?[slot],
                channels: chStatsByObj[slot],
                isFlagged: flaggedIDs.contains(lbl)
            ))
        }

        return MaskStatsSummary(
            layerName: layerName,
            scopeLabel: scopeLabel,
            objectCount: results.count,
            totalAreaPx: totalAreaPx,
            totalAreaUm2: pxAreaUm2.map { Double(totalAreaPx) * $0 },
            objects: results,
            channelLabels: chLabels,
            elapsedMs: Date().timeIntervalSince(t0) * 1000.0
        )
    }

    /// Formats extracted mask object statistics as clean TSV (for instant Excel/Prism/R paste) or CSV.
    public static func formatTable(_ summary: MaskStatsSummary, delimiter: String = "\t") -> String {
        func esc(_ s: String) -> String {
            if delimiter == "," {
                if s.contains(",") || s.contains("\"") || s.contains("\n") || s.contains("\r") {
                    return "\"\(s.replacingOccurrences(of: "\"", with: "\"\""))\""
                }
                return s
            }
            return s
                .replacingOccurrences(of: delimiter, with: " ")
                .replacingOccurrences(of: "\t", with: " ")
                .replacingOccurrences(of: "\r", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
        }
        func fmt(_ v: Double, _ spec: String) -> String {
            v.isFinite ? String(format: spec, v) : ""
        }
        let hasROI = summary.objects.contains { $0.roiName != nil }
        let hasSpots = summary.objects.contains { $0.spotCount != nil || $0.channels.contains { $0.spotCount != nil } }
        let hasFlagged = summary.objects.contains { $0.isFlagged }

        var header = ["Object_ID", "Mask_Layer"]
        if hasROI { header.append("ROI") }
        if hasFlagged { header.append("Flagged") }
        header += ["Area_px", "Area_um2", "Centroid_X", "Centroid_Y", "Circularity"]
        if hasSpots { header.append("Spot_Count") }
        for lbl in summary.channelLabels {
            let safe = lbl.replacingOccurrences(of: " ", with: "_")
            header += ["\(safe)_Mean", "\(safe)_Median", "\(safe)_StdDev", "\(safe)_IntDen", "\(safe)_Max"]
            if hasSpots {
                header.append("\(safe)_Spots")
            }
        }

        var lines: [String] = [header.map(esc).joined(separator: delimiter)]
        lines.reserveCapacity(summary.objects.count + 1)
        for obj in summary.objects {
            var cols: [String] = ["\(obj.id)", obj.layerName]
            if hasROI { cols.append(obj.roiName ?? "") }
            if hasFlagged { cols.append(obj.isFlagged ? "1" : "0") }
            cols += [
                "\(obj.areaPx)",
                obj.areaUm2.map { fmt($0, "%.3f") } ?? "",
                fmt(obj.centroidX, "%.2f"),
                fmt(obj.centroidY, "%.2f"),
                fmt(obj.circularity, "%.3f"),
            ]
            if hasSpots { cols.append(obj.spotCount.map(String.init) ?? "") }
            for c in obj.channels {
                cols += [
                    fmt(c.mean, "%.2f"),
                    fmt(c.median, "%.1f"),
                    fmt(c.stdDev, "%.2f"),
                    fmt(c.intDen, "%.0f"),
                    "\(c.maxValue)",
                ]
                if hasSpots {
                    cols.append(c.spotCount.map(String.init) ?? "")
                }
            }
            lines.append(cols.map(esc).joined(separator: delimiter))
        }
        return lines.joined(separator: "\n") + "\n"
    }
}
