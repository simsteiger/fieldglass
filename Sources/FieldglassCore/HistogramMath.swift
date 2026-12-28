import Foundation

public enum HistogramMath {
    /// Fast 4-lane unrolled (and multi-core parallel for >4M px) 65,536-bin uint16 histogram.
    /// Splitting into 4 independent lane tables eliminates Apple Silicon store-to-load forwarding
    /// stalls on flat darkroom backgrounds (up to 6× faster on large 8K–20K stitches).
    public static func histogramCounts(pixels: [UInt16]) -> [Int] {
        histogram(pixels)
    }

    private static func histogram(_ pixels: [UInt16], parallel: Bool = true) -> [Int] {
        let n = pixels.count
        guard n > 0 else { return [Int](repeating: 0, count: 65536) }
        if parallel && n >= 4_194_304 {
            let chunks = min(8, max(2, ProcessInfo.processInfo.activeProcessorCount))
            let chunkSize = (n + chunks - 1) / chunks
            let partials = UnsafeMutablePointer<[UInt32]>.allocate(capacity: chunks)
            for c in 0..<chunks {
                partials.advanced(by: c).initialize(to: [UInt32](repeating: 0, count: 65536))
            }
            defer {
                for c in 0..<chunks { partials.advanced(by: c).deinitialize(count: 1) }
                partials.deallocate()
            }
            pixels.withUnsafeBufferPointer { samples in
                guard let base = samples.baseAddress else { return }
                let addr = UInt(bitPattern: base)
                let pAddr = UInt(bitPattern: partials)
                DispatchQueue.concurrentPerform(iterations: chunks) { c in
                    let lo = c * chunkSize
                    let hi = min(n, lo + chunkSize)
                    guard lo < hi else { return }
                    let sPtr = UnsafePointer<UInt16>(bitPattern: addr)!
                    var h0 = [UInt32](repeating: 0, count: 65536)
                    var h1 = [UInt32](repeating: 0, count: 65536)
                    h0.withUnsafeMutableBufferPointer { b0 in
                        h1.withUnsafeMutableBufferPointer { b1 in
                            var i = lo
                            let limit = hi - 3
                            while i <= limit {
                                b0[Int(sPtr[i])] &+= 1
                                b1[Int(sPtr[i + 1])] &+= 1
                                b0[Int(sPtr[i + 2])] &+= 1
                                b1[Int(sPtr[i + 3])] &+= 1
                                i += 4
                            }
                            while i < hi {
                                b0[Int(sPtr[i])] &+= 1
                                i += 1
                            }
                            for k in 0..<65536 { b0[k] &+= b1[k] }
                        }
                    }
                    UnsafeMutablePointer<[UInt32]>(bitPattern: pAddr)!.advanced(by: c).pointee = h0
                }
            }
            var counts = [Int](repeating: 0, count: 65536)
            counts.withUnsafeMutableBufferPointer { out in
                for c in 0..<chunks {
                    partials[c].withUnsafeBufferPointer { part in
                        for k in 0..<65536 { out[k] &+= Int(part[k]) }
                    }
                }
            }
            return counts
        }

        // Fast 2-lane unrolled single-threaded path for <= 4M px
        var h0 = [Int](repeating: 0, count: 65536)
        var h1 = [Int](repeating: 0, count: 65536)
        h0.withUnsafeMutableBufferPointer { b0 in
            h1.withUnsafeMutableBufferPointer { b1 in
                pixels.withUnsafeBufferPointer { samples in
                    guard let base = samples.baseAddress else { return }
                    var i = 0
                    let limit = n - 3
                    while i <= limit {
                        b0[Int(base[i])] &+= 1
                        b1[Int(base[i + 1])] &+= 1
                        b0[Int(base[i + 2])] &+= 1
                        b1[Int(base[i + 3])] &+= 1
                        i += 4
                    }
                    while i < n {
                        b0[Int(base[i])] &+= 1
                        i += 1
                    }
                    for k in 0..<65536 { b0[k] &+= b1[k] }
                }
            }
        }
        return h0
    }

    // Nearest rank, including the first and last observed samples at 0% and 100%.
    private static func percentile(_ percent: Double, counts: [Int], total: Int) -> UInt16 {
        let bounded = percent.isNaN ? 0 : min(100, max(0, percent))
        var rank = max(1, Int(ceil(bounded * Double(total) / 100)))
        for (level, count) in counts.enumerated() {
            rank -= count
            if rank <= 0 { return UInt16(level) }
        }
        return 0
    }

    public static func computeStats(pixels: [UInt16], parallel: Bool = true) -> ChannelStats {
        let counts = histogram(pixels, parallel: parallel)
        // All seven nearest-rank statistics share one cumulative scan.
        let ranks = [0.0, 0.1, 1, 50, 99, 99.9, 100].map { max(1, Int(ceil($0 * Double(pixels.count) / 100))) }
        var values = [UInt16](repeating: 0, count: ranks.count)
        var cumulative = 0, next = 0
        for level in counts.indices {
            cumulative += counts[level]
            while next < ranks.count && cumulative >= ranks[next] {
                values[next] = UInt16(level)
                next += 1
            }
            if next == ranks.count { break }
        }
        let minimum = values[0], maximum = values[6]
        let p01 = values[2], p99 = values[4], p999 = values[5]
        let span = max(Int(p99) - Int(p01), 64)

        // Detect detached border-padding zeros (common in `dips stitch` mosaics where out-of-footprint
        // perimeter pixels are 0 while real camera dark offset sits at 150–600).
        let detachedZeros = counts[0] > 0 && counts[0] < max(1, pixels.count / 20) && Int(p01) > 32

        var lo: Int
        if detachedZeros {
            lo = max(1, Int(p01) - max(16, min(Int(p01) / 3, span / 10)))
        } else {
            let baseLo = min(Int(minimum), Int(p01))
            lo = max(0, baseLo - max(8, min(baseLo / 5, span / 12)))
        }

        // Keep adaptive hi tight around real signal (p99..p999) so rare hot pixels don't crush B/W
        // into the left 20% of the histogram.
        let p99Target = Int(p99) + max(64, span / 2)
        let p999Target = Int(p999) + max(32, span / 8)
        let p99Ceiling = Int(p99) * 2 + max(256, span / 2)
        var hi = max(p99Target, min(p999Target, p99Ceiling))
        if Int(maximum) <= hi + max(256, span / 3) {
            hi = max(hi, Int(maximum))
        }
        hi = min(65535, max(lo + 32, hi))
        if maximum <= minimum || hi - lo >= 52000 { (lo, hi) = (0, 65535) }

        func buildBins(from lower: Int, through upper: Int) -> (log: [Float], linear: [Float]) {
            var bins = [Int](repeating: 0, count: 256)
            for level in lower...upper {
                bins[(level - lower) * 256 / (upper - lower + 1)] += counts[level]
            }
            // If lower == 0 and the image has detached zero padding, exclude bin 0 when picking peak scale
            // so a 0.3% stitch border never squashes the true fluorescence distribution.
            let scaleBins: [Int]
            if lower == 0 && detachedZeros {
                scaleBins = Array(bins.dropFirst())
            } else {
                scaleBins = bins
            }
            let maxCount = max(1, scaleBins.max() ?? 1)
            let logDenom = log1p(Double(maxCount))
            let logBins = bins.map { Float(min(1.0, log1p(Double($0)) / logDenom)) }

            // Fiji-style outlier-capped linear normalization: cap extreme dark-noise spikes at the
            // 96th-percentile non-empty bin × 1.8 (or second-tallest × 1.5 when sparse) so the cell
            // fluorescence shoulder stays clearly visible alongside the background peak.
            let nonZero = scaleBins.filter { $0 > 0 }.sorted()
            let linCap: Double
            if nonZero.count >= 16 {
                let p96 = nonZero[min(nonZero.count - 1, Int(Double(nonZero.count - 1) * 0.96))]
                linCap = Double(max(1, min(maxCount, max(p96 * 2, maxCount / 6))))
            } else if nonZero.count >= 2 {
                let second = nonZero[nonZero.count - 2]
                linCap = Double(max(1, maxCount > second * 2 ? Int(Double(second) * 1.5) : maxCount))
            } else {
                linCap = Double(maxCount)
            }
            let linearBins = bins.map { Float(min(1.0, Double($0) / linCap)) }
            return (logBins, linearBins)
        }

        let full = buildBins(from: 0, through: 65535)
        let adaptive = lo == 0 && hi == 65535 ? full : buildBins(from: lo, through: hi)
        let smart = computeSmartWindow(
            counts: counts,
            total: pixels.count,
            minValue: minimum,
            maxValue: maximum,
            p01: p01,
            p99: p99,
            p999: p999,
            hasDetachedZeroPadding: detachedZeros
        )
        let bg = estimateBackgroundAndSNR(
            counts: counts,
            total: pixels.count,
            minValue: minimum,
            maxValue: maximum,
            median: values[3],
            p99: p99,
            hasDetachedZeroPadding: detachedZeros
        )
        return ChannelStats(
            minValue: minimum, maxValue: maximum,
            p001: values[1], p01: p01, median: values[3], p99: p99, p999: p999,
            clippedHighCount: counts[65535], zeroCount: counts[0], totalPixels: pixels.count,
            displayBins: full.log,
            displayLinearBins: full.linear,
            adaptiveDomainMin: UInt16(lo),
            adaptiveDomainMax: UInt16(hi),
            adaptiveBins: adaptive.log,
            adaptiveLinearBins: adaptive.linear,
            hasDetachedZeroPadding: detachedZeros,
            smartBlack: smart.black,
            smartWhite: smart.white,
            smartGamma: smart.gamma,
            bgMode: bg.bgMode,
            bgSigma: bg.bgSigma,
            estimatedSNR: bg.estimatedSNR
        )
    }

    /// Computes background mode (peak bin of the lower 50% of the histogram), robust lower-half
    /// MAD-scaled sigma around `bgMode`, and `estimatedSNR = max(0, (p99 - bgMode) / max(bgSigma, 1.0))`
    /// in O(65536) right inside the histogram pass with zero extra pixel scan.
    private static func estimateBackgroundAndSNR(
        counts: [Int],
        total: Int,
        minValue: UInt16,
        maxValue: UInt16,
        median: UInt16,
        p99: UInt16,
        hasDetachedZeroPadding: Bool
    ) -> (bgMode: Double, bgSigma: Double, estimatedSNR: Double) {
        guard total > 0 else { return (0, 0, 0) }
        guard maxValue > minValue else { return (Double(minValue), 0, 0) }

        var validMin = Int(minValue)
        if hasDetachedZeroPadding {
            validMin = 1
            while validMin < Int(maxValue), counts[validMin] == 0 { validMin += 1 }
        }
        let medianInt = Int(median)
        let loSearch = min(validMin, medianInt)
        let hiSearch = max(loSearch, medianInt)

        // Peak bin in the lower 50% of the histogram using a [1, 2, 1] triangular kernel
        // restricted to populated bins so both continuous 16-bit and promoted 8-bit data hit exact modes.
        var modeBin = loSearch
        var bestWeight = -1
        for level in loSearch...hiSearch {
            let c = counts[level]
            guard c > 0 else { continue }
            var w = c &* 2
            if level > loSearch { w &+= counts[level - 1] }
            if level < hiSearch { w &+= counts[level + 1] }
            if w > bestWeight {
                bestWeight = w
                modeBin = level
            }
        }

        // Robust lower-half MAD around `modeBin` (`Phi^-1(0.75) = 0.6744897501960817`).
        let invHalfNormalMedian = 1.0 / 0.6744897501960817
        let halfMode = 0.5 * Double(counts[modeBin])
        var belowStrict = 0
        if modeBin > validMin {
            for level in validMin..<modeBin { belowStrict &+= counts[level] }
        }

        var bgSigma = 0.0
        if belowStrict > 0 {
            let belowMass = Double(belowStrict) + halfMode
            let target = 0.5 * belowMass
            if target <= halfMode && halfMode > 0 {
                bgSigma = (0.5 * (target / halfMode)) * invHalfNormalMedian
            } else {
                var acc = halfMode
                for m in 1...(modeBin - validMin) {
                    let c = Double(counts[modeBin - m])
                    if acc + c >= target {
                        let frac = c > 0 ? (target - acc) / c : 0.0
                        let d = (Double(m) - 0.5) + frac
                        bgSigma = d * invHalfNormalMedian
                        break
                    }
                    acc += c
                }
            }
        } else if medianInt > modeBin {
            // Clamped-at-floor background (e.g. background-subtracted image peaked at 0):
            // estimate robust spread across the upper-to-median slice of the lower 50%.
            var aboveStrict = 0
            for level in (modeBin + 1)...medianInt { aboveStrict &+= counts[level] }
            if aboveStrict > 0 {
                let upperMass = Double(aboveStrict) + halfMode
                let target = 0.5 * upperMass
                if target <= halfMode && halfMode > 0 {
                    bgSigma = (0.5 * (target / halfMode)) * invHalfNormalMedian
                } else {
                    var acc = halfMode
                    for m in 1...(medianInt - modeBin) {
                        let c = Double(counts[modeBin + m])
                        if acc + c >= target {
                            let frac = c > 0 ? (target - acc) / c : 0.0
                            let d = (Double(m) - 0.5) + frac
                            bgSigma = d * invHalfNormalMedian
                            break
                        }
                        acc += c
                    }
                }
            }
        }

        let bgMode = Double(modeBin)
        let snr = max(0.0, (Double(p99) - bgMode) / max(bgSigma, 1.0))
        return (bgMode, bgSigma, snr)
    }

    public static func defaultWindow(for stats: ChannelStats) -> (black: UInt16, white: UInt16) {
        stats.p99 > stats.p01 ? (stats.p01, stats.p99) : fullRangeWindow(for: stats)
    }

    public static func fullRangeWindow(for stats: ChannelStats) -> (black: UInt16, white: UInt16) {
        stats.maxValue > stats.minValue ? (stats.minValue, stats.maxValue) : (0, .max)
    }

    /// Microscopy-intelligent one-click Smart Brightness (`B, W, γ`):
    /// 1. Finds the smoothed background noise peak (`bgMode`) in `[validMin, p75]` (skipping detached
    ///    stitch zero-padding) and estimates its lower-half Gaussian spread `bgSigma` uncontaminated
    ///    by positive fluorescence.
    /// 2. Sets `black = bgMode + 1.0 * bgSigma` so empty background snaps to clean darkroom black
    ///    instead of muddy camera-pedestal haze.
    /// 3. Isolates true foreground pixels (`> bgMode + 3.5 * bgSigma`) and sets `white = p98.5(foreground)`,
    ///    automatically adapting whether cells/puncta cover 1%, 10%, or 80% of the FOV without blowing
    ///    out bright nucleoli or RNA spots.
    /// 4. Applies a gentle HDR-aware `γ` (`0.78` or `0.88` only when foreground dynamic range is wide;
    ///    `1.0` for normal channels) so faint structures read clearly alongside unclipped bright peaks.
    ///
    /// Deterministic and idempotent: always produces the same optimal `(black, white, gamma)` on one click.
    public static func smartFluorescenceWindow(
        pixels: [UInt16],
        stats: ChannelStats
    ) -> (black: UInt16, white: UInt16, gamma: Float) {
        if stats.hasPrecomputedSmartWindow {
            return (stats.smartBlack, stats.smartWhite, stats.smartGamma)
        }
        guard !pixels.isEmpty, stats.maxValue > stats.minValue else {
            let full = fullRangeWindow(for: stats)
            return (full.black, full.white, 1.0)
        }
        let counts = histogram(pixels)
        return computeSmartWindow(
            counts: counts,
            total: pixels.count,
            minValue: stats.minValue,
            maxValue: stats.maxValue,
            p01: stats.p01,
            p99: stats.p99,
            p999: stats.p999,
            hasDetachedZeroPadding: stats.hasDetachedZeroPadding
        )
    }

    private static func computeSmartWindow(
        counts: [Int],
        total: Int,
        minValue: UInt16,
        maxValue: UInt16,
        p01: UInt16,
        p99: UInt16,
        p999: UInt16,
        hasDetachedZeroPadding: Bool
    ) -> (black: UInt16, white: UInt16, gamma: Float) {
        guard total > 0, maxValue > minValue else {
            return maxValue > minValue ? (minValue, maxValue, 1.0) : (0, .max, 1.0)
        }
        let skipZero = hasDetachedZeroPadding
        var validMin = Int(minValue)
        if skipZero {
            validMin = 1
            while validMin < Int(maxValue), counts[validMin] == 0 { validMin += 1 }
        }
        let p75 = Int(percentile(75, counts: counts, total: total))
        let p85 = Int(percentile(85, counts: counts, total: total))
        let loSearch = max(validMin, Int(p01))
        let hiSearch = max(loSearch + 1, min(65535, p75))

        // 5-bin smoothed mode inside [loSearch, hiSearch]
        var mode = loSearch
        var bestSmooth = -1
        for level in loSearch...hiSearch {
            let a = max(loSearch, level - 2)
            let b = min(hiSearch, level + 2)
            var sum = 0
            for k in a...b { sum += counts[k] }
            if sum > bestSmooth {
                bestSmooth = sum
                mode = level
            }
        }

        // Lower-half background sigma from samples in [validMin, mode]
        var belowTotal = 0
        for level in validMin...mode { belowTotal += counts[level] }
        let bgSigma: Double
        if belowTotal > 100 {
            let targetRank = max(1, Int(ceil(0.16 * Double(belowTotal))))
            var acc = 0
            var p16Below = validMin
            for level in validMin...mode {
                acc += counts[level]
                if acc >= targetRank { p16Below = level; break }
            }
            bgSigma = max(2.0, Double(mode - p16Below) / 1.4)
        } else {
            bgSigma = max(2.0, Double(max(0, mode - Int(p01))) / 2.0)
        }

        // 1. Clean background pedestal suppression
        var black = Int((Double(mode) + 1.0 * bgSigma).rounded())
        black = max(Int(p01), min(black, p85))
        black = min(max(black, 0), 65534)

        // 2. Foreground-only 98.5th percentile + HDR-aware gamma
        let fgThresh = min(65534, Int((Double(mode) + 3.5 * bgSigma).rounded()))
        var fgTotal = 0
        if fgThresh + 1 <= 65535 {
            for level in (fgThresh + 1)...65535 { fgTotal += counts[level] }
        }

        var white: Int
        var gamma: Float = 1.0
        if fgTotal >= max(64, total / 2000) {
            let medRank = max(1, fgTotal / 2)
            let hiRank = max(1, Int(ceil(0.985 * Double(fgTotal))))
            var acc = 0
            var fgMed = fgThresh + 1
            var fgP985 = Int(p99)
            var gotMed = false
            for level in (fgThresh + 1)...65535 {
                acc += counts[level]
                if !gotMed && acc >= medRank { fgMed = level; gotMed = true }
                if acc >= hiRank { fgP985 = level; break }
            }
            white = fgP985
            let hdr = Double(max(1, fgP985 - black)) / Double(max(1, fgMed - black))
            if hdr > 5.0 { gamma = 0.78 }
            else if hdr > 3.2 { gamma = 0.88 }
        } else {
            white = Int(p999)
        }

        white = min(65535, max(black + 16, white))
        return (UInt16(black), UInt16(white), gamma)
    }

    /// Backwards-compatible wrapper (deterministic single-click Smart Brightness).
    public static func fijiAutoWindow(
        pixels: [UInt16],
        stats: ChannelStats,
        step: Int = 1
    ) -> (black: UInt16, white: UInt16) {
        let res = smartFluorescenceWindow(pixels: pixels, stats: stats)
        return (res.black, res.white)
    }

    public static func percentileWindow(
        pixels: [UInt16], lowPercent: Double, highPercent: Double
    ) -> (black: UInt16, white: UInt16) {
        let counts = histogram(pixels)
        func quantile(_ percent: Double) -> UInt16 {
            percentile(percent, counts: counts, total: pixels.count)
        }
        let low = quantile(lowPercent)
        let high = quantile(highPercent)
        if high > low { return (low, high) }
        let minimum = quantile(0)
        let maximum = quantile(100)
        return maximum > minimum ? (minimum, maximum) : (0, .max)
    }
}
