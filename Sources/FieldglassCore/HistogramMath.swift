import Foundation

public enum HistogramMath {
    private static func histogram(_ pixels: [UInt16]) -> [Int] {
        var counts = [Int](repeating: 0, count: 65536)
        counts.withUnsafeMutableBufferPointer { bins in
            pixels.withUnsafeBufferPointer { samples in
                for i in samples.indices { bins[Int(samples[i])] &+= 1 }
            }
        }
        return counts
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

    public static func computeStats(pixels: [UInt16]) -> ChannelStats {
        let counts = histogram(pixels)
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
        var lo = max(0, min(Int(minimum), Int(p01)) - max(16, span / 8))
        var hi = max(Int(p99) + max(64, span / 2), Int(p999) + max(32, span / 6))
        if Int(maximum) <= hi * 2 { hi = max(hi, Int(maximum)) }
        hi = min(65535, max(lo + 16, hi))
        if maximum <= minimum || hi - lo >= 52000 { (lo, hi) = (0, 65535) }

        func displayBins(from lower: Int, through upper: Int) -> [Float] {
            var bins = [Int](repeating: 0, count: 256)
            // Exclude the off-axis tail rather than inventing a spike at the upper boundary.
            for level in lower...upper {
                bins[(level - lower) * 256 / (upper - lower + 1)] += counts[level]
            }
            let denominator = log1p(Double(max(1, bins.max() ?? 0)))
            return bins.map { Float(log1p(Double($0)) / denominator) }
        }
        let full = displayBins(from: 0, through: 65535)
        let adaptive = lo == 0 && hi == 65535 ? full : displayBins(from: lo, through: hi)
        return ChannelStats(
            minValue: minimum, maxValue: maximum,
            p001: values[1], p01: p01, median: values[3], p99: p99, p999: p999,
            clippedHighCount: counts[65535], zeroCount: counts[0], totalPixels: pixels.count,
            displayBins: full, adaptiveDomainMin: UInt16(lo), adaptiveDomainMax: UInt16(hi), adaptiveBins: adaptive
        )
    }

    public static func defaultWindow(for stats: ChannelStats) -> (black: UInt16, white: UInt16) {
        stats.p99 > stats.p01 ? (stats.p01, stats.p99) : fullRangeWindow(for: stats)
    }

    public static func fullRangeWindow(for stats: ChannelStats) -> (black: UInt16, white: UInt16) {
        stats.maxValue > stats.minValue ? (stats.minValue, stats.maxValue) : (0, .max)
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
