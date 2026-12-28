import Foundation

// MARK: - Dual-Mask Cell Identity Harmonization

/// Result of harmonizing `maskB`'s integer cell labels onto `maskA`'s canonical label namespace
/// via optimal greedy 1:1 overlap/IoU matching.
public struct MaskIdentityHarmonizationResult: Sendable, Equatable {
    /// `maskB` with every matched cell remapped to its canonical `maskA` ID and every unmatched cell
    /// assigned a fresh deterministic non-colliding ID strictly greater than `max(maxIdA, 1)`.
    public let harmonizedMaskB: MaskPlane
    /// Complete injective map from each positive label in original `maskB` to its label in `harmonizedMaskB`.
    public let bToCanonicalA: [UInt32: UInt32]
    /// Number of 1:1 matched `(idA, idB)` pairs meeting `minIoU`.
    public let matchedPairs: Int
    /// Number of `maskA` cells overlapped by `>= 2` distinct `maskB` cells each contributing `>= 20%` of that B cell's area.
    public let splits: Int
    /// Number of `maskB` cells overlapping `>= 2` distinct `maskA` cells each by `>= 20%` of that A cell's area.
    public let merges: Int
    /// Number of positive cells in `maskA` with no 1:1 match in `maskB`.
    public let unmatchedA: Int
    /// Number of positive cells in `maskB` with no 1:1 match in `maskA`.
    public let unmatchedB: Int
    /// Median Intersection-over-Union across all 1:1 matched pairs (`0.0` when `matchedPairs == 0`).
    public let medianIoU: Double
    /// `true` when at least one positive label in `maskB` was mapped to a different ID.
    public let wasRelabeled: Bool

    public init(
        harmonizedMaskB: MaskPlane,
        bToCanonicalA: [UInt32: UInt32],
        matchedPairs: Int,
        splits: Int,
        merges: Int,
        unmatchedA: Int,
        unmatchedB: Int,
        medianIoU: Double,
        wasRelabeled: Bool
    ) {
        self.harmonizedMaskB = harmonizedMaskB
        self.bToCanonicalA = bToCanonicalA
        self.matchedPairs = matchedPairs
        self.splits = splits
        self.merges = merges
        self.unmatchedA = unmatchedA
        self.unmatchedB = unmatchedB
        self.medianIoU = medianIoU
        self.wasRelabeled = wasRelabeled
    }
}

/// Fast O(W×H) overlap + IoU cell identity harmonizer for comparing two independently labeled
/// segmentation masks (`maskA` and `maskB`) without false ID-numbering disagreement.
public enum MaskIdentityMatcher {

    /// Harmonizes `maskB` into `maskA`'s canonical cell-ID space in O(W×H) time.
    ///
    /// - Matched 1:1 `(idA, idB)` pairs with `IoU >= minIoU` remap `idB -> idA`.
    /// - Unmatched `idB` objects receive deterministic non-colliding IDs starting at `max(maxIdA, 1) + 1`.
    /// - Split and merge events are counted at the `>= 20%` fractional overlap threshold.
    public static func harmonize(
        maskA: MaskPlane,
        maskB: MaskPlane,
        minIoU: Double = 0.15
    ) -> MaskIdentityHarmonizationResult {
        let count = maskA.labels.count
        guard maskA.width == maskB.width,
              maskA.height == maskB.height,
              count == maskB.labels.count,
              count > 0 else {
            return MaskIdentityHarmonizationResult(
                harmonizedMaskB: maskB,
                bToCanonicalA: [:],
                matchedPairs: 0,
                splits: 0,
                merges: 0,
                unmatchedA: maskA.uniqueCellCount,
                unmatchedB: maskB.uniqueCellCount,
                medianIoU: 0.0,
                wasRelabeled: false
            )
        }

        let effectiveMinIoU = minIoU.isFinite ? max(0.0, minIoU) : 0.15

        // 1. Single O(W×H) pass accumulating per-cell areas and sparse (idA, idB) overlap counts.
        var areaA: [UInt32: Int] = [:]
        var areaB: [UInt32: Int] = [:]
        var overlaps: [UInt64: Int] = [:]
        let reserveHint = max(16, min(count / 16, max(maskA.uniqueCellCount, maskB.uniqueCellCount)))
        areaA.reserveCapacity(reserveHint)
        areaB.reserveCapacity(reserveHint)
        overlaps.reserveCapacity(reserveHint * 2)

        var maxIdA: UInt32 = 0
        var maxIdB: UInt32 = 0

        maskA.labels.withUnsafeBufferPointer { aBuf in
            maskB.labels.withUnsafeBufferPointer { bBuf in
                guard let aPtr = aBuf.baseAddress, let bPtr = bBuf.baseAddress else { return }
                for i in 0..<count {
                    let idA = aPtr[i]
                    let idB = bPtr[i]
                    if idA > 0 {
                        areaA[idA, default: 0] += 1
                        if idA > maxIdA { maxIdA = idA }
                    }
                    if idB > 0 {
                        areaB[idB, default: 0] += 1
                        if idB > maxIdB { maxIdB = idB }
                    }
                    if idA > 0 && idB > 0 {
                        let key = (UInt64(idA) << 32) | UInt64(idB)
                        overlaps[key, default: 0] += 1
                    }
                }
            }
        }

        guard !areaB.isEmpty else {
            return MaskIdentityHarmonizationResult(
                harmonizedMaskB: maskB,
                bToCanonicalA: [:],
                matchedPairs: 0,
                splits: 0,
                merges: 0,
                unmatchedA: areaA.count,
                unmatchedB: 0,
                medianIoU: 0.0,
                wasRelabeled: false
            )
        }

        // 2. Compute IoU for every overlapping (idA, idB) pair and count split/merge events (>= 20% overlap).
        struct CandidatePair {
            let idA: UInt32
            let idB: UInt32
            let shared: Int
            let iou: Double
        }

        var candidates: [CandidatePair] = []
        candidates.reserveCapacity(overlaps.count)
        var sigBsForA: [UInt32: Int] = [:]
        var sigAsForB: [UInt32: Int] = [:]

        for (key, shared) in overlaps where shared > 0 {
            let idA = UInt32(key >> 32)
            let idB = UInt32(key & 0xFFFF_FFFF)
            let aPixels = areaA[idA] ?? shared
            let bPixels = areaB[idB] ?? shared
            let unionPixels = aPixels + bPixels - shared
            let iou = unionPixels > 0 ? Double(shared) / Double(unionPixels) : 0.0
            candidates.append(CandidatePair(idA: idA, idB: idB, shared: shared, iou: iou))

            // Split evidence: distinct idB significantly overlapping idA (>= 20% of B's area).
            if Double(shared) >= 0.20 * Double(bPixels) {
                sigBsForA[idA, default: 0] += 1
            }
            // Merge evidence: distinct idA significantly overlapped by idB (>= 20% of A's area).
            if Double(shared) >= 0.20 * Double(aPixels) {
                sigAsForB[idB, default: 0] += 1
            }
        }

        let splits = sigBsForA.values.reduce(0) { $0 + ($1 >= 2 ? 1 : 0) }
        let merges = sigAsForB.values.reduce(0) { $0 + ($1 >= 2 ? 1 : 0) }

        // 3. Sort descending by (iou, sharedPixels, -idA, -idB) -> ascending idA, idB for ties.
        candidates.sort { lhs, rhs in
            if lhs.iou != rhs.iou { return lhs.iou > rhs.iou }
            if lhs.shared != rhs.shared { return lhs.shared > rhs.shared }
            if lhs.idA != rhs.idA { return lhs.idA < rhs.idA }
            return lhs.idB < rhs.idB
        }

        // 4. Greedy 1:1 optimal matching for pairs meeting minIoU.
        var matchedA = Set<UInt32>()
        var matchedB = Set<UInt32>()
        matchedA.reserveCapacity(min(areaA.count, areaB.count))
        matchedB.reserveCapacity(min(areaA.count, areaB.count))

        var bToCanonicalA: [UInt32: UInt32] = [:]
        bToCanonicalA.reserveCapacity(areaB.count)
        var matchedIoUs: [Double] = []
        matchedIoUs.reserveCapacity(min(areaA.count, areaB.count))

        for cand in candidates {
            guard cand.iou >= effectiveMinIoU else { break }
            guard !matchedA.contains(cand.idA), !matchedB.contains(cand.idB) else { continue }
            matchedA.insert(cand.idA)
            matchedB.insert(cand.idB)
            bToCanonicalA[cand.idB] = cand.idA
            matchedIoUs.append(cand.iou)
        }

        let matchedPairs = matchedIoUs.count
        let unmatchedA = areaA.count - matchedA.count
        let unmatchedB = areaB.count - matchedB.count

        let medianIoU: Double = {
            guard !matchedIoUs.isEmpty else { return 0.0 }
            let sorted = matchedIoUs.sorted()
            let mid = sorted.count / 2
            if sorted.count % 2 == 1 {
                return sorted[mid]
            }
            return 0.5 * (sorted[mid - 1] + sorted[mid])
        }()

        // 5. Assign deterministic non-colliding IDs to every unmatched idB starting at max(maxIdA, 1) + 1.
        var nextID: UInt64 = UInt64(max(maxIdA, 1)) + 1
        let unmatchedBIds = areaB.keys.filter { !matchedB.contains($0) }.sorted()
        for idB in unmatchedBIds {
            let assigned: UInt32
            if nextID <= UInt64(UInt32.max) {
                assigned = UInt32(nextID)
                nextID += 1
            } else {
                var fallback: UInt32 = 1
                while areaA[fallback] != nil || bToCanonicalA.values.contains(fallback) {
                    fallback &+= 1
                }
                assigned = fallback
            }
            bToCanonicalA[idB] = assigned
        }

        var wasRelabeled = false
        var maxNewID: UInt32 = 0
        for (idB, mapped) in bToCanonicalA {
            if mapped != idB { wasRelabeled = true }
            if mapped > maxNewID { maxNewID = mapped }
        }

        // 6. Remap maskB.labels in a single O(W×H) pass (fast flat LUT when maxIdB is compact).
        let harmonizedMaskB: MaskPlane
        if !wasRelabeled {
            harmonizedMaskB = maskB
        } else {
            var remapped = [UInt32](repeating: 0, count: count)
            if maxIdB <= 2_000_000 {
                var lut = [UInt32](repeating: 0, count: Int(maxIdB) + 1)
                for (idB, mapped) in bToCanonicalA {
                    lut[Int(idB)] = mapped
                }
                maskB.labels.withUnsafeBufferPointer { srcBuf in
                    lut.withUnsafeBufferPointer { lutBuf in
                        remapped.withUnsafeMutableBufferPointer { dstBuf in
                            guard let src = srcBuf.baseAddress,
                                  let lutPtr = lutBuf.baseAddress,
                                  let dst = dstBuf.baseAddress else { return }
                            for i in 0..<count {
                                let lbl = src[i]
                                if lbl > 0 {
                                    dst[i] = lutPtr[Int(lbl)]
                                }
                            }
                        }
                    }
                }
            } else {
                maskB.labels.withUnsafeBufferPointer { srcBuf in
                    remapped.withUnsafeMutableBufferPointer { dstBuf in
                        guard let src = srcBuf.baseAddress, let dst = dstBuf.baseAddress else { return }
                        for i in 0..<count {
                            let lbl = src[i]
                            if lbl > 0 {
                                dst[i] = bToCanonicalA[lbl] ?? lbl
                            }
                        }
                    }
                }
            }
            harmonizedMaskB = MaskPlane(
                url: maskB.url,
                width: maskB.width,
                height: maskB.height,
                labels: remapped,
                uniqueCellCount: areaB.count,
                maxLabelID: maxNewID,
                sourceFormat: maskB.sourceFormat
            )
        }

        return MaskIdentityHarmonizationResult(
            harmonizedMaskB: harmonizedMaskB,
            bToCanonicalA: bToCanonicalA,
            matchedPairs: matchedPairs,
            splits: splits,
            merges: merges,
            unmatchedA: unmatchedA,
            unmatchedB: unmatchedB,
            medianIoU: medianIoU,
            wasRelabeled: wasRelabeled
        )
    }
}
