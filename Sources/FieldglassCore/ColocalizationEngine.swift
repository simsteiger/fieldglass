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
    /// Manders' tM1: fraction of Channel A total intensity in double-positive pixels (`A >= thresholdA && B >= thresholdB`).
    public let mandersM1: Double
    /// Manders' tM2: fraction of Channel B total intensity in double-positive pixels (`A >= thresholdA && B >= thresholdB`).
    public let mandersM2: Double
    /// Li's Intensity Correlation Quotient `ICQ ∈ [-0.5, +0.5]` (+0.5 = dependent, 0 = random, -0.5 = segregated).
    public let liICQ: Double
    /// Costes (or Otsu fallback / user-supplied) thresholds in uint16 storage units used for Manders & `r_thr`.
    public let thresholdA: UInt16
    public let thresholdB: UInt16
    /// Calibrated physical thresholds (equal to `Double(thresholdA)` / `Double(thresholdB)` for identity uint16 calibration).
    public let thresholdAPhysical: Double
    public let thresholdBPhysical: Double
    /// Explicit provenance of thresholds (e.g. `"Costes"`, `"Otsu (fallback: r ≤ 0)"`, `"Manual"`).
    public let thresholdMethodUsed: String
    /// Linear regression `B = slope * A + intercept` in physical intensity space.
    public let regressionSlope: Double
    public let regressionIntercept: Double
    /// `gridSize × gridSize` normalized log-density cytofluorogram `[0...1]` (row 0 = low B, row gridSize-1 = high B).
    public let gridSize: Int
    public let cytofluorogram: [Float]
    public let axisAMin: UInt16
    public let axisAMax: UInt16
    public let axisBMin: UInt16
    public let axisBMax: UInt16
    /// Calibrated physical axis bounds matching the cytofluorogram X/Y extents (`min <= max` even for inverted WhiteIsZero).
    public let axisAPhysicalMin: Double
    public let axisAPhysicalMax: Double
    public let axisBPhysicalMin: Double
    public let axisBPhysicalMax: Double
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
        doubleNegativePixels: Int = 0,
        thresholdMethodUsed: String = "Costes",
        thresholdAPhysical: Double? = nil,
        thresholdBPhysical: Double? = nil,
        axisAPhysicalMin: Double? = nil,
        axisAPhysicalMax: Double? = nil,
        axisBPhysicalMin: Double? = nil,
        axisBPhysicalMax: Double? = nil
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
        self.thresholdAPhysical = thresholdAPhysical ?? Double(thresholdA)
        self.thresholdBPhysical = thresholdBPhysical ?? Double(thresholdB)
        self.thresholdMethodUsed = thresholdMethodUsed
        self.regressionSlope = regressionSlope
        self.regressionIntercept = regressionIntercept
        self.gridSize = gridSize
        self.cytofluorogram = cytofluorogram
        self.axisAMin = axisAMin
        self.axisAMax = axisAMax
        self.axisBMin = axisBMin
        self.axisBMax = axisBMax
        let rawPhysAMin = axisAPhysicalMin ?? Double(axisAMin)
        let rawPhysAMax = axisAPhysicalMax ?? Double(axisAMax)
        self.axisAPhysicalMin = min(rawPhysAMin, rawPhysAMax)
        self.axisAPhysicalMax = max(rawPhysAMin, rawPhysAMax)
        let rawPhysBMin = axisBPhysicalMin ?? Double(axisBMin)
        let rawPhysBMax = axisBPhysicalMax ?? Double(axisBMax)
        self.axisBPhysicalMin = min(rawPhysBMin, rawPhysBMax)
        self.axisBPhysicalMax = max(rawPhysBMin, rawPhysBMax)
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

    /// Computes Pearson's `r`, Manders' `M1`/`M2`, Li's `ICQ`, exact full-16-bit Costes auto-thresholding,
    /// and a `gridSize × gridSize` log-scaled 2D cytofluorogram across any two equal-dimension planes
    /// (applying `intensityCalibration`), optionally restricted to an `ImageJROI` and/or a `validMask`
    /// excluding out-of-field pixels.
    public static func analyze(
        planeA: TIFFPlane,
        labelA: String,
        planeB: TIFFPlane,
        labelB: String,
        roi: ImageJROI? = nil,
        manualThresholdA: UInt16? = nil,
        manualThresholdB: UInt16? = nil,
        gridSize: Int = 128,
        validMask: [Bool]? = nil
    ) -> ColocalizationResult? {
        guard planeA.width == planeB.width, planeA.height == planeB.height,
              planeA.pixels.count == planeB.pixels.count, !planeA.pixels.isEmpty else {
            return nil
        }
        if let mask = validMask, mask.count != planeA.pixels.count {
            return nil
        }

        let candidateIndices: [Int]?
        if let roi {
            let pts = ROIMeasurementEngine.samplePixelIndices(for: roi, width: planeA.width, height: planeA.height)
            guard !pts.isEmpty else { return nil }
            if let mask = validMask {
                candidateIndices = pts.filter { $0 >= 0 && $0 < mask.count && mask[$0] }
            } else {
                candidateIndices = pts
            }
        } else if let mask = validMask {
            var validIdx: [Int] = []
            validIdx.reserveCapacity(mask.count)
            for i in 0..<mask.count where mask[i] { validIdx.append(i) }
            candidateIndices = validIdx
        } else {
            candidateIndices = nil
        }

        let totalCount = candidateIndices?.count ?? planeA.pixels.count
        guard totalCount > 1 else { return nil }

        return analyzeIndexedPlanes(
            pixelsA: planeA.pixels,
            calA: planeA.intensityCalibration,
            labelA: labelA,
            pixelsB: planeB.pixels,
            physBOverride: nil,
            calB: planeB.intensityCalibration,
            labelB: labelB,
            indices: candidateIndices,
            totalCount: totalCount,
            manualThresholdA: manualThresholdA,
            manualThresholdB: manualThresholdB,
            gridSize: gridSize
        )
    }

    /// Cross-modality colocalization between a primary `TIFFPlane` and a pre-resampled `ResampledPartnerPlane`.
    /// Uses exact bilinear physical values from `resampledB` and strictly excludes `validMask == false` pixels.
    public static func analyze(
        planeA: TIFFPlane,
        labelA: String,
        resampledB: ResampledPartnerPlane,
        labelB: String,
        roi: ImageJROI? = nil,
        manualThresholdA: UInt16? = nil,
        manualThresholdB: UInt16? = nil,
        gridSize: Int = 128
    ) -> ColocalizationResult? {
        let count = planeA.pixels.count
        guard planeA.width == resampledB.width,
              planeA.height == resampledB.height,
              resampledB.pixels.count == count,
              resampledB.physicalValues.count == count,
              resampledB.validMask.count == count,
              count > 0 else {
            return nil
        }

        let validIndices: [Int]
        if let roi {
            let pts = ROIMeasurementEngine.samplePixelIndices(for: roi, width: planeA.width, height: planeA.height)
            validIndices = pts.filter { $0 >= 0 && $0 < count && resampledB.validMask[$0] }
        } else {
            var idx: [Int] = []
            idx.reserveCapacity(resampledB.validPixelCount)
            for i in 0..<count where resampledB.validMask[i] { idx.append(i) }
            validIndices = idx
        }
        guard validIndices.count > 1 else { return nil }

        return analyzeIndexedPlanes(
            pixelsA: planeA.pixels,
            calA: planeA.intensityCalibration,
            labelA: labelA,
            pixelsB: resampledB.pixels,
            physBOverride: resampledB.physicalValues,
            calB: resampledB.intensityCalibration,
            labelB: labelB,
            indices: validIndices,
            totalCount: validIndices.count,
            manualThresholdA: manualThresholdA,
            manualThresholdB: manualThresholdB,
            gridSize: gridSize
        )
    }

    /// Cross-modality colocalization sampling `planeB` into `planeA`'s coordinate frame through `partnerTransform`
    /// via `RegisteredPartnerSampler`. Out-of-field pixels are strictly excluded so spatial shifts/warps never zero-pad.
    public static func analyze(
        planeA: TIFFPlane,
        labelA: String,
        planeB: TIFFPlane,
        labelB: String,
        partnerTransform: PartnerSamplingTransform,
        roi: ImageJROI? = nil,
        manualThresholdA: UInt16? = nil,
        manualThresholdB: UInt16? = nil,
        gridSize: Int = 128
    ) -> ColocalizationResult? {
        guard planeA.width > 0, planeA.height > 0, planeB.width > 0, planeB.height > 0,
              planeA.pixels.count == planeA.width * planeA.height,
              planeB.pixels.count == planeB.width * planeB.height else {
            return nil
        }
        if partnerTransform == .identity && planeA.width == planeB.width && planeA.height == planeB.height {
            return analyze(
                planeA: planeA,
                labelA: labelA,
                planeB: planeB,
                labelB: labelB,
                roi: roi,
                manualThresholdA: manualThresholdA,
                manualThresholdB: manualThresholdB,
                gridSize: gridSize,
                validMask: nil
            )
        }
        if let roi {
            // Fast ROI-only partner sampling: avoids allocating a full-frame resampled buffer for small ROIs.
            let roiIndices = ROIMeasurementEngine.samplePixelIndices(for: roi, width: planeA.width, height: planeA.height)
            guard roiIndices.count > 1 else { return nil }
            let fw = planeA.width
            let fh = planeA.height
            var sampledRawA: [UInt16] = []
            var sampledRawB: [UInt16] = []
            var sampledPhysB: [Double] = []
            sampledRawA.reserveCapacity(roiIndices.count)
            sampledRawB.reserveCapacity(roiIndices.count)
            sampledPhysB.reserveCapacity(roiIndices.count)
            for idx in roiIndices where idx >= 0 && idx < planeA.pixels.count {
                let fx = Double(idx % fw)
                let fy = Double(idx / fw)
                if let sampleB = RegisteredPartnerSampler.samplePointWithRaw(
                    plane: planeB,
                    fixedX: fx,
                    fixedY: fy,
                    fixedWidth: fw,
                    fixedHeight: fh,
                    transform: partnerTransform
                ) {
                    sampledRawA.append(planeA.pixels[idx])
                    sampledRawB.append(sampleB.rawUInt16)
                    sampledPhysB.append(sampleB.physical)
                }
            }
            guard sampledRawA.count > 1 else { return nil }
            return analyzeIndexedPlanes(
                pixelsA: sampledRawA,
                calA: planeA.intensityCalibration,
                labelA: labelA,
                pixelsB: sampledRawB,
                physBOverride: sampledPhysB,
                calB: planeB.intensityCalibration,
                labelB: labelB,
                indices: nil,
                totalCount: sampledRawA.count,
                manualThresholdA: manualThresholdA,
                manualThresholdB: manualThresholdB,
                gridSize: gridSize
            )
        }
        let resampled = RegisteredPartnerSampler.resample(
            plane: planeB,
            toFixedWidth: planeA.width,
            fixedHeight: planeA.height,
            transform: partnerTransform
        )
        return analyze(
            planeA: planeA,
            labelA: labelA,
            resampledB: resampled,
            labelB: labelB,
            roi: nil,
            manualThresholdA: manualThresholdA,
            manualThresholdB: manualThresholdB,
            gridSize: gridSize
        )
    }

    // MARK: - Core Quantitative Colocalization Implementation

    private static func analyzeIndexedPlanes(
        pixelsA: [UInt16],
        calA: IntensityCalibration,
        labelA: String,
        pixelsB: [UInt16],
        physBOverride: [Double]?,
        calB: IntensityCalibration,
        labelB: String,
        indices: [Int]?,
        totalCount: Int,
        manualThresholdA: UInt16?,
        manualThresholdB: UInt16?,
        gridSize: Int
    ) -> ColocalizationResult? {
        guard totalCount > 1, gridSize >= 2 else { return nil }
        let calAId = calA.isIdentity
        let calBId = calB.isIdentity && physBOverride == nil

        @inline(__always)
        func physA(_ raw: UInt16) -> Double {
            calAId ? Double(raw) : calA.physicalValue(forUInt16: raw)
        }

        // Pass 1: physical means, physical min/max, raw UInt16 axis min/max
        var sumA = 0.0, sumB = 0.0
        var rawMinA: UInt16 = .max, rawMaxA: UInt16 = 0
        var rawMinB: UInt16 = .max, rawMaxB: UInt16 = 0
        var minAPhys = Double.infinity, maxAPhys = -Double.infinity
        var minBPhys = Double.infinity, maxBPhys = -Double.infinity

        pixelsA.withUnsafeBufferPointer { bufA in
            pixelsB.withUnsafeBufferPointer { bufB in
                let pA = bufA.baseAddress!, pB = bufB.baseAddress!
                if let physB = physBOverride {
                    physB.withUnsafeBufferPointer { pbBuf in
                        let pb = pbBuf.baseAddress!
                        if let indices {
                            for idx in indices {
                                let ra = pA[idx], rb = pB[idx]
                                let a = physA(ra), b = pb[idx]
                                sumA += a; sumB += b
                                if ra < rawMinA { rawMinA = ra }; if ra > rawMaxA { rawMaxA = ra }
                                if rb < rawMinB { rawMinB = rb }; if rb > rawMaxB { rawMaxB = rb }
                                if a < minAPhys { minAPhys = a }; if a > maxAPhys { maxAPhys = a }
                                if b < minBPhys { minBPhys = b }; if b > maxBPhys { maxBPhys = b }
                            }
                        } else {
                            for i in 0..<totalCount {
                                let ra = pA[i], rb = pB[i]
                                let a = physA(ra), b = pb[i]
                                sumA += a; sumB += b
                                if ra < rawMinA { rawMinA = ra }; if ra > rawMaxA { rawMaxA = ra }
                                if rb < rawMinB { rawMinB = rb }; if rb > rawMaxB { rawMaxB = rb }
                                if a < minAPhys { minAPhys = a }; if a > maxAPhys { maxAPhys = a }
                                if b < minBPhys { minBPhys = b }; if b > maxBPhys { maxBPhys = b }
                            }
                        }
                    }
                } else {
                    if let indices {
                        for idx in indices {
                            let ra = pA[idx], rb = pB[idx]
                            let a = physA(ra)
                            let b = calBId ? Double(rb) : calB.physicalValue(forUInt16: rb)
                            sumA += a; sumB += b
                            if ra < rawMinA { rawMinA = ra }; if ra > rawMaxA { rawMaxA = ra }
                            if rb < rawMinB { rawMinB = rb }; if rb > rawMaxB { rawMaxB = rb }
                            if a < minAPhys { minAPhys = a }; if a > maxAPhys { maxAPhys = a }
                            if b < minBPhys { minBPhys = b }; if b > maxBPhys { maxBPhys = b }
                        }
                    } else {
                        for i in 0..<totalCount {
                            let ra = pA[i], rb = pB[i]
                            let a = physA(ra)
                            let b = calBId ? Double(rb) : calB.physicalValue(forUInt16: rb)
                            sumA += a; sumB += b
                            if ra < rawMinA { rawMinA = ra }; if ra > rawMaxA { rawMaxA = ra }
                            if rb < rawMinB { rawMinB = rb }; if rb > rawMaxB { rawMaxB = rb }
                            if a < minAPhys { minAPhys = a }; if a > maxAPhys { maxAPhys = a }
                            if b < minBPhys { minBPhys = b }; if b > maxBPhys { maxBPhys = b }
                        }
                    }
                }
            }
        }

        let meanAPhys = sumA / Double(totalCount)
        let meanBPhys = sumB / Double(totalCount)
        let invA = calA.isInverted
        let invB = calB.isInverted

        // Signal-ascending coordinates: for WhiteIsZero (`isInverted`), flip via `maxPhys - physicalValue`
        // so bright signal corresponds to larger values for Pearson/Costes/Otsu/Manders/quadrants.
        @inline(__always)
        func signalA(fromPhys a: Double) -> Double {
            invA ? (maxAPhys - a) : a
        }

        @inline(__always)
        func signalB(fromPhys b: Double) -> Double {
            invB ? (maxBPhys - b) : b
        }

        let minSigA = invA ? 0.0 : minAPhys
        let maxSigA = invA ? max(0.0, maxAPhys - minAPhys) : maxAPhys
        let meanSigA = invA ? (maxAPhys - meanAPhys) : meanAPhys

        let minSigB = invB ? 0.0 : minBPhys
        let maxSigB = invB ? max(0.0, maxBPhys - minBPhys) : maxBPhys
        let meanSigB = invB ? (maxBPhys - meanBPhys) : meanBPhys

        var sAA = 0.0, sBB = 0.0, sAB = 0.0
        var icqPos = 0

        let spanSigA = max(1e-12, maxSigA - minSigA)
        let spanSigB = max(1e-12, maxSigB - minSigB)
        var rawGrid = [Int](repeating: 0, count: gridSize * gridSize)

        pixelsA.withUnsafeBufferPointer { bufA in
            pixelsB.withUnsafeBufferPointer { bufB in
                let pA = bufA.baseAddress!, pB = bufB.baseAddress!
                @inline(__always)
                func process(_ aPhys: Double, _ bPhys: Double) {
                    let a = signalA(fromPhys: aPhys)
                    let b = signalB(fromPhys: bPhys)
                    let da = a - meanSigA
                    let db = b - meanSigB
                    sAA += da * da
                    sBB += db * db
                    sAB += da * db
                    if da * db > 0 { icqPos += 1 }
                    let gx = min(gridSize - 1, max(0, Int(((a - minSigA) / spanSigA) * Double(gridSize - 1))))
                    let gy = min(gridSize - 1, max(0, Int(((b - minSigB) / spanSigB) * Double(gridSize - 1))))
                    rawGrid[gy * gridSize + gx] += 1
                }
                if let physB = physBOverride {
                    physB.withUnsafeBufferPointer { pbBuf in
                        let pb = pbBuf.baseAddress!
                        if let indices {
                            for idx in indices { process(physA(pA[idx]), pb[idx]) }
                        } else {
                            for i in 0..<totalCount { process(physA(pA[i]), pb[i]) }
                        }
                    }
                } else {
                    if let indices {
                        for idx in indices {
                            let b = calBId ? Double(pB[idx]) : calB.physicalValue(forUInt16: pB[idx])
                            process(physA(pA[idx]), b)
                        }
                    } else {
                        for i in 0..<totalCount {
                            let b = calBId ? Double(pB[i]) : calB.physicalValue(forUInt16: pB[i])
                            process(physA(pA[i]), b)
                        }
                    }
                }
            }
        }

        let denom = sqrt(max(0.0, sAA * sBB))
        let pearsonR = denom > 1e-12 ? min(1.0, max(-1.0, sAB / denom)) : 0.0
        let slope = sAA > 1e-12 ? (sAB / sAA) : 0.0
        let intercept = meanSigB - slope * meanSigA
        let liICQ: Double = (sAA <= 1e-12 || sBB <= 1e-12)
            ? 0.0
            : (Double(icqPos) / Double(totalCount)) - 0.5

        // Threshold determination with full 16-bit Costes precision & explicit fallback provenance
        // (evaluated strictly in signal-ascending space so WhiteIsZero channels threshold bright foreground).
        let threshA: UInt16
        let threshB: UInt16
        let threshAPhys: Double
        let threshBPhys: Double
        let evalThreshSigA: Double
        let evalThreshSigB: Double
        let thresholdMethodUsed: String

        if let mA = manualThresholdA, let mB = manualThresholdB {
            threshA = mA
            threshB = mB
            threshAPhys = calA.physicalValue(forUInt16: mA)
            threshBPhys = calB.physicalValue(forUInt16: mB)
            evalThreshSigA = calAId ? Double(mA) : signalA(fromPhys: threshAPhys)
            evalThreshSigB = calBId ? Double(mB) : signalB(fromPhys: threshBPhys)
            thresholdMethodUsed = "Manual"
        } else if pearsonR <= 0 || slope <= 0 {
            let autoA = otsuFallbackThreshold(pixels: pixelsA, indices: indices)
            let autoB = otsuFallbackThreshold(pixels: pixelsB, indices: indices)
            threshA = manualThresholdA ?? autoA
            threshB = manualThresholdB ?? autoB
            threshAPhys = calA.physicalValue(forUInt16: threshA)
            threshBPhys = calB.physicalValue(forUInt16: threshB)
            evalThreshSigA = calAId ? Double(threshA) : signalA(fromPhys: threshAPhys)
            evalThreshSigB = calBId ? Double(threshB) : signalB(fromPhys: threshBPhys)
            thresholdMethodUsed = (manualThresholdA != nil || manualThresholdB != nil)
                ? "Manual + Otsu (fallback: r ≤ 0)"
                : "Otsu (fallback: r ≤ 0)"
        } else {
            let costes = costesThresholdExact(
                pixelsA: pixelsA,
                calA: calA,
                pixelsB: pixelsB,
                physBOverride: physBOverride,
                calB: calB,
                indices: indices,
                totalCount: totalCount,
                meanSigA: meanSigA,
                meanSigB: meanSigB,
                minSigA: minSigA,
                maxSigA: maxSigA,
                minSigB: minSigB,
                maxSigB: maxSigB,
                maxAPhys: maxAPhys,
                maxBPhys: maxBPhys,
                slope: slope,
                intercept: intercept
            )
            if let mA = manualThresholdA {
                threshA = mA
                threshAPhys = calA.physicalValue(forUInt16: mA)
                evalThreshSigA = calAId ? Double(mA) : signalA(fromPhys: threshAPhys)
            } else {
                let tPhys = invA ? (maxAPhys - costes.tSigA) : costes.tSigA
                threshAPhys = tPhys
                threshA = uint16Value(forPhysical: tPhys, calibration: calA)
                evalThreshSigA = calAId ? Double(threshA) : costes.tSigA
            }
            if let mB = manualThresholdB {
                threshB = mB
                threshBPhys = calB.physicalValue(forUInt16: mB)
                evalThreshSigB = calBId ? Double(mB) : signalB(fromPhys: threshBPhys)
            } else {
                let tPhys = invB ? (maxBPhys - costes.tSigB) : costes.tSigB
                threshBPhys = tPhys
                threshB = uint16Value(forPhysical: tPhys, calibration: calB)
                evalThreshSigB = calBId ? Double(threshB) : costes.tSigB
            }
            thresholdMethodUsed = (manualThresholdA != nil || manualThresholdB != nil)
                ? "Manual + Costes"
                : "Costes"
        }

        let reportThreshAPhys = calAId ? Double(threshA) : threshAPhys
        let reportThreshBPhys = calBId ? Double(threshB) : threshBPhys

        // Shift negative-valued Float32 / signed Int16 intensities into non-negative range before
        // accumulating Manders M1 / M2 so total signal denominators cannot cancel or invert.
        let mandersShiftA = -min(0.0, minSigA)
        let mandersShiftB = -min(0.0, minSigB)

        // Pass 2: Thresholded Manders tM1 / tM2 + Welford/Pébay centered r_thr + quadrant pixel counts
        var sumAAll = 0.0, sumAColoc = 0.0
        var sumBAll = 0.0, sumBColoc = 0.0
        var thrCount = 0
        var aOnlyCount = 0
        var bOnlyCount = 0
        var doubleNegCount = 0
        var thrMeanA = 0.0, thrMeanB = 0.0
        var thrM2A = 0.0, thrM2B = 0.0, thrC = 0.0

        pixelsA.withUnsafeBufferPointer { bufA in
            pixelsB.withUnsafeBufferPointer { bufB in
                let pA = bufA.baseAddress!, pB = bufB.baseAddress!
                @inline(__always)
                func accum(_ aPhys: Double, _ bPhys: Double) {
                    let sa = signalA(fromPhys: aPhys)
                    let sb = signalB(fromPhys: bPhys)
                    let ma = max(0.0, sa + mandersShiftA)
                    let mb = max(0.0, sb + mandersShiftB)
                    sumAAll += ma
                    sumBAll += mb
                    let aboveA = sa >= evalThreshSigA
                    let aboveB = sb >= evalThreshSigB
                    if aboveA && aboveB {
                        sumAColoc += ma
                        sumBColoc += mb
                        thrCount += 1
                        let invN = 1.0 / Double(thrCount)
                        let deltaA = sa - thrMeanA
                        let deltaB = sb - thrMeanB
                        thrMeanA += deltaA * invN
                        thrMeanB += deltaB * invN
                        let deltaA2 = sa - thrMeanA
                        let deltaB2 = sb - thrMeanB
                        thrM2A += deltaA * deltaA2
                        thrM2B += deltaB * deltaB2
                        thrC += deltaA * deltaB2
                    } else if aboveA {
                        aOnlyCount += 1
                    } else if aboveB {
                        bOnlyCount += 1
                    } else {
                        doubleNegCount += 1
                    }
                }
                if let physB = physBOverride {
                    physB.withUnsafeBufferPointer { pbBuf in
                        let pb = pbBuf.baseAddress!
                        if let indices {
                            for idx in indices { accum(physA(pA[idx]), pb[idx]) }
                        } else {
                            for i in 0..<totalCount { accum(physA(pA[i]), pb[i]) }
                        }
                    }
                } else {
                    if let indices {
                        for idx in indices {
                            let b = calBId ? Double(pB[idx]) : calB.physicalValue(forUInt16: pB[idx])
                            accum(physA(pA[idx]), b)
                        }
                    } else {
                        for i in 0..<totalCount {
                            let b = calBId ? Double(pB[i]) : calB.physicalValue(forUInt16: pB[i])
                            accum(physA(pA[i]), b)
                        }
                    }
                }
            }
        }

        let m1 = sumAAll > 1e-12 ? min(1.0, max(0.0, sumAColoc / sumAAll)) : 0.0
        let m2 = sumBAll > 1e-12 ? min(1.0, max(0.0, sumBColoc / sumBAll)) : 0.0
        var rThr = 0.0
        if thrCount > 1 {
            let d = sqrt(max(0.0, thrM2A * thrM2B))
            if d > 1e-12 {
                rThr = min(1.0, max(-1.0, thrC / d))
            }
        }

        // Log-normalized cytofluorogram
        let maxCell = rawGrid.max() ?? 1
        let logDenom = max(1e-6, log(Double(maxCell) + 1.0))
        let cyto = rawGrid.map { c -> Float in
            c > 0 ? Float(log(Double(c) + 1.0) / logDenom) : 0
        }

        let physA0 = calA.physicalValue(forUInt16: rawMinA)
        let physA1 = calA.physicalValue(forUInt16: rawMaxA)
        let axisAPhysLo = minAPhys.isFinite ? minAPhys : min(physA0, physA1)
        let axisAPhysHi = maxAPhys.isFinite ? maxAPhys : max(physA0, physA1)
        let physB0 = calB.physicalValue(forUInt16: rawMinB)
        let physB1 = calB.physicalValue(forUInt16: rawMaxB)
        let axisBPhysLo = minBPhys.isFinite ? minBPhys : min(physB0, physB1)
        let axisBPhysHi = maxBPhys.isFinite ? maxBPhys : max(physB0, physB1)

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
            axisAMin: rawMinA,
            axisAMax: rawMaxA,
            axisBMin: rawMinB,
            axisBMax: rawMaxB,
            doublePositivePixels: thrCount,
            aOnlyPixels: aOnlyCount,
            bOnlyPixels: bOnlyCount,
            doubleNegativePixels: doubleNegCount,
            thresholdMethodUsed: thresholdMethodUsed,
            thresholdAPhysical: reportThreshAPhys,
            thresholdBPhysical: reportThreshBPhys,
            axisAPhysicalMin: min(axisAPhysLo, axisAPhysHi),
            axisAPhysicalMax: max(axisAPhysLo, axisAPhysHi),
            axisBPhysicalMin: min(axisBPhysLo, axisBPhysHi),
            axisBPhysicalMax: max(axisBPhysLo, axisBPhysHi)
        )
    }

    // MARK: - Full 16-Bit Precision Costes Auto-Threshold (Exact 1D Key Reduction)

    @inline(__always)
    private static func uint16Value(forPhysical p: Double, calibration cal: IntensityCalibration) -> UInt16 {
        if cal.isIdentity {
            return UInt16(clamping: Int(max(0.0, min(65535.0, p)).rounded()))
        }
        guard cal.scale.isFinite, abs(cal.scale) > 1e-18 else { return 0 }
        let v = (p - cal.offset) / cal.scale
        guard v.isFinite else { return 0 }
        let raw = cal.isInverted ? (65535.0 - v) : v
        return UInt16(clamping: Int(max(0.0, min(65535.0, raw)).rounded()))
    }

    private static func otsuFallbackThreshold(pixels: [UInt16], indices: [Int]?) -> UInt16 {
        var counts = [Int](repeating: 0, count: 65536)
        pixels.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            if let indices {
                for idx in indices { counts[Int(base[idx])] += 1 }
            } else {
                for i in 0..<buf.count { counts[Int(base[i])] += 1 }
            }
        }
        return ThresholdEngine.autoThreshold(method: .otsu, histogram65536: counts)
    }

    /// Exact Costes (2004) auto-threshold at full 16-bit precision without 128-bin quantization.
    /// Exploits the exact algebraic equivalence: for `slope > 0`, pixel `i` belongs to the L-shaped
    /// sub-threshold region `A_i < tA || B_i < slope * tA + intercept` iff `k_i < tA`, where
    /// `k_i = min(A_i, (B_i - intercept) / slope)`. Walking prefix sums in centered coordinates
    /// `(A_i - meanA, B_i - meanB)` evaluates all 65,536 thresholds in O(N + 65536) with zero
    /// hot-pixel coarsening and zero catastrophic cancellation.
    private static func costesThresholdExact(
        pixelsA: [UInt16],
        calA: IntensityCalibration,
        pixelsB: [UInt16],
        physBOverride: [Double]?,
        calB: IntensityCalibration,
        indices: [Int]?,
        totalCount: Int,
        meanSigA: Double,
        meanSigB: Double,
        minSigA: Double,
        maxSigA: Double,
        minSigB: Double,
        maxSigB: Double,
        maxAPhys: Double,
        maxBPhys: Double,
        slope: Double,
        intercept: Double
    ) -> (tSigA: Double, tSigB: Double) {
        let calAId = calA.isIdentity
        let calBId = calB.isIdentity && physBOverride == nil
        let invA = calA.isInverted
        let invB = calB.isInverted
        let invSlope = 1.0 / slope

        @inline(__always)
        func sigA(_ raw: UInt16) -> Double {
            let p = calA.physicalValue(forUInt16: raw)
            return invA ? (maxAPhys - p) : p
        }

        @inline(__always)
        func sigBFromPhys(_ p: Double) -> Double {
            invB ? (maxBPhys - p) : p
        }

        @inline(__always)
        func sigB(_ raw: UInt16) -> Double {
            let p = calBId ? Double(raw) : calB.physicalValue(forUInt16: raw)
            return invB ? (maxBPhys - p) : p
        }

        // Exact 65,536-bucket integer-level path for identity uint16 channel A (1-count precision over 0...65535).
        if calAId {
            let bucketCount = 65_537
            var cnt = [Int](repeating: 0, count: bucketCount)
            var sumA = [Double](repeating: 0, count: bucketCount)
            var sumB = [Double](repeating: 0, count: bucketCount)
            var sumAA = [Double](repeating: 0, count: bucketCount)
            var sumBB = [Double](repeating: 0, count: bucketCount)
            var sumAB = [Double](repeating: 0, count: bucketCount)

            pixelsA.withUnsafeBufferPointer { bufA in
                pixelsB.withUnsafeBufferPointer { bufB in
                    let pA = bufA.baseAddress!, pB = bufB.baseAddress!
                    @inline(__always)
                    func scatter(_ a: Double, _ b: Double) {
                        let k = min(a, (b - intercept) * invSlope)
                        guard k.isFinite else { return }
                        let bucket: Int
                        if k < 0.0 {
                            bucket = 0
                        } else if k >= 65_535.0 {
                            bucket = 65_536
                        } else {
                            bucket = Int(floor(k)) + 1
                        }
                        let da = a - meanSigA
                        let db = b - meanSigB
                        cnt[bucket] += 1
                        sumA[bucket] += da
                        sumB[bucket] += db
                        sumAA[bucket] += da * da
                        sumBB[bucket] += db * db
                        sumAB[bucket] += da * db
                    }
                    if let physB = physBOverride {
                        physB.withUnsafeBufferPointer { pbBuf in
                            let pb = pbBuf.baseAddress!
                            if let indices {
                                for idx in indices { scatter(Double(pA[idx]), sigBFromPhys(pb[idx])) }
                            } else {
                                for i in 0..<totalCount { scatter(Double(pA[i]), sigBFromPhys(pb[i])) }
                            }
                        }
                    } else {
                        if let indices {
                            for idx in indices {
                                scatter(Double(pA[idx]), sigB(pB[idx]))
                            }
                        } else {
                            for i in 0..<totalCount {
                                scatter(Double(pA[i]), sigB(pB[i]))
                            }
                        }
                    }
                }
            }

            let minAInt = max(0, min(65_535, Int(minSigA.rounded(.down))))
            let maxAInt = max(minAInt, min(65_535, Int(maxSigA.rounded(.up))))
            var n = 0
            var sA = 0.0, sB = 0.0, sAA = 0.0, sBB = 0.0, sAB = 0.0
            var highestZeroTA: Int? = nil
            var lowestValidTA: Int? = nil

            for t in 0...maxAInt {
                let c = cnt[t]
                if c > 0 {
                    n += c
                    sA += sumA[t]
                    sB += sumB[t]
                    sAA += sumAA[t]
                    sBB += sumBB[t]
                    sAB += sumAB[t]
                }
                guard t >= minAInt + 1, n > 10 else { continue }
                if lowestValidTA == nil { lowestValidTA = t }
                let invN = 1.0 / Double(n)
                let vX = sAA - sA * sA * invN
                let vY = sBB - sB * sB * invN
                let cov = sAB - sA * sB * invN
                if vX <= 1e-12 || vY <= 1e-12 || cov <= 0.0 {
                    highestZeroTA = t
                }
            }

            let chosenTA = highestZeroTA
                ?? lowestValidTA
                ?? Int((minSigA + (maxSigA - minSigA) * 0.2).rounded())
            let tAVal = Double(max(minAInt, min(maxAInt, chosenTA)))
            let tBVal = max(minSigB, min(maxSigB, slope * tAVal + intercept))
            return (tAVal, tBVal)
        }

        // Continuous physical path for calibrated non-identity planes (e.g. Float32, signed Int16, inverted).
        if totalCount <= 262_144 {
            struct SampleKey {
                let k: Double
                let da: Double
                let db: Double
            }
            var entries: [SampleKey] = []
            entries.reserveCapacity(totalCount)
            pixelsA.withUnsafeBufferPointer { bufA in
                pixelsB.withUnsafeBufferPointer { bufB in
                    let pA = bufA.baseAddress!, pB = bufB.baseAddress!
                    @inline(__always)
                    func push(_ a: Double, _ b: Double) {
                        let k = min(a, (b - intercept) * invSlope)
                        guard k.isFinite else { return }
                        entries.append(SampleKey(k: k, da: a - meanSigA, db: b - meanSigB))
                    }
                    if let physB = physBOverride {
                        physB.withUnsafeBufferPointer { pbBuf in
                            let pb = pbBuf.baseAddress!
                            if let indices {
                                for idx in indices { push(sigA(pA[idx]), sigBFromPhys(pb[idx])) }
                            } else {
                                for i in 0..<totalCount { push(sigA(pA[i]), sigBFromPhys(pb[i])) }
                            }
                        }
                    } else {
                        if let indices {
                            for idx in indices {
                                push(sigA(pA[idx]), sigB(pB[idx]))
                            }
                        } else {
                            for i in 0..<totalCount {
                                push(sigA(pA[i]), sigB(pB[i]))
                            }
                        }
                    }
                }
            }
            entries.sort { $0.k < $1.k }
            var n = 0
            var sA = 0.0, sB = 0.0, sAA = 0.0, sBB = 0.0, sAB = 0.0
            var highestZeroTA: Double? = nil
            var lowestValidTA: Double? = nil
            var i = 0
            while i < entries.count {
                let kCur = entries[i].k
                while i < entries.count && entries[i].k == kCur {
                    let e = entries[i]
                    n += 1
                    sA += e.da
                    sB += e.db
                    sAA += e.da * e.da
                    sBB += e.db * e.db
                    sAB += e.da * e.db
                    i += 1
                }
                guard i < entries.count, n > 10 else { continue }
                let candTA = entries[i].k
                if lowestValidTA == nil { lowestValidTA = candTA }
                let invN = 1.0 / Double(n)
                let vX = sAA - sA * sA * invN
                let vY = sBB - sB * sB * invN
                let cov = sAB - sA * sB * invN
                if vX <= 1e-12 || vY <= 1e-12 || cov <= 0.0 {
                    highestZeroTA = candTA
                }
            }
            let chosen = highestZeroTA ?? lowestValidTA ?? (minSigA + (maxSigA - minSigA) * 0.2)
            let tAVal = max(minSigA, min(maxSigA, chosen))
            let tBVal = max(minSigB, min(maxSigB, slope * tAVal + intercept))
            return (tAVal, tBVal)
        }

        // Large-image (>262K px) calibrated physical path: 65,536-bin exact 16-bit lattice over [minSigA, maxSigA].
        let bins = 65_536
        let bucketCount = bins + 1
        let span = max(1e-12, maxSigA - minSigA)
        let invSpan = Double(bins - 1) / span
        var cnt = [Int](repeating: 0, count: bucketCount)
        var sumA = [Double](repeating: 0, count: bucketCount)
        var sumB = [Double](repeating: 0, count: bucketCount)
        var sumAA = [Double](repeating: 0, count: bucketCount)
        var sumBB = [Double](repeating: 0, count: bucketCount)
        var sumAB = [Double](repeating: 0, count: bucketCount)

        pixelsA.withUnsafeBufferPointer { bufA in
            pixelsB.withUnsafeBufferPointer { bufB in
                let pA = bufA.baseAddress!, pB = bufB.baseAddress!
                @inline(__always)
                func scatter(_ a: Double, _ b: Double) {
                    let k = min(a, (b - intercept) * invSlope)
                    guard k.isFinite else { return }
                    let pos = (k - minSigA) * invSpan
                    let bucket: Int
                    if pos < 0.0 {
                        bucket = 0
                    } else if pos >= Double(bins - 1) {
                        bucket = bins
                    } else {
                        bucket = Int(floor(pos)) + 1
                    }
                    let da = a - meanSigA
                    let db = b - meanSigB
                    cnt[bucket] += 1
                    sumA[bucket] += da
                    sumB[bucket] += db
                    sumAA[bucket] += da * da
                    sumBB[bucket] += db * db
                    sumAB[bucket] += da * db
                }
                if let physB = physBOverride {
                    physB.withUnsafeBufferPointer { pbBuf in
                        let pb = pbBuf.baseAddress!
                        if let indices {
                            for idx in indices { scatter(sigA(pA[idx]), sigBFromPhys(pb[idx])) }
                        } else {
                            for i in 0..<totalCount { scatter(sigA(pA[i]), sigBFromPhys(pb[i])) }
                        }
                    }
                } else {
                    if let indices {
                        for idx in indices {
                            scatter(sigA(pA[idx]), sigB(pB[idx]))
                        }
                    } else {
                        for i in 0..<totalCount {
                            scatter(sigA(pA[i]), sigB(pB[i]))
                        }
                    }
                }
            }
        }

        var n = 0
        var sA = 0.0, sB = 0.0, sAA = 0.0, sBB = 0.0, sAB = 0.0
        var highestZeroBin: Int? = nil
        var lowestValidBin: Int? = nil
        for b in 0..<bins {
            let c = cnt[b]
            if c > 0 {
                n += c
                sA += sumA[b]
                sB += sumB[b]
                sAA += sumAA[b]
                sBB += sumBB[b]
                sAB += sumAB[b]
            }
            guard b >= 1, n > 10 else { continue }
            if lowestValidBin == nil { lowestValidBin = b }
            let invN = 1.0 / Double(n)
            let vX = sAA - sA * sA * invN
            let vY = sBB - sB * sB * invN
            let cov = sAB - sA * sB * invN
            if vX <= 1e-12 || vY <= 1e-12 || cov <= 0.0 {
                highestZeroBin = b
            }
        }
        let chosenBin = highestZeroBin ?? lowestValidBin ?? Int(Double(bins - 1) * 0.2)
        let tAVal = minSigA + (Double(chosenBin) / Double(bins - 1)) * span
        let tBVal = max(minSigB, min(maxSigB, slope * tAVal + intercept))
        return (tAVal, tBVal)
    }
}
