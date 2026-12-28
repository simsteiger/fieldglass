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
    public let maxPhysical: Double
    public let perimeterPx: Double
    public let perimeterUm: Double?

    public init(
        id: Int,
        pixelCount: Int,
        areaUm2: Double?,
        bounds: CGRect,
        centroid: CGPoint,
        meanIntensity: Double,
        maxIntensity: UInt16,
        integratedDensity: Double = 0,
        maxPhysical: Double? = nil,
        perimeterPx: Double? = nil,
        perimeterUm: Double? = nil
    ) {
        self.id = id
        self.pixelCount = pixelCount
        self.areaUm2 = areaUm2
        self.bounds = bounds
        self.centroid = centroid
        self.meanIntensity = meanIntensity
        self.maxIntensity = maxIntensity
        self.integratedDensity = integratedDensity
        self.maxPhysical = maxPhysical ?? Double(maxIntensity)
        if let p = perimeterPx, p.isFinite, p > 0 {
            self.perimeterPx = p
        } else {
            let bw = max(1.0, Double(bounds.width))
            let bh = max(1.0, Double(bounds.height))
            self.perimeterPx = max(1.0, 2.0 * (bw + bh) * (Double.pi / 4.0))
        }
        self.perimeterUm = perimeterUm
    }

    /// True isoperimetric circularity `4πA / P²` clamped to `[0, 1]` using Marching-Squares perimeter
    /// (in physical units when calibrated for anisotropic pixels, or pixel units otherwise).
    public var circularity: Double {
        if let aUm2 = areaUm2, let pUm = perimeterUm, aUm2.isFinite, pUm.isFinite, aUm2 > 0, pUm > 0 {
            return min(1.0, max(0.0, (4.0 * Double.pi * aUm2) / (pUm * pUm)))
        }
        guard pixelCount > 0, perimeterPx.isFinite, perimeterPx > 0 else { return 0.0 }
        return min(1.0, max(0.0, (4.0 * Double.pi * Double(pixelCount)) / (perimeterPx * perimeterPx)))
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

    /// Computes a 16-bit auto-threshold (inclusive lower bound) directly on an exact 65,536-bin histogram
    /// (zero +128 bin-center bias!). Otsu, Yen, Li, and Moments operate at full 16-bit resolution over
    /// `[minBin...maxBin]`; Triangle uses exact 1:1 bins when `span <= 255` and equal-width floor-edge bins
    /// mapped back to the exact bin lower edge when `span > 255` (robust against 12-bit comb gaps).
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

        let spanInt = maxBin - minBin
        let totalD = Double(total)

        switch method {
        case .otsu:
            let offset = otsuExact(counts: counts, minBin: minBin, maxBin: maxBin, total: totalD)
            return UInt16(clamping: minBin + offset)

        case .yen:
            let offset = yenExact(counts: counts, minBin: minBin, maxBin: maxBin, total: totalD)
            return UInt16(clamping: minBin + offset)

        case .li:
            let exactT = liExact(counts: counts, minBin: minBin, maxBin: maxBin, total: totalD)
            return UInt16(clamping: exactT)

        case .moments:
            let offset = momentsExact(counts: counts, minBin: minBin, maxBin: maxBin, total: totalD)
            return UInt16(clamping: minBin + offset)

        case .triangle:
            if spanInt <= 255 {
                var h = [Double](repeating: 0, count: spanInt + 1)
                for v in minBin...maxBin { h[v - minBin] = Double(counts[v]) }
                let binIdx = triangleBin(h)
                return UInt16(clamping: minBin + binIdx)
            } else {
                // Equal-width floor bins over [minBin, maxBin + 1) with exact lower-edge threshold mapping
                // (avoids both 12-bit comb gaps and the +128 bin-center bias).
                let bins = 256
                let binWidth = Double(spanInt + 1) / Double(bins)
                var h = [Double](repeating: 0, count: bins)
                for v in minBin...maxBin {
                    let c = counts[v]
                    if c == 0 { continue }
                    let b = min(bins - 1, Int(Double(v - minBin) / binWidth))
                    h[b] += Double(c)
                }
                let binIdx = triangleBin(h)
                let lowerEdge = Double(minBin) + Double(binIdx) * binWidth
                return UInt16(clamping: Int(lowerEdge.rounded(.up)))
            }
        }
    }

    // MARK: Exact Full-16-Bit Auto-Threshold Algorithms

    private static func otsuExact(counts: [Int], minBin: Int, maxBin: Int, total: Double) -> Int {
        let len = maxBin - minBin + 1
        var sumAll = 0.0
        for i in 0..<len {
            let c = counts[minBin + i]
            if c > 0 { sumAll += Double(i) * Double(c) }
        }
        var wB = 0.0
        var sumB = 0.0
        var bestVar = -1.0
        var bestFirstT = 1
        var bestLastT = 1
        for t in 0..<(len - 1) {
            let c = Double(counts[minBin + t])
            wB += c
            if wB <= 0 { continue }
            let wF = total - wB
            if wF <= 0 { break }
            sumB += Double(t) * c
            let mB = sumB / wB
            let mF = (sumAll - sumB) / wF
            let diff = mB - mF
            let between = wB * wF * diff * diff
            let tol = 1e-12 * max(1.0, bestVar)
            if between > bestVar + tol {
                bestVar = between
                bestFirstT = t + 1
                bestLastT = t + 1
            } else if abs(between - bestVar) <= tol {
                bestLastT = t + 1
            }
        }
        // Midpoint of exact maximum-variance plateau (exact unique peak when bestFirstT == bestLastT).
        return min(len - 1, (bestFirstT + bestLastT) / 2)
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

    private static func yenExact(counts: [Int], minBin: Int, maxBin: Int, total: Double) -> Int {
        let len = maxBin - minBin + 1
        let invTotal = 1.0 / total
        var p1 = [Double](repeating: 0, count: len)
        var p1Sq = [Double](repeating: 0, count: len)
        var p2Sq = [Double](repeating: 0, count: len)

        let p0 = Double(counts[minBin]) * invTotal
        p1[0] = p0
        p1Sq[0] = p0 * p0
        for i in 1..<len {
            let pi = Double(counts[minBin + i]) * invTotal
            p1[i] = p1[i - 1] + pi
            p1Sq[i] = p1Sq[i - 1] + pi * pi
        }
        p2Sq[len - 1] = 0
        for i in stride(from: len - 2, through: 0, by: -1) {
            let pNext = Double(counts[minBin + i + 1]) * invTotal
            p2Sq[i] = p2Sq[i + 1] + pNext * pNext
        }

        var bestCrit = -Double.greatestFiniteMagnitude
        var bestFirstT = 1
        var bestLastT = 1
        for t in 0..<(len - 1) {
            let w1 = p1[t]
            let w2 = 1.0 - w1
            guard w1 > 1e-12, w2 > 1e-12, p1Sq[t] > 1e-18, p2Sq[t] > 1e-18 else { continue }
            let crit = -log(p1Sq[t] * p2Sq[t]) + 2.0 * log(w1 * w2)
            let tol = 1e-12 * max(1.0, abs(bestCrit))
            if crit > bestCrit + tol {
                bestCrit = crit
                bestFirstT = t + 1
                bestLastT = t + 1
            } else if abs(crit - bestCrit) <= tol {
                bestLastT = t + 1
            }
        }
        return min(len - 1, (bestFirstT + bestLastT) / 2)
    }

    private static func liExact(counts: [Int], minBin: Int, maxBin: Int, total: Double) -> Int {
        // Shift by +1 only when minBin == 0 so log(mB) is always strictly positive and unbiased.
        let shift = (minBin == 0) ? 1.0 : 0.0
        var sumAll = 0.0
        for v in minBin...maxBin {
            let c = counts[v]
            if c > 0 { sumAll += (Double(v) + shift) * Double(c) }
        }
        var newT = sumAll / max(1.0, total)
        var oldT = -1.0
        var iter = 0
        while abs(newT - oldT) > 0.5 && iter < 64 {
            iter += 1
            oldT = newT
            let splitVal = max(minBin, min(maxBin - 1, Int((oldT - shift).rounded(.down))))
            var sumB = 0.0, cntB = 0.0
            for v in minBin...splitVal {
                let c = counts[v]
                if c > 0 {
                    sumB += (Double(v) + shift) * Double(c)
                    cntB += Double(c)
                }
            }
            let cntF = total - cntB
            let sumF = sumAll - sumB
            let mB = cntB > 0 ? max(1e-6, sumB / cntB) : 1e-6
            let mF = cntF > 0 ? max(1e-6, sumF / cntF) : 1e-6
            let denom = log(mF) - log(mB)
            guard abs(denom) > 1e-9 else { break }
            newT = (mF - mB) / denom
        }
        let unshifted = newT - shift
        return max(minBin + 1, min(maxBin, Int(unshifted.rounded(.up))))
    }

    private static func momentsExact(counts: [Int], minBin: Int, maxBin: Int, total: Double) -> Int {
        let len = maxBin - minBin + 1
        let invSpan = 1.0 / Double(max(1, len - 1))
        let invTotal = 1.0 / total
        let m0 = 1.0
        var m1 = 0.0, m2 = 0.0, m3 = 0.0
        for i in 0..<len {
            let c = counts[minBin + i]
            if c == 0 { continue }
            let p = Double(c) * invTotal
            let x = Double(i) * invSpan
            m1 += x * p
            m2 += x * x * p
            m3 += x * x * x * p
        }
        let cd = m0 * m2 - m1 * m1
        guard abs(cd) > 1e-12 else { return otsuExact(counts: counts, minBin: minBin, maxBin: maxBin, total: total) }
        let c0 = (-m2 * m2 + m1 * m3) / cd
        let c1 = (m0 * (-m3) + m2 * m1) / cd
        let disc = c1 * c1 - 4.0 * c0
        guard disc >= 0 else { return otsuExact(counts: counts, minBin: minBin, maxBin: maxBin, total: total) }
        let z0 = 0.5 * (-c1 - sqrt(disc))
        let z1 = 0.5 * (-c1 + sqrt(disc))
        guard abs(z1 - z0) > 1e-12 else { return otsuExact(counts: counts, minBin: minBin, maxBin: maxBin, total: total) }
        let p0 = (z1 - m1) / (z1 - z0)
        var sum = 0.0
        for i in 0..<(len - 1) {
            sum += Double(counts[minBin + i]) * invTotal
            if sum >= p0 - 1e-9 {
                // If there is an empty gap after bin i, place threshold at the midpoint of the gap.
                var nextPop = i + 1
                while nextPop < len - 1 && counts[minBin + nextPop] == 0 {
                    nextPop += 1
                }
                return min(len - 1, (i + 1 + nextPop) / 2)
            }
        }
        return len / 2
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
        pixelSizeYUm: Double? = nil,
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

        // Fast BFS connected components (8-connected) + exact 2×2 Marching Squares perimeter pass
        struct ParticleDraft {
            let id: Int
            let area: Int
            let bounds: CGRect
            let centroid: CGPoint
            let meanIntensity: Double
            let maxIntensity: UInt16
            let maxPhysical: Double
            let integratedDensity: Double
        }

        var queue = [Int]()
        queue.reserveCapacity(1024)
        var drafts: [ParticleDraft] = []
        var compSlot = [Int32](repeating: -1, count: totalPx)
        var totalParticleCount = 0
        var excludedEdgeCount = 0
        var totalParticlePx = 0
        let resolvedPxX: Double? = physicalSizeXUm.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }
        let resolvedPxY: Double? = pixelSizeYUm.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }
            ?? plane.metadata.physicalSizeYUm.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }
            ?? resolvedPxX
        let pxAreaUm2: Double? = {
            guard let sx = resolvedPxX else { return nil }
            return sx * (resolvedPxY ?? sx)
        }()
        let cal = plane.intensityCalibration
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
                var maxPhys = -Double.infinity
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
                    let phys = cal.physicalValue(forUInt16: v)
                    sumVal += phys
                    if v > maxVal { maxVal = v }
                    if phys > maxPhys { maxPhys = phys }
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
                if drafts.count < maxReportedParticles {
                    let slot = Int32(drafts.count)
                    for idx in queue {
                        compSlot[idx] = slot
                    }
                    drafts.append(ParticleDraft(
                        id: totalParticleCount,
                        area: area,
                        bounds: CGRect(x: x0 + minX, y: y0 + minY, width: maxX - minX + 1, height: maxY - minY + 1),
                        centroid: CGPoint(x: sumX / Double(area), y: sumY / Double(area)),
                        meanIntensity: sumVal / Double(area),
                        maxIntensity: maxVal,
                        maxPhysical: maxPhys.isFinite ? maxPhys : Double(maxVal),
                        integratedDensity: sumVal
                    ))
                }
            }
        }

        // Single-pass O(rw × rh) 2×2 Marching Squares contour perimeter (exact to ~1% on circles & rectangles,
        // handles anisotropic pixel spacing and holes cleanly).
        var particles: [DetectedParticle] = []
        particles.reserveCapacity(drafts.count)
        if !drafts.isEmpty {
            let objN = drafts.count
            let hasPhys = (resolvedPxX != nil && resolvedPxY != nil)
            let dxUm = resolvedPxX ?? 1.0
            let dyUm = resolvedPxY ?? 1.0
            let diagPx = 0.7071067811865476
            let twoDiagPx = 1.4142135623730951
            let diagUm = 0.5 * hypot(dxUm, dyUm)
            let twoDiagUm = hypot(dxUm, dyUm)

            var perimPxBySlot = [Double](repeating: 0.0, count: objN)
            var perimUmBySlot = [Double](repeating: 0.0, count: hasPhys ? objN : 0)
            var prevRow = [Int](repeating: -1, count: rw + 2)
            var currRow = [Int](repeating: -1, count: rw + 2)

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

            compSlot.withUnsafeBufferPointer { sBuf in
                guard let sPtr = sBuf.baseAddress else { return }
                for y in 0...rh {
                    if y < rh {
                        currRow[0] = -1
                        currRow[rw + 1] = -1
                        let rowOff = y * rw
                        for x in 0..<rw {
                            currRow[x + 1] = Int(sPtr[rowOff + x])
                        }
                    } else {
                        for c in 0..<(rw + 2) { currRow[c] = -1 }
                    }
                    for c in 0...rw {
                        accumulateMarchingSquaresCell(prevRow[c], prevRow[c + 1], currRow[c], currRow[c + 1])
                    }
                    swap(&prevRow, &currRow)
                }
            }

            for (slot, d) in drafts.enumerated() {
                let pPx = max(1e-6, perimPxBySlot[slot])
                let pUm: Double? = hasPhys ? max(1e-9, perimUmBySlot[slot]) : nil
                particles.append(DetectedParticle(
                    id: d.id,
                    pixelCount: d.area,
                    areaUm2: pxAreaUm2.map { Double(d.area) * $0 },
                    bounds: d.bounds,
                    centroid: d.centroid,
                    meanIntensity: d.meanIntensity,
                    maxIntensity: d.maxIntensity,
                    integratedDensity: d.integratedDensity,
                    maxPhysical: d.maxPhysical,
                    perimeterPx: pPx,
                    perimeterUm: pUm
                ))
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
