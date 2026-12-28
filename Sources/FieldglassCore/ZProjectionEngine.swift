import Foundation

// MARK: - Multi-Mode Z-Stack Projection Engine (Max / Mean / Median / Sum / StdDev / Depth-Color)

public enum ZProjectionKind: String, CaseIterable, Identifiable, Sendable {
    case max = "Max (MIP)"
    case mean = "Mean"
    case median = "Median"
    case sum = "Sum"
    case stdDev = "StdDev"
    case depthColor = "Depth Color"

    public var id: String { rawValue }
    public var shortLabel: String {
        switch self {
        case .max: return "Max"
        case .mean: return "Mean"
        case .median: return "Med"
        case .sum: return "Sum"
        case .stdDev: return "StdDev"
        case .depthColor: return "Depth"
        }
    }
}

public enum ZProjectionEngine {
    /// Clamps an optional 0-based inclusive substack `zRange` cleanly into `0...(sliceCount - 1)`.
    public static func clampedRange(_ zRange: ClosedRange<Int>?, sliceCount: Int) -> ClosedRange<Int> {
        guard sliceCount > 0 else { return 0...0 }
        let maxIdx = sliceCount - 1
        guard let r = zRange else { return 0...maxIdx }
        let lo = min(max(r.lowerBound, 0), maxIdx)
        let hi = min(max(r.upperBound, lo), maxIdx)
        return lo...hi
    }

    /// Projects a non-empty array of equal-dimension Z-slices (`[z][pixel]`) into a single uint16 plane
    /// using the requested Fiji/ImageJ-compatible Z-projection mode, optionally restricted to a 0-based
    /// inclusive substack `zRange` (clamped safely to `0...(slices.count - 1)`).
    public static func project(
        slices: [[UInt16]],
        width: Int,
        height: Int,
        kind: ZProjectionKind,
        zRange: ClosedRange<Int>? = nil
    ) -> [UInt16] {
        projectCalibrated(
            slices: slices,
            calibrations: nil,
            width: width,
            height: height,
            kind: kind,
            zRange: zRange
        ).pixels
    }

    /// Projects a non-empty array of `TIFFPlane` Z-slices into a calibrated `TIFFPlane`.
    /// When slices carry non-identity or differing `IntensityCalibration`s (e.g. Float32 stacks where each
    /// Z-slice was independently min/max normalized, signed Int16, UInt8, or WhiteIsZero), projection runs
    /// in native Double physical units and normalizes ONCE at the end with exact `IntensityCalibration`.
    /// For `.sum` projections exceeding `65535`, preserves the true rescale factor in `IntensityCalibration`.
    public static func project(
        planes: [TIFFPlane],
        kind: ZProjectionKind,
        zRange: ClosedRange<Int>? = nil
    ) -> TIFFPlane? {
        guard let first = planes.first else { return nil }
        let activeRange = clampedRange(zRange, sliceCount: planes.count)
        let activePlanes = Array(planes[activeRange])
        guard let base = activePlanes.first else { return nil }
        let slices = activePlanes.map(\.pixels)
        let calibrations = activePlanes.map(\.intensityCalibration)
        let (pixels, cal) = projectCalibrated(
            slices: slices,
            calibrations: calibrations,
            width: base.width,
            height: base.height,
            kind: kind,
            zRange: nil
        )
        let m = base.metadata
        let isFloat = m.isFloat32Source || cal.sourceType == "float32" || cal.sourceType == "float64"
        let newFloatMin: Float?
        let newFloatMax: Float?
        if isFloat {
            let lo = cal.offset
            let hi = cal.offset + 65535.0 * cal.scale
            let fLo = Float(lo), fHi = Float(hi)
            newFloatMin = fLo.isFinite ? fLo : nil
            newFloatMax = fHi.isFinite ? fHi : nil
        } else {
            newFloatMin = nil
            newFloatMax = nil
        }
        let updatedMeta = TIFFMetadata(
            width: m.width,
            height: m.height,
            bitsPerSample: m.bitsPerSample,
            samplesPerPixel: m.samplesPerPixel,
            compression: m.compression,
            photometricInterpretation: cal.isInverted ? 0 : 1,
            isBigEndian: m.isBigEndian,
            ifdOffset: m.ifdOffset,
            imageDescription: m.imageDescription,
            pageIndex: m.pageIndex,
            totalPages: m.totalPages,
            channelName: m.channelName,
            omeColorRGBA: m.omeColorRGBA,
            physicalSizeXUm: m.physicalSizeXUm,
            physicalSizeYUm: m.physicalSizeYUm,
            fileFormat: m.fileFormat,
            isFloat32Source: isFloat,
            floatMin: newFloatMin,
            floatMax: newFloatMax,
            isSignedInt16Source: activePlanes.count == 1 && kind != .stdDev ? m.isSignedInt16Source : false,
            intensityCalibration: cal
        )
        return TIFFPlane(url: first.url, metadata: updatedMeta, pixels: pixels)
    }

    /// Projects Z-slices with optional per-slice `IntensityCalibration`s, returning both the normalized
    /// 16-bit display pixels and the resulting exact `IntensityCalibration`.
    public static func projectCalibrated(
        slices: [[UInt16]],
        calibrations: [IntensityCalibration]? = nil,
        width: Int,
        height: Int,
        kind: ZProjectionKind,
        zRange: ClosedRange<Int>? = nil
    ) -> (pixels: [UInt16], calibration: IntensityCalibration) {
        let count = width * height
        guard count > 0, !slices.isEmpty else { return ([], .identity) }

        let activeRange = clampedRange(zRange, sliceCount: slices.count)
        let activeSlices: ArraySlice<[UInt16]> = slices[activeRange]
        let activeCals: [IntensityCalibration]
        if let calibrations, calibrations.count == slices.count {
            activeCals = Array(calibrations[activeRange])
        } else {
            activeCals = [IntensityCalibration](repeating: .identity, count: activeSlices.count)
        }
        let zCount = activeSlices.count

        if zCount == 1, let only = activeSlices.first {
            if kind == .stdDev {
                let zeroCal = activeCals[0].isIdentity
                    ? IntensityCalibration.identity
                    : IntensityCalibration(scale: 0.0, offset: 0.0, sourceType: activeCals[0].sourceType)
                return ([UInt16](repeating: 0, count: count), zeroCal)
            }
            let px = only.count == count ? only : Array(only.prefix(count))
            return (px, activeCals[0])
        }

        let needsPhysicalSpace = activeCals.contains { !$0.isIdentity }
        if needsPhysicalSpace {
            return projectPhysical(
                slices: Array(activeSlices),
                calibrations: activeCals,
                count: count,
                kind: kind
            )
        }

        var out = [UInt16](repeating: 0, count: count)

        switch kind {
        case .max:
            for s in activeSlices {
                guard s.count == count else { continue }
                for i in 0..<count {
                    if s[i] > out[i] { out[i] = s[i] }
                }
            }
            return (out, .identity)

        case .mean:
            var acc = [Double](repeating: 0, count: count)
            for s in activeSlices {
                guard s.count == count else { continue }
                for i in 0..<count { acc[i] += Double(s[i]) }
            }
            let inv = 1.0 / Double(zCount)
            for i in 0..<count {
                out[i] = UInt16(clamping: Int((acc[i] * inv).rounded()))
            }
            return (out, .identity)

        case .median:
            let validSlices = activeSlices.filter { $0.count == count }
            let n = validSlices.count
            guard n > 0 else { return (out, .identity) }
            if n == 1 { return (validSlices[0], .identity) }
            var buf = [UInt16](repeating: 0, count: n)
            let mid = n / 2
            let isEven = (n % 2 == 0)
            for i in 0..<count {
                for z in 0..<n {
                    buf[z] = validSlices[z][i]
                }
                buf.sort()
                if isEven {
                    let avg = (Int(buf[mid - 1]) + Int(buf[mid]) + 1) / 2
                    out[i] = UInt16(clamping: avg)
                } else {
                    out[i] = buf[mid]
                }
            }
            return (out, .identity)

        case .sum:
            var acc = [Double](repeating: 0, count: count)
            var maxSum = 0.0
            for s in activeSlices {
                guard s.count == count else { continue }
                for i in 0..<count {
                    acc[i] += Double(s[i])
                }
            }
            for i in 0..<count where acc[i] > maxSum { maxSum = acc[i] }
            if maxSum > 65535.0 {
                let scale = 65535.0 / maxSum
                for i in 0..<count {
                    out[i] = UInt16(clamping: Int((acc[i] * scale).rounded()))
                }
                return (out, IntensityCalibration(scale: maxSum / 65535.0, offset: 0.0, sourceType: "sum_proj"))
            } else {
                for i in 0..<count {
                    out[i] = UInt16(clamping: Int(acc[i].rounded()))
                }
                return (out, .identity)
            }

        case .stdDev:
            var sum = [Double](repeating: 0, count: count)
            var sumSq = [Double](repeating: 0, count: count)
            for s in activeSlices {
                guard s.count == count else { continue }
                for i in 0..<count {
                    let v = Double(s[i])
                    sum[i] += v
                    sumSq[i] += v * v
                }
            }
            let n = Double(zCount)
            let denom = max(1.0, n - 1.0)
            for i in 0..<count {
                let mean = sum[i] / n
                let v = max(0.0, (sumSq[i] - sum[i] * mean) / denom)
                out[i] = UInt16(clamping: Int(sqrt(v).rounded()))
            }
            return (out, .identity)

        case .depthColor:
            // Encodes the Z-index of the maximum-intensity slice into the upper uint16 range
            // weighted by signal presence (so Depth LUT / Fire / Viridis reveals axial Z height cleanly).
            var maxVal = [UInt16](repeating: 0, count: count)
            var argMax = [UInt16](repeating: 0, count: count)
            var globalMax: UInt16 = 1
            for (localZ, s) in activeSlices.enumerated() {
                guard s.count == count else { continue }
                let zU16 = UInt16(localZ)
                for i in 0..<count {
                    let v = s[i]
                    if v > maxVal[i] {
                        maxVal[i] = v
                        argMax[i] = zU16
                        if v > globalMax { globalMax = v }
                    }
                }
            }
            let zSpan = Double(max(1, zCount - 1))
            let bgFloor = Double(globalMax) * 0.03
            for i in 0..<count {
                if Double(maxVal[i]) <= bgFloor {
                    out[i] = 0
                } else {
                    let depthFrac = (Double(argMax[i]) + 0.5) / (zSpan + 1.0)
                    out[i] = UInt16(clamping: Int((depthFrac * 65535.0).rounded()))
                }
            }
            return (out, .identity)
        }
    }

    private static func projectPhysical(
        slices: [[UInt16]],
        calibrations: [IntensityCalibration],
        count: Int,
        kind: ZProjectionKind
    ) -> (pixels: [UInt16], calibration: IntensityCalibration) {
        let validPairs: [(pixels: [UInt16], cal: IntensityCalibration)] = zip(slices, calibrations)
            .compactMap { $0.0.count == count ? ($0.0, $0.1) : nil }
        let n = validPairs.count
        guard n > 0 else { return ([UInt16](repeating: 0, count: count), .identity) }
        if n == 1 {
            if kind == .stdDev {
                return ([UInt16](repeating: 0, count: count), IntensityCalibration(scale: 0.0, offset: 0.0, sourceType: validPairs[0].cal.sourceType))
            }
            return (validPairs[0].pixels, validPairs[0].cal)
        }

        let allInverted = validPairs.allSatisfy { $0.cal.isInverted }

        var out = [UInt16](repeating: 0, count: count)
        if kind == .depthColor {
            var bestVal = [Double](repeating: allInverted ? Double.infinity : -.infinity, count: count)
            var minVal = Double.infinity
            var maxVal = -Double.infinity
            var argBest = [UInt16](repeating: 0, count: count)
            for (localZ, pair) in validPairs.enumerated() {
                let zU16 = UInt16(clamping: localZ)
                let s = pair.pixels
                let cal = pair.cal
                for i in 0..<count {
                    let v = cal.physicalValue(forUInt16: s[i])
                    if v < minVal { minVal = v }
                    if v > maxVal { maxVal = v }
                    if allInverted {
                        if v < bestVal[i] {
                            bestVal[i] = v
                            argBest[i] = zU16
                        }
                    } else if v > bestVal[i] {
                        bestVal[i] = v
                        argBest[i] = zU16
                    }
                }
            }
            let zSpan = Double(max(1, n - 1))
            let bgThreshold = allInverted
                ? (maxVal - (maxVal - minVal) * 0.03)
                : (minVal + (maxVal - minVal) * 0.03)
            for i in 0..<count {
                let isBg = allInverted ? (bestVal[i] >= bgThreshold) : (bestVal[i] <= bgThreshold)
                if isBg {
                    out[i] = 0
                } else {
                    let depthFrac = (Double(argBest[i]) + 0.5) / (zSpan + 1.0)
                    out[i] = UInt16(clamping: Int((depthFrac * 65535.0).rounded()))
                }
            }
            return (out, IntensityCalibration(scale: 1.0, offset: 0.0, sourceType: "depth_proj"))
        }

        var acc = [Double](repeating: 0.0, count: count)
        switch kind {
        case .max:
            if allInverted {
                // WhiteIsZero: smallest raw value represents the brightest optical signal.
                for i in 0..<count { acc[i] = Double.infinity }
                for (s, cal) in validPairs {
                    for i in 0..<count {
                        let v = cal.physicalValue(forUInt16: s[i])
                        if v < acc[i] { acc[i] = v }
                    }
                }
            } else {
                for i in 0..<count { acc[i] = -.infinity }
                for (s, cal) in validPairs {
                    for i in 0..<count {
                        let v = cal.physicalValue(forUInt16: s[i])
                        if v > acc[i] { acc[i] = v }
                    }
                }
            }
        case .mean:
            for (s, cal) in validPairs {
                for i in 0..<count {
                    acc[i] += cal.physicalValue(forUInt16: s[i])
                }
            }
            let inv = 1.0 / Double(n)
            for i in 0..<count { acc[i] *= inv }
        case .median:
            var buf = [Double](repeating: 0.0, count: n)
            let mid = n / 2
            let isEven = (n % 2 == 0)
            for i in 0..<count {
                for z in 0..<n {
                    buf[z] = validPairs[z].cal.physicalValue(forUInt16: validPairs[z].pixels[i])
                }
                buf.sort()
                acc[i] = isEven ? 0.5 * (buf[mid - 1] + buf[mid]) : buf[mid]
            }
        case .sum:
            for (s, cal) in validPairs {
                for i in 0..<count {
                    acc[i] += cal.physicalValue(forUInt16: s[i])
                }
            }
        case .stdDev:
            var mean = [Double](repeating: 0.0, count: count)
            for (s, cal) in validPairs {
                for i in 0..<count {
                    mean[i] += cal.physicalValue(forUInt16: s[i])
                }
            }
            let invN = 1.0 / Double(n)
            for i in 0..<count { mean[i] *= invN }
            var sumSq = [Double](repeating: 0.0, count: count)
            for (s, cal) in validPairs {
                for i in 0..<count {
                    let d = cal.physicalValue(forUInt16: s[i]) - mean[i]
                    sumSq[i] += d * d
                }
            }
            let denom = max(1.0, Double(n - 1))
            for i in 0..<count {
                acc[i] = sqrt(max(0.0, sumSq[i] / denom))
            }
        case .depthColor:
            break
        }

        var lo = Double.infinity
        var hi = -Double.infinity
        for v in acc where v.isFinite {
            if v < lo { lo = v }
            if v > hi { hi = v }
        }
        let baseSource = validPairs[0].cal.sourceType
        let resultType = kind == .sum ? "sum_proj" : baseSource
        let outputInverted = allInverted && kind != .stdDev
        guard lo.isFinite && hi.isFinite else {
            return (out, IntensityCalibration(scale: 0.0, offset: 0.0, sourceType: resultType, isInverted: outputInverted))
        }
        let span = hi - lo
        if span > 0 {
            let invSpan = 65535.0 / span
            for i in 0..<count {
                let v = acc[i]
                guard v.isFinite else {
                    out[i] = 0
                    continue
                }
                let scaled = ((v - lo) * invSpan).rounded()
                let u16 = UInt16(clamping: Int(min(65535.0, max(0.0, scaled))))
                out[i] = outputInverted ? ~u16 : u16
            }
        } else if outputInverted {
            for i in 0..<count where acc[i].isFinite {
                out[i] = UInt16.max
            }
        }
        let cal = IntensityCalibration(
            scale: span > 0 ? span / 65535.0 : 0.0,
            offset: lo,
            sourceType: resultType,
            isInverted: outputInverted
        )
        return (out, cal)
    }
}
