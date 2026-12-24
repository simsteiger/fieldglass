import Foundation

// MARK: - Multi-Mode Z-Stack Projection Engine (Max / Mean / Sum / StdDev / Depth-Color)

public enum ZProjectionKind: String, CaseIterable, Identifiable, Sendable {
    case max = "Max (MIP)"
    case mean = "Mean"
    case sum = "Sum"
    case stdDev = "StdDev"
    case depthColor = "Depth Color"

    public var id: String { rawValue }
    public var shortLabel: String {
        switch self {
        case .max: return "Max"
        case .mean: return "Mean"
        case .sum: return "Sum"
        case .stdDev: return "StdDev"
        case .depthColor: return "Depth"
        }
    }
}

public enum ZProjectionEngine {
    /// Projects a non-empty array of equal-dimension Z-slices (`[z][pixel]`) into a single uint16 plane
    /// using the requested Fiji/ImageJ-compatible Z-projection mode.
    public static func project(slices: [[UInt16]], width: Int, height: Int, kind: ZProjectionKind) -> [UInt16] {
        let count = width * height
        guard count > 0, !slices.isEmpty else { return [] }
        if slices.count == 1 {
            return slices[0].count == count ? slices[0] : Array(slices[0].prefix(count))
        }
        let zCount = slices.count
        var out = [UInt16](repeating: 0, count: count)

        switch kind {
        case .max:
            for z in 0..<zCount {
                let s = slices[z]
                guard s.count == count else { continue }
                for i in 0..<count {
                    if s[i] > out[i] { out[i] = s[i] }
                }
            }
            return out

        case .mean:
            var acc = [Double](repeating: 0, count: count)
            for z in 0..<zCount {
                let s = slices[z]
                guard s.count == count else { continue }
                for i in 0..<count { acc[i] += Double(s[i]) }
            }
            let inv = 1.0 / Double(zCount)
            for i in 0..<count {
                out[i] = UInt16(clamping: Int((acc[i] * inv).rounded()))
            }
            return out

        case .sum:
            var acc = [Double](repeating: 0, count: count)
            var maxSum = 1.0
            for z in 0..<zCount {
                let s = slices[z]
                guard s.count == count else { continue }
                for i in 0..<count {
                    acc[i] += Double(s[i])
                }
            }
            for i in 0..<count where acc[i] > maxSum { maxSum = acc[i] }
            let scale = maxSum > 65535.0 ? (65535.0 / maxSum) : 1.0
            for i in 0..<count {
                out[i] = UInt16(clamping: Int((acc[i] * scale).rounded()))
            }
            return out

        case .stdDev:
            var sum = [Double](repeating: 0, count: count)
            var sumSq = [Double](repeating: 0, count: count)
            for z in 0..<zCount {
                let s = slices[z]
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
            return out

        case .depthColor:
            // Encodes the Z-index of the maximum-intensity slice into the upper uint16 range
            // weighted by signal presence (so Depth LUT / Fire / Viridis reveals axial Z height cleanly).
            var maxVal = [UInt16](repeating: 0, count: count)
            var argMax = [UInt16](repeating: 0, count: count)
            var globalMax: UInt16 = 1
            for z in 0..<zCount {
                let s = slices[z]
                guard s.count == count else { continue }
                let zU16 = UInt16(z)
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
            return out
        }
    }
}
