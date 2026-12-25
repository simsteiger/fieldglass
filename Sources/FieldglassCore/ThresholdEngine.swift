import CoreGraphics
import Foundation

// MARK: - ImageJ-Compatible Auto-Thresholding & Connected-Component Particle Analysis

public enum AutoThresholdMethod: String, CaseIterable, Identifiable, Sendable {
    case otsu = "Otsu"
    case triangle = "Triangle"
    case yen = "Yen"
    case li = "Li"
    case moments = "Moments"

    public var id: String { rawValue }

    public var summary: String {
        switch self {
        case .otsu: return "Maximizes between-class variance (classic bimodal DAPI / nuclei)"
        case .triangle: return "Zack geometric triangle (ideal for sparse puncta / bright spots)"
        case .yen: return "Maximum correlation criterion (robust to faint foreground)"
        case .li: return "Minimum cross-entropy iterative threshold (balanced nuclei & cytoplasm)"
        case .moments: return "Tsai moment-preserving threshold"
        }
    }
}

public struct DetectedParticle: Identifiable, Sendable, Equatable {
    public let id: Int
    public let pixelCount: Int
    public let areaUm2: Double?
    public let bounds: CGRect
    public let centroid: CGPoint
    public let meanIntensity: Double
    public let maxIntensity: UInt16
    public let integratedDensity: Double

    public init(
        id: Int,
        pixelCount: Int,
        areaUm2: Double?,
        bounds: CGRect,
        centroid: CGPoint,
        meanIntensity: Double,
        maxIntensity: UInt16,
        integratedDensity: Double = 0
    ) {
        self.id = id
        self.pixelCount = pixelCount
        self.areaUm2 = areaUm2
        self.bounds = bounds
        self.centroid = centroid
        self.meanIntensity = meanIntensity
        self.maxIntensity = maxIntensity
        self.integratedDensity = integratedDensity
    }
}

public struct ParticleAnalysisSummary: Sendable, Equatable {
    public let lowerThreshold: UInt16
    public let upperThreshold: UInt16
    public let foregroundPixels: Int
    public let totalPixels: Int
    public let areaFractionPercent: Double
    public let particleCount: Int
    public let excludedEdgeCount: Int
    public let meanParticleAreaPx: Double
    public let meanParticleAreaUm2: Double?
    public let particles: [DetectedParticle]

    public init(
        lowerThreshold: UInt16,
        upperThreshold: UInt16,
        foregroundPixels: Int,
        totalPixels: Int,
        areaFractionPercent: Double,
        particleCount: Int,
        excludedEdgeCount: Int = 0,
        meanParticleAreaPx: Double,
        meanParticleAreaUm2: Double?,
        particles: [DetectedParticle]
    ) {
        self.lowerThreshold = lowerThreshold
        self.upperThreshold = upperThreshold
        self.foregroundPixels = foregroundPixels
        self.totalPixels = totalPixels
        self.areaFractionPercent = areaFractionPercent
        self.particleCount = particleCount
        self.excludedEdgeCount = excludedEdgeCount
        self.meanParticleAreaPx = meanParticleAreaPx
        self.meanParticleAreaUm2 = meanParticleAreaUm2
        self.particles = particles
    }
}

public enum ThresholdEngine {

    /// Computes a 16-bit auto-threshold (inclusive lower bound) on an exact 65,536-bin histogram
    /// by compressing the active dynamic range `[minBin...maxBin]` to 256 bins (matching ImageJ's AutoThresholder)
    /// and mapping the threshold cleanly back into uint16 counts (`< 0.2 ms`).
    public static func autoThreshold(
        method: AutoThresholdMethod,
        pixels: [UInt16],
        stats: ChannelStats? = nil
    ) -> UInt16 {
        let counts = HistogramMath.histogramCounts(pixels: pixels)
        return autoThreshold(method: method, histogram65536: counts)
    }

    public static func autoThreshold(
        method: AutoThresholdMethod,
        histogram65536 counts: [Int]
    ) -> UInt16 {
        guard counts.count == 65536 else { return 0 }
        var minBin = 65535
        var maxBin = 0
        var total = 0
        for i in 0..<65536 {
            let c = counts[i]
            if c > 0 {
                if i < minBin { minBin = i }
                if i > maxBin { maxBin = i }
                total += c
            }
        }
        guard total > 0, maxBin > minBin else { return UInt16(clamping: minBin) }

        // Bin active range [minBin...maxBin] into 256 bins for exact ImageJ algorithm stability & speed.
        let bins = 256
        var h = [Double](repeating: 0, count: bins)
        let span = Double(maxBin - minBin)
        for v in minBin...maxBin {
            let c = counts[v]
            if c == 0 { continue }
            let b = min(bins - 1, Int((Double(v - minBin) / span * Double(bins - 1)).rounded()))
            h[b] += Double(c)
        }

        let binIdx: Int
        switch method {
        case .otsu:     binIdx = otsuBin(h, total: Double(total))
        case .triangle: binIdx = triangleBin(h)
        case .yen:      binIdx = yenBin(h, total: Double(total))
        case .li:       binIdx = liBin(h, total: Double(total))
        case .moments:  binIdx = momentsBin(h, total: Double(total))
        }
        let mapped = Double(minBin) + (Double(binIdx) / Double(bins - 1)) * span
        return UInt16(clamping: Int(mapped.rounded()))
    }

    // MARK: Classic ImageJ Auto-Threshold Algorithms

    private static func otsuBin(_ h: [Double], total: Double) -> Int {
        var sumAll = 0.0
        for i in 0..<h.count { sumAll += Double(i) * h[i] }
        var wB = 0.0
        var sumB = 0.0
        var bestVar = -1.0
        var bestT = 0
        for t in 0..<(h.count - 1) {
            wB += h[t]
            if wB <= 0 { continue }
            let wF = total - wB
            if wF <= 0 { break }
            sumB += Double(t) * h[t]
            let mB = sumB / wB
            let mF = (sumAll - sumB) / wF
            let diff = mB - mF
            let between = wB * wF * diff * diff
            if between > bestVar {
                bestVar = between
                bestT = t + 1
            }
        }
        return min(h.count - 1, bestT)
    }

    private static func triangleBin(_ h: [Double]) -> Int {
        let n = h.count
        var minI = 0
        while minI < n - 1 && h[minI] == 0 { minI += 1 }
        var maxI = n - 1
        while maxI > minI && h[maxI] == 0 { maxI -= 1 }
        var peakI = minI
        var peakVal = -1.0
        for i in minI...maxI {
            if h[i] > peakVal {
                peakVal = h[i]
                peakI = i
            }
        }
        guard peakVal > 0, maxI > minI else { return peakI }

        // Choose the longer tail from peak (right tail for dark-background fluorescence).
        let searchRight = (maxI - peakI) >= (peakI - minI)
        let x1 = Double(peakI), y1 = peakVal
        let x2 = Double(searchRight ? maxI : minI), y2 = h[searchRight ? maxI : minI]
        let dx = x2 - x1
        let dy = y2 - y1
        let denom = hypot(dx, dy)
        guard denom > 0 else { return peakI }

        let start = searchRight ? peakI : minI
        let end = searchRight ? maxI : peakI
        let sign = searchRight ? 1.0 : -1.0
        var bestDist = -1.0
        var bestT = peakI
        for i in start...end {
            // Signed perpendicular distance strictly below the peak-to-tail chord
            // (negative for secondary peaks protruding above the chord).
            let signedDist = sign * (dy * Double(i) - dx * h[i] + x2 * y1 - y2 * x1) / denom
            if signedDist > bestDist {
                bestDist = signedDist
                bestT = i
            }
        }
        return min(n - 1, bestT + (searchRight ? 1 : 0))
    }

    private static func yenBin(_ h: [Double], total: Double) -> Int {
        let n = h.count
        let p = h.map { $0 / total }
        var P1 = [Double](repeating: 0, count: n)
        var P1Sq = [Double](repeating: 0, count: n)
        var P2Sq = [Double](repeating: 0, count: n)

        P1[0] = p[0]
        P1Sq[0] = p[0] * p[0]
        for i in 1..<n {
            P1[i] = P1[i - 1] + p[i]
            P1Sq[i] = P1Sq[i - 1] + p[i] * p[i]
        }
        P2Sq[n - 1] = 0
        for i in stride(from: n - 2, through: 0, by: -1) {
            P2Sq[i] = P2Sq[i + 1] + p[i + 1] * p[i + 1]
        }

        var bestCrit = -Double.greatestFiniteMagnitude
        var bestT = 0
        for t in 0..<(n - 1) {
            let p1 = P1[t]
            let p2 = 1.0 - p1
            guard p1 > 1e-12, p2 > 1e-12, P1Sq[t] > 1e-18, P2Sq[t] > 1e-18 else { continue }
            let crit = -log(P1Sq[t] * P2Sq[t]) + 2.0 * log(p1 * p2)
            if crit > bestCrit {
                bestCrit = crit
                bestT = t + 1
            }
        }
        return min(n - 1, bestT)
    }

    private static func liBin(_ h: [Double], total: Double) -> Int {
        let n = h.count
        var mean = 0.0
        for i in 0..<n { mean += Double(i) * h[i] }
        mean /= max(1.0, total)
        var newT = mean
        var oldT = -1.0
        var iter = 0
        while abs(newT - oldT) > 0.5 && iter < 64 {
            iter += 1
            oldT = newT
            let tInt = max(0, min(n - 2, Int(oldT.rounded())))
            var sumB = 0.0, cntB = 0.0
            for i in 0...tInt { sumB += Double(i) * h[i]; cntB += h[i] }
            var sumF = 0.0, cntF = 0.0
            for i in (tInt + 1)..<n { sumF += Double(i) * h[i]; cntF += h[i] }
            let mB = cntB > 0 ? max(1e-6, sumB / cntB) : 1e-6
            let mF = cntF > 0 ? max(1e-6, sumF / cntF) : 1e-6
            let denom = log(mF) - log(mB)
            guard abs(denom) > 1e-9 else { break }
            newT = (mF - mB) / denom
        }
        return max(1, min(n - 1, Int(newT.rounded())))
    }

    private static func momentsBin(_ h: [Double], total: Double) -> Int {
        let n = h.count
        var m0 = 1.0, m1 = 0.0, m2 = 0.0, m3 = 0.0
        for i in 0..<n {
            let p = h[i] / total
            let x = Double(i)
            m1 += x * p
            m2 += x * x * p
            m3 += x * x * x * p
        }
        let cd = m0 * m2 - m1 * m1
        guard abs(cd) > 1e-12 else { return otsuBin(h, total: total) }
        let c0 = (-m2 * m2 + m1 * m3) / cd
        let c1 = (m0 * (-m3) + m2 * m1) / cd
        let disc = c1 * c1 - 4.0 * c0
        guard disc >= 0 else { return otsuBin(h, total: total) }
        let z0 = 0.5 * (-c1 - sqrt(disc))
        let z1 = 0.5 * (-c1 + sqrt(disc))
        guard abs(z1 - z0) > 1e-12 else { return otsuBin(h, total: total) }
        let p0 = (z1 - m1) / (z1 - z0)
        var sum = 0.0
        for i in 0..<(n - 1) {
            sum += h[i] / total
            if sum >= p0 - 1e-9 { return min(n - 2, i + 1) }
        }
        return n / 2
    }

    // MARK: Fast Connected-Component Particle Counter (8-connected BFS, ROI-aware)

    public static func analyzeParticles(
        plane: TIFFPlane,
        lower: UInt16,
        upper: UInt16 = 65535,
        minAreaPx: Int = 4,
        maxAreaPx: Int = Int.max,
        excludeEdges: Bool = false,
        roi: CGRect? = nil,
        physicalSizeXUm: Double? = nil,
        maxReportedParticles: Int = 2000
    ) -> ParticleAnalysisSummary {
        let w = plane.width
        let h = plane.height
        let x0 = roi.map { max(0, min(w, Int(floor($0.minX)))) } ?? 0
        let y0 = roi.map { max(0, min(h, Int(floor($0.minY)))) } ?? 0
        let x1 = roi.map { max(x0, min(w, Int(ceil($0.maxX)))) } ?? w
        let y1 = roi.map { max(y0, min(h, Int(ceil($0.maxY)))) } ?? h
        let rw = max(0, x1 - x0)
        let rh = max(0, y1 - y0)
        let totalPx = rw * rh
        guard rw > 0, rh > 0 else {
            return ParticleAnalysisSummary(
                lowerThreshold: lower, upperThreshold: upper, foregroundPixels: 0, totalPixels: 0,
                areaFractionPercent: 0, particleCount: 0, excludedEdgeCount: 0, meanParticleAreaPx: 0,
                meanParticleAreaUm2: nil, particles: []
            )
        }

        let lo = min(lower, upper)
        let hi = max(lower, upper)
        var mask = [UInt8](repeating: 0, count: totalPx)
        var fgCount = 0
        plane.pixels.withUnsafeBufferPointer { buf in
            let base = buf.baseAddress!
            for ry in 0..<rh {
                let sRow = (y0 + ry) * w + x0
                let dRow = ry * rw
                for rx in 0..<rw {
                    let v = base[sRow + rx]
                    if v >= lo && v <= hi {
                        mask[dRow + rx] = 1
                        fgCount += 1
                    }
                }
            }
        }

        // Fast BFS connected components (8-connected)
        var queue = [Int]()
        queue.reserveCapacity(1024)
        var particles: [DetectedParticle] = []
        var totalParticleCount = 0
        var excludedEdgeCount = 0
        var totalParticlePx = 0
        let pxAreaUm2 = physicalSizeXUm.flatMap { $0 > 0 ? ($0 * $0) : nil }
        let neighbors = [(-1, -1), (0, -1), (1, -1), (-1, 0), (1, 0), (-1, 1), (0, 1), (1, 1)]

        plane.pixels.withUnsafeBufferPointer { buf in
            let base = buf.baseAddress!
            for startIdx in 0..<totalPx where mask[startIdx] == 1 {
                mask[startIdx] = 2
                queue.removeAll(keepingCapacity: true)
                queue.append(startIdx)
                var head = 0
                var minX = rw, maxX = 0, minY = rh, maxY = 0
                var sumX = 0.0, sumY = 0.0, sumVal = 0.0
                var maxVal: UInt16 = 0
                var touchesEdge = false
                while head < queue.count {
                    let cur = queue[head]
                    head += 1
                    let cx = cur % rw
                    let cy = cur / rw
                    if cx == 0 || cx == rw - 1 || cy == 0 || cy == rh - 1 {
                        touchesEdge = true
                    }
                    if cx < minX { minX = cx }
                    if cx > maxX { maxX = cx }
                    if cy < minY { minY = cy }
                    if cy > maxY { maxY = cy }
                    let gx = x0 + cx
                    let gy = y0 + cy
                    sumX += Double(gx) + 0.5
                    sumY += Double(gy) + 0.5
                    let v = base[gy * w + gx]
                    sumVal += Double(v)
                    if v > maxVal { maxVal = v }
                    for (dx, dy) in neighbors {
                        let nx = cx + dx, ny = cy + dy
                        if nx >= 0 && nx < rw && ny >= 0 && ny < rh {
                            let ni = ny * rw + nx
                            if mask[ni] == 1 {
                                mask[ni] = 2
                                queue.append(ni)
                            }
                        }
                    }
                }
                let area = queue.count
                guard area >= minAreaPx && area <= maxAreaPx else { continue }
                if excludeEdges && touchesEdge {
                    excludedEdgeCount += 1
                    continue
                }
                totalParticleCount += 1
                totalParticlePx += area
                if particles.count < maxReportedParticles {
                    particles.append(DetectedParticle(
                        id: totalParticleCount,
                        pixelCount: area,
                        areaUm2: pxAreaUm2.map { Double(area) * $0 },
                        bounds: CGRect(x: x0 + minX, y: y0 + minY, width: maxX - minX + 1, height: maxY - minY + 1),
                        centroid: CGPoint(x: sumX / Double(area), y: sumY / Double(area)),
                        meanIntensity: sumVal / Double(area),
                        maxIntensity: maxVal,
                        integratedDensity: sumVal
                    ))
                }
            }
        }

        let meanPx = totalParticleCount > 0 ? Double(totalParticlePx) / Double(totalParticleCount) : 0
        return ParticleAnalysisSummary(
            lowerThreshold: lo,
            upperThreshold: hi,
            foregroundPixels: fgCount,
            totalPixels: totalPx,
            areaFractionPercent: totalPx > 0 ? (Double(fgCount) / Double(totalPx)) * 100.0 : 0,
            particleCount: totalParticleCount,
            excludedEdgeCount: excludedEdgeCount,
            meanParticleAreaPx: meanPx,
            meanParticleAreaUm2: pxAreaUm2.map { meanPx * $0 },
            particles: particles
        )
    }
}
