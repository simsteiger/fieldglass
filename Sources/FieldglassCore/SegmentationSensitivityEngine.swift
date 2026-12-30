import CoreGraphics
import Foundation

// MARK: - Interactive Segmentation Comparison & Sensitivity Analysis
//
// Compares any two segmentation masks (`maskA` reference vs `maskB` alternative) in O(W×H):
//   - Harmonized 1:1 cell matching, splits, merges, unmatched objects (built on `MaskIdentityMatcher`)
//   - Exact linear-time 2D Euclidean distance transform for per-cell & median boundary displacement (px & µm)
//   - Spot / transcript cell-reassignment sensitivity in harmonized ID space
//   - Cell phenotype / class stability across matched cell pairs
// Every summary metric exposes the exact `Set<UInt32>` of affected Mask A cell IDs for 1-click GPU highlighting.

public enum SegmentationCellMatchStatus: String, Sendable, Equatable, CaseIterable {
    case matched = "Matched"
    case split = "Split"
    case merged = "Merged"
    case onlyInA = "Only in A"
}

public struct SegmentationCellSensitivityRow: Identifiable, Sendable, Equatable {
    public let id: UInt32
    public let status: SegmentationCellMatchStatus
    public let matchedIDsB: [UInt32]
    public let iou: Double
    public let areaPxA: Int
    public let areaPxB: Int
    public let areaDeltaPercent: Double?
    public let boundaryDisplacementPx: Double?
    public let boundaryDisplacementUm: Double?
    public let boundaryDisplacementP95Px: Double?
    public let boundaryDisplacementP95Um: Double?
    public let centroidX: Double
    public let centroidY: Double
    public let spotsA: Int
    public let spotsB: Int
    public let reassignedSpots: Int
    public let classA: Int?
    public let classB: Int?

    public var classChanged: Bool {
        guard let a = classA, let b = classB else { return false }
        return a != b
    }

    public init(
        id: UInt32,
        status: SegmentationCellMatchStatus,
        matchedIDsB: [UInt32],
        iou: Double,
        areaPxA: Int,
        areaPxB: Int,
        areaDeltaPercent: Double?,
        boundaryDisplacementPx: Double?,
        boundaryDisplacementUm: Double?,
        boundaryDisplacementP95Px: Double? = nil,
        boundaryDisplacementP95Um: Double? = nil,
        centroidX: Double,
        centroidY: Double,
        spotsA: Int,
        spotsB: Int,
        reassignedSpots: Int,
        classA: Int?,
        classB: Int?
    ) {
        self.id = id
        self.status = status
        self.matchedIDsB = matchedIDsB
        self.iou = iou
        self.areaPxA = areaPxA
        self.areaPxB = areaPxB
        self.areaDeltaPercent = areaDeltaPercent
        self.boundaryDisplacementPx = boundaryDisplacementPx
        self.boundaryDisplacementUm = boundaryDisplacementUm
        self.boundaryDisplacementP95Px = boundaryDisplacementP95Px
        self.boundaryDisplacementP95Um = boundaryDisplacementP95Um
        self.centroidX = centroidX
        self.centroidY = centroidY
        self.spotsA = spotsA
        self.spotsB = spotsB
        self.reassignedSpots = reassignedSpots
        self.classA = classA
        self.classB = classB
    }
}

public struct SegmentationSensitivityReport: Sendable, Equatable {
    public let layerAName: String
    public let layerBName: String
    public let width: Int
    public let height: Int
    public let minIoU: Double
    public let physicalSizeXUm: Double?
    public let physicalSizeYUm: Double?

    public let totalCellsA: Int
    public let totalCellsB: Int
    public let matchedCount: Int
    public let splitCount: Int
    public let mergedCount: Int
    public let unmatchedACount: Int
    public let unmatchedBCount: Int

    public let matchedIDsA: Set<UInt32>
    public let splitIDsA: Set<UInt32>
    public let mergedIDsA: Set<UInt32>
    public let unmatchedIDsA: Set<UInt32>
    public let unmatchedIDsB: Set<UInt32>

    public let medianIoU: Double
    public let medianBoundaryDisplacementPx: Double?
    public let medianBoundaryDisplacementUm: Double?
    public let medianBoundaryDisplacementP95Px: Double?
    public let medianBoundaryDisplacementP95Um: Double?
    public let restrictedBoundsApplied: Bool

    public let totalSpotsEvaluated: Int
    public let assignedSpotCount: Int
    public let reassignedSpotCount: Int
    public let swappedCellSpotCount: Int
    public let gainedSpotCount: Int
    public let lostSpotCount: Int
    public let spotAffectedCellIDsA: Set<UInt32>

    public let comparedClassCount: Int
    public let changedClassCount: Int
    public let changedClassCellIDsA: Set<UInt32>

    public let rows: [SegmentationCellSensitivityRow]
    public let elapsedMs: Double

    public var matchedPercentA: Double {
        totalCellsA > 0 ? (Double(matchedCount) / Double(totalCellsA)) * 100.0 : 0.0
    }

    public var splitPercentA: Double {
        totalCellsA > 0 ? (Double(splitCount) / Double(totalCellsA)) * 100.0 : 0.0
    }

    public var mergedPercentA: Double {
        totalCellsA > 0 ? (Double(mergedCount) / Double(totalCellsA)) * 100.0 : 0.0
    }

    public var unmatchedPercentA: Double {
        totalCellsA > 0 ? (Double(unmatchedACount) / Double(totalCellsA)) * 100.0 : 0.0
    }

    public var reassignedSpotPercent: Double? {
        guard assignedSpotCount > 0 else { return nil }
        return (Double(reassignedSpotCount) / Double(assignedSpotCount)) * 100.0
    }

    public var changedClassPercent: Double? {
        guard comparedClassCount > 0 else { return nil }
        return (Double(changedClassCount) / Double(comparedClassCount)) * 100.0
    }

    /// All Mask A cells exhibiting any topological, spot-assignment, or class discrepancy between Mask A and Mask B.
    public var allDiscrepantIDsA: Set<UInt32> {
        splitIDsA.union(mergedIDsA).union(unmatchedIDsA).union(spotAffectedCellIDsA).union(changedClassCellIDsA)
    }
}

public enum SegmentationSensitivityEngine {

    /// Compares `maskA` (reference) against `maskB` (alternative) in O(W×H) time, returning harmonized
    /// topology counts, exact boundary displacement, spot reassignment sensitivity, and class stability.
    public static func compare(
        maskA rawMaskA: MaskPlane,
        maskB rawMaskB: MaskPlane,
        layerAName: String,
        layerBName: String,
        excludedIDsA: Set<UInt32> = [],
        excludedIDsB: Set<UInt32> = [],
        spots: [SpotiflowSpot]? = nil,
        classesA: [UInt32: Int] = [:],
        classesB: [UInt32: Int] = [:],
        physicalSizeXUm: Double? = nil,
        physicalSizeYUm: Double? = nil,
        minIoU: Double = 0.15,
        restrictToActiveBoundsOfB: Bool = false,
        restrictRect: (minX: Int, minY: Int, maxX: Int, maxY: Int)? = nil,
        shouldCancel: (@Sendable () -> Bool)? = nil
    ) -> SegmentationSensitivityReport {
        let t0 = CFAbsoluteTimeGetCurrent()
        let w = rawMaskA.width
        let h = rawMaskA.height
        let count = w * h
        let calX: Double? = physicalSizeXUm.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }
        let calY: Double? = physicalSizeYUm.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil } ?? calX
        let effectiveMinIoU = minIoU.isFinite ? max(0.0, minIoU) : 0.15

        @inline(__always)
        func isCancelled() -> Bool {
            Task.isCancelled || (shouldCancel?() == true)
        }

        func makeEmptyReport() -> SegmentationSensitivityReport {
            SegmentationSensitivityReport(
                layerAName: layerAName, layerBName: layerBName,
                width: w, height: h, minIoU: effectiveMinIoU,
                physicalSizeXUm: calX, physicalSizeYUm: calY,
                totalCellsA: 0, totalCellsB: 0,
                matchedCount: 0, splitCount: 0, mergedCount: 0,
                unmatchedACount: 0, unmatchedBCount: 0,
                matchedIDsA: [], splitIDsA: [], mergedIDsA: [],
                unmatchedIDsA: [], unmatchedIDsB: [],
                medianIoU: 0.0,
                medianBoundaryDisplacementPx: nil, medianBoundaryDisplacementUm: nil,
                medianBoundaryDisplacementP95Px: nil, medianBoundaryDisplacementP95Um: nil,
                restrictedBoundsApplied: false,
                totalSpotsEvaluated: spots?.count ?? 0,
                assignedSpotCount: 0, reassignedSpotCount: 0,
                swappedCellSpotCount: 0, gainedSpotCount: 0, lostSpotCount: 0,
                spotAffectedCellIDsA: [],
                comparedClassCount: 0, changedClassCount: 0, changedClassCellIDsA: [],
                rows: [],
                elapsedMs: (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
            )
        }

        guard w > 0, h > 0,
              rawMaskB.width == w, rawMaskB.height == h,
              rawMaskA.labels.count == count, rawMaskB.labels.count == count,
              !isCancelled() else {
            return makeEmptyReport()
        }

        let maskB = excludedIDsB.isEmpty ? rawMaskB : rawMaskB.applyingExclusions(excludedIDsB)
        if isCancelled() { return makeEmptyReport() }

        // Optional ROI-bounds restriction: compute tight pixel bounding box of non-zero pixels in `maskB`
        // (or clamp explicit `restrictRect`) and exclude Mask A cells whose centroid falls outside.
        var effectiveBounds: (minX: Int, minY: Int, maxX: Int, maxY: Int)? = nil
        if let rect = restrictRect {
            let minX = max(0, rect.minX)
            let minY = max(0, rect.minY)
            let maxX = min(w - 1, rect.maxX)
            let maxY = min(h - 1, rect.maxY)
            if minX <= maxX && minY <= maxY {
                effectiveBounds = (minX: minX, minY: minY, maxX: maxX, maxY: maxY)
            }
        } else if restrictToActiveBoundsOfB {
            var bMinX = w
            var bMinY = h
            var bMaxX = -1
            var bMaxY = -1
            var abortedBounds = false
            maskB.labels.withUnsafeBufferPointer { bBuf in
                guard let bPtr = bBuf.baseAddress else { return }
                for y in 0..<h {
                    if (y & 63) == 0 && isCancelled() {
                        abortedBounds = true
                        return
                    }
                    let row = y * w
                    for x in 0..<w {
                        if bPtr[row + x] > 0 {
                            if x < bMinX { bMinX = x }
                            if x > bMaxX { bMaxX = x }
                            if y < bMinY { bMinY = y }
                            if y > bMaxY { bMaxY = y }
                        }
                    }
                }
            }
            if abortedBounds || isCancelled() { return makeEmptyReport() }
            if bMinX <= bMaxX && bMinY <= bMaxY {
                effectiveBounds = (minX: bMinX, minY: bMinY, maxX: bMaxX, maxY: bMaxY)
            }
        }

        let restrictedBoundsApplied = (effectiveBounds != nil)
        let maskA: MaskPlane
        if let bounds = effectiveBounds {
            var rawMaxA: UInt32 = 0
            rawMaskA.labels.withUnsafeBufferPointer { buf in
                guard let p = buf.baseAddress else { return }
                for i in 0..<buf.count {
                    let v = p[i]
                    if v > rawMaxA { rawMaxA = v }
                }
            }
            let denseLimitBounds: UInt32 = 131_072
            let useDenseBoundsA = rawMaxA > 0 && rawMaxA <= denseLimitBounds
            var preAreaDense = useDenseBoundsA ? [Int](repeating: 0, count: Int(rawMaxA) + 1) : []
            var preSumXDense = useDenseBoundsA ? [Double](repeating: 0.0, count: Int(rawMaxA) + 1) : []
            var preSumYDense = useDenseBoundsA ? [Double](repeating: 0.0, count: Int(rawMaxA) + 1) : []
            var preAreaDict: [UInt32: Int] = [:]
            var preSumXDict: [UInt32: Double] = [:]
            var preSumYDict: [UInt32: Double] = [:]
            var abortedPreA = false
            let hasExclA = !excludedIDsA.isEmpty

            rawMaskA.labels.withUnsafeBufferPointer { aBuf in
                guard let aPtr = aBuf.baseAddress else { return }
                for y in 0..<h {
                    if (y & 63) == 0 && isCancelled() {
                        abortedPreA = true
                        return
                    }
                    let row = y * w
                    let yd = Double(y)
                    for x in 0..<w {
                        let idA = aPtr[row + x]
                        guard idA > 0 else { continue }
                        if hasExclA && excludedIDsA.contains(idA) { continue }
                        if useDenseBoundsA {
                            let ia = Int(idA)
                            preAreaDense[ia] &+= 1
                            preSumXDense[ia] += Double(x)
                            preSumYDense[ia] += yd
                        } else {
                            preAreaDict[idA, default: 0] += 1
                            preSumXDict[idA, default: 0.0] += Double(x)
                            preSumYDict[idA, default: 0.0] += yd
                        }
                    }
                }
            }
            if abortedPreA || isCancelled() { return makeEmptyReport() }

            let minXd = Double(bounds.minX)
            let maxXd = Double(bounds.maxX)
            let minYd = Double(bounds.minY)
            let maxYd = Double(bounds.maxY)
            var combinedExcludedA = excludedIDsA
            if useDenseBoundsA {
                for id in 1...Int(rawMaxA) {
                    let c = preAreaDense[id]
                    guard c > 0 else { continue }
                    let cx = preSumXDense[id] / Double(c)
                    let cy = preSumYDense[id] / Double(c)
                    if cx < minXd || cx > maxXd || cy < minYd || cy > maxYd {
                        combinedExcludedA.insert(UInt32(id))
                    }
                }
            } else {
                for (idA, c) in preAreaDict where c > 0 {
                    let cx = (preSumXDict[idA] ?? 0.0) / Double(c)
                    let cy = (preSumYDict[idA] ?? 0.0) / Double(c)
                    if cx < minXd || cx > maxXd || cy < minYd || cy > maxYd {
                        combinedExcludedA.insert(idA)
                    }
                }
            }
            maskA = combinedExcludedA.isEmpty ? rawMaskA : rawMaskA.applyingExclusions(combinedExcludedA)
            if isCancelled() { return makeEmptyReport() }
        } else {
            maskA = excludedIDsA.isEmpty ? rawMaskA : rawMaskA.applyingExclusions(excludedIDsA)
            if isCancelled() { return makeEmptyReport() }
        }

        // 1. Single O(W×H) pass accumulating per-cell areas, centroids, overlaps, and boundary masks.
        //    Uses direct dense arrays when max label ID <= 131,072 (10× faster than Dictionary hashing
        //    per foreground pixel) with exact Dictionary fallback for arbitrary 32-bit label IDs.
        var maxA: UInt32 = 0
        var maxB: UInt32 = 0
        maskA.labels.withUnsafeBufferPointer { buf in
            guard let p = buf.baseAddress else { return }
            for i in 0..<buf.count { let v = p[i]; if v > maxA { maxA = v } }
        }
        maskB.labels.withUnsafeBufferPointer { buf in
            guard let p = buf.baseAddress else { return }
            for i in 0..<buf.count { let v = p[i]; if v > maxB { maxB = v } }
        }

        var areaA: [UInt32: Int] = [:]
        var areaB: [UInt32: Int] = [:]
        var sumXA: [UInt32: Double] = [:]
        var sumYA: [UInt32: Double] = [:]
        var overlaps: [UInt64: Int] = [:]
        let reserveHint = max(16, min(count / 16, max(maskA.uniqueCellCount, maskB.uniqueCellCount)))
        areaA.reserveCapacity(reserveHint)
        areaB.reserveCapacity(reserveHint)
        sumXA.reserveCapacity(reserveHint)
        sumYA.reserveCapacity(reserveHint)
        overlaps.reserveCapacity(reserveHint * 2)

        var boundaryMaskA = [UInt8](repeating: 0, count: count)
        var boundaryMaskB = [UInt8](repeating: 0, count: count)
        var hasAnyBoundaryB = false

        let denseLimit: UInt32 = 131_072
        let useDenseA = maxA > 0 && maxA <= denseLimit
        let useDenseB = maxB > 0 && maxB <= denseLimit
        var denseAreaA = useDenseA ? [Int](repeating: 0, count: Int(maxA) + 1) : []
        var denseSumXA = useDenseA ? [Double](repeating: 0.0, count: Int(maxA) + 1) : []
        var denseSumYA = useDenseA ? [Double](repeating: 0.0, count: Int(maxA) + 1) : []
        var denseAreaB = useDenseB ? [Int](repeating: 0, count: Int(maxB) + 1) : []

        var abortedPass1 = false
        maskA.labels.withUnsafeBufferPointer { aBuf in
            maskB.labels.withUnsafeBufferPointer { bBuf in
                boundaryMaskA.withUnsafeMutableBufferPointer { baBuf in
                    boundaryMaskB.withUnsafeMutableBufferPointer { bbBuf in
                        guard let aPtr = aBuf.baseAddress,
                              let bPtr = bBuf.baseAddress,
                              let baPtr = baBuf.baseAddress,
                              let bbPtr = bbBuf.baseAddress else { return }
                        var lastOverlapKey: UInt64 = 0
                        var lastOverlapRun: Int = 0
                        for y in 0..<h {
                            if (y & 63) == 0 && isCancelled() {
                                abortedPass1 = true
                                break
                            }
                            let row = y * w
                            let yd = Double(y)
                            let yEdge = (y == 0 || y + 1 == h)
                            for x in 0..<w {
                                let idx = row + x
                                let idA = aPtr[idx]
                                let idB = bPtr[idx]
                                if idA > 0 {
                                    if useDenseA {
                                        let ia = Int(idA)
                                        denseAreaA[ia] &+= 1
                                        denseSumXA[ia] += Double(x)
                                        denseSumYA[ia] += yd
                                    } else {
                                        areaA[idA, default: 0] += 1
                                        sumXA[idA, default: 0.0] += Double(x)
                                        sumYA[idA, default: 0.0] += yd
                                    }
                                    let isEdgeA = (x == 0 || yEdge || x + 1 == w)
                                        || aPtr[idx - 1] != idA || aPtr[idx + 1] != idA
                                        || aPtr[idx - w] != idA || aPtr[idx + w] != idA
                                    if isEdgeA { baPtr[idx] = 1 }
                                }
                                if idB > 0 {
                                    if useDenseB {
                                        denseAreaB[Int(idB)] &+= 1
                                    } else {
                                        areaB[idB, default: 0] += 1
                                    }
                                    let isEdgeB = (x == 0 || yEdge || x + 1 == w)
                                        || bPtr[idx - 1] != idB || bPtr[idx + 1] != idB
                                        || bPtr[idx - w] != idB || bPtr[idx + w] != idB
                                    if isEdgeB {
                                        bbPtr[idx] = 1
                                        hasAnyBoundaryB = true
                                    }
                                }
                                if idA > 0 && idB > 0 {
                                    let key = (UInt64(idA) << 32) | UInt64(idB)
                                    if key == lastOverlapKey {
                                        lastOverlapRun &+= 1
                                    } else {
                                        if lastOverlapRun > 0 {
                                            overlaps[lastOverlapKey, default: 0] &+= lastOverlapRun
                                        }
                                        lastOverlapKey = key
                                        lastOverlapRun = 1
                                    }
                                }
                            }
                        }
                        if !abortedPass1 && lastOverlapRun > 0 {
                            overlaps[lastOverlapKey, default: 0] &+= lastOverlapRun
                        }
                    }
                }
            }
        }
        if abortedPass1 || isCancelled() { return makeEmptyReport() }
        if useDenseA {
            for id in 1...Int(maxA) {
                let c = denseAreaA[id]
                if c > 0 {
                    let u = UInt32(id)
                    areaA[u] = c
                    sumXA[u] = denseSumXA[id]
                    sumYA[u] = denseSumYA[id]
                }
            }
        }
        if useDenseB {
            for id in 1...Int(maxB) {
                let c = denseAreaB[id]
                if c > 0 {
                    areaB[UInt32(id)] = c
                }
            }
        }

        // 2. Harmonize cell identities via MaskIdentityMatcher and build candidate split/merge sets at >=20% fractional overlap.
        if isCancelled() { return makeEmptyReport() }
        let harmonization = MaskIdentityMatcher.harmonize(maskA: maskA, maskB: maskB, minIoU: effectiveMinIoU)
        if isCancelled() { return makeEmptyReport() }

        var sigBsByA: [UInt32: [(idB: UInt32, shared: Int, iou: Double)]] = [:]
        var sigAsByB: [UInt32: [UInt32]] = [:]
        var bestIoUByA: [UInt32: Double] = [:]
        var bestBByA: [UInt32: UInt32] = [:]

        // Reverse canonical lookup for exact 1:1 matched pairs (idA -> original idB).
        var matchedBForA: [UInt32: UInt32] = [:]
        matchedBForA.reserveCapacity(harmonization.matchedPairs)
        for (idB, canonicalA) in harmonization.bToCanonicalA {
            if areaA[canonicalA] != nil {
                matchedBForA[canonicalA] = idB
            }
        }

        for (key, shared) in overlaps where shared > 0 {
            let idA = UInt32(key >> 32)
            let idB = UInt32(key & 0xFFFF_FFFF)
            let pxA = areaA[idA] ?? shared
            let pxB = areaB[idB] ?? shared
            let unionPx = pxA + pxB - shared
            let iou = unionPx > 0 ? Double(shared) / Double(unionPx) : 0.0
            if iou > (bestIoUByA[idA] ?? -1.0) {
                bestIoUByA[idA] = iou
                bestBByA[idA] = idB
            }
            if Double(shared) >= 0.20 * Double(pxB) {
                sigBsByA[idA, default: []].append((idB, shared, iou))
            }
            if Double(shared) >= 0.20 * Double(pxA) {
                sigAsByB[idB, default: []].append(idA)
            }
        }

        var rawSplitIDsA = Set<UInt32>()
        for (idA, bs) in sigBsByA where bs.count >= 2 {
            rawSplitIDsA.insert(idA)
        }
        var rawMergedIDsA = Set<UInt32>()
        var mergedGroupBForA: [UInt32: UInt32] = [:]
        for (idB, aList) in sigAsByB where aList.count >= 2 {
            for idA in aList {
                rawMergedIDsA.insert(idA)
                if mergedGroupBForA[idA] == nil { mergedGroupBForA[idA] = idB }
            }
        }

        // 3. Exact linear-time 2D Euclidean distance transform from Mask B boundaries to measure
        //    per-cell mean & P95 boundary displacement (in px and anisotropic-aware µm) on matched & overlapping cells.
        if isCancelled() { return makeEmptyReport() }
        var dispSumPxByA: [UInt32: Double] = [:]
        var dispSumUmByA: [UInt32: Double] = [:]
        var dispCountByA: [UInt32: Int] = [:]
        var dispValuesPxByA: [UInt32: [Float]] = [:]
        var dispValuesUmByA: [UInt32: [Float]] = [:]
        var usedAnisotropicUm = false
        let dispReserveHint = matchedBForA.count + rawSplitIDsA.count + rawMergedIDsA.count
        dispValuesPxByA.reserveCapacity(dispReserveHint)
        if hasAnyBoundaryB && !areaA.isEmpty {
            guard let distPx = euclideanDistanceTransform2D(
                seedMask: boundaryMaskB,
                width: w,
                height: h,
                scaleX: 1.0,
                scaleY: 1.0,
                shouldCancel: shouldCancel
            ) else {
                return makeEmptyReport()
            }
            var distUm: [Float]? = nil
            if let sx = calX, let sy = calY, abs(sx - sy) >= 1e-9 {
                // Isotropic calibration multiplies distPx by sx without running a second EDT.
                guard let computedUm = euclideanDistanceTransform2D(
                    seedMask: boundaryMaskB,
                    width: w,
                    height: h,
                    scaleX: sx,
                    scaleY: sy,
                    shouldCancel: shouldCancel
                ) else {
                    return makeEmptyReport()
                }
                distUm = computedUm
                usedAnisotropicUm = true
                dispValuesUmByA.reserveCapacity(dispReserveHint)
            }
            if isCancelled() { return makeEmptyReport() }

            maskA.labels.withUnsafeBufferPointer { aBuf in
                boundaryMaskA.withUnsafeBufferPointer { baBuf in
                    distPx.withUnsafeBufferPointer { dBuf in
                        guard let aPtr = aBuf.baseAddress,
                              let baPtr = baBuf.baseAddress,
                              let dPtr = dBuf.baseAddress else { return }
                        for i in 0..<count where baPtr[i] != 0 {
                            let idA = aPtr[i]
                            guard idA > 0,
                                  matchedBForA[idA] != nil || rawSplitIDsA.contains(idA) || rawMergedIDsA.contains(idA) else { continue }
                            let rawDp = dPtr[i]
                            let dp = Double(rawDp)
                            guard dp.isFinite else { continue }
                            dispSumPxByA[idA, default: 0.0] += dp
                            dispCountByA[idA, default: 0] += 1
                            dispValuesPxByA[idA, default: []].append(rawDp)
                            if let dUm = distUm {
                                let rawUm = dUm[i]
                                if rawUm.isFinite {
                                    dispSumUmByA[idA, default: 0.0] += Double(rawUm)
                                    dispValuesUmByA[idA, default: []].append(rawUm)
                                }
                            } else if let sx = calX {
                                dispSumUmByA[idA, default: 0.0] += dp * sx
                            }
                        }
                    }
                }
            }
        }
        if isCancelled() { return makeEmptyReport() }

        // 4. Spot / transcript assignment sensitivity in harmonized canonical cell-ID space.
        var spotsAByCell: [UInt32: Int] = [:]
        var spotsBByCellA: [UInt32: Int] = [:]
        var reassignedSpotsByCellA: [UInt32: Int] = [:]
        var spotAffectedCellIDsA = Set<UInt32>()
        var totalSpotsEvaluated = 0
        var assignedSpotCount = 0
        var reassignedSpotCount = 0
        var swappedCellSpotCount = 0
        var gainedSpotCount = 0
        var lostSpotCount = 0

        if let spots, !spots.isEmpty {
            let harmB = harmonization.harmonizedMaskB.labels
            let labelsA = maskA.labels
            let maxX = Double(w) - 0.5
            let maxY = Double(h) - 0.5
            for sp in spots {
                guard sp.xPx.isFinite, sp.yPx.isFinite,
                      sp.xPx >= -0.5, sp.xPx < maxX,
                      sp.yPx >= -0.5, sp.yPx < maxY else { continue }
                let px = Int(sp.xPx.rounded())
                let py = Int(sp.yPx.rounded())
                guard px >= 0, py >= 0, px < w, py < h else { continue }
                totalSpotsEvaluated += 1
                let idx = py * w + px
                let cA = labelsA[idx]
                let cB = harmB[idx]
                if cA > 0 { spotsAByCell[cA, default: 0] += 1 }
                if cB > 0 && areaA[cB] != nil { spotsBByCellA[cB, default: 0] += 1 }
                guard cA > 0 || cB > 0 else { continue }
                assignedSpotCount += 1
                if cA != cB {
                    reassignedSpotCount += 1
                    if cA > 0 && cB > 0 {
                        swappedCellSpotCount += 1
                    } else if cA == 0 && cB > 0 {
                        gainedSpotCount += 1
                    } else {
                        lostSpotCount += 1
                    }
                    if cA > 0 {
                        reassignedSpotsByCellA[cA, default: 0] += 1
                        spotAffectedCellIDsA.insert(cA)
                    }
                    if cB > 0 && areaA[cB] != nil && cB != cA {
                        reassignedSpotsByCellA[cB, default: 0] += 1
                        spotAffectedCellIDsA.insert(cB)
                    }
                }
            }
        }
        if isCancelled() { return makeEmptyReport() }

        // 5. Build per-cell drilldown rows and derive the strict exclusive topology partition,
        //    class stability sets, median IoU, and median boundary displacement directly from `rows`
        //    so every summary card, canvas highlight, and table filter uses the exact same ID set.
        var matchedIDsA = Set<UInt32>()
        var splitIDsA = Set<UInt32>()
        var mergedIDsA = Set<UInt32>()
        var unmatchedIDsA = Set<UInt32>()
        var linkedIDsB = Set<UInt32>()
        matchedIDsA.reserveCapacity(matchedBForA.count)
        linkedIDsB.reserveCapacity(areaB.count)

        var comparedClassCount = 0
        var changedClassCount = 0
        var changedClassCellIDsA = Set<UInt32>()

        var matchedIoUValues: [Double] = []
        var matchedDispPxValues: [Double] = []
        var matchedDispUmValues: [Double] = []
        var matchedDispP95PxValues: [Double] = []
        var matchedDispP95UmValues: [Double] = []
        matchedIoUValues.reserveCapacity(matchedBForA.count)
        matchedDispPxValues.reserveCapacity(matchedBForA.count)
        matchedDispUmValues.reserveCapacity(matchedBForA.count)
        matchedDispP95PxValues.reserveCapacity(matchedBForA.count)
        matchedDispP95UmValues.reserveCapacity(matchedBForA.count)

        let sortedIDsA = areaA.keys.sorted()
        var rows: [SegmentationCellSensitivityRow] = []
        rows.reserveCapacity(sortedIDsA.count)

        for idA in sortedIDsA {
            let pxA = areaA[idA] ?? 0
            let cx = pxA > 0 ? (sumXA[idA] ?? 0.0) / Double(pxA) : 0.0
            let cy = pxA > 0 ? (sumYA[idA] ?? 0.0) / Double(pxA) : 0.0

            let status: SegmentationCellMatchStatus
            let linkedBs: [UInt32]
            let pxB: Int
            let rowIoU: Double
            let classBVal: Int?

            if rawSplitIDsA.contains(idA) {
                status = .split
                let bs = (sigBsByA[idA] ?? []).sorted { $0.shared > $1.shared }
                linkedBs = bs.map(\.idB)
                pxB = linkedBs.reduce(0) { $0 + (areaB[$1] ?? 0) }
                rowIoU = bestIoUByA[idA] ?? 0.0
                classBVal = matchedBForA[idA].flatMap { classesB[$0] }
                splitIDsA.insert(idA)
            } else if rawMergedIDsA.contains(idA) {
                status = .merged
                let bID = matchedBForA[idA] ?? mergedGroupBForA[idA] ?? bestBByA[idA]
                linkedBs = bID.map { [$0] } ?? []
                pxB = bID.flatMap { areaB[$0] } ?? 0
                rowIoU = bestIoUByA[idA] ?? 0.0
                classBVal = bID.flatMap { classesB[$0] }
                mergedIDsA.insert(idA)
            } else if let bID = matchedBForA[idA] {
                status = .matched
                linkedBs = [bID]
                pxB = areaB[bID] ?? 0
                let key = (UInt64(idA) << 32) | UInt64(bID)
                let shared = overlaps[key] ?? 0
                let unionPx = pxA + pxB - shared
                rowIoU = unionPx > 0 ? Double(shared) / Double(unionPx) : 0.0
                classBVal = classesB[bID]
                matchedIDsA.insert(idA)
                matchedIoUValues.append(rowIoU)
            } else {
                status = .onlyInA
                linkedBs = []
                pxB = 0
                rowIoU = bestIoUByA[idA] ?? 0.0
                classBVal = nil
                unmatchedIDsA.insert(idA)
            }

            for bID in linkedBs {
                linkedIDsB.insert(bID)
            }

            let classAVal = classesA[idA]
            if let cA = classAVal, let cB = classBVal {
                comparedClassCount += 1
                if cA != cB {
                    changedClassCount += 1
                    changedClassCellIDsA.insert(idA)
                }
            }

            let areaDeltaPct: Double? = (pxA > 0 && pxB > 0)
                ? ((Double(pxB - pxA) / Double(pxA)) * 100.0)
                : nil

            let cellDispPx: Double? = {
                guard let c = dispCountByA[idA], c > 0, let s = dispSumPxByA[idA] else { return nil }
                return s / Double(c)
            }()
            let cellDispUm: Double? = {
                guard calX != nil, let c = dispCountByA[idA], c > 0, let s = dispSumUmByA[idA] else { return nil }
                return s / Double(c)
            }()
            let cellDispP95Px: Double? = dispValuesPxByA[idA].flatMap { Self.percentile(of: $0, q: 0.95) }
            let cellDispP95Um: Double? = {
                guard let sx = calX else { return nil }
                if usedAnisotropicUm {
                    return dispValuesUmByA[idA].flatMap { Self.percentile(of: $0, q: 0.95) }
                }
                return cellDispP95Px.map { $0 * sx }
            }()
            if status == .matched, let dp = cellDispPx {
                matchedDispPxValues.append(dp)
                if let du = cellDispUm { matchedDispUmValues.append(du) }
            }
            if status == .matched, let p95Px = cellDispP95Px {
                matchedDispP95PxValues.append(p95Px)
                if let p95Um = cellDispP95Um { matchedDispP95UmValues.append(p95Um) }
            }

            rows.append(SegmentationCellSensitivityRow(
                id: idA,
                status: status,
                matchedIDsB: linkedBs,
                iou: rowIoU,
                areaPxA: pxA,
                areaPxB: pxB,
                areaDeltaPercent: areaDeltaPct,
                boundaryDisplacementPx: cellDispPx,
                boundaryDisplacementUm: cellDispUm,
                boundaryDisplacementP95Px: cellDispP95Px,
                boundaryDisplacementP95Um: cellDispP95Um,
                centroidX: cx,
                centroidY: cy,
                spotsA: spotsAByCell[idA] ?? 0,
                spotsB: spotsBByCellA[idA] ?? 0,
                reassignedSpots: reassignedSpotsByCellA[idA] ?? 0,
                classA: classAVal,
                classB: classBVal
            ))
        }

        // B-only objects are those not matched or linked via a split/merge in Mask A.
        for idB in matchedBForA.values { linkedIDsB.insert(idB) }
        var unmatchedIDsB = Set<UInt32>()
        for idB in areaB.keys where !linkedIDsB.contains(idB) {
            unmatchedIDsB.insert(idB)
        }

        let finalMedianIoU = median(of: matchedIoUValues) ?? 0.0
        let medianDispPx = median(of: matchedDispPxValues)
        let medianDispUm = median(of: matchedDispUmValues)
        let medianDispP95Px = median(of: matchedDispP95PxValues)
        let medianDispP95Um = median(of: matchedDispP95UmValues)

        return SegmentationSensitivityReport(
            layerAName: layerAName,
            layerBName: layerBName,
            width: w,
            height: h,
            minIoU: effectiveMinIoU,
            physicalSizeXUm: calX,
            physicalSizeYUm: calY,
            totalCellsA: areaA.count,
            totalCellsB: areaB.count,
            matchedCount: matchedIDsA.count,
            splitCount: splitIDsA.count,
            mergedCount: mergedIDsA.count,
            unmatchedACount: unmatchedIDsA.count,
            unmatchedBCount: unmatchedIDsB.count,
            matchedIDsA: matchedIDsA,
            splitIDsA: splitIDsA,
            mergedIDsA: mergedIDsA,
            unmatchedIDsA: unmatchedIDsA,
            unmatchedIDsB: unmatchedIDsB,
            medianIoU: finalMedianIoU,
            medianBoundaryDisplacementPx: medianDispPx,
            medianBoundaryDisplacementUm: medianDispUm,
            medianBoundaryDisplacementP95Px: medianDispP95Px,
            medianBoundaryDisplacementP95Um: medianDispP95Um,
            restrictedBoundsApplied: restrictedBoundsApplied,
            totalSpotsEvaluated: totalSpotsEvaluated,
            assignedSpotCount: assignedSpotCount,
            reassignedSpotCount: reassignedSpotCount,
            swappedCellSpotCount: swappedCellSpotCount,
            gainedSpotCount: gainedSpotCount,
            lostSpotCount: lostSpotCount,
            spotAffectedCellIDsA: spotAffectedCellIDsA,
            comparedClassCount: comparedClassCount,
            changedClassCount: changedClassCount,
            changedClassCellIDsA: changedClassCellIDsA,
            rows: rows,
            elapsedMs: (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
        )
    }

    /// Formats the per-cell sensitivity comparison table as CSV or TSV for R / Python / Prism.
    /// Pass `rowsOverride` to export a filtered/sorted table view in exact display order.
    public static func formatTable(
        _ report: SegmentationSensitivityReport,
        classNames: [Int: String] = [:],
        delimiter: String = "\t",
        rowsOverride: [SegmentationCellSensitivityRow]? = nil,
        activeFilterLabel: String? = nil
    ) -> String {
        func escape(_ raw: String) -> String {
            if delimiter == "," {
                if raw.contains(",") || raw.contains("\"") || raw.contains("\n") || raw.contains("\r") {
                    return "\"\(raw.replacingOccurrences(of: "\"", with: "\"\""))\""
                }
                return raw
            }
            return raw
                .replacingOccurrences(of: delimiter, with: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "\r", with: " ")
        }
        let targetRows = rowsOverride ?? report.rows
        let hasCal = report.physicalSizeXUm != nil
        let hasSpots = report.assignedSpotCount > 0
        let hasClasses = report.comparedClassCount > 0
        let normalizedFilter: String? = {
            guard let raw = activeFilterLabel?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty else { return nil }
            return raw
        }()

        var headers = [
            "Cell_ID_A", "Status", "Matched_IDs_B", "IoU",
            "Area_A_px", "Area_B_px", "Area_Delta_Pct",
            "Boundary_Disp_px", "Boundary_P95_px",
        ]
        if hasCal {
            headers.append(contentsOf: ["Boundary_Disp_um", "Boundary_P95_um"])
        }
        headers.append(contentsOf: ["Centroid_X", "Centroid_Y"])
        if hasSpots { headers.append(contentsOf: ["Spots_A", "Spots_B", "Reassigned_Spots"]) }
        if hasClasses { headers.append(contentsOf: ["Class_A", "Class_B", "Class_Changed"]) }
        headers.append(contentsOf: ["Layer_A", "Layer_B", "Min_IoU"])
        if normalizedFilter != nil { headers.append("Filter") }

        let escapedLayerA = escape(report.layerAName)
        let escapedLayerB = escape(report.layerBName)
        let minIoUStr = String(format: "%.2f", report.minIoU)
        let escapedFilter = normalizedFilter.map(escape)

        var lines = [headers.joined(separator: delimiter)]
        lines.reserveCapacity(targetRows.count + 1)

        for row in targetRows {
            let bIDs = row.matchedIDsB.map(String.init).joined(separator: ";")
            var cols = [
                String(row.id),
                escape(row.status.rawValue),
                escape(bIDs),
                String(format: "%.4f", row.iou),
                String(row.areaPxA),
                String(row.areaPxB),
                row.areaDeltaPercent.map { String(format: "%.2f", $0) } ?? "",
                row.boundaryDisplacementPx.map { String(format: "%.3f", $0) } ?? "",
                row.boundaryDisplacementP95Px.map { String(format: "%.3f", $0) } ?? "",
            ]
            if hasCal {
                cols.append(row.boundaryDisplacementUm.map { String(format: "%.4f", $0) } ?? "")
                cols.append(row.boundaryDisplacementP95Um.map { String(format: "%.4f", $0) } ?? "")
            }
            cols.append(String(format: "%.2f", row.centroidX))
            cols.append(String(format: "%.2f", row.centroidY))
            if hasSpots {
                cols.append(String(row.spotsA))
                cols.append(String(row.spotsB))
                cols.append(String(row.reassignedSpots))
            }
            if hasClasses {
                let nameA = row.classA.map { classNames[$0] ?? "Class \($0)" } ?? ""
                let nameB = row.classB.map { classNames[$0] ?? "Class \($0)" } ?? ""
                cols.append(escape(nameA))
                cols.append(escape(nameB))
                cols.append((row.classA != nil && row.classB != nil) ? (row.classChanged ? "1" : "0") : "")
            }
            cols.append(escapedLayerA)
            cols.append(escapedLayerB)
            cols.append(minIoUStr)
            if let escapedFilter {
                cols.append(escapedFilter)
            }
            lines.append(cols.joined(separator: delimiter))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    // MARK: - Exact Linear-Time 2D Squared Euclidean Distance Transform (Felzenszwalb & Huttenlocher, 2012)

    private static func median(of values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let mid = sorted.count / 2
        if sorted.count % 2 == 1 { return sorted[mid] }
        return 0.5 * (sorted[mid - 1] + sorted[mid])
    }

    private static func percentile(of values: [Float], q: Double) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        if sorted.count == 1 { return Double(sorted[0]) }
        let clampedQ = min(max(q, 0.0), 1.0)
        let pos = clampedQ * Double(sorted.count - 1)
        let lo = Int(floor(pos))
        let hi = min(sorted.count - 1, lo + 1)
        let frac = pos - Double(lo)
        return Double(sorted[lo]) * (1.0 - frac) + Double(sorted[hi]) * frac
    }

    /// Computes exact Euclidean distance from every pixel to the nearest non-zero pixel in `seedMask`
    /// in O(W×H) time with optional anisotropic `(scaleX, scaleY)` spacing.
    /// Returns `nil` when cancelled mid-pass.
    private static func euclideanDistanceTransform2D(
        seedMask: [UInt8],
        width w: Int,
        height h: Int,
        scaleX: Double,
        scaleY: Double,
        shouldCancel: (@Sendable () -> Bool)? = nil
    ) -> [Float]? {
        @inline(__always)
        func isCancelled() -> Bool {
            Task.isCancelled || (shouldCancel?() == true)
        }

        let count = w * h
        let inf: Double = 1.0e20
        let sx2 = scaleX * scaleX
        let sy2 = scaleY * scaleY
        let maxDim = max(w, h)

        // Store intermediate column-pass squared distances in Float (4 B/px vs 8 B/px) to halve peak RAM;
        // 1D parabola envelopes `f` and `z` remain Double for exact intersection precision.
        var colPass = [Float](repeating: Float.infinity, count: count)
        var f = [Double](repeating: inf, count: maxDim)
        var v = [Int](repeating: 0, count: maxDim)
        var z = [Double](repeating: 0.0, count: maxDim + 1)
        var out = [Float](repeating: Float.infinity, count: count)
        var aborted = false

        seedMask.withUnsafeBufferPointer { sBuf in
            colPass.withUnsafeMutableBufferPointer { colBuf in
                f.withUnsafeMutableBufferPointer { fBuf in
                    v.withUnsafeMutableBufferPointer { vBuf in
                        z.withUnsafeMutableBufferPointer { zBuf in
                            out.withUnsafeMutableBufferPointer { outBuf in
                                guard let sPtr = sBuf.baseAddress,
                                      let colPtr = colBuf.baseAddress,
                                      let fPtr = fBuf.baseAddress,
                                      let vPtr = vBuf.baseAddress,
                                      let zPtr = zBuf.baseAddress,
                                      let outPtr = outBuf.baseAddress else { return }

                                // Pass 1: 1D lower envelope along columns (Y axis)
                                for x in 0..<w {
                                    if (x & 63) == 0 && isCancelled() {
                                        aborted = true
                                        return
                                    }
                                    var hasSeed = false
                                    var idx = x
                                    for y in 0..<h {
                                        if sPtr[idx] != 0 {
                                            fPtr[y] = 0.0
                                            hasSeed = true
                                        } else {
                                            fPtr[y] = inf
                                        }
                                        idx += w
                                    }
                                    if !hasSeed { continue }
                                    let k = buildParabolaEnvelope(fPtr: fPtr, n: h, stepSq: sy2, vPtr: vPtr, zPtr: zPtr)
                                    if k < 0 { continue }
                                    var cursor = 0
                                    idx = x
                                    for q in 0..<h {
                                        let qd = Double(q)
                                        while zPtr[cursor + 1] < qd { cursor += 1 }
                                        let vc = vPtr[cursor]
                                        let diff = qd - Double(vc)
                                        let d2 = sy2 * diff * diff + fPtr[vc]
                                        colPtr[idx] = d2 < 1.0e19 ? Float(d2) : Float.infinity
                                        idx += w
                                    }
                                }

                                // Pass 2: 1D lower envelope along rows (X axis), then sqrt
                                for y in 0..<h {
                                    if (y & 63) == 0 && isCancelled() {
                                        aborted = true
                                        return
                                    }
                                    let row = y * w
                                    var hasFinite = false
                                    for x in 0..<w {
                                        let raw = colPtr[row + x]
                                        if raw.isFinite {
                                            let val = Double(raw)
                                            fPtr[x] = val
                                            if val < 1.0e19 { hasFinite = true }
                                        } else {
                                            fPtr[x] = inf
                                        }
                                    }
                                    if !hasFinite { continue }
                                    let k = buildParabolaEnvelope(fPtr: fPtr, n: w, stepSq: sx2, vPtr: vPtr, zPtr: zPtr)
                                    if k < 0 { continue }
                                    var cursor = 0
                                    for q in 0..<w {
                                        let qd = Double(q)
                                        while zPtr[cursor + 1] < qd { cursor += 1 }
                                        let vc = vPtr[cursor]
                                        let diff = qd - Double(vc)
                                        let d2 = sx2 * diff * diff + fPtr[vc]
                                        outPtr[row + q] = d2 < 1.0e19 ? Float(sqrt(max(0.0, d2))) : Float.infinity
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        return aborted ? nil : out
    }

    /// Builds the 1D lower envelope of parabolas `f[p] + stepSq * (q - p)^2` in O(n) pointer arithmetic.
    /// Returns `-1` when all entries are infinite.
    @inline(__always)
    private static func buildParabolaEnvelope(
        fPtr: UnsafePointer<Double>,
        n: Int,
        stepSq: Double,
        vPtr: UnsafeMutablePointer<Int>,
        zPtr: UnsafeMutablePointer<Double>
    ) -> Int {
        guard n > 0 else { return -1 }
        var k = 0
        vPtr[0] = 0
        zPtr[0] = -Double.infinity
        zPtr[1] = Double.infinity
        let invTwoStep = 1.0 / (2.0 * stepSq)

        for q in 1..<n {
            let fq = fPtr[q]
            if fq >= 1.0e19 { continue }
            let qd = Double(q)
            let qTerm = fq + stepSq * qd * qd
            while true {
                let vk = vPtr[k]
                let fvk = fPtr[vk]
                if fvk >= 1.0e19 {
                    if k == 0 {
                        vPtr[0] = q
                        zPtr[0] = -Double.infinity
                        zPtr[1] = Double.infinity
                        break
                    }
                    k -= 1
                    continue
                }
                let vkd = Double(vk)
                let s = (qTerm - (fvk + stepSq * vkd * vkd)) * invTwoStep / (qd - vkd)
                if s <= zPtr[k] {
                    k -= 1
                } else {
                    k += 1
                    vPtr[k] = q
                    zPtr[k] = s
                    zPtr[k + 1] = Double.infinity
                    break
                }
            }
        }
        return fPtr[vPtr[0]] >= 1.0e19 ? -1 : k
    }
}
