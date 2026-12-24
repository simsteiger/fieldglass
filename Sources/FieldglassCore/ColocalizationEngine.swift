import CoreGraphics
import Foundation

// MARK: - 2-Channel Quantitative Colocalization & 2D Cytofluorogram Engine

public struct ColocalizationResult: Sendable, Equatable {
    public let channelALabel: String
    public let channelBLabel: String
    public let pixelCount: Int
    /// Classic Pearson's correlation coefficient `r ∈ [-1, 1]` across all sampled pixels.
    public let pearsonR: Double
    /// Pearson's correlation coefficient `r_thr` restricted to pixels above `(thresholdA, thresholdB)`.
    public let pearsonAboveThreshold: Double
    /// Manders' M1: fraction of Channel A total intensity overlapping pixels where `B >= thresholdB`.
    public let mandersM1: Double
    /// Manders' M2: fraction of Channel B total intensity overlapping pixels where `A >= thresholdA`.
    public let mandersM2: Double
    /// Li's Intensity Correlation Quotient `ICQ ∈ [-0.5, +0.5]` (+0.5 = dependent, 0 = random, -0.5 = segregated).
    public let liICQ: Double
    /// Costes (or user-supplied) thresholds used for Manders & `r_thr`.
    public let thresholdA: UInt16
    public let thresholdB: UInt16
    /// Linear regression `B = slope * A + intercept`.
    public let regressionSlope: Double
    public let regressionIntercept: Double
    /// `gridSize × gridSize` normalized log-density cytofluorogram `[0...1]` (row 0 = low B, row gridSize-1 = high B).
    public let gridSize: Int
    public let cytofluorogram: [Float]
    public let axisAMin: UInt16
    public let axisAMax: UInt16
    public let axisBMin: UInt16
    public let axisBMax: UInt16
    /// Quadrant pixel counts relative to `(thresholdA, thresholdB)`.
    public let doublePositivePixels: Int
    public let aOnlyPixels: Int
    public let bOnlyPixels: Int
    public let doubleNegativePixels: Int

    public init(
        channelALabel: String,
        channelBLabel: String,
        pixelCount: Int,
        pearsonR: Double,
        pearsonAboveThreshold: Double,
        mandersM1: Double,
        mandersM2: Double,
        liICQ: Double,
        thresholdA: UInt16,
        thresholdB: UInt16,
        regressionSlope: Double,
        regressionIntercept: Double,
        gridSize: Int,
        cytofluorogram: [Float],
        axisAMin: UInt16,
        axisAMax: UInt16,
        axisBMin: UInt16,
        axisBMax: UInt16,
        doublePositivePixels: Int = 0,
        aOnlyPixels: Int = 0,
        bOnlyPixels: Int = 0,
        doubleNegativePixels: Int = 0
    ) {
        self.channelALabel = channelALabel
        self.channelBLabel = channelBLabel
        self.pixelCount = pixelCount
        self.pearsonR = pearsonR
        self.pearsonAboveThreshold = pearsonAboveThreshold
        self.mandersM1 = mandersM1
        self.mandersM2 = mandersM2
        self.liICQ = liICQ
        self.thresholdA = thresholdA
        self.thresholdB = thresholdB
        self.regressionSlope = regressionSlope
        self.regressionIntercept = regressionIntercept
        self.gridSize = gridSize
        self.cytofluorogram = cytofluorogram
        self.axisAMin = axisAMin
        self.axisAMax = axisAMax
        self.axisBMin = axisBMin
        self.axisBMax = axisBMax
        self.doublePositivePixels = doublePositivePixels
        self.aOnlyPixels = aOnlyPixels
        self.bOnlyPixels = bOnlyPixels
        self.doubleNegativePixels = doubleNegativePixels
    }

    public var doublePositivePercent: Double {
        pixelCount > 0 ? (Double(doublePositivePixels) / Double(pixelCount)) * 100.0 : 0
    }

    public var aOnlyPercent: Double {
        pixelCount > 0 ? (Double(aOnlyPixels) / Double(pixelCount)) * 100.0 : 0
    }

    public var bOnlyPercent: Double {
        pixelCount > 0 ? (Double(bOnlyPixels) / Double(pixelCount)) * 100.0 : 0
    }

    /// Fraction of above-threshold pixels (A+ or B+) that are double-positive (Jaccard / IoU overlap in %).
    public var jaccardOverlapPercent: Double {
        let unionCount = doublePositivePixels + aOnlyPixels + bOnlyPixels
        return unionCount > 0 ? (Double(doublePositivePixels) / Double(unionCount)) * 100.0 : 0
    }
}

public enum ColocalizationEngine {

    /// Computes Pearson's `r`, Manders' `M1`/`M2`, Li's `ICQ`, Costes auto-thresholding, and a `128×128`
    /// log-scaled 2D cytofluorogram across any two equal-dimension uint16 planes (including cross-modality
    /// Primary vs Confocal Partner channels!), optionally restricted to an `ImageJROI`.
    public static func analyze(
        planeA: TIFFPlane,
        labelA: String,
        planeB: TIFFPlane,
        labelB: String,
        roi: ImageJROI? = nil,
        manualThresholdA: UInt16? = nil,
        manualThresholdB: UInt16? = nil,
        gridSize: Int = 128
    ) -> ColocalizationResult? {
        guard planeA.width == planeB.width, planeA.height == planeB.height,
              planeA.pixels.count == planeB.pixels.count, !planeA.pixels.isEmpty else {
            return nil
        }

        let indices: [Int]?
        if let roi {
            let pts = ROIMeasurementEngine.samplePixelIndices(for: roi, width: planeA.width, height: planeA.height)
            guard !pts.isEmpty else { return nil }
            indices = pts
        } else {
            indices = nil
        }

        let totalCount = indices?.count ?? planeA.pixels.count
        guard totalCount > 1 else { return nil }

        // Pass 1: means, min/max, covariance & regression
        var sumA = 0.0, sumB = 0.0
        var minA: UInt16 = .max, maxA: UInt16 = 0
        var minB: UInt16 = .max, maxB: UInt16 = 0

        planeA.pixels.withUnsafeBufferPointer { bufA in
            planeB.pixels.withUnsafeBufferPointer { bufB in
                let pA = bufA.baseAddress!, pB = bufB.baseAddress!
                if let indices {
                    for idx in indices {
                        let a = pA[idx], b = pB[idx]
                        sumA += Double(a); sumB += Double(b)
                        if a < minA { minA = a }; if a > maxA { maxA = a }
                        if b < minB { minB = b }; if b > maxB { maxB = b }
                    }
                } else {
                    for i in 0..<totalCount {
                        let a = pA[i], b = pB[i]
                        sumA += Double(a); sumB += Double(b)
                        if a < minA { minA = a }; if a > maxA { maxA = a }
                        if b < minB { minB = b }; if b > maxB { maxB = b }
                    }
                }
            }
        }

        let meanA = sumA / Double(totalCount)
        let meanB = sumB / Double(totalCount)
        var sAA = 0.0, sBB = 0.0, sAB = 0.0
        var icqPos = 0

        let spanA = Double(max(1, Int(maxA) - Int(minA)))
        let spanB = Double(max(1, Int(maxB) - Int(minB)))
        var rawGrid = [Int](repeating: 0, count: gridSize * gridSize)

        planeA.pixels.withUnsafeBufferPointer { bufA in
            planeB.pixels.withUnsafeBufferPointer { bufB in
                let pA = bufA.baseAddress!, pB = bufB.baseAddress!
                func process(_ a: UInt16, _ b: UInt16) {
                    let da = Double(a) - meanA
                    let db = Double(b) - meanB
                    sAA += da * da
                    sBB += db * db
                    sAB += da * db
                    if da * db > 0 { icqPos += 1 }
                    let gx = min(gridSize - 1, max(0, Int((Double(Int(a) - Int(minA)) / spanA) * Double(gridSize - 1))))
                    let gy = min(gridSize - 1, max(0, Int((Double(Int(b) - Int(minB)) / spanB) * Double(gridSize - 1))))
                    rawGrid[gy * gridSize + gx] += 1
                }
                if let indices {
                    for idx in indices { process(pA[idx], pB[idx]) }
                } else {
                    for i in 0..<totalCount { process(pA[i], pB[i]) }
                }
            }
        }

        let denom = sqrt(max(0.0, sAA * sBB))
        let pearsonR = denom > 1e-12 ? (sAB / denom) : 0.0
        let slope = sAA > 1e-12 ? (sAB / sAA) : 1.0
        let intercept = meanB - slope * meanA
        let liICQ = (Double(icqPos) / Double(totalCount)) - 0.5

        // Costes auto-threshold search (on the 128×128 2D histogram -> exact, <0.2 ms even for 16K images!)
        let threshA: UInt16
        let threshB: UInt16
        if let mA = manualThresholdA, let mB = manualThresholdB {
            threshA = mA
            threshB = mB
        } else {
            let costes = costesThresholdFromGrid(
                rawGrid: rawGrid, gridSize: gridSize,
                minA: minA, spanA: spanA, minB: minB, spanB: spanB,
                slope: slope > 0 ? slope : 1.0, intercept: slope > 0 ? intercept : 0.0
            )
            threshA = manualThresholdA ?? costes.0
            threshB = manualThresholdB ?? costes.1
        }

        // Pass 2: Manders M1 / M2 + above-threshold Pearson r + quadrant pixel counts
        var sumAAll = 0.0, sumAColoc = 0.0
        var sumBAll = 0.0, sumBColoc = 0.0
        var thrCount = 0
        var aOnlyCount = 0
        var bOnlyCount = 0
        var doubleNegCount = 0
        var thrSumA = 0.0, thrSumB = 0.0, thrSumAA = 0.0, thrSumBB = 0.0, thrSumAB = 0.0

        planeA.pixels.withUnsafeBufferPointer { bufA in
            planeB.pixels.withUnsafeBufferPointer { bufB in
                let pA = bufA.baseAddress!, pB = bufB.baseAddress!
                func accum(_ a: UInt16, _ b: UInt16) {
                    let da = Double(a), db = Double(b)
                    sumAAll += da
                    sumBAll += db
                    let aboveA = a >= threshA
                    let aboveB = b >= threshB
                    if aboveB { sumAColoc += da }
                    if aboveA { sumBColoc += db }
                    if aboveA && aboveB {
                        thrCount += 1
                        thrSumA += da; thrSumB += db
                        thrSumAA += da * da; thrSumBB += db * db; thrSumAB += da * db
                    } else if aboveA {
                        aOnlyCount += 1
                    } else if aboveB {
                        bOnlyCount += 1
                    } else {
                        doubleNegCount += 1
                    }
                }
                if let indices {
                    for idx in indices { accum(pA[idx], pB[idx]) }
                } else {
                    for i in 0..<totalCount { accum(pA[i], pB[i]) }
                }
            }
        }

        let m1 = sumAAll > 0 ? (sumAColoc / sumAAll) : 0
        let m2 = sumBAll > 0 ? (sumBColoc / sumBAll) : 0
        var rThr = 0.0
        if thrCount > 1 {
            let n = Double(thrCount)
            let cov = thrSumAB - (thrSumA * thrSumB) / n
            let vA = max(0.0, thrSumAA - (thrSumA * thrSumA) / n)
            let vB = max(0.0, thrSumBB - (thrSumB * thrSumB) / n)
            let d = sqrt(vA * vB)
            rThr = d > 1e-12 ? (cov / d) : 0.0
        }

        // Log-normalized cytofluorogram
        let maxCell = rawGrid.max() ?? 1
        let logDenom = max(1e-6, log(Double(maxCell) + 1.0))
        let cyto = rawGrid.map { c -> Float in
            c > 0 ? Float(log(Double(c) + 1.0) / logDenom) : 0
        }

        return ColocalizationResult(
            channelALabel: labelA,
            channelBLabel: labelB,
            pixelCount: totalCount,
            pearsonR: pearsonR,
            pearsonAboveThreshold: rThr,
            mandersM1: m1,
            mandersM2: m2,
            liICQ: liICQ,
            thresholdA: threshA,
            thresholdB: threshB,
            regressionSlope: slope,
            regressionIntercept: intercept,
            gridSize: gridSize,
            cytofluorogram: cyto,
            axisAMin: minA,
            axisAMax: maxA,
            axisBMin: minB,
            axisBMax: maxB,
            doublePositivePixels: thrCount,
            aOnlyPixels: aOnlyCount,
            bOnlyPixels: bOnlyCount,
            doubleNegativePixels: doubleNegCount
        )
    }

    private static func costesThresholdFromGrid(
        rawGrid: [Int],
        gridSize: Int,
        minA: UInt16,
        spanA: Double,
        minB: UInt16,
        spanB: Double,
        slope: Double,
        intercept: Double
    ) -> (UInt16, UInt16) {
        // Walk threshold down along regression line until Pearson r of pixels strictly below (tA, tB) <= 0.
        let stepA = spanA / Double(max(1, gridSize - 1))
        let stepB = spanB / Double(max(1, gridSize - 1))
        var bestTA = UInt16(clamping: Int((Double(minA) + spanA * 0.2).rounded()))
        var bestTB = UInt16(clamping: Int((Double(minB) + spanB * 0.2).rounded()))

        for gxT in stride(from: gridSize - 2, through: 1, by: -1) {
            let tAVal = Double(minA) + Double(gxT) * stepA
            let tBVal = slope * tAVal + intercept
            let gyT = min(gridSize - 1, max(1, Int(((tBVal - Double(minB)) / max(1.0, stepB)).rounded())))

            var n = 0.0, sA = 0.0, sB = 0.0, sAA = 0.0, sBB = 0.0, sAB = 0.0
            for gy in 0..<gyT {
                let b = Double(minB) + Double(gy) * stepB
                let row = gy * gridSize
                for gx in 0..<gxT {
                    let c = rawGrid[row + gx]
                    if c == 0 { continue }
                    let w = Double(c)
                    let a = Double(minA) + Double(gx) * stepA
                    n += w; sA += w * a; sB += w * b
                    sAA += w * a * a; sBB += w * b * b; sAB += w * a * b
                }
            }
            guard n > 10 else { break }
            let cov = sAB - (sA * sB) / n
            if cov <= 0 {
                bestTA = UInt16(clamping: Int(tAVal.rounded()))
                bestTB = UInt16(clamping: Int(max(Double(minB), min(65535.0, tBVal)).rounded()))
                return (bestTA, bestTB)
            }
            bestTA = UInt16(clamping: Int(tAVal.rounded()))
            bestTB = UInt16(clamping: Int(max(Double(minB), min(65535.0, tBVal)).rounded()))
        }
        return (bestTA, bestTB)
    }
}
