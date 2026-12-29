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
    public var plane: TIFFPlane {
        didSet { planeRevision &+= 1 }
    }
    /// Monotonic revision incremented automatically whenever `plane` pixels are mutated (unchanged by flagging/curation).
    public var planeRevision: Int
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
    /// Multi-Class Cell Counter assignments mapping object `cellID -> counterClass (1...8)`.
    public var cellClasses: [UInt32: Int]
    /// Object IDs whose class in `cellClasses` was assigned by the interactive phenotype classifier rather than a manual click.
    public var predictedCellIDs: Set<UInt32>
    /// Posterior probability confidence in `[0, 1]` for classifier-predicted cell IDs.
    public var predictedCellConfidences: [UInt32: Double]
    /// True when `cellClasses` were loaded from a legacy project/sidecar lacking manual-vs-predicted provenance metadata.
    public var hasUnverifiedLegacyCellClasses: Bool
    public let createdAt: Date

    public var activeObjectCount: Int {
        max(0, objectCount - excludedCellIDs.count)
    }

    /// Strictly manual (gold-standard) cell class assignments, excluding predicted and hidden cells.
    public var manualCellClasses: [UInt32: Int] {
        var out: [UInt32: Int] = [:]
        out.reserveCapacity(cellClasses.count)
        for (cid, cls) in cellClasses where !predictedCellIDs.contains(cid) && !excludedCellIDs.contains(cid) && (1...8).contains(cls) {
            out[cid] = cls
        }
        return out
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
        cellClasses: [UInt32: Int] = [:],
        predictedCellIDs: Set<UInt32> = [],
        predictedCellConfidences: [UInt32: Double] = [:],
        hasUnverifiedLegacyCellClasses: Bool = false,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.source = source
        self.url = url
        self.plane = plane
        self.planeRevision = 0
        self.objectCount = objectCount ?? DIPSInspector.countUniqueLabels(in: plane.pixels)
        self.isVisible = isVisible
        self.colorARGB = colorARGB
        self.roiScopeLabel = roiScopeLabel
        self.modelLabel = modelLabel
        self.excludedCellIDs = excludedCellIDs
        self.flaggedCellIDs = flaggedCellIDs
        self.cellClasses = cellClasses
        self.predictedCellIDs = predictedCellIDs
        self.predictedCellConfidences = predictedCellConfidences
        self.hasUnverifiedLegacyCellClasses = hasUnverifiedLegacyCellClasses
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
    /// so hidden cells with label ID > 65,535 are zeroed out cleanly and display IDs > 65,535 wrap
    /// modularly into `[1...65535]` rather than collapsing together into a single label `65535`.
    public func effectivePlane(using mask32: MaskPlane?) -> TIFFPlane {
        guard let raw32 = mask32,
              raw32.width == plane.width,
              raw32.height == plane.height,
              raw32.labels.count == plane.width * plane.height else {
            return effectivePlane()
        }
        let filtered32 = raw32.applyingExclusions(excludedCellIDs)
        if filtered32.maxLabelID <= UInt32(UInt16.max) {
            guard !excludedCellIDs.isEmpty else {
                return filtered32.toUInt16TIFFPlane()
            }
            let pixels16 = filtered32.toUInt16TIFFPlane().pixels
            return TIFFPlane(url: plane.url, metadata: plane.metadata, pixels: pixels16)
        }
        // Preserve visual separation for label IDs > 65,535 instead of clamping them all into 65,535.
        let pixels16: [UInt16] = filtered32.labels.map { id in
            if id == 0 { return 0 }
            if id <= UInt32(UInt16.max) { return UInt16(id) }
            return UInt16(((id - 1) % 65_535) + 1)
        }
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
    /// If `maxBase + maxIncoming > 65535`, compacts incoming IDs into unused `1...65535` slots without collision;
    /// returns `nil` if the combined unique object count exceeds `65535` (preventing silent label collapse — use
    /// `merge32(base:incoming:)` for >65,535 objects).
    public static func merge(base: TIFFPlane, incoming: TIFFPlane) -> (plane: TIFFPlane, objectCount: Int)? {
        guard base.width == incoming.width, base.height == incoming.height else { return nil }
        let count = base.width * base.height
        guard base.pixels.count == count, incoming.pixels.count == count else { return nil }
        var maxBase: UInt16 = 0
        for v in base.pixels where v > maxBase { maxBase = v }
        var maxIncoming: UInt16 = 0
        for v in incoming.pixels where v > maxIncoming { maxIncoming = v }

        var merged = base.pixels
        if UInt32(maxBase) + UInt32(maxIncoming) <= UInt32(UInt16.max) {
            let offset = UInt32(maxBase)
            for i in 0..<count {
                let inc = incoming.pixels[i]
                if inc > 0 {
                    merged[i] = UInt16(UInt32(inc) + offset)
                }
            }
            let plane = TIFFPlane(url: incoming.url, metadata: base.metadata, pixels: merged)
            return (plane, DIPSInspector.countUniqueLabels(in: merged))
        }

        // Sparse-ID compaction path: remap incoming IDs strictly into free slots in 1...65535.
        var usedBase = Set<UInt16>()
        for v in base.pixels where v > 0 { usedBase.insert(v) }
        var incomingSet = Set<UInt16>()
        for v in incoming.pixels where v > 0 { incomingSet.insert(v) }
        guard usedBase.count + incomingSet.count <= Int(UInt16.max) else {
            return nil
        }
        var remap: [UInt16: UInt16] = [:]
        remap.reserveCapacity(incomingSet.count)
        var nextFree: UInt32 = 1
        for incID in incomingSet.sorted() {
            while nextFree <= UInt32(UInt16.max), usedBase.contains(UInt16(nextFree)) {
                nextFree += 1
            }
            guard nextFree <= UInt32(UInt16.max) else { return nil }
            let assigned = UInt16(nextFree)
            remap[incID] = assigned
            usedBase.insert(assigned)
            nextFree += 1
        }
        for i in 0..<count {
            let inc = incoming.pixels[i]
            if inc > 0, let mapped = remap[inc] {
                merged[i] = mapped
            }
        }
        let plane = TIFFPlane(url: incoming.url, metadata: base.metadata, pixels: merged)
        return (plane, DIPSInspector.countUniqueLabels(in: merged))
    }

    /// Lossless 32-bit label merge supporting >65,535 total segmented objects without 16-bit overflow.
    public static func merge32(base: MaskPlane, incoming: MaskPlane) -> (mask: MaskPlane, objectCount: Int)? {
        guard base.width == incoming.width, base.height == incoming.height else { return nil }
        let count = base.width * base.height
        guard base.labels.count == count, incoming.labels.count == count else { return nil }
        let maxBase = base.maxLabelID
        let maxIncoming = incoming.maxLabelID
        guard UInt64(maxBase) + UInt64(maxIncoming) <= UInt64(UInt32.max) else { return nil }
        var merged = base.labels
        for i in 0..<count {
            let inc = incoming.labels[i]
            if inc > 0 {
                merged[i] = inc + maxBase
            }
        }
        let mask = MaskPlane(
            url: incoming.url,
            width: base.width,
            height: base.height,
            labels: merged,
            sourceFormat: base.sourceFormat
        )
        return (mask, mask.uniqueCellCount)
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
    /// Calibrated physical minimum intensity (equals `Double(minValue)` for identity uint16 calibration).
    public let minPhysical: Double
    /// Calibrated physical maximum intensity (equals `Double(maxValue)` for identity uint16 calibration).
    public let maxPhysical: Double
    /// Integrated Density: `areaUm2 * mean` when spatially calibrated, else `rawIntDen` (matches `ROIMeasurementEngine` & Fiji `IntDen`).
    public let intDen: Double
    /// Raw Integrated Density: exact sum of physical intensities inside the object (matches Fiji `RawIntDen`).
    public let rawIntDen: Double
    public let spotCount: Int?
    /// Area-weighted per-channel background mean supplied to `MaskStatsEngine.extract(...)` (`nil` when not provided).
    public let backgroundMean: Double?
    /// Background-subtracted mean intensity (`mean - backgroundMean`), or `nil` when no background baseline was provided.
    public let correctedMean: Double?
    /// Corrected Total Cell Fluorescence (`rawIntDen - Double(areaPx) * backgroundMean`) in physical intensity units.
    public let ctcf: Double?

    public init(
        channelIndex: Int,
        channelLabel: String,
        mean: Double,
        stdDev: Double,
        median: Double,
        minValue: UInt16,
        maxValue: UInt16,
        intDen: Double,
        rawIntDen: Double? = nil,
        spotCount: Int? = nil,
        minPhysical: Double? = nil,
        maxPhysical: Double? = nil,
        backgroundMean: Double? = nil,
        correctedMean: Double? = nil,
        ctcf: Double? = nil
    ) {
        self.channelIndex = channelIndex
        self.channelLabel = channelLabel
        self.mean = mean
        self.stdDev = stdDev
        self.median = median
        self.minValue = minValue
        self.maxValue = maxValue
        self.minPhysical = minPhysical ?? Double(minValue)
        self.maxPhysical = maxPhysical ?? Double(maxValue)
        self.intDen = intDen
        self.rawIntDen = rawIntDen ?? intDen
        self.spotCount = spotCount
        self.backgroundMean = backgroundMean
        self.correctedMean = correctedMean
        self.ctcf = ctcf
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
    public let perimeterUm: Double?
    public let circularity: Double
    public let spotCount: Int?
    public let channels: [MaskObjectChannelStat]
    public let isFlagged: Bool
    /// Optional resolved Multi-Class Cell Counter label (e.g. `"Positive"`, `"Negative"`, `"Mitotic"`).
    public let cellClass: String?
    /// `true` when the object's bounding box touches the outer image boundary (`x == 0`, `y == 0`, `x == W - 1`, or `y == H - 1`).
    public let touchesBorder: Bool
    /// `true` when `cellClass` came from the interactive Random Forest phenotype classifier rather than a manual click.
    public let isPredictedClass: Bool
    /// Posterior probability confidence in `[0, 1]` for predicted classes (`nil` for manual or unclassified cells).
    public let cellClassConfidence: Double?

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
        isFlagged: Bool = false,
        perimeterUm: Double? = nil,
        cellClass: String? = nil,
        touchesBorder: Bool = false,
        isPredictedClass: Bool = false,
        cellClassConfidence: Double? = nil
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
        self.perimeterUm = perimeterUm
        self.circularity = circularity
        self.spotCount = spotCount
        self.channels = channels
        self.isFlagged = isFlagged
        self.cellClass = cellClass
        self.touchesBorder = touchesBorder
        self.isPredictedClass = isPredictedClass
        self.cellClassConfidence = cellClassConfidence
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
        flaggedIDs: Set<UInt32> = [],
        backgroundMeanByChannel: [Int: Double]? = nil,
        cellClasses: [UInt32: Int] = [:],
        counterClassNames: [Int: String] = [:],
        predictedCellIDs: Set<UInt32> = [],
        predictedCellConfidences: [UInt32: Double] = [:]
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
            flaggedIDs: flaggedIDs,
            backgroundMeanByChannel: backgroundMeanByChannel,
            cellClasses: cellClasses,
            counterClassNames: counterClassNames,
            predictedCellIDs: predictedCellIDs,
            predictedCellConfidences: predictedCellConfidences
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
        flaggedIDs: Set<UInt32> = [],
        backgroundMeanByChannel: [Int: Double]? = nil,
        cellClasses: [UInt32: Int] = [:],
        counterClassNames: [Int: String] = [:],
        predictedCellIDs: Set<UInt32> = [],
        predictedCellConfidences: [UInt32: Double] = [:]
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
            flaggedIDs: flaggedIDs,
            backgroundMeanByChannel: backgroundMeanByChannel,
            cellClasses: cellClasses,
            counterClassNames: counterClassNames,
            predictedCellIDs: predictedCellIDs,
            predictedCellConfidences: predictedCellConfidences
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
        var touchesSpecialBorder: Bool = false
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
        flaggedIDs: Set<UInt32>,
        backgroundMeanByChannel: [Int: Double]?,
        cellClasses: [UInt32: Int],
        counterClassNames: [Int: String],
        predictedCellIDs: Set<UInt32>,
        predictedCellConfidences: [UInt32: Double]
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

        // Detect exterior border-connected stitch 0-padding wedges (camera offset median > 32 with exact-zero
        // padding strips along the outer frame). Restricting strictly to pixels 4-connected to the outer image
        // edges ensures isolated interior dead/zero pixels never falsely flag healthy interior cells as border-touching.
        let stitchZeroPadMask: [UInt8]? = {
            guard !bundle.channels.isEmpty,
                  bundle.channels.contains(where: { $0.stats.hasDetachedZeroPadding || ($0.stats.minValue == 0 && $0.stats.median > 32) }) else {
                return nil
            }
            let planes: [[UInt16]] = bundle.channels.compactMap { ch in
                let p = (showRaw ? ch.rawPlane : nil) ?? ch.plane
                return p.pixels.count == pxCount ? p.pixels : nil
            }
            guard !planes.isEmpty else { return nil }

            // Fast O(W + H) perimeter check: if no outer-edge pixel is zero across all channels, no exterior wedge exists.
            var hasZeroPerimeter = false
            @inline(__always)
            func isAllZero(at idx: Int) -> Bool {
                for pix in planes where pix[idx] != 0 { return false }
                return true
            }
            for x in 0..<w where isAllZero(at: x) || isAllZero(at: (h - 1) * w + x) {
                hasZeroPerimeter = true
                break
            }
            if !hasZeroPerimeter {
                for y in 1..<max(1, h - 1) where isAllZero(at: y * w) || isAllZero(at: y * w + (w - 1)) {
                    hasZeroPerimeter = true
                    break
                }
            }
            guard hasZeroPerimeter else { return nil }

            var allZero = [UInt8](repeating: 1, count: pxCount)
            for pix in planes {
                pix.withUnsafeBufferPointer { sBuf in
                    allZero.withUnsafeMutableBufferPointer { dBuf in
                        guard let s = sBuf.baseAddress, let d = dBuf.baseAddress else { return }
                        for i in 0..<pxCount where d[i] != 0 && s[i] != 0 {
                            d[i] = 0
                        }
                    }
                }
            }

            // 4-connected BFS flood-fill from all-zero outer border pixels.
            var exteriorPad = [UInt8](repeating: 0, count: pxCount)
            var queue: [Int] = []
            queue.reserveCapacity(min(pxCount, 4 * (w + h)))

            func seedIfZero(_ idx: Int) {
                if allZero[idx] != 0 && exteriorPad[idx] == 0 {
                    exteriorPad[idx] = 1
                    queue.append(idx)
                }
            }
            for x in 0..<w {
                seedIfZero(x)
                seedIfZero((h - 1) * w + x)
            }
            if h > 2 {
                for y in 1..<(h - 1) {
                    seedIfZero(y * w)
                    seedIfZero(y * w + (w - 1))
                }
            }
            guard !queue.isEmpty else { return nil }

            allZero.withUnsafeBufferPointer { zBuf in
                exteriorPad.withUnsafeMutableBufferPointer { eBuf in
                    guard let z = zBuf.baseAddress, let e = eBuf.baseAddress else { return }
                    var head = 0
                    while head < queue.count {
                        let idx = queue[head]
                        head += 1
                        let x = idx % w
                        let y = idx / w
                        if x > 0 {
                            let n = idx - 1
                            if z[n] != 0 && e[n] == 0 { e[n] = 1; queue.append(n) }
                        }
                        if x + 1 < w {
                            let n = idx + 1
                            if z[n] != 0 && e[n] == 0 { e[n] = 1; queue.append(n) }
                        }
                        if y > 0 {
                            let n = idx - w
                            if z[n] != 0 && e[n] == 0 { e[n] = 1; queue.append(n) }
                        }
                        if y + 1 < h {
                            let n = idx + w
                            if z[n] != 0 && e[n] == 0 { e[n] = 1; queue.append(n) }
                        }
                    }
                }
            }
            return exteriorPad
        }()

        // Pass 1: discover active labels & accumulate area, centroid, bbox, border touch, and majority-pixel ROI votes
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
                            if !g.touchesSpecialBorder {
                                if x == 0 || y == 0 || x == w - 1 || y == h - 1
                                    || r[idx - 1] == 0 || r[idx + 1] == 0
                                    || r[idx - w] == 0 || r[idx + w] == 0 {
                                    g.touchesSpecialBorder = true
                                } else if let pad = stitchZeroPadMask,
                                          pad[idx] != 0 || pad[idx - 1] != 0 || pad[idx + 1] != 0
                                              || pad[idx - w] != 0 || pad[idx + w] != 0 {
                                    g.touchesSpecialBorder = true
                                }
                            }
                            g.recordROI(rCode)
                            geomByLabel[lbl] = g
                        }
                    }
                }
            } else if let pad = stitchZeroPadMask {
                pad.withUnsafeBufferPointer { pbuf in
                    guard let p = pbuf.baseAddress else { return }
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
                            if !g.touchesSpecialBorder {
                                if p[idx] != 0
                                    || (x > 0 && p[idx - 1] != 0)
                                    || (x + 1 < w && p[idx + 1] != 0)
                                    || (y > 0 && p[idx - w] != 0)
                                    || (y + 1 < h && p[idx + w] != 0) {
                                    g.touchesSpecialBorder = true
                                }
                            }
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

        // Physical spatial calibration (anisotropic-aware)
        let pxX: Double? = {
            guard bundle.hasValidCalibration, let sx = bundle.physicalSizeXUm, sx.isFinite, sx > 0 else { return nil }
            return sx
        }()
        let pxY: Double? = pxX.map { sx in
            let sy = bundle.effectivePhysicalSizeYUm ?? sx
            return (sy.isFinite && sy > 0) ? sy : sx
        }
        let pxAreaUm2: Double? = (pxX != nil && pxY != nil) ? (pxX! * pxY!) : nil
        let hasPhys = (pxX != nil && pxY != nil)
        let dxUm = pxX ?? 1.0
        let dyUm = pxY ?? 1.0
        let diagPx = 0.7071067811865476
        let twoDiagPx = 1.4142135623730951
        let diagUm = 0.5 * hypot(dxUm, dyUm)
        let twoDiagUm = hypot(dxUm, dyUm)

        // Pass 1b: Single-pass O(W × H) 2×2 Marching Squares contour perimeter (exact to ~1% on circles & rectangles,
        // handles anisotropic pixel spacing cleanly, zero heap allocation inside the pixel loop).
        var perimPxBySlot = [Double](repeating: 0.0, count: objN)
        var perimUmBySlot = [Double](repeating: 0.0, count: hasPhys ? objN : 0)
        var prevRow = [Int](repeating: -1, count: w + 2)
        var currRow = [Int](repeating: -1, count: w + 2)

        @inline(__always)
        func accumulateMarchingSquaresCell(_ s00: Int, _ s10: Int, _ s01: Int, _ s11: Int) {
            if s00 == s10 && s10 == s01 && s01 == s11 { return }

            @inline(__always)
            func addForSlot(_ s: Int) {
                let m = (s00 == s ? 1 : 0)
                    | (s10 == s ? 2 : 0)
                    | (s01 == s ? 4 : 0)
                    | (s11 == s ? 8 : 0)
                switch m {
                case 3, 12:
                    perimPxBySlot[s] += 1.0
                    if hasPhys { perimUmBySlot[s] += dxUm }
                case 5, 10:
                    perimPxBySlot[s] += 1.0
                    if hasPhys { perimUmBySlot[s] += dyUm }
                case 6, 9:
                    perimPxBySlot[s] += twoDiagPx
                    if hasPhys { perimUmBySlot[s] += twoDiagUm }
                default:
                    perimPxBySlot[s] += diagPx
                    if hasPhys { perimUmBySlot[s] += diagUm }
                }
            }

            if s00 >= 0 { addForSlot(s00) }
            if s10 >= 0 && s10 != s00 { addForSlot(s10) }
            if s01 >= 0 && s01 != s00 && s01 != s10 { addForSlot(s01) }
            if s11 >= 0 && s11 != s00 && s11 != s10 && s11 != s01 { addForSlot(s11) }
        }

        labels.withUnsafeBufferPointer { mbuf in
            guard let m = mbuf.baseAddress else { return }
            if let grid = roiIndexGrid {
                grid.withUnsafeBufferPointer { rbuf in
                    guard let r = rbuf.baseAddress else { return }
                    for y in 0...h {
                        if y < h {
                            currRow[0] = -1
                            currRow[w + 1] = -1
                            let row = y * w
                            for x in 0..<w {
                                let idx = row + x
                                if r[idx] == 0 {
                                    currRow[x + 1] = -1
                                } else {
                                    let rawLbl = m[idx]
                                    currRow[x + 1] = rawLbl > 0 ? slotForLabel(UInt32(rawLbl)) : -1
                                }
                            }
                        } else {
                            for c in 0..<(w + 2) { currRow[c] = -1 }
                        }
                        for c in 0...w {
                            accumulateMarchingSquaresCell(prevRow[c], prevRow[c + 1], currRow[c], currRow[c + 1])
                        }
                        swap(&prevRow, &currRow)
                    }
                }
            } else {
                for y in 0...h {
                    if y < h {
                        currRow[0] = -1
                        currRow[w + 1] = -1
                        let row = y * w
                        for x in 0..<w {
                            let rawLbl = m[row + x]
                            currRow[x + 1] = rawLbl > 0 ? slotForLabel(UInt32(rawLbl)) : -1
                        }
                    } else {
                        for c in 0..<(w + 2) { currRow[c] = -1 }
                    }
                    for c in 0...w {
                        accumulateMarchingSquaresCell(prevRow[c], prevRow[c + 1], currRow[c], currRow[c + 1])
                    }
                    swap(&prevRow, &currRow)
                }
            }
        }

        // Pass 2: Optional Spotiflow spot counts (both object total and exact per-channel)
        // Uses nearest-pixel rounding matching RadialSymmetrySpotCaller's pixel-center convention.
        let chCount = bundle.channels.count
        var spotCounts: [Int]? = nil
        var chSpotCounts: [[Int]]? = nil
        if let spots {
            var sc = [Int](repeating: 0, count: objN)
            var perCh = Array(repeating: [Int](repeating: 0, count: objN), count: chCount)
            let channels = bundle.channels
            let maxX = Double(w) - 0.5
            let maxY = Double(h) - 0.5
            labels.withUnsafeBufferPointer { mbuf in
                guard let m = mbuf.baseAddress else { return }
                for sp in spots {
                    guard sp.xPx.isFinite, sp.yPx.isFinite,
                          sp.xPx >= -0.5, sp.xPx < maxX,
                          sp.yPx >= -0.5, sp.yPx < maxY else { continue }
                    let sx = Int(sp.xPx.rounded())
                    let sy = Int(sp.yPx.rounded())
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
        // in calibrated physical intensity space + flat CSR bucket scatter for 100% exact median at ANY object count.
        var offsets = [Int](repeating: 0, count: objN + 1)
        for slot in 0..<objN {
            offsets[slot + 1] = offsets[slot] + (geomByLabel[sortedLabels[slot]]?.count ?? 0)
        }
        let totalLabeledPx = offsets[objN]
        var flatSamples = [UInt16](repeating: 0, count: totalLabeledPx)
        var writeCursors = [Int](repeating: 0, count: objN)

        var chStatsByObj: [[MaskObjectChannelStat]] = Array(repeating: [], count: objN)
        for slot in 0..<objN { chStatsByObj[slot].reserveCapacity(chCount) }
        let explicitChannelIndices = Set(bundle.channels.map(\.index))

        for (cIdx, ch) in bundle.channels.enumerated() {
            let plane = (showRaw ? ch.rawPlane : nil) ?? ch.plane
            guard plane.width == w, plane.height == h, plane.pixels.count == pxCount else { continue }
            let cal = plane.intensityCalibration
            let calIsIdentity = cal.isIdentity
            let resolvedBGMean: Double? = {
                guard let bgMap = backgroundMeanByChannel else { return nil }
                if let v = bgMap[ch.index], v.isFinite { return v }
                if !explicitChannelIndices.contains(cIdx), let v = bgMap[cIdx], v.isFinite { return v }
                return nil
            }()

            var counts = [Int](repeating: 0, count: objN)
            var sums = [Double](repeating: 0, count: objN)
            var means = [Double](repeating: 0, count: objN)
            var m2s = [Double](repeating: 0, count: objN)
            var rawMins = [Int](repeating: Int.max, count: objN)
            var rawMaxs = [Int](repeating: Int.min, count: objN)
            var physMins = [Double](repeating: Double.infinity, count: objN)
            var physMaxs = [Double](repeating: -Double.infinity, count: objN)
            for slot in 0..<objN { writeCursors[slot] = offsets[slot] }

            labels.withUnsafeBufferPointer { mbuf in
                plane.pixels.withUnsafeBufferPointer { pbuf in
                    flatSamples.withUnsafeMutableBufferPointer { sbuf in
                        guard let m = mbuf.baseAddress, let p = pbuf.baseAddress, let sPtr = sbuf.baseAddress else { return }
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
                                    let iv = Int(v)
                                    let dv = calIsIdentity ? Double(v) : cal.physicalValue(forUInt16: v)
                                    let nextCount = counts[slot] + 1
                                    counts[slot] = nextCount
                                    sums[slot] += dv
                                    let delta = dv - means[slot]
                                    let updatedMean = means[slot] + delta / Double(nextCount)
                                    means[slot] = updatedMean
                                    m2s[slot] += delta * (dv - updatedMean)
                                    if iv < rawMins[slot] { rawMins[slot] = iv }
                                    if iv > rawMaxs[slot] { rawMaxs[slot] = iv }
                                    if dv < physMins[slot] { physMins[slot] = dv }
                                    if dv > physMaxs[slot] { physMaxs[slot] = dv }
                                    let cursor = writeCursors[slot]
                                    if cursor < offsets[slot + 1] {
                                        sPtr[cursor] = v
                                        writeCursors[slot] = cursor + 1
                                    }
                                }
                            }
                        } else {
                            for i in 0..<pxCount {
                                let rawLbl = m[i]
                                guard rawLbl > 0 else { continue }
                                let slot = slotForLabel(UInt32(rawLbl))
                                guard slot >= 0 else { continue }
                                let v = p[i]
                                let iv = Int(v)
                                let dv = calIsIdentity ? Double(v) : cal.physicalValue(forUInt16: v)
                                let nextCount = counts[slot] + 1
                                counts[slot] = nextCount
                                sums[slot] += dv
                                let delta = dv - means[slot]
                                let updatedMean = means[slot] + delta / Double(nextCount)
                                means[slot] = updatedMean
                                m2s[slot] += delta * (dv - updatedMean)
                                if iv < rawMins[slot] { rawMins[slot] = iv }
                                if iv > rawMaxs[slot] { rawMaxs[slot] = iv }
                                if dv < physMins[slot] { physMins[slot] = dv }
                                if dv > physMaxs[slot] { physMaxs[slot] = dv }
                                let cursor = writeCursors[slot]
                                if cursor < offsets[slot + 1] {
                                    sPtr[cursor] = v
                                    writeCursors[slot] = cursor + 1
                                }
                            }
                        }
                    }
                }
            }

            for slot in 0..<objN {
                let c = counts[slot]
                let mean = c > 0 ? means[slot] : 0.0
                let variance = c > 1 ? max(0.0, m2s[slot] / Double(c - 1)) : 0.0
                let start = offsets[slot]
                let written = writeCursors[slot] - start
                let med: Double
                if written > 0 {
                    flatSamples[start..<(start + written)].sort()
                    let mid = start + written / 2
                    if written % 2 == 1 {
                        med = calIsIdentity
                            ? Double(flatSamples[mid])
                            : cal.physicalValue(forUInt16: flatSamples[mid])
                    } else {
                        let a = calIsIdentity
                            ? Double(flatSamples[mid - 1])
                            : cal.physicalValue(forUInt16: flatSamples[mid - 1])
                        let b = calIsIdentity
                            ? Double(flatSamples[mid])
                            : cal.physicalValue(forUInt16: flatSamples[mid])
                        med = 0.5 * (a + b)
                    }
                } else {
                    med = 0.0
                }
                let rawIntDen = sums[slot]
                let intDen = pxAreaUm2.map { Double(c) * $0 * mean } ?? rawIntDen
                let minU16: UInt16 = (c > 0 && rawMins[slot] != Int.max) ? UInt16(clamping: rawMins[slot]) : 0
                let maxU16: UInt16 = (c > 0 && rawMaxs[slot] != Int.min) ? UInt16(clamping: rawMaxs[slot]) : 0
                let minP: Double = (c > 0 && physMins[slot].isFinite) ? physMins[slot] : 0.0
                let maxP: Double = (c > 0 && physMaxs[slot].isFinite) ? physMaxs[slot] : 0.0
                let corrMean: Double? = (c > 0) ? resolvedBGMean.map { mean - $0 } : nil
                let ctcfVal: Double? = (c > 0) ? resolvedBGMean.map { rawIntDen - Double(c) * $0 } : nil

                chStatsByObj[slot].append(MaskObjectChannelStat(
                    channelIndex: cIdx,
                    channelLabel: ch.label,
                    mean: mean,
                    stdDev: variance.squareRoot(),
                    median: med,
                    minValue: minU16,
                    maxValue: maxU16,
                    intDen: intDen,
                    rawIntDen: rawIntDen,
                    spotCount: chSpotCounts?[cIdx][slot],
                    minPhysical: minP,
                    maxPhysical: maxP,
                    backgroundMean: resolvedBGMean,
                    correctedMean: corrMean,
                    ctcf: ctcfVal
                ))
            }
        }

        var totalAreaPx = 0
        var results: [MaskObjectStat] = []
        results.reserveCapacity(objN)
        for (slot, lbl) in sortedLabels.enumerated() {
            guard let g = geomByLabel[lbl] else { continue }
            totalAreaPx += g.count
            let area = Double(g.count)
            let areaUm2 = pxAreaUm2.map { area * $0 }
            let perimPx = max(1e-6, perimPxBySlot[slot])
            let perimUm: Double? = hasPhys ? max(1e-9, perimUmBySlot[slot]) : nil
            let rawCirc: Double
            if let aUm = areaUm2, let pUm = perimUm {
                rawCirc = (4.0 * Double.pi * aUm) / (pUm * pUm)
            } else {
                rawCirc = (4.0 * Double.pi * area) / (perimPx * perimPx)
            }
            let circ = min(1.0, max(0.0, rawCirc))
            let winCode = g.majorityROICode
            let roiName: String? = (winCode > 0 && Int(winCode - 1) < scopeROIs.count)
                ? scopeROIs[Int(winCode - 1)].name
                : nil
            let bbox = CGRect(
                x: g.minX, y: g.minY,
                width: max(1, g.maxX - g.minX + 1),
                height: max(1, g.maxY - g.minY + 1)
            )
            let hasAssignedClass = cellClasses[lbl] != nil
            let resolvedCellClass: String? = cellClasses[lbl].map { cls in
                CellCounterClassSummary.resolvedClassName(forClass: cls, customClassNames: counterClassNames)
            }
            let isPredicted = hasAssignedClass && predictedCellIDs.contains(lbl)
            let classConfidence: Double? = isPredicted ? predictedCellConfidences[lbl] : nil
            let touchesBorder = g.touchesSpecialBorder || g.minX <= 0 || g.minY <= 0 || g.maxX >= w - 1 || g.maxY >= h - 1
            results.append(MaskObjectStat(
                id: lbl,
                layerName: layerName,
                roiName: roiName,
                areaPx: g.count,
                areaUm2: areaUm2,
                centroidX: g.sumX / area,
                centroidY: g.sumY / area,
                bbox: bbox,
                perimeterPx: perimPx,
                circularity: circ,
                spotCount: spotCounts?[slot],
                channels: chStatsByObj[slot],
                isFlagged: flaggedIDs.contains(lbl),
                perimeterUm: perimUm,
                cellClass: resolvedCellClass,
                touchesBorder: touchesBorder,
                isPredictedClass: isPredicted,
                cellClassConfidence: classConfidence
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
        let hasCellClass = summary.objects.contains { $0.cellClass != nil }
        let hasPredictions = summary.objects.contains { $0.isPredictedClass || $0.cellClassConfidence != nil }
        let hasCTCF = summary.objects.contains { $0.channels.contains { $0.ctcf != nil } }

        var header = ["Object_ID", "Mask_Layer"]
        if hasROI { header.append("ROI") }
        if hasFlagged { header.append("Flagged") }
        if hasCellClass { header.append("cell_class") }
        if hasPredictions {
            header.append("class_source")
            header.append("class_confidence")
        }
        header += ["Area_px", "Area_um2", "Centroid_X", "Centroid_Y", "Circularity"]
        if hasSpots { header.append("Spot_Count") }
        for lbl in summary.channelLabels {
            let safe = lbl.replacingOccurrences(of: " ", with: "_")
            header += ["\(safe)_Mean", "\(safe)_Median", "\(safe)_StdDev", "\(safe)_IntDen", "\(safe)_RawIntDen", "\(safe)_Max"]
            if hasCTCF {
                header += ["\(safe)_CorrMean", "\(safe)_CTCF"]
            }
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
            if hasCellClass { cols.append(obj.cellClass ?? "") }
            if hasPredictions {
                let srcStr: String = {
                    guard obj.cellClass != nil else { return "" }
                    return obj.isPredictedClass ? "predicted" : "manual"
                }()
                let confStr = obj.cellClassConfidence.map { fmt($0, "%.3f") } ?? (obj.cellClass != nil && !obj.isPredictedClass ? "1.000" : "")
                cols.append(srcStr)
                cols.append(confStr)
            }
            cols += [
                "\(obj.areaPx)",
                obj.areaUm2.map { fmt($0, "%.3f") } ?? "",
                fmt(obj.centroidX, "%.2f"),
                fmt(obj.centroidY, "%.2f"),
                fmt(obj.circularity, "%.3f"),
            ]
            if hasSpots { cols.append(obj.spotCount.map(String.init) ?? "") }
            for c in obj.channels {
                let maxStr = abs(c.maxPhysical - Double(c.maxValue)) > 1e-6
                    ? fmt(c.maxPhysical, "%.3f")
                    : "\(c.maxValue)"
                cols += [
                    fmt(c.mean, "%.2f"),
                    fmt(c.median, "%.1f"),
                    fmt(c.stdDev, "%.2f"),
                    fmt(c.intDen, "%.2f"),
                    fmt(c.rawIntDen, "%.0f"),
                    maxStr,
                ]
                if hasCTCF {
                    cols += [
                        c.correctedMean.map { fmt($0, "%.2f") } ?? "",
                        c.ctcf.map { fmt($0, "%.2f") } ?? "",
                    ]
                }
                if hasSpots {
                    cols.append(c.spotCount.map(String.init) ?? "")
                }
            }
            lines.append(cols.map(esc).joined(separator: delimiter))
        }
        return lines.joined(separator: "\n") + "\n"
    }
}
