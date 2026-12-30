import AppKit
import SwiftUI
import UniformTypeIdentifiers
import FieldglassCore

// MARK: - Live 2D Flow-Cytometry Cell Scatter & Quadrant Gating
//
// Optical Graphite interactive 2D cytometry scatter plot embedded inside Mask Manager and
// linked live at 60 fps to MetalCompositor's GPU `filterBuffer` so dragging a quadrant gate
// immediately spotlights gated cells on the fluorescence darkroom canvas.

enum ScatterAxisScaleMode: String, CaseIterable, Identifiable, Hashable, Sendable {
    case linear = "Linear"
    case log10 = "Log₁₀"
    var id: String { rawValue }
}

enum ScatterQuadrantFilter: String, CaseIterable, Identifiable, Hashable, Sendable {
    case all = "All"
    case q1 = "Q1 (-+)"
    case q2 = "Q2 (++)"
    case q3 = "Q3 (--)"
    case q4 = "Q4 (+-)"

    var id: String { rawValue }

    var shortBadgePrefix: String {
        switch self {
        case .all: return "All"
        case .q1: return "Q1 -+"
        case .q2: return "Q2 ++"
        case .q3: return "Q3 --"
        case .q4: return "Q4 +-"
        }
    }

    var slug: String {
        switch self {
        case .all: return "all"
        case .q1: return "q1_neg_pos"
        case .q2: return "q2_double_pos"
        case .q3: return "q3_double_neg"
        case .q4: return "q4_pos_neg"
        }
    }

    var accentColor: Color {
        switch self {
        case .all: return Color(hex: 0x2FA878)
        case .q1: return Color(hex: 0x3AD4E8)
        case .q2: return Color(hex: 0x2FA878)
        case .q3: return Color(hex: 0x2FA878)
        case .q4: return Color(hex: 0x3AD4E8)
        }
    }
}

enum CellScatterAxisKind: Hashable, Sendable {
    case areaUm2
    case areaPx
    case perimeterUm
    case perimeterPx
    case circularity
    case channelMean(Int)
    case channelMedian(Int)
    case channelIntDen(Int)
    case channelCorrectedMean(Int)
    case channelCTCF(Int)
    case spotCount
    case spotDensityPer100Um2
}

struct CellScatterAxis: Identifiable, Hashable, Sendable {
    let kind: CellScatterAxisKind
    let title: String
    let shortTitle: String
    let channelIndex: Int?

    var id: CellScatterAxisKind { kind }

    func value(for obj: MaskObjectStat) -> Double? {
        switch kind {
        case .areaUm2:
            return obj.areaUm2
        case .areaPx:
            return Double(obj.areaPx)
        case .perimeterUm:
            return obj.perimeterUm
        case .perimeterPx:
            return obj.perimeterPx
        case .circularity:
            return obj.circularity
        case .channelMean(let idx):
            return obj.channels.indices.contains(idx) ? obj.channels[idx].mean : nil
        case .channelMedian(let idx):
            return obj.channels.indices.contains(idx) ? obj.channels[idx].median : nil
        case .channelIntDen(let idx):
            return obj.channels.indices.contains(idx) ? obj.channels[idx].intDen : nil
        case .channelCorrectedMean(let idx):
            return obj.channels.indices.contains(idx) ? obj.channels[idx].correctedMean : nil
        case .channelCTCF(let idx):
            return obj.channels.indices.contains(idx) ? obj.channels[idx].ctcf : nil
        case .spotCount:
            return obj.spotCount.map(Double.init)
        case .spotDensityPer100Um2:
            guard let sc = obj.spotCount, let area = obj.areaUm2, area > 1e-6 else { return nil }
            return (Double(sc) / area) * 100.0
        }
    }

    private static func shortChannelName(_ label: String) -> String {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        if let range = trimmed.range(of: "·") {
            let after = trimmed[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            if !after.isEmpty { return after }
        }
        return trimmed
    }

    static func availableAxes(from stats: MaskStatsSummary) -> [CellScatterAxis] {
        var axes: [CellScatterAxis] = []
        let hasCalArea = stats.objects.contains { $0.areaUm2 != nil }
        let hasCalPerim = stats.objects.contains { $0.perimeterUm != nil }

        // Per-channel intensities listed first for immediate cytometry access
        for (idx, lbl) in stats.channelLabels.enumerated() {
            let short = shortChannelName(lbl)
            let hasAny = stats.objects.contains { $0.channels.indices.contains(idx) }
            guard hasAny || stats.objects.isEmpty else { continue }
            axes.append(CellScatterAxis(kind: .channelMean(idx), title: "\(short) Mean", shortTitle: "\(short) Mean", channelIndex: idx))
            axes.append(CellScatterAxis(kind: .channelMedian(idx), title: "\(short) Median", shortTitle: "\(short) Med", channelIndex: idx))
            axes.append(CellScatterAxis(kind: .channelIntDen(idx), title: "\(short) IntDen", shortTitle: "\(short) IntDen", channelIndex: idx))
            let hasCorr = stats.objects.contains { $0.channels.indices.contains(idx) && $0.channels[idx].correctedMean != nil }
            if hasCorr {
                axes.append(CellScatterAxis(kind: .channelCorrectedMean(idx), title: "\(short) Corr Mean", shortTitle: "\(short) Corr", channelIndex: idx))
            }
            let hasCTCF = stats.objects.contains { $0.channels.indices.contains(idx) && $0.channels[idx].ctcf != nil }
            if hasCTCF {
                axes.append(CellScatterAxis(kind: .channelCTCF(idx), title: "\(short) CTCF", shortTitle: "\(short) CTCF", channelIndex: idx))
            }
        }

        // Morphology features
        if hasCalArea {
            axes.append(CellScatterAxis(kind: .areaUm2, title: "Area (µm²)", shortTitle: "Area (µm²)", channelIndex: nil))
        } else {
            axes.append(CellScatterAxis(kind: .areaPx, title: "Area (px)", shortTitle: "Area (px)", channelIndex: nil))
        }
        if hasCalPerim {
            axes.append(CellScatterAxis(kind: .perimeterUm, title: "Perimeter (µm)", shortTitle: "Perim (µm)", channelIndex: nil))
        } else {
            axes.append(CellScatterAxis(kind: .perimeterPx, title: "Perimeter (px)", shortTitle: "Perim (px)", channelIndex: nil))
        }
        axes.append(CellScatterAxis(kind: .circularity, title: "Circularity", shortTitle: "Circularity", channelIndex: nil))

        // Spot features (when present)
        if stats.objects.contains(where: { $0.spotCount != nil }) {
            axes.append(CellScatterAxis(kind: .spotCount, title: "Spot Count", shortTitle: "Spots", channelIndex: nil))
            if hasCalArea {
                axes.append(CellScatterAxis(kind: .spotDensityPer100Um2, title: "Spots / 100 µm²", shortTitle: "Spots/100µm²", channelIndex: nil))
            }
        }
        return axes
    }

    private static func isNuclearLike(label: String, wavelengthNm: Int?) -> Bool {
        if let nm = wavelengthNm, nm <= 425 { return true }
        let lower = label.lowercased()
        return lower.contains("dapi") || lower.contains("hoechst") || lower.contains("405") || lower.contains("nuc")
    }

    static func defaultAxisPair(
        from axes: [CellScatterAxis],
        stats: MaskStatsSummary,
        bundleChannels: [LoadedChannel]?
    ) -> (x: CellScatterAxisKind, y: CellScatterAxisKind) {
        let meanAxes = axes.compactMap { ax -> (idx: Int, kind: CellScatterAxisKind)? in
            if case .channelMean(let idx) = ax.kind { return (idx, ax.kind) }
            return nil
        }

        if meanAxes.count >= 2 {
            // If >= 3 channels and there are >= 2 non-DAPI markers, default X/Y to first two non-DAPI markers;
            // otherwise default to Channel 1 Mean vs Channel 2 Mean.
            if meanAxes.count >= 3 {
                let nonDAPI = meanAxes.filter { entry in
                    let lbl = stats.channelLabels.indices.contains(entry.idx) ? stats.channelLabels[entry.idx] : ""
                    let nm = (bundleChannels?.indices.contains(entry.idx) == true) ? bundleChannels?[entry.idx].wavelengthNm : nil
                    return !isNuclearLike(label: lbl, wavelengthNm: nm)
                }
                if nonDAPI.count >= 2 {
                    return (nonDAPI[0].kind, nonDAPI[1].kind)
                }
            }
            return (meanAxes[0].kind, meanAxes[1].kind)
        }

        let areaKind: CellScatterAxisKind = axes.contains(where: { $0.kind == .areaUm2 }) ? .areaUm2 : .areaPx
        if let firstMean = meanAxes.first {
            return (areaKind, firstMean.kind)
        }
        return (areaKind, .circularity)
    }
}

// MARK: - Invertible Axis Scale Transform & Tick Formatting

struct ScatterTick: Equatable, Sendable {
    let plotValue: Double
    let label: String
}

struct ScatterAxisTransform: Equatable, Sendable {
    let mode: ScatterAxisScaleMode
    /// Used for pure log10 when all data are strictly positive (`log10(max(v, logFloor))`).
    let logFloor: Double
    /// Positive additive shift used when `mode == .log10 && minVal == 0 && !usesSymlog`
    /// so `forward(raw) = log10(max(0, raw) + logShift)` and `inverse(plotted) = max(0, pow(10, plotted) - logShift)`
    /// remain smoothly invertible all the way down to `0`.
    let logShift: Double
    /// True when data include negative values in Log₁₀ mode (uses exact invertible signed-log10).
    let usesSymlog: Bool
    let symlogLinThresh: Double

    static func make(mode: ScatterAxisScaleMode, rawValues: [Double]) -> ScatterAxisTransform {
        guard mode == .log10 else {
            return ScatterAxisTransform(mode: .linear, logFloor: 1.0, logShift: 0.0, usesSymlog: false, symlogLinThresh: 1.0)
        }
        let finite = rawValues.filter(\.isFinite)
        let minVal = finite.min() ?? 0
        if minVal < 0 {
            let absPos = finite.map(abs).filter { $0 > 0 }
            let medAbs = absPos.sorted().dropFirst(absPos.count / 2).first ?? 1.0
            let linThresh = max(1e-3, pow(10.0, floor(log10(max(medAbs * 0.05, 1e-3)))))
            return ScatterAxisTransform(mode: .log10, logFloor: 1.0, logShift: 0.0, usesSymlog: true, symlogLinThresh: linThresh)
        }
        let minPos = finite.filter { $0 > 0 }.min() ?? 1.0
        if minVal == 0 {
            let shift = minPos >= 1.0 ? 1.0 : max(1e-4, pow(10.0, floor(log10(minPos))))
            return ScatterAxisTransform(mode: .log10, logFloor: shift, logShift: shift, usesSymlog: false, symlogLinThresh: 1.0)
        }
        let floorVal: Double
        if minPos >= 1.0 {
            floorVal = 1.0
        } else {
            floorVal = max(1e-4, pow(10.0, floor(log10(minPos)) - 0.5))
        }
        return ScatterAxisTransform(mode: .log10, logFloor: floorVal, logShift: 0.0, usesSymlog: false, symlogLinThresh: 1.0)
    }

    func forward(_ raw: Double) -> Double {
        guard raw.isFinite else { return 0 }
        switch mode {
        case .linear:
            return raw
        case .log10:
            if usesSymlog {
                let s = raw < 0 ? -1.0 : 1.0
                return s * log10(1.0 + abs(raw) / symlogLinThresh)
            }
            if logShift > 0 {
                return log10(max(0.0, raw) + logShift)
            }
            return log10(max(raw, logFloor))
        }
    }

    func inverse(_ plotted: Double) -> Double {
        guard plotted.isFinite else { return 0 }
        switch mode {
        case .linear:
            return plotted
        case .log10:
            if usesSymlog {
                let s = plotted < 0 ? -1.0 : 1.0
                return s * symlogLinThresh * (pow(10.0, abs(plotted)) - 1.0)
            }
            if logShift > 0 {
                return max(0.0, pow(10.0, plotted) - logShift)
            }
            return pow(10.0, plotted)
        }
    }

    func niceTicks(in range: ClosedRange<Double>, targetCount: Int = 5) -> [ScatterTick] {
        let lo = range.lowerBound
        let hi = range.upperBound
        let span = hi - lo
        guard span.isFinite, span > 1e-12 else {
            let v = inverse(lo)
            return [ScatterTick(plotValue: lo, label: Self.formatTickNumber(v))]
        }

        if mode == .log10 && !usesSymlog && logShift > 0 {
            var candidates: [(raw: Double, label: String)] = [(0.0, "0")]
            let maxRaw = max(0.0, inverse(hi))
            if maxRaw > 0 {
                let baseExp = Int(floor(log10(logShift)))
                let maxExp = Int(ceil(log10(maxRaw + logShift)))
                let startExp = (span > 2.5) ? (baseExp + 1) : baseExp
                if maxExp >= startExp && maxExp - startExp <= 8 {
                    for exp in startExp...maxExp {
                        let rawVal = pow(10.0, Double(exp))
                        candidates.append((rawVal, Self.formatLogTick(exp: exp, raw: rawVal)))
                    }
                }
            }
            var ticks: [ScatterTick] = []
            for c in candidates {
                let pv = forward(c.raw)
                guard pv >= lo - 1e-6 && pv <= hi + 1e-6 else { continue }
                ticks.append(ScatterTick(plotValue: pv, label: c.label))
            }
            if ticks.count >= 2 { return ticks }
        } else if mode == .log10 && !usesSymlog {
            let minExp = Int(floor(lo))
            let maxExp = Int(ceil(hi))
            var ticks: [ScatterTick] = []
            if maxExp - minExp >= 1 && maxExp - minExp <= 8 {
                for exp in minExp...maxExp {
                    let pv = Double(exp)
                    guard pv >= lo - 1e-6 && pv <= hi + 1e-6 else { continue }
                    let rawVal = pow(10.0, pv)
                    ticks.append(ScatterTick(plotValue: pv, label: Self.formatLogTick(exp: exp, raw: rawVal)))
                }
                if ticks.count >= 2 { return ticks }
            }
        }

        if mode == .log10 && usesSymlog {
            var candidates: [Double] = [0]
            let maxRaw = max(abs(inverse(lo)), abs(inverse(hi)))
            if maxRaw > 0 {
                let maxExp = Int(ceil(log10(maxRaw)))
                let minExp = Int(floor(log10(symlogLinThresh)))
                for exp in minExp...min(maxExp, minExp + 8) {
                    let mag = pow(10.0, Double(exp))
                    candidates.append(mag)
                    candidates.append(-mag)
                }
            }
            var ticks: [ScatterTick] = []
            for raw in candidates.sorted() {
                let pv = forward(raw)
                guard pv >= lo - 1e-6 && pv <= hi + 1e-6 else { continue }
                ticks.append(ScatterTick(plotValue: pv, label: Self.formatTickNumber(raw)))
            }
            if ticks.count >= 2 {
                // Thin if overcrowded
                let step = max(1, (ticks.count + targetCount - 1) / targetCount)
                return stride(from: 0, to: ticks.count, by: step).map { ticks[$0] }
            }
        }

        let rawStep = span / Double(max(2, targetCount))
        let mag = pow(10.0, floor(log10(rawStep)))
        let norm = rawStep / mag
        let niceMult: Double = norm <= 1.5 ? 1.0 : (norm <= 3.0 ? 2.0 : (norm <= 7.0 ? 5.0 : 10.0))
        let step = niceMult * mag
        let start = ceil(lo / step) * step
        var ticks: [ScatterTick] = []
        var cur = start
        var guardCount = 0
        while cur <= hi + step * 1e-6 && guardCount < 16 {
            let clean = abs(cur) < step * 1e-9 ? 0.0 : cur
            let raw = inverse(clean)
            ticks.append(ScatterTick(plotValue: clean, label: Self.formatTickNumber(raw)))
            cur += step
            guardCount += 1
        }
        if ticks.isEmpty {
            ticks.append(ScatterTick(plotValue: lo, label: Self.formatTickNumber(inverse(lo))))
            ticks.append(ScatterTick(plotValue: hi, label: Self.formatTickNumber(inverse(hi))))
        }
        return ticks
    }

    private static func formatLogTick(exp: Int, raw: Double) -> String {
        if exp >= 0 && exp <= 3 {
            return Fmt.grouped(Int(raw.rounded()))
        }
        if exp == 4 { return "10k" }
        if exp == 5 { return "100k" }
        if exp == 6 { return "1M" }
        return formatTickNumber(raw)
    }

    static func formatTickNumber(_ v: Double) -> String {
        guard v.isFinite else { return "—" }
        let a = abs(v)
        if a == 0 { return "0" }
        if a >= 1_000_000 { return String(format: "%.1fM", v / 1_000_000.0) }
        if a >= 10_000 { return String(format: "%.0fk", v / 1_000.0) }
        if a >= 1_000 {
            let k = v / 1_000.0
            return abs(k - k.rounded()) < 0.05 ? String(format: "%.0fk", k) : String(format: "%.1fk", k)
        }
        if a >= 100 { return String(format: "%.0f", v) }
        if a >= 10 { return abs(v - v.rounded()) < 0.05 ? String(format: "%.0f", v) : String(format: "%.1f", v) }
        if a >= 1 { return abs(v - v.rounded()) < 0.02 ? String(format: "%.0f", v) : String(format: "%.2f", v) }
        return String(format: "%.2f", v)
    }

    static func formatReadout(_ v: Double) -> String {
        guard v.isFinite else { return "—" }
        let a = abs(v)
        if a >= 1_000_000 { return String(format: "%.2fM", v / 1_000_000.0) }
        if a >= 1_000 { return Fmt.grouped(Int(v.rounded())) }
        if a >= 100 { return String(format: "%.0f", v) }
        if a >= 10 { return String(format: "%.1f", v) }
        return String(format: "%.2f", v)
    }
}

// MARK: - Prepared Scatter Dataset & Fast Quadrant Math

struct ScatterPoint: Sendable {
    let id: UInt32
    let rawX: Double
    let rawY: Double
    let plotX: Double
    let plotY: Double
    let isFlagged: Bool
    let objectIndex: Int
}

struct ScatterQuadrantCounts: Equatable, Sendable {
    let total: Int
    let q1: Int
    let q2: Int
    let q3: Int
    let q4: Int

    func count(for filter: ScatterQuadrantFilter) -> Int {
        switch filter {
        case .all: return total
        case .q1: return q1
        case .q2: return q2
        case .q3: return q3
        case .q4: return q4
        }
    }

    func percent(for filter: ScatterQuadrantFilter) -> Double {
        guard total > 0 else { return 0 }
        return (Double(count(for: filter)) / Double(total)) * 100.0
    }
}

struct ScatterPreparedData: Sendable {
    let key: String
    let points: [ScatterPoint]
    let xTransform: ScatterAxisTransform
    let yTransform: ScatterAxisTransform
    let xRange: ClosedRange<Double>
    let yRange: ClosedRange<Double>
    let xTicks: [ScatterTick]
    let yTicks: [ScatterTick]
    let defaultXThresh: Double
    let defaultYThresh: Double

    static let empty = ScatterPreparedData(
        key: "",
        points: [],
        xTransform: ScatterAxisTransform(mode: .linear, logFloor: 1, logShift: 0, usesSymlog: false, symlogLinThresh: 1),
        yTransform: ScatterAxisTransform(mode: .linear, logFloor: 1, logShift: 0, usesSymlog: false, symlogLinThresh: 1),
        xRange: 0...1,
        yRange: 0...1,
        xTicks: [],
        yTicks: [],
        defaultXThresh: 0.5,
        defaultYThresh: 0.5
    )

    static func build(
        key: String,
        stats: MaskStatsSummary,
        xAxis: CellScatterAxis,
        yAxis: CellScatterAxis,
        xScale: ScatterAxisScaleMode,
        yScale: ScatterAxisScaleMode
    ) -> ScatterPreparedData {
        var rawPairs: [(objIdx: Int, id: UInt32, x: Double, y: Double, flagged: Bool)] = []
        rawPairs.reserveCapacity(stats.objects.count)
        var rawXs: [Double] = []
        var rawYs: [Double] = []
        rawXs.reserveCapacity(stats.objects.count)
        rawYs.reserveCapacity(stats.objects.count)

        for (idx, obj) in stats.objects.enumerated() {
            guard let xv = xAxis.value(for: obj), xv.isFinite,
                  let yv = yAxis.value(for: obj), yv.isFinite else { continue }
            rawPairs.append((idx, obj.id, xv, yv, obj.isFlagged))
            rawXs.append(xv)
            rawYs.append(yv)
        }

        guard !rawPairs.isEmpty else {
            return ScatterPreparedData(
                key: key,
                points: [],
                xTransform: ScatterAxisTransform.make(mode: xScale, rawValues: []),
                yTransform: ScatterAxisTransform.make(mode: yScale, rawValues: []),
                xRange: 0...1,
                yRange: 0...1,
                xTicks: [],
                yTicks: [],
                defaultXThresh: 0.5,
                defaultYThresh: 0.5
            )
        }

        let xTransform = ScatterAxisTransform.make(mode: xScale, rawValues: rawXs)
        let yTransform = ScatterAxisTransform.make(mode: yScale, rawValues: rawYs)

        var points: [ScatterPoint] = []
        points.reserveCapacity(rawPairs.count)
        var minPX = Double.infinity
        var maxPX = -Double.infinity
        var minPY = Double.infinity
        var maxPY = -Double.infinity

        for pair in rawPairs {
            let px = xTransform.forward(pair.x)
            let py = yTransform.forward(pair.y)
            if px < minPX { minPX = px }
            if px > maxPX { maxPX = px }
            if py < minPY { minPY = py }
            if py > maxPY { maxPY = py }
            points.append(ScatterPoint(
                id: pair.id,
                rawX: pair.x,
                rawY: pair.y,
                plotX: px,
                plotY: py,
                isFlagged: pair.flagged,
                objectIndex: pair.objIdx
            ))
        }

        let xRange = paddedRange(min: minPX, max: maxPX)
        let yRange = paddedRange(min: minPY, max: maxPY)
        let xTicks = xTransform.niceTicks(in: xRange, targetCount: 5)
        let yTicks = yTransform.niceTicks(in: yRange, targetCount: 5)
        let defX = autoGateThreshold(rawValues: rawXs, transform: xTransform)
        let defY = autoGateThreshold(rawValues: rawYs, transform: yTransform)

        return ScatterPreparedData(
            key: key,
            points: points,
            xTransform: xTransform,
            yTransform: yTransform,
            xRange: xRange,
            yRange: yRange,
            xTicks: xTicks,
            yTicks: yTicks,
            defaultXThresh: defX,
            defaultYThresh: defY
        )
    }

    private static func paddedRange(min lo: Double, max hi: Double) -> ClosedRange<Double> {
        guard lo.isFinite, hi.isFinite else { return 0...1 }
        let span = hi - lo
        if span <= 1e-9 {
            let pad = max(abs(lo) * 0.15, 0.5)
            return (lo - pad)...(hi + pad)
        }
        let pad = span * 0.055
        return (lo - pad)...(hi + pad)
    }

    /// 1D Otsu bimodal threshold estimator in transformed space, falling back cleanly to the exact median
    /// when the population is unimodal or strongly skewed.
    static func autoGateThreshold(rawValues: [Double], transform: ScatterAxisTransform) -> Double {
        let count = rawValues.count
        guard count > 0 else { return 0 }
        let sortedRaw = rawValues.sorted()
        let median: Double = {
            let mid = count / 2
            if count % 2 == 1 { return sortedRaw[mid] }
            return 0.5 * (sortedRaw[mid - 1] + sortedRaw[mid])
        }()
        let minPos = sortedRaw.first(where: { $0 > 0 })
        let defaultThreshold: Double = {
            if median == 0, let minPos {
                return minPos * 0.5
            }
            return median
        }()
        guard count >= 12 else { return defaultThreshold }

        let plotted = rawValues.map { transform.forward($0) }
        guard let lo = plotted.min(), let hi = plotted.max(), hi - lo > 1e-9 else {
            return defaultThreshold
        }

        let bins = 128
        var hist = [Int](repeating: 0, count: bins)
        let invSpan = Double(bins - 1) / (hi - lo)
        for v in plotted {
            let b = min(bins - 1, max(0, Int(((v - lo) * invSpan).rounded())))
            hist[b] += 1
        }

        let totalD = Double(count)
        var totalSum = 0.0
        for b in 0..<bins {
            totalSum += Double(b) * Double(hist[b])
        }
        let globalMean = totalSum / totalD
        var totalVar = 0.0
        for b in 0..<bins where hist[b] > 0 {
            let diff = Double(b) - globalMean
            totalVar += Double(hist[b]) * diff * diff
        }
        totalVar /= totalD
        guard totalVar > 1e-9 else { return defaultThreshold }

        var wB = 0.0
        var sumB = 0.0
        var bestVar = -1.0
        var bestBin = bins / 2
        let minSideCount = max(2.0, totalD * 0.03)

        for b in 0..<(bins - 1) {
            wB += Double(hist[b])
            if wB < minSideCount { continue }
            let wF = totalD - wB
            if wF < minSideCount { break }
            sumB += Double(b) * Double(hist[b])
            let mB = sumB / wB
            let mF = (totalSum - sumB) / wF
            let diff = mB - mF
            let between = (wB / totalD) * (wF / totalD) * diff * diff
            if between > bestVar {
                bestVar = between
                bestBin = b
            }
        }

        let separability = bestVar / totalVar
        if separability >= 0.35 && bestVar > 0 {
            let plotSplit = lo + ((Double(bestBin) + 0.5) / Double(bins - 1)) * (hi - lo)
            let rawSplit = transform.inverse(plotSplit)
            if rawSplit.isFinite {
                if rawSplit <= 0 && median == 0, let minPos {
                    return minPos * 0.5
                }
                return rawSplit
            }
        }
        return defaultThreshold
    }

    func screenPoint(plotX: Double, plotY: Double, in rect: CGRect) -> CGPoint {
        let xSpan = max(1e-9, xRange.upperBound - xRange.lowerBound)
        let ySpan = max(1e-9, yRange.upperBound - yRange.lowerBound)
        let nx = (plotX - xRange.lowerBound) / xSpan
        let ny = (plotY - yRange.lowerBound) / ySpan
        let sx = rect.minX + CGFloat(nx) * rect.width
        let sy = rect.maxY - CGFloat(ny) * rect.height
        return CGPoint(x: sx, y: sy)
    }

    func screenX(forRaw rawX: Double, in rect: CGRect) -> CGFloat {
        let px = xTransform.forward(rawX)
        let xSpan = max(1e-9, xRange.upperBound - xRange.lowerBound)
        let nx = (px - xRange.lowerBound) / xSpan
        return rect.minX + CGFloat(min(max(nx, 0.0), 1.0)) * rect.width
    }

    func screenY(forRaw rawY: Double, in rect: CGRect) -> CGFloat {
        let py = yTransform.forward(rawY)
        let ySpan = max(1e-9, yRange.upperBound - yRange.lowerBound)
        let ny = (py - yRange.lowerBound) / ySpan
        return rect.maxY - CGFloat(min(max(ny, 0.0), 1.0)) * rect.height
    }

    func rawX(atScreenX sx: CGFloat, in rect: CGRect) -> Double {
        let nx = Double(min(max((sx - rect.minX) / max(1.0, rect.width), 0.0), 1.0))
        let px = xRange.lowerBound + nx * (xRange.upperBound - xRange.lowerBound)
        return xTransform.inverse(px)
    }

    func rawY(atScreenY sy: CGFloat, in rect: CGRect) -> Double {
        let ny = Double(min(max((rect.maxY - sy) / max(1.0, rect.height), 0.0), 1.0))
        let py = yRange.lowerBound + ny * (yRange.upperBound - yRange.lowerBound)
        return yTransform.inverse(py)
    }

    func quadrant(for point: ScatterPoint, xThresh: Double, yThresh: Double) -> ScatterQuadrantFilter {
        let xPos = point.rawX >= xThresh
        let yPos = point.rawY >= yThresh
        if !xPos && yPos { return .q1 }
        if xPos && yPos { return .q2 }
        if !xPos && !yPos { return .q3 }
        return .q4
    }

    func quadrantCounts(xThresh: Double, yThresh: Double) -> ScatterQuadrantCounts {
        var q1 = 0
        var q2 = 0
        var q3 = 0
        var q4 = 0
        for p in points {
            let xPos = p.rawX >= xThresh
            let yPos = p.rawY >= yThresh
            if !xPos && yPos {
                q1 += 1
            } else if xPos && yPos {
                q2 += 1
            } else if !xPos && !yPos {
                q3 += 1
            } else {
                q4 += 1
            }
        }
        return ScatterQuadrantCounts(total: points.count, q1: q1, q2: q2, q3: q3, q4: q4)
    }

    func gatedCellIDs(for filter: ScatterQuadrantFilter, xThresh: Double, yThresh: Double) -> Set<UInt32> {
        var ids = Set<UInt32>()
        ids.reserveCapacity(points.count / 2)
        if filter == .all {
            for p in points { ids.insert(p.id) }
            return ids
        }
        for p in points {
            if quadrant(for: p, xThresh: xThresh, yThresh: yThresh) == filter {
                ids.insert(p.id)
            }
        }
        return ids
    }

    /// Shared subsampling stride used by BOTH scatter rendering and hit-testing so every
    /// drawn dot is guaranteed clickable (zero stride coprimality misses at >25k cells).
    static func renderStride(for pointCount: Int) -> Int {
        pointCount > 25_000 ? max(1, pointCount / 25_000) : 1
    }

    func nearestPoint(
        to location: CGPoint,
        in rect: CGRect,
        maxDistance: CGFloat = 12,
        prioritizeIDs: Set<UInt32> = [],
        preferredOverlayIDs: Set<UInt32> = []
    ) -> ScatterPoint? {
        guard !points.isEmpty, rect.width > 1, rect.height > 1 else { return nil }
        let xLo = xRange.lowerBound
        let xSpan = max(1e-9, xRange.upperBound - xLo)
        let yLo = yRange.lowerBound
        let ySpan = max(1e-9, yRange.upperBound - yLo)
        let rMinX = Double(rect.minX)
        let rMaxY = Double(rect.maxY)
        let rW = Double(rect.width)
        let rH = Double(rect.height)
        let tx = Double(location.x)
        let ty = Double(location.y)
        let maxD2 = Double(maxDistance * maxDistance)

        // 0. Prioritize visible foreground overlay cells (e.g. Compare / Flagged amber bridge series)
        //    so hovering or clicking an emphasized overlay dot sitting over dense background points
        //    reliably targets the foreground overlay cell.
        if !preferredOverlayIDs.isEmpty {
            let overlayRadius = min(maxDistance, CGFloat(10))
            var bestOverlayDist2 = Double(overlayRadius * overlayRadius)
            var bestOverlay: ScatterPoint? = nil
            for p in points where preferredOverlayIDs.contains(p.id) {
                let sx = rMinX + ((p.plotX - xLo) / xSpan) * rW
                let sy = rMaxY - ((p.plotY - yLo) / ySpan) * rH
                let dx = sx - tx
                let dy = sy - ty
                let d2 = dx * dx + dy * dy
                if d2 <= bestOverlayDist2 {
                    bestOverlayDist2 = d2
                    bestOverlay = p
                }
            }
            if let bestOverlay {
                return bestOverlay
            }
        }

        var bestDist2 = maxD2
        var best: ScatterPoint? = nil
        let strideStep = Self.renderStride(for: points.count)

        // 1. Check every rendered point first (exact same stride as ScatterPlotCanvasRenderer + always-drawn flagged/selected/hovered/overlay)
        //    so clicking any visible dot always selects that exact visible dot.
        var idx = 0
        while idx < points.count {
            let p = points[idx]
            let sx = rMinX + ((p.plotX - xLo) / xSpan) * rW
            let sy = rMaxY - ((p.plotY - yLo) / ySpan) * rH
            let dx = sx - tx
            let dy = sy - ty
            let d2 = dx * dx + dy * dy
            if d2 <= bestDist2 {
                bestDist2 = d2
                best = p
            }
            idx += strideStep
        }
        if strideStep > 1 {
            for p in points where p.isFlagged || prioritizeIDs.contains(p.id) || preferredOverlayIDs.contains(p.id) {
                let sx = rMinX + ((p.plotX - xLo) / xSpan) * rW
                let sy = rMaxY - ((p.plotY - yLo) / ySpan) * rH
                let dx = sx - tx
                let dy = sy - ty
                let d2 = dx * dx + dy * dy
                if d2 <= bestDist2 {
                    bestDist2 = d2
                    best = p
                }
            }
        }
        return best
    }
}

// MARK: - Interactive Crosshair Drag Mode

private enum ScatterDragMode: Equatable {
    case none
    case vertical
    case horizontal
    case both
    case clickCandidate
}

// MARK: - Shared High-Speed Scatter Canvas Renderer (Live Interactive + 2× Retina Export)

private enum ScatterPlotCanvasRenderer {
    static let leftMargin: CGFloat = 58
    static let rightMargin: CGFloat = 18
    static let topMargin: CGFloat = 18
    static let bottomMargin: CGFloat = 38

    static func plotRect(for canvasSize: CGSize) -> CGRect {
        let w = max(24, canvasSize.width - leftMargin - rightMargin)
        let h = max(24, canvasSize.height - topMargin - bottomMargin)
        return CGRect(x: leftMargin, y: topMargin, width: w, height: h)
    }

    static func draw(
        in context: GraphicsContext,
        size: CGSize,
        data: ScatterPreparedData,
        xAxisTitle: String,
        yAxisTitle: String,
        xThresh: Double,
        yThresh: Double,
        activeQuadrant: ScatterQuadrantFilter,
        selectedCellID: UInt32?,
        hoveredCellID: UInt32?,
        externalHighlightIDs: Set<UInt32> = [],
        dragMode: ScatterDragMode,
        hoverHandle: ScatterDragMode,
        showInteractiveHandles: Bool
    ) {
        let rect = plotRect(for: size)
        guard rect.width > 12, rect.height > 12 else { return }

        let gateX = data.screenX(forRaw: xThresh, in: rect)
        let gateY = data.screenY(forRaw: yThresh, in: rect)

        // 1. Subtle active-quadrant background wash
        if activeQuadrant != .all {
            let qRect: CGRect = {
                switch activeQuadrant {
                case .q1:
                    return CGRect(x: rect.minX, y: rect.minY, width: max(0, gateX - rect.minX), height: max(0, gateY - rect.minY))
                case .q2:
                    return CGRect(x: gateX, y: rect.minY, width: max(0, rect.maxX - gateX), height: max(0, gateY - rect.minY))
                case .q3:
                    return CGRect(x: rect.minX, y: gateY, width: max(0, gateX - rect.minX), height: max(0, rect.maxY - gateY))
                case .q4:
                    return CGRect(x: gateX, y: gateY, width: max(0, rect.maxX - gateX), height: max(0, rect.maxY - gateY))
                case .all:
                    return .zero
                }
            }()
            if qRect.width > 0 && qRect.height > 0 {
                context.fill(Path(qRect), with: .color(activeQuadrant.accentColor.opacity(0.07)))
            }
        }

        // 2. Subtle gridlines (white @ 6%) and crisp ticks
        let gridColor = Color.white.opacity(0.06)
        let tickLineColor = Color.white.opacity(0.18)
        let tickTextColor = Color.white.opacity(0.56)

        for tick in data.xTicks {
            let sx = data.screenPoint(plotX: tick.plotValue, plotY: data.yRange.lowerBound, in: rect).x
            guard sx >= rect.minX - 1 && sx <= rect.maxX + 1 else { continue }
            var grid = Path()
            grid.move(to: CGPoint(x: sx, y: rect.minY))
            grid.addLine(to: CGPoint(x: sx, y: rect.maxY))
            context.stroke(grid, with: .color(gridColor), lineWidth: 0.5)

            var tickMark = Path()
            tickMark.move(to: CGPoint(x: sx, y: rect.maxY))
            tickMark.addLine(to: CGPoint(x: sx, y: rect.maxY + 4))
            context.stroke(tickMark, with: .color(tickLineColor), lineWidth: 0.8)

            let resolved = context.resolve(
                Text(verbatim: tick.label)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(tickTextColor)
            )
            context.draw(resolved, at: CGPoint(x: sx, y: rect.maxY + 12), anchor: .center)
        }

        for tick in data.yTicks {
            let sy = data.screenPoint(plotX: data.xRange.lowerBound, plotY: tick.plotValue, in: rect).y
            guard sy >= rect.minY - 1 && sy <= rect.maxY + 1 else { continue }
            var grid = Path()
            grid.move(to: CGPoint(x: rect.minX, y: sy))
            grid.addLine(to: CGPoint(x: rect.maxX, y: sy))
            context.stroke(grid, with: .color(gridColor), lineWidth: 0.5)

            var tickMark = Path()
            tickMark.move(to: CGPoint(x: rect.minX - 4, y: sy))
            tickMark.addLine(to: CGPoint(x: rect.minX, y: sy))
            context.stroke(tickMark, with: .color(tickLineColor), lineWidth: 0.8)

            let resolved = context.resolve(
                Text(verbatim: tick.label)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(tickTextColor)
            )
            context.draw(resolved, at: CGPoint(x: rect.minX - 7, y: sy), anchor: .trailing)
        }

        // 3. Plot frame hairline
        context.stroke(Path(rect), with: .color(Color.white.opacity(0.14)), lineWidth: 0.75)

        // 4. Axis titles
        let xLabelResolved = context.resolve(
            Text(verbatim: xAxisTitle)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(Darkroom.secondary)
        )
        context.draw(xLabelResolved, at: CGPoint(x: rect.midX, y: size.height - 10), anchor: .center)

        context.drawLayer { layerCtx in
            let yLabelResolved = layerCtx.resolve(
                Text(verbatim: yAxisTitle)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Darkroom.secondary)
            )
            layerCtx.translateBy(x: 13, y: rect.midY)
            layerCtx.rotate(by: .degrees(-90))
            layerCtx.draw(yLabelResolved, at: .zero, anchor: .center)
        }

        // 5. Clipped cell scatter points (density-adaptive up to >25k cells)
        context.drawLayer { clipped in
            clipped.clip(to: Path(rect.insetBy(dx: -3, dy: -3)))

            let n = data.points.count
            let dotDiameter: CGFloat = n <= 1_500 ? 4.8 : (n <= 6_000 ? 4.0 : 3.5)
            let dotRadius = dotDiameter * 0.5
            let activeAlpha: Double = n <= 2_500 ? 0.88 : (n <= 10_000 ? 0.72 : (n <= 25_000 ? 0.54 : 0.42))
            let ungatedAlpha: Double = n <= 6_000 ? 0.22 : (n <= 25_000 ? 0.16 : 0.12)
            let strideStep = ScatterPreparedData.renderStride(for: n)

            let emerald = Color(hex: 0x2FA878)
            let cyan = Color(hex: 0x3AD4E8)
            let slateNeutral = Color.white.opacity(activeAlpha * 0.48)
            let ungatedColor = Color.white.opacity(ungatedAlpha)

            let xLo = data.xRange.lowerBound
            let xSpan = max(1e-9, data.xRange.upperBound - xLo)
            let yLo = data.yRange.lowerBound
            let ySpan = max(1e-9, data.yRange.upperBound - yLo)
            let rMinX = rect.minX
            let rMaxY = rect.maxY
            let rW = rect.width
            let rH = rect.height

            var ungatedPath = Path()
            var emeraldPath = Path()
            var cyanPath = Path()
            var neutralPath = Path()
            var flaggedRingPath = Path()

            var selectedPoint: CGPoint? = nil
            var hoveredPoint: CGPoint? = nil

            var idx = 0
            while idx < n {
                let p = data.points[idx]
                let sx = rMinX + CGFloat((p.plotX - xLo) / xSpan) * rW
                let sy = rMaxY - CGFloat((p.plotY - yLo) / ySpan) * rH
                let dotRect = CGRect(x: sx - dotRadius, y: sy - dotRadius, width: dotDiameter, height: dotDiameter)

                let q = data.quadrant(for: p, xThresh: xThresh, yThresh: yThresh)
                if activeQuadrant == .all {
                    switch q {
                    case .q2:
                        emeraldPath.addEllipse(in: dotRect)
                    case .q1, .q4:
                        cyanPath.addEllipse(in: dotRect)
                    case .q3, .all:
                        neutralPath.addEllipse(in: dotRect)
                    }
                } else if q == activeQuadrant {
                    if q == .q1 || q == .q4 {
                        cyanPath.addEllipse(in: dotRect)
                    } else {
                        emeraldPath.addEllipse(in: dotRect)
                    }
                } else {
                    ungatedPath.addEllipse(in: dotRect)
                }

                if p.isFlagged {
                    let ringRect = dotRect.insetBy(dx: -1.1, dy: -1.1)
                    flaggedRingPath.addEllipse(in: ringRect)
                }
                if selectedCellID == p.id {
                    selectedPoint = CGPoint(x: sx, y: sy)
                }
                if hoveredCellID == p.id {
                    hoveredPoint = CGPoint(x: sx, y: sy)
                }
                idx += strideStep
            }

            // Guarantee selected/hovered/flagged cells never vanish under subsampling (>25k cells)
            if strideStep > 1 {
                for p in data.points where p.isFlagged || p.id == selectedCellID || p.id == hoveredCellID {
                    let sx = rMinX + CGFloat((p.plotX - xLo) / xSpan) * rW
                    let sy = rMaxY - CGFloat((p.plotY - yLo) / ySpan) * rH
                    if p.isFlagged {
                        let ringRect = CGRect(x: sx - dotRadius - 1.1, y: sy - dotRadius - 1.1, width: dotDiameter + 2.2, height: dotDiameter + 2.2)
                        flaggedRingPath.addEllipse(in: ringRect)
                    }
                    if selectedCellID == p.id { selectedPoint = CGPoint(x: sx, y: sy) }
                    if hoveredCellID == p.id { hoveredPoint = CGPoint(x: sx, y: sy) }
                }
            }

            // Draw ungated behind active cells so gated populations always read crisply on top
            if !ungatedPath.isEmpty {
                clipped.fill(ungatedPath, with: .color(ungatedColor))
            }
            if !neutralPath.isEmpty {
                clipped.fill(neutralPath, with: .color(slateNeutral))
            }
            if !cyanPath.isEmpty {
                clipped.fill(cyanPath, with: .color(cyan.opacity(activeAlpha)))
            }
            if !emeraldPath.isEmpty {
                clipped.fill(emeraldPath, with: .color(emerald.opacity(activeAlpha)))
            }
            if !flaggedRingPath.isEmpty {
                clipped.stroke(flaggedRingPath, with: .color(Darkroom.amber.opacity(0.95)), lineWidth: CGFloat(1.2))
            }

            // Emphasized Compare / Flagged visual bridge overlay series (dark halo + amber point + luminous rim)
            if !externalHighlightIDs.isEmpty {
                var overlayHaloPath = Path()
                var overlayFillPath = Path()
                var overlayRingPath = Path()
                let overlayRadius = max(dotRadius + CGFloat(1.0), CGFloat(3.0))
                let haloRadius = overlayRadius + CGFloat(2.2)
                let ringRadius = overlayRadius + CGFloat(1.25)
                let haloDiameter = haloRadius * CGFloat(2.0)
                let fillDiameter = overlayRadius * CGFloat(2.0)
                let ringDiameter = ringRadius * CGFloat(2.0)
                for p in data.points where externalHighlightIDs.contains(p.id) {
                    let sx = rMinX + CGFloat((p.plotX - xLo) / xSpan) * rW
                    let sy = rMaxY - CGFloat((p.plotY - yLo) / ySpan) * rH
                    overlayHaloPath.addEllipse(in: CGRect(x: sx - haloRadius, y: sy - haloRadius, width: haloDiameter, height: haloDiameter))
                    overlayFillPath.addEllipse(in: CGRect(x: sx - overlayRadius, y: sy - overlayRadius, width: fillDiameter, height: fillDiameter))
                    overlayRingPath.addEllipse(in: CGRect(x: sx - ringRadius, y: sy - ringRadius, width: ringDiameter, height: ringDiameter))
                }
                if !overlayHaloPath.isEmpty {
                    clipped.fill(overlayHaloPath, with: .color(Color.black.opacity(0.84)))
                    clipped.fill(overlayFillPath, with: .color(Darkroom.amber))
                    clipped.stroke(overlayRingPath, with: .color(Color.white.opacity(0.80)), lineWidth: CGFloat(1.1))
                }
            }

            // Hovered cell subtle crisp halo
            if let hp = hoveredPoint {
                let isOverlayHovered = hoveredCellID.map { externalHighlightIDs.contains($0) } ?? false
                let hoverPad: CGFloat = isOverlayHovered ? CGFloat(4.6) : CGFloat(3.0)
                let hr = CGRect(
                    x: hp.x - dotRadius - hoverPad,
                    y: hp.y - dotRadius - hoverPad,
                    width: dotDiameter + hoverPad * CGFloat(2.0),
                    height: dotDiameter + hoverPad * CGFloat(2.0)
                )
                clipped.stroke(Path(ellipseIn: hr), with: .color(Color.white.opacity(0.82)), lineWidth: CGFloat(1.3))
            }

            // Selected cell bold white halo ring
            if let sp = selectedPoint {
                let outer = CGRect(x: sp.x - dotRadius - 5.0, y: sp.y - dotRadius - 5.0, width: dotDiameter + 10.0, height: dotDiameter + 10.0)
                let inner = CGRect(x: sp.x - dotRadius - 2.6, y: sp.y - dotRadius - 2.6, width: dotDiameter + 5.2, height: dotDiameter + 5.2)
                clipped.stroke(Path(ellipseIn: outer), with: .color(Darkroom.amber.opacity(0.55)), lineWidth: 1.6)
                clipped.stroke(Path(ellipseIn: inner), with: .color(Color.white), lineWidth: 2.0)
            }
        }

        // 6. Draggable Quadrant Crosshair Lines + Handles + Center Diamond
        let vActive = dragMode == .vertical || dragMode == .both || hoverHandle == .vertical || hoverHandle == .both
        let hActive = dragMode == .horizontal || dragMode == .both || hoverHandle == .horizontal || hoverHandle == .both
        let centerActive = dragMode == .both || hoverHandle == .both
        let accent = Color(hex: 0x2FA878)

        var vLine = Path()
        vLine.move(to: CGPoint(x: gateX, y: rect.minY))
        vLine.addLine(to: CGPoint(x: gateX, y: rect.maxY))
        context.stroke(
            vLine,
            with: .color(vActive ? accent : Color.white.opacity(0.62)),
            style: StrokeStyle(lineWidth: vActive ? 1.5 : 1.1, dash: [5, 4])
        )

        var hLine = Path()
        hLine.move(to: CGPoint(x: rect.minX, y: gateY))
        hLine.addLine(to: CGPoint(x: rect.maxX, y: gateY))
        context.stroke(
            hLine,
            with: .color(hActive ? accent : Color.white.opacity(0.62)),
            style: StrokeStyle(lineWidth: hActive ? 1.5 : 1.1, dash: [5, 4])
        )

        if showInteractiveHandles {
            // Top edge pill handle for vertical threshold
            let topHandle = CGRect(x: gateX - 5, y: rect.minY - 4, width: 10, height: 8)
            let topPill = Path(roundedRect: topHandle, cornerRadius: 4)
            context.fill(topPill, with: .color(vActive ? accent : Darkroom.raised))
            context.stroke(topPill, with: .color(vActive ? Color.white : Color.white.opacity(0.55)), lineWidth: 1.0)

            // Right edge pill handle for horizontal threshold
            let rightHandle = CGRect(x: rect.maxX - 4, y: gateY - 5, width: 8, height: 10)
            let rightPill = Path(roundedRect: rightHandle, cornerRadius: 4)
            context.fill(rightPill, with: .color(hActive ? accent : Darkroom.raised))
            context.stroke(rightPill, with: .color(hActive ? Color.white : Color.white.opacity(0.55)), lineWidth: 1.0)

            // Center diamond handle at crosshair intersection
            let d: CGFloat = centerActive ? 6.0 : 5.0
            var diamond = Path()
            diamond.move(to: CGPoint(x: gateX, y: gateY - d))
            diamond.addLine(to: CGPoint(x: gateX + d, y: gateY))
            diamond.addLine(to: CGPoint(x: gateX, y: gateY + d))
            diamond.addLine(to: CGPoint(x: gateX - d, y: gateY))
            diamond.closeSubpath()
            context.fill(diamond, with: .color(centerActive ? accent : Darkroom.well))
            context.stroke(diamond, with: .color(centerActive ? Color.white : Color.white.opacity(0.86)), lineWidth: 1.4)
        }
    }
}

// MARK: - Main Interactive 2D Cell Scatter & Quadrant Gating View

struct CellScatterGatingView: View {
    let model: AppModel
    let stats: MaskStatsSummary

    @ViewState private var xAxisKind: CellScatterAxisKind = .areaPx
    @ViewState private var yAxisKind: CellScatterAxisKind = .circularity
    @ViewState private var xScale: ScatterAxisScaleMode = .linear
    @ViewState private var yScale: ScatterAxisScaleMode = .linear
    @ViewState private var xThreshold: Double = 0
    @ViewState private var yThreshold: Double = 0
    @ViewState private var hasInitializedAxes = false
    @ViewState private var suppressNextAxisAutoGate = false
    @ViewState private var lastLayerIdentity: String = ""

    @ViewState private var activeQuadrant: ScatterQuadrantFilter = .all
    @ViewState private var liveCanvasHighlight: Bool = true

    @ViewState private var cachedData: ScatterPreparedData = .empty
    @ViewState private var dragMode: ScatterDragMode = .none
    @ViewState private var dragStartLocation: CGPoint = .zero
    @ViewState private var hoverHandle: ScatterDragMode = .none
    @ViewState private var hoveredPoint: ScatterPoint? = nil
    @ViewState private var hoverScreenLocation: CGPoint = .zero

    private var availableAxes: [CellScatterAxis] {
        CellScatterAxis.availableAxes(from: stats)
    }

    private var resolvedXAxis: CellScatterAxis {
        availableAxes.first(where: { $0.kind == xAxisKind })
            ?? availableAxes.first
            ?? CellScatterAxis(kind: .areaPx, title: "Area (px)", shortTitle: "Area (px)", channelIndex: nil)
    }

    private var resolvedYAxis: CellScatterAxis {
        availableAxes.first(where: { $0.kind == yAxisKind })
            ?? availableAxes.dropFirst().first
            ?? resolvedXAxis
    }

    private var activeLayerIdentity: String {
        model.activeMaskLayerID?.uuidString ?? stats.layerName
    }

    private var statsIdentityKey: String {
        let chSig = stats.channelLabels.joined(separator: ",")
        let hasSpots = stats.objects.contains { $0.spotCount != nil } ? 1 : 0
        let hasCTCF = stats.objects.contains { $0.channels.contains { $0.ctcf != nil } } ? 1 : 0
        var flaggedIDs: [UInt32] = []
        for obj in stats.objects where obj.isFlagged {
            flaggedIDs.append(obj.id)
        }
        flaggedIDs.sort()
        var flagHash: UInt64 = 14695981039346656037
        for id in flaggedIDs {
            flagHash ^= UInt64(id)
            flagHash &*= 1099511628211
        }
        return "\(activeLayerIdentity)|\(stats.layerName)|\(stats.scopeLabel)|\(stats.objectCount)|\(stats.totalAreaPx)|\(flaggedIDs.count):\(flagHash)|\(chSig)|\(hasSpots)|\(hasCTCF)|\(String(format: "%.2f", stats.elapsedMs))"
    }

    private var axisSelectionKey: String {
        "\(resolvedXAxis.title)|\(resolvedYAxis.title)"
    }

    private var scaleSelectionKey: String {
        "\(xScale.rawValue)|\(yScale.rawValue)"
    }

    private var datasetCacheKey: String {
        "\(statsIdentityKey)|\(axisSelectionKey)|\(scaleSelectionKey)"
    }

    private struct ExternalHighlightOverlay: Equatable {
        let ids: Set<UInt32>
        let label: String
    }

    private var externalHighlightOverlay: ExternalHighlightOverlay? {
        guard let ids = model.gatedCellHighlightIDs, !ids.isEmpty,
              let source = model.cellHighlightSource else { return nil }
        switch source {
        case .compare(let label):
            let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
            let display: String = {
                if trimmed.isEmpty { return "Compare" }
                if trimmed.hasPrefix("Compare:") { return trimmed }
                return "Compare: \(trimmed)"
            }()
            return ExternalHighlightOverlay(ids: ids, label: display)
        case .flagged:
            return ExternalHighlightOverlay(ids: ids, label: "Flagged")
        case .gate, .profile:
            return nil
        }
    }

    private var modelSelectedCellID32: UInt32? {
        model.selectedCellID32 ?? model.selectedCellID.map(UInt32.init)
    }

    var body: some View {
        attachGateObservers(attachDatasetObservers(contentBody))
            .onAppear {
                ensureAxesInitialized(resetGateIfNewDataset: true)
                rebuildPreparedData(autoResetGate: !hasInitializedAxes)
                syncLiveCanvasGate(allowReplacingExternalHighlight: false)
            }
    }

    private func attachDatasetObservers<V: View>(_ content: V) -> some View {
        content
            .onChange(of: statsIdentityKey) { _, _ in
                let isLayerSwitch = activeLayerIdentity != lastLayerIdentity
                ensureAxesInitialized(resetGateIfNewDataset: isLayerSwitch)
                rebuildPreparedData(autoResetGate: isLayerSwitch)
                syncLiveCanvasGate(allowReplacingExternalHighlight: false)
            }
            .onChange(of: axisSelectionKey) { _, _ in
                if suppressNextAxisAutoGate {
                    suppressNextAxisAutoGate = false
                    rebuildPreparedData(autoResetGate: false)
                } else {
                    rebuildPreparedData(autoResetGate: true)
                }
                syncLiveCanvasGate()
            }
            .onChange(of: scaleSelectionKey) { _, _ in
                rebuildPreparedData(autoResetGate: false)
            }
    }

    private func attachGateObservers<V: View>(_ content: V) -> some View {
        content
            .onChange(of: activeQuadrant) { _, _ in
                syncLiveCanvasGate()
            }
            .onChange(of: liveCanvasHighlight) { _, _ in
                syncLiveCanvasGate()
            }
    }

    private var contentBody: some View {
        let data = cachedData
        let counts = data.quadrantCounts(xThresh: xThreshold, yThresh: yThreshold)
        let activeCount = counts.count(for: activeQuadrant)
        let ungatedCount = max(0, counts.total - activeCount)

        return VStack(spacing: CGFloat(0)) {
            axisControlsStrip
            Divider().overlay(Darkroom.hairline)

            quadrantFilterStrip(counts: counts)
            Divider().overlay(Darkroom.hairline)

            if let overlay = externalHighlightOverlay {
                externalHighlightChipBar(overlay: overlay, data: data)
                Divider().overlay(Darkroom.hairline)
            }

            if data.points.isEmpty {
                emptyPlotPlaceholder
            } else {
                interactivePlotArea(data: data, counts: counts)
                    .padding(CGFloat(10))
                    .frame(minHeight: CGFloat(210), maxHeight: .infinity)
            }

            Divider().overlay(Darkroom.hairline)
            populationActionsStrip(data: data, counts: counts, activeCount: activeCount, ungatedCount: ungatedCount)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Darkroom.canvas)
    }

    // MARK: Controls Strip (Axes, Scales, Swap, Auto-Gate)

    private var axisControlsStrip: some View {
        let axisOptions = availableAxes.map { (value: $0.kind, title: $0.title) }
        let scaleOptions: [(value: ScatterAxisScaleMode, title: String)] = [
            (value: .linear, title: "Linear"),
            (value: .log10, title: "Log₁₀"),
        ]

        let xGroup = HStack(spacing: 5) {
            DarkroomPopUp(
                options: axisOptions,
                selection: resolvedXAxis.kind,
                prefix: "X:",
                compact: true,
                helpText: "Choose horizontal (X) feature axis"
            ) { next in
                xAxisKind = next
            }
            .frame(minWidth: 112, maxWidth: 176)

            DarkroomSegmentedSwitch(
                options: scaleOptions,
                selection: $xScale,
                compact: true,
                helpText: "Switch X axis between Linear and Log₁₀ scale"
            )
            .fixedSize()
        }

        let swapButton = Button {
            let prevX = resolvedXAxis.kind
            let prevY = resolvedYAxis.kind
            let prevXScale = xScale
            let prevYScale = yScale
            let prevXT = xThreshold
            let prevYT = yThreshold
            if prevX != prevY {
                suppressNextAxisAutoGate = true
            }
            xAxisKind = prevY
            yAxisKind = prevX
            xScale = prevYScale
            yScale = prevXScale
            xThreshold = prevYT
            yThreshold = prevXT
            if activeQuadrant == .q1 {
                activeQuadrant = .q4
            } else if activeQuadrant == .q4 {
                activeQuadrant = .q1
            }
            rebuildPreparedData(autoResetGate: false)
            syncLiveCanvasGate()
        } label: {
            Image(systemName: "arrow.left.arrow.right")
                .font(.system(size: 10.5, weight: .semibold))
        }
        .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
        .fixedSize()
        .help("Swap X and Y axes")

        let yGroup = HStack(spacing: 5) {
            DarkroomPopUp(
                options: axisOptions,
                selection: resolvedYAxis.kind,
                prefix: "Y:",
                compact: true,
                helpText: "Choose vertical (Y) feature axis"
            ) { next in
                yAxisKind = next
            }
            .frame(minWidth: 112, maxWidth: 176)

            DarkroomSegmentedSwitch(
                options: scaleOptions,
                selection: $yScale,
                compact: true,
                helpText: "Switch Y axis between Linear and Log₁₀ scale"
            )
            .fixedSize()
        }

        let autoGateButton = Button {
            xThreshold = cachedData.defaultXThresh
            yThreshold = cachedData.defaultYThresh
            syncLiveCanvasGate()
            model.flashStatus("Auto-gated crosshair (X: \(ScatterAxisTransform.formatReadout(xThreshold)), Y: \(ScatterAxisTransform.formatReadout(yThreshold)))")
        } label: {
            Label("Auto-Gate", systemImage: "scope")
        }
        .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
        .fixedSize()
        .disabled(cachedData.points.isEmpty)
        .help("Reset quadrant crosshair to Otsu / median population split")

        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                xGroup
                swapButton
                yGroup
                Spacer(minLength: 4)
                autoGateButton
            }
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    xGroup
                    swapButton
                    Spacer(minLength: 4)
                    autoGateButton
                }
                HStack(spacing: 6) {
                    yGroup
                    Spacer(minLength: 4)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Darkroom.sidebar.opacity(0.62))
    }

    // MARK: Quadrant Filter & Live Canvas Highlight Strip

    private func quadrantFilterStrip(counts: ScatterQuadrantCounts) -> some View {
        let wideOptions: [(value: ScatterQuadrantFilter, title: String)] = [
            (value: .all, title: "All (\(Fmt.grouped(counts.total)))"),
            (value: .q1, title: String(format: "Q1 (-+) %@ (%.0f%%)", Fmt.grouped(counts.q1), counts.percent(for: .q1))),
            (value: .q2, title: String(format: "Q2 (++) %@ (%.0f%%)", Fmt.grouped(counts.q2), counts.percent(for: .q2))),
            (value: .q3, title: String(format: "Q3 (--) %@ (%.0f%%)", Fmt.grouped(counts.q3), counts.percent(for: .q3))),
            (value: .q4, title: String(format: "Q4 (+-) %@ (%.0f%%)", Fmt.grouped(counts.q4), counts.percent(for: .q4))),
        ]

        let compactOptions: [(value: ScatterQuadrantFilter, title: String)] = [
            (value: .all, title: "All"),
            (value: .q1, title: String(format: "Q1 (-+) %.0f%%", counts.percent(for: .q1))),
            (value: .q2, title: String(format: "Q2 (++) %.0f%%", counts.percent(for: .q2))),
            (value: .q3, title: String(format: "Q3 (--) %.0f%%", counts.percent(for: .q3))),
            (value: .q4, title: String(format: "Q4 (+-) %.0f%%", counts.percent(for: .q4))),
        ]

        let isAllQuadrants = (activeQuadrant == .all)
        let liveToggle = DarkroomSwitchToggle(
            "Highlight on Canvas",
            isOn: Binding(
                get: { liveCanvasHighlight && !isAllQuadrants },
                set: { liveCanvasHighlight = $0 }
            ),
            compact: true,
            accent: isAllQuadrants ? Darkroom.tertiary : Color(hex: 0x2FA878),
            helpText: isAllQuadrants
                ? "Select a quadrant (Q1–Q4) to spotlight gated cells live on the canvas"
                : "Spotlight gated cells live on the 60 fps Metal canvas (adjust Subtle / Vivid / Spotlight on the canvas pill)"
        )
        .disabled(isAllQuadrants)
        .fixedSize()

        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                DarkroomSegmentedSwitch(
                    options: wideOptions,
                    selection: $activeQuadrant,
                    compact: true,
                    helpText: "Filter and spotlight cells by quadrant gate"
                )
                .fixedSize()
                Spacer(minLength: 4)
                liveToggle
            }
            HStack(spacing: 8) {
                DarkroomSegmentedSwitch(
                    options: compactOptions,
                    selection: $activeQuadrant,
                    compact: true,
                    helpText: "Filter and spotlight cells by quadrant gate"
                )
                .fixedSize()
                Spacer(minLength: 4)
                liveToggle
            }
            VStack(alignment: .leading, spacing: 5) {
                DarkroomSegmentedSwitch(
                    options: compactOptions,
                    selection: $activeQuadrant,
                    compact: true,
                    fill: true,
                    helpText: "Filter and spotlight cells by quadrant gate"
                )
                HStack {
                    Spacer(minLength: 0)
                    liveToggle
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Darkroom.sidebar.opacity(0.4))
    }

    // MARK: External Compare / Flagged Overlay Chip

    private func externalHighlightChipBar(
        overlay: ExternalHighlightOverlay,
        data: ScatterPreparedData
    ) -> some View {
        let plottedCount = data.points.reduce(0) { $0 + (overlay.ids.contains($1.id) ? 1 : 0) }
        let totalCount = overlay.ids.count
        let countText: String = {
            if plottedCount == totalCount {
                let noun = totalCount == 1 ? "cell" : "cells"
                return "\(Fmt.grouped(totalCount)) \(noun)"
            }
            return "\(Fmt.grouped(plottedCount)) / \(Fmt.grouped(totalCount)) cells"
        }()

        return HStack(spacing: CGFloat(8)) {
            HStack(spacing: CGFloat(6)) {
                Circle()
                    .fill(Darkroom.amber)
                    .frame(width: CGFloat(6.5), height: CGFloat(6.5))
                Text(verbatim: "\(overlay.label) (\(countText))")
                    .font(.system(size: CGFloat(10.5), weight: .semibold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(Darkroom.text)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Button {
                    model.clearCellHighlight()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: CGFloat(10), weight: .semibold))
                        .foregroundStyle(Darkroom.secondary)
                        .frame(width: CGFloat(16), height: CGFloat(16))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Clear \(overlay.label) overlay from scatter plot and canvas")
            }
            .padding(.horizontal, CGFloat(8))
            .padding(.vertical, CGFloat(3))
            .background(
                Capsule()
                    .fill(Darkroom.amber.opacity(0.14))
            )
            .overlay(
                Capsule()
                    .strokeBorder(Darkroom.amber.opacity(0.42), lineWidth: CGFloat(0.75))
            )

            Spacer(minLength: CGFloat(4))

            Text("Amber overlay · click dot to zoom")
                .font(.system(size: CGFloat(10)))
                .foregroundStyle(Darkroom.tertiary)
                .lineLimit(1)
        }
        .padding(.horizontal, CGFloat(12))
        .padding(.vertical, CGFloat(4))
        .background(Darkroom.amber.opacity(0.05))
    }

    // MARK: Interactive Quadrant Scatter Plot

    private func interactivePlotArea(data: ScatterPreparedData, counts: ScatterQuadrantCounts) -> some View {
        let selID = modelSelectedCellID32
        let xTitle = resolvedXAxis.title
        let yTitle = resolvedYAxis.title
        let overlayIDs = externalHighlightOverlay?.ids ?? []

        return GeometryReader { geo in
            let size = geo.size
            let plotRect = ScatterPlotCanvasRenderer.plotRect(for: size)
            let gateX = data.screenX(forRaw: xThreshold, in: plotRect)
            let gateY = data.screenY(forRaw: yThreshold, in: plotRect)

            ZStack(alignment: .topLeading) {
                Canvas(opaque: false, rendersAsynchronously: false) { ctx, canvasSize in
                    ScatterPlotCanvasRenderer.draw(
                        in: ctx,
                        size: canvasSize,
                        data: data,
                        xAxisTitle: xTitle,
                        yAxisTitle: yTitle,
                        xThresh: xThreshold,
                        yThresh: yThreshold,
                        activeQuadrant: activeQuadrant,
                        selectedCellID: selID,
                        hoveredCellID: hoveredPoint?.id,
                        externalHighlightIDs: overlayIDs,
                        dragMode: dragMode,
                        hoverHandle: hoverHandle,
                        showInteractiveHandles: true
                    )
                }

                // 4 Corner Quadrant Percentage Badges anchored inside plotRect so they never clip or collide
                VStack(spacing: 4) {
                    HStack(spacing: 4) {
                        quadrantCornerBadge(
                            label: String(format: "%@: %.1f%%", ScatterQuadrantFilter.q1.shortBadgePrefix, counts.percent(for: .q1)),
                            isActive: activeQuadrant == .q1,
                            accent: ScatterQuadrantFilter.q1.accentColor
                        )
                        Spacer(minLength: 4)
                        quadrantCornerBadge(
                            label: String(format: "%@: %.1f%%", ScatterQuadrantFilter.q2.shortBadgePrefix, counts.percent(for: .q2)),
                            isActive: activeQuadrant == .q2,
                            accent: ScatterQuadrantFilter.q2.accentColor
                        )
                    }
                    Spacer(minLength: 4)
                    HStack(spacing: 4) {
                        quadrantCornerBadge(
                            label: String(format: "%@: %.1f%%", ScatterQuadrantFilter.q3.shortBadgePrefix, counts.percent(for: .q3)),
                            isActive: activeQuadrant == .q3,
                            accent: ScatterQuadrantFilter.q3.accentColor
                        )
                        Spacer(minLength: 4)
                        quadrantCornerBadge(
                            label: String(format: "%@: %.1f%%", ScatterQuadrantFilter.q4.shortBadgePrefix, counts.percent(for: .q4)),
                            isActive: activeQuadrant == .q4,
                            accent: ScatterQuadrantFilter.q4.accentColor
                        )
                    }
                }
                .padding(6)
                .frame(width: max(0, plotRect.width), height: max(0, plotRect.height))
                .offset(x: plotRect.minX, y: plotRect.minY)
                .allowsHitTesting(false)

                // Live threshold callout pills while dragging the crosshair
                if dragMode == .vertical || dragMode == .both {
                    gateThresholdCallout("X = \(ScatterAxisTransform.formatReadout(xThreshold))")
                        .position(
                            x: min(max(gateX, plotRect.minX + 44), plotRect.maxX - 44),
                            y: max(12, plotRect.minY - 8)
                        )
                        .allowsHitTesting(false)
                }
                if dragMode == .horizontal || dragMode == .both {
                    gateThresholdCallout("Y = \(ScatterAxisTransform.formatReadout(yThreshold))")
                        .position(
                            x: max(plotRect.minX + 46, plotRect.maxX - 48),
                            y: min(max(gateY - 14, plotRect.minY + 14), plotRect.maxY - 14)
                        )
                        .allowsHitTesting(false)
                }

                // Floating `.canvasHUDShell` Hover Tooltip
                if dragMode == .none, let hp = hoveredPoint {
                    hoverTooltipView(for: hp, in: size)
                        .allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let loc):
                    hoverScreenLocation = loc
                    let handle = hitTestCrosshair(at: loc, gateX: gateX, gateY: gateY, plotRect: plotRect)
                    hoverHandle = handle
                    if handle == .none && plotRect.insetBy(dx: CGFloat(-8), dy: CGFloat(-8)).contains(loc) {
                        var prio = Set<UInt32>()
                        let sel32 = model.activeSelectedCellID32
                        if sel32 != 0 { prio.insert(sel32) }
                        if let hid = hoveredPoint?.id { prio.insert(hid) }
                        hoveredPoint = data.nearestPoint(
                            to: loc,
                            in: plotRect,
                            maxDistance: CGFloat(12),
                            prioritizeIDs: prio,
                            preferredOverlayIDs: overlayIDs
                        )
                    } else {
                        hoveredPoint = nil
                    }
                case .ended:
                    hoverHandle = .none
                    hoveredPoint = nil
                }
            }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        if dragMode == .none {
                            dragStartLocation = value.startLocation
                            let hit = hitTestCrosshair(at: value.startLocation, gateX: gateX, gateY: gateY, plotRect: plotRect)
                            dragMode = (hit == .none) ? .clickCandidate : hit
                            if hit != .none {
                                hoveredPoint = nil
                            }
                        }
                        switch dragMode {
                        case .vertical:
                            xThreshold = data.rawX(atScreenX: value.location.x, in: plotRect)
                            syncLiveCanvasGate()
                        case .horizontal:
                            yThreshold = data.rawY(atScreenY: value.location.y, in: plotRect)
                            syncLiveCanvasGate()
                        case .both:
                            xThreshold = data.rawX(atScreenX: value.location.x, in: plotRect)
                            yThreshold = data.rawY(atScreenY: value.location.y, in: plotRect)
                            syncLiveCanvasGate()
                        case .clickCandidate, .none:
                            break
                        }
                    }
                    .onEnded { value in
                        let endedMode = dragMode
                        dragMode = .none
                        if endedMode == .clickCandidate {
                            let dx = value.location.x - dragStartLocation.x
                            let dy = value.location.y - dragStartLocation.y
                            if dx * dx + dy * dy <= 25 {
                                var prio = Set<UInt32>()
                                let sel32 = model.activeSelectedCellID32
                                if sel32 != 0 { prio.insert(sel32) }
                                if let hid = hoveredPoint?.id { prio.insert(hid) }
                                if let hit = data.nearestPoint(
                                    to: value.location,
                                    in: plotRect,
                                    maxDistance: CGFloat(14),
                                    prioritizeIDs: prio,
                                    preferredOverlayIDs: overlayIDs
                                ),
                                   stats.objects.indices.contains(hit.objectIndex) {
                                    model.zoomToMaskObject(stats.objects[hit.objectIndex])
                                }
                            }
                        } else if endedMode != .none {
                            syncLiveCanvasGate()
                        }
                    }
            )
        }
        .background(
            RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard)
                .fill(Darkroom.well)
        )
        .overlay(
            RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard)
                .strokeBorder(Darkroom.hairlineStrong, lineWidth: 0.75)
        )
    }

    private func hitTestCrosshair(at loc: CGPoint, gateX: CGFloat, gateY: CGFloat, plotRect: CGRect) -> ScatterDragMode {
        let expanded = plotRect.insetBy(dx: -12, dy: -12)
        guard expanded.contains(loc) else { return .none }
        let distCenter = hypot(loc.x - gateX, loc.y - gateY)
        if distCenter <= 13 {
            return .both
        }
        let nearTopHandle = abs(loc.x - gateX) <= 12 && abs(loc.y - plotRect.minY) <= 12
        let nearRightHandle = abs(loc.y - gateY) <= 12 && abs(loc.x - plotRect.maxX) <= 12
        if nearTopHandle { return .vertical }
        if nearRightHandle { return .horizontal }

        let nearV = abs(loc.x - gateX) <= 9 && loc.y >= plotRect.minY - 6 && loc.y <= plotRect.maxY + 6
        let nearH = abs(loc.y - gateY) <= 9 && loc.x >= plotRect.minX - 6 && loc.x <= plotRect.maxX + 6
        if nearV && nearH { return .both }
        if nearV { return .vertical }
        if nearH { return .horizontal }
        return .none
    }

    private func quadrantCornerBadge(label: String, isActive: Bool, accent: Color) -> some View {
        Text(verbatim: label)
            .font(.system(size: 10, weight: isActive ? .semibold : .medium, design: .monospaced))
            .monospacedDigit()
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .foregroundStyle(isActive ? Color.white : Darkroom.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: DarkroomMetrics.radiusBadge)
                    .fill(isActive ? accent.opacity(0.28) : Color.black.opacity(0.55))
            )
            .overlay(
                RoundedRectangle(cornerRadius: DarkroomMetrics.radiusBadge)
                    .strokeBorder(isActive ? accent.opacity(0.75) : Color.white.opacity(0.08), lineWidth: 0.75)
            )
    }

    private func gateThresholdCallout(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.system(size: 10, weight: .semibold, design: .monospaced))
            .monospacedDigit()
            .foregroundStyle(Color.white)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: DarkroomMetrics.radiusBadge)
                    .fill(Color(hex: 0x2FA878).opacity(0.92))
            )
            .fixedSize()
    }

    private func hoverTooltipView(for point: ScatterPoint, in canvasSize: CGSize) -> some View {
        let xStr = ScatterAxisTransform.formatReadout(point.rawX)
        let yStr = ScatterAxisTransform.formatReadout(point.rawY)
        let isOverlayHit = externalHighlightOverlay?.ids.contains(point.id) ?? false
        let tipW: CGFloat = CGFloat(228)
        let tipH: CGFloat = CGFloat(46)
        let flipLeft = hoverScreenLocation.x + tipW + CGFloat(18) > canvasSize.width
        let flipUp = hoverScreenLocation.y - tipH - CGFloat(14) < CGFloat(6)
        let rawX = flipLeft ? (hoverScreenLocation.x - tipW * CGFloat(0.5) - CGFloat(14)) : (hoverScreenLocation.x + tipW * CGFloat(0.5) + CGFloat(14))
        let rawY = flipUp ? (hoverScreenLocation.y + tipH * CGFloat(0.5) + CGFloat(14)) : (hoverScreenLocation.y - tipH * CGFloat(0.5) - CGFloat(12))
        let clampedX = min(max(rawX, tipW * CGFloat(0.5) + CGFloat(8)), max(tipW * CGFloat(0.5) + CGFloat(8), canvasSize.width - tipW * CGFloat(0.5) - CGFloat(8)))
        let clampedY = min(max(rawY, tipH * CGFloat(0.5) + CGFloat(6)), max(tipH * CGFloat(0.5) + CGFloat(6), canvasSize.height - tipH * CGFloat(0.5) - CGFloat(6)))

        return VStack(alignment: .leading, spacing: CGFloat(2)) {
            HStack(spacing: CGFloat(5)) {
                if isOverlayHit {
                    Circle()
                        .fill(Darkroom.amber)
                        .frame(width: CGFloat(6), height: CGFloat(6))
                }
                Text(verbatim: "Cell #\(point.id)")
                    .font(.system(size: CGFloat(11), weight: .semibold, design: .monospaced))
                    .foregroundStyle(Darkroom.text)
                if point.isFlagged {
                    Image(systemName: "flag.fill")
                        .font(.system(size: CGFloat(10)))
                        .foregroundStyle(Darkroom.amber)
                }
                Spacer(minLength: CGFloat(4))
                Text("Click to zoom")
                    .font(.system(size: CGFloat(10)))
                    .foregroundStyle(Darkroom.tertiary)
            }
            Text(verbatim: "X: \(xStr) · Y: \(yStr)")
                .font(.system(size: CGFloat(10.5), design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(Darkroom.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, CGFloat(9))
        .padding(.vertical, CGFloat(6))
        .frame(width: tipW, alignment: .leading)
        .canvasHUDShell(cornerRadius: CGFloat(8))
        .position(x: clampedX, y: clampedY)
    }

    private var emptyPlotPlaceholder: some View {
        VStack(spacing: 8) {
            Image(systemName: "chart.dots.scatter")
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(Darkroom.tertiary)
            Text("No plottable objects for the selected axes")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Darkroom.secondary)
            Text("Choose another X/Y feature or broaden the active ROI / curation filter.")
                .font(.system(size: 11))
                .foregroundStyle(Darkroom.tertiary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: 1-Click Population Actions Footer

    private func populationActionsStrip(
        data: ScatterPreparedData,
        counts: ScatterQuadrantCounts,
        activeCount: Int,
        ungatedCount: Int
    ) -> some View {
        let gateSummary = HStack(spacing: 6) {
            Circle()
                .fill(activeQuadrant == .all ? Darkroom.secondary : activeQuadrant.accentColor)
                .frame(width: 6, height: 6)
            Text(verbatim: String(
                format: "%@ · %@/%@ (%.1f%%)",
                activeQuadrant.rawValue,
                Fmt.grouped(activeCount),
                Fmt.grouped(counts.total),
                counts.percent(for: activeQuadrant)
            ))
            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
            .monospacedDigit()
            .foregroundStyle(Darkroom.text)
            .lineLimit(1)
            .fixedSize()

            Text(verbatim: "· X:\(ScatterAxisTransform.formatReadout(xThreshold)) Y:\(ScatterAxisTransform.formatReadout(yThreshold))")
                .font(.system(size: 10, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(Darkroom.tertiary)
                .lineLimit(1)
                .fixedSize()
        }

        let actions = HStack(spacing: 5) {
            Button {
                let ids = data.gatedCellIDs(for: activeQuadrant, xThresh: xThreshold, yThresh: yThreshold)
                model.flagMaskCells(ids, label: activeQuadrant == .all ? "Active" : activeQuadrant.rawValue)
            } label: {
                Label("Flag Gated (\(Fmt.grouped(activeCount)))", systemImage: "flag")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .fixedSize()
            .disabled(activeQuadrant == .all || activeCount == 0)
            .help(activeQuadrant == .all
                  ? "Select a quadrant (Q1–Q4) to flag cells in a gate"
                  : "Flag all \(Fmt.grouped(activeCount)) cells in \(activeQuadrant.rawValue) (⌘Z to undo)")

            Button {
                let gatedIDs = data.gatedCellIDs(for: activeQuadrant, xThresh: xThreshold, yThresh: yThreshold)
                let allIDs = Set(data.points.map(\.id))
                let ungatedIDs = allIDs.subtracting(gatedIDs)
                model.excludeMaskCells(ungatedIDs, label: "Ungated")
            } label: {
                Label("Hide Ungated", systemImage: "eye.slash")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .fixedSize()
            .disabled(activeQuadrant == .all || ungatedCount == 0)
            .help(activeQuadrant == .all
                  ? "Select a quadrant (Q1–Q4) to hide cells outside the gate"
                  : "Exclude \(Fmt.grouped(ungatedCount)) cells outside \(activeQuadrant.rawValue) (⌘Z to undo)")

            Button {
                exportGatedCSV(data: data)
            } label: {
                Label("Export Gated CSV…", systemImage: "tablecells")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .fixedSize()
            .disabled(activeCount == 0)
            .help("Export measurements strictly for the \(Fmt.grouped(activeCount)) gated cells as CSV")

            Button {
                copyPlotPNG(data: data, counts: counts)
            } label: {
                Label("Copy Plot PNG", systemImage: "doc.on.clipboard")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
            .fixedSize()
            .disabled(data.points.isEmpty)
            .help("Copy 2× Retina scatter plot PNG to clipboard")

            Button {
                exportPlotPNG(data: data, counts: counts)
            } label: {
                Label("Export Plot PNG (2×)…", systemImage: "photo")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .fixedSize()
            .disabled(data.points.isEmpty)
            .help("Save 2× Retina scatter plot PNG (300 DPI)")
        }

        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                gateSummary
                Spacer(minLength: 4)
                actions
            }
            VStack(alignment: .leading, spacing: 5) {
                gateSummary
                ScrollView(.horizontal, showsIndicators: false) {
                    actions
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Darkroom.sidebar.opacity(0.65))
    }

    // MARK: State Synchronization Helpers

    private func ensureAxesInitialized(resetGateIfNewDataset: Bool) {
        let axes = availableAxes
        let validKinds = Set(axes.map(\.kind))
        if !hasInitializedAxes || !validKinds.contains(xAxisKind) || !validKinds.contains(yAxisKind) || resetGateIfNewDataset {
            let pair = CellScatterAxis.defaultAxisPair(from: axes, stats: stats, bundleChannels: model.bundle?.channels)
            if !hasInitializedAxes || !validKinds.contains(xAxisKind) {
                xAxisKind = pair.x
            }
            if !hasInitializedAxes || !validKinds.contains(yAxisKind) {
                yAxisKind = pair.y
            }
        }
        lastLayerIdentity = activeLayerIdentity
    }

    private func rebuildPreparedData(autoResetGate: Bool) {
        let key = datasetCacheKey
        let built = ScatterPreparedData.build(
            key: key,
            stats: stats,
            xAxis: resolvedXAxis,
            yAxis: resolvedYAxis,
            xScale: xScale,
            yScale: yScale
        )
        cachedData = built
        if autoResetGate || !hasInitializedAxes || !xThreshold.isFinite || !yThreshold.isFinite {
            xThreshold = built.defaultXThresh
            yThreshold = built.defaultYThresh
            hasInitializedAxes = true
        }
    }

    /// Synchronizes quadrant-gate canvas highlights strictly for `.gate(...)` sources;
    /// never wipes or passively overwrites `.compare(...)` or `.flagged` highlights.
    private func syncLiveCanvasGate(allowReplacingExternalHighlight: Bool = true) {
        guard liveCanvasHighlight, activeQuadrant != .all, !cachedData.points.isEmpty else {
            if case .gate = model.cellHighlightSource {
                model.clearCellHighlight()
            }
            return
        }
        if !allowReplacingExternalHighlight {
            if case .compare = model.cellHighlightSource { return }
            if case .flagged = model.cellHighlightSource { return }
        }
        let ids = cachedData.gatedCellIDs(for: activeQuadrant, xThresh: xThreshold, yThresh: yThreshold)
        let src: AppModel.CellHighlightSource = .gate(activeQuadrant.rawValue)
        if model.gatedCellHighlightIDs != ids || model.cellHighlightSource != src {
            model.setGatedCellHighlightIDs(ids, source: src)
        }
    }

    // MARK: Gated CSV & 2× Retina Plot PNG Export

    private func exportGatedCSV(data: ScatterPreparedData) {
        let gatedIDs = data.gatedCellIDs(for: activeQuadrant, xThresh: xThreshold, yThresh: yThreshold)
        let gatedObjects = stats.objects.filter { gatedIDs.contains($0.id) }
        guard !gatedObjects.isEmpty else {
            model.flashStatus("No gated cells to export")
            return
        }
        let totalPx = gatedObjects.reduce(0) { $0 + $1.areaPx }
        let umAreas = gatedObjects.compactMap(\.areaUm2)
        let totalUm2: Double? = (umAreas.count == gatedObjects.count) ? umAreas.reduce(0, +) : nil
        let filteredSummary = MaskStatsSummary(
            layerName: stats.layerName,
            scopeLabel: "\(stats.scopeLabel) · \(activeQuadrant.rawValue)",
            objectCount: gatedObjects.count,
            totalAreaPx: totalPx,
            totalAreaUm2: totalUm2,
            objects: gatedObjects,
            channelLabels: stats.channelLabels,
            elapsedMs: stats.elapsedMs
        )
        let csv = MaskStatsEngine.formatTable(filteredSummary, delimiter: ",")
        let stem = FilenameSlugifier.slug(from: model.bundle?.title ?? "Fieldglass", fallback: "fieldglass")
        let layerSlug = FilenameSlugifier.slug(from: stats.layerName, fallback: "mask")
        ClipboardAndSaveHelper.presentTextSavePanel(
            title: "Export Gated Cell Measurements (CSV)",
            defaultFilename: "\(stem)_\(layerSlug)_\(activeQuadrant.slug)_gated.csv",
            allowedContentTypes: [.commaSeparatedText],
            content: csv,
            successStatus: { url in
                "Exported \(Fmt.grouped(gatedObjects.count)) gated cells (\(activeQuadrant.rawValue)) to \(url.lastPathComponent)"
            },
            model: model
        )
    }

    private func renderPlotPNGData(data: ScatterPreparedData, counts: ScatterQuadrantCounts) -> Data? {
        let overlay = externalHighlightOverlay
        let overlaySuffix: String = {
            guard let overlay else { return "" }
            let noun = overlay.ids.count == 1 ? "cell" : "cells"
            return " · \(overlay.label) (\(Fmt.grouped(overlay.ids.count)) \(noun))"
        }()
        let card = CellScatterExportCard(
            title: "\(model.bundle?.title ?? "Fieldglass") — \(stats.layerName)",
            subtitle: "\(stats.scopeLabel) · N = \(Fmt.grouped(counts.total)) cells · Active: \(activeQuadrant.rawValue) (\(Fmt.grouped(counts.count(for: activeQuadrant))), \(String(format: "%.1f%%", counts.percent(for: activeQuadrant))))\(overlaySuffix)",
            xAxisTitle: "\(resolvedXAxis.title) (\(xScale.rawValue))",
            yAxisTitle: "\(resolvedYAxis.title) (\(yScale.rawValue))",
            data: data,
            counts: counts,
            xThresh: xThreshold,
            yThresh: yThreshold,
            activeQuadrant: activeQuadrant,
            selectedCellID: modelSelectedCellID32,
            externalHighlightIDs: overlay?.ids ?? []
        )
        let renderer = ImageRenderer(content: card)
        renderer.scale = 2.0
        guard let cgImage = renderer.cgImage else { return nil }
        return HeadlessExporter.encodePNGData(cgImage, dpi: 300.0)
    }

    private func copyPlotPNG(data: ScatterPreparedData, counts: ScatterQuadrantCounts) {
        guard let pngData = renderPlotPNGData(data: data, counts: counts) else {
            model.flashStatus("Could not render scatter plot PNG")
            return
        }
        ClipboardAndSaveHelper.copyData(
            pngData,
            type: .png,
            status: "Copied 2× Retina Cell Scatter Plot PNG",
            model: model
        )
    }

    private func exportPlotPNG(data: ScatterPreparedData, counts: ScatterQuadrantCounts) {
        guard let pngData = renderPlotPNGData(data: data, counts: counts) else {
            model.flashStatus("Could not render scatter plot PNG")
            return
        }
        let stem = FilenameSlugifier.slug(from: model.bundle?.title ?? "Fieldglass", fallback: "fieldglass")
        let xSlug = FilenameSlugifier.slug(from: resolvedXAxis.shortTitle, fallback: "x")
        let ySlug = FilenameSlugifier.slug(from: resolvedYAxis.shortTitle, fallback: "y")
        let panel = NSSavePanel()
        panel.title = "Export Cell Scatter Plot PNG (2× Retina)"
        panel.nameFieldStringValue = "\(stem)_scatter_\(xSlug)_vs_\(ySlug).png"
        panel.allowedContentTypes = [.png]
        panel.canCreateDirectories = true
        panel.directoryURL = model.bundle?.sourceDirectory
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try pngData.write(to: url, options: .atomic)
            model.flashStatus("Exported 2× scatter plot PNG to \(url.lastPathComponent)")
        } catch {
            model.flashStatus("Export failed: \(error.localizedDescription)")
        }
    }
}

// MARK: - 2× Retina Publication PNG Export Card (`ImageRenderer`)

private struct CellScatterExportCard: View {
    let title: String
    let subtitle: String
    let xAxisTitle: String
    let yAxisTitle: String
    let data: ScatterPreparedData
    let counts: ScatterQuadrantCounts
    let xThresh: Double
    let yThresh: Double
    let activeQuadrant: ScatterQuadrantFilter
    let selectedCellID: UInt32?
    let externalHighlightIDs: Set<UInt32>

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Darkroom.text)
                    .lineLimit(1)
                Text(verbatim: subtitle)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Darkroom.secondary)
                    .lineLimit(1)
            }

            ZStack(alignment: .topLeading) {
                Canvas(opaque: false, rendersAsynchronously: false) { ctx, size in
                    ScatterPlotCanvasRenderer.draw(
                        in: ctx,
                        size: size,
                        data: data,
                        xAxisTitle: xAxisTitle,
                        yAxisTitle: yAxisTitle,
                        xThresh: xThresh,
                        yThresh: yThresh,
                        activeQuadrant: activeQuadrant,
                        selectedCellID: selectedCellID,
                        hoveredCellID: nil,
                        externalHighlightIDs: externalHighlightIDs,
                        dragMode: .none,
                        hoverHandle: .none,
                        showInteractiveHandles: false
                    )
                }

                let plotRect = ScatterPlotCanvasRenderer.plotRect(for: CGSize(width: 720, height: 430))
                VStack(spacing: 4) {
                    HStack(spacing: 4) {
                        exportCornerBadge(String(format: "%@: %.1f%%", ScatterQuadrantFilter.q1.shortBadgePrefix, counts.percent(for: .q1)), active: activeQuadrant == .q1, accent: ScatterQuadrantFilter.q1.accentColor)
                        Spacer(minLength: 4)
                        exportCornerBadge(String(format: "%@: %.1f%%", ScatterQuadrantFilter.q2.shortBadgePrefix, counts.percent(for: .q2)), active: activeQuadrant == .q2, accent: ScatterQuadrantFilter.q2.accentColor)
                    }
                    Spacer(minLength: 4)
                    HStack(spacing: 4) {
                        exportCornerBadge(String(format: "%@: %.1f%%", ScatterQuadrantFilter.q3.shortBadgePrefix, counts.percent(for: .q3)), active: activeQuadrant == .q3, accent: ScatterQuadrantFilter.q3.accentColor)
                        Spacer(minLength: 4)
                        exportCornerBadge(String(format: "%@: %.1f%%", ScatterQuadrantFilter.q4.shortBadgePrefix, counts.percent(for: .q4)), active: activeQuadrant == .q4, accent: ScatterQuadrantFilter.q4.accentColor)
                    }
                }
                .padding(6)
                .frame(width: plotRect.width, height: plotRect.height)
                .offset(x: plotRect.minX, y: plotRect.minY)
            }
            .frame(width: 720, height: 430)
            .background(RoundedRectangle(cornerRadius: 8).fill(Darkroom.well))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Darkroom.hairlineStrong, lineWidth: 0.75))

            HStack(spacing: 14) {
                legendChip("Q1 (-+)", count: counts.q1, pct: counts.percent(for: .q1), color: ScatterQuadrantFilter.q1.accentColor)
                legendChip("Q2 (++)", count: counts.q2, pct: counts.percent(for: .q2), color: ScatterQuadrantFilter.q2.accentColor)
                legendChip("Q3 (--)", count: counts.q3, pct: counts.percent(for: .q3), color: Color.white.opacity(0.45))
                legendChip("Q4 (+-)", count: counts.q4, pct: counts.percent(for: .q4), color: ScatterQuadrantFilter.q4.accentColor)
                Spacer()
                Text(verbatim: "Gate X = \(ScatterAxisTransform.formatReadout(xThresh)) · Y = \(ScatterAxisTransform.formatReadout(yThresh))")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(Darkroom.tertiary)
            }
        }
        .padding(20)
        .frame(width: 760, height: 540)
        .background(Darkroom.canvas)
        .preferredColorScheme(.dark)
    }

    private func exportCornerBadge(_ text: String, active: Bool, accent: Color) -> some View {
        Text(verbatim: text)
            .font(.system(size: 10, weight: active ? .semibold : .medium, design: .monospaced))
            .foregroundStyle(active ? Color.white : Darkroom.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(RoundedRectangle(cornerRadius: 4).fill(active ? accent.opacity(0.28) : Color.black.opacity(0.55)))
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(active ? accent.opacity(0.75) : Color.white.opacity(0.08), lineWidth: 0.75))
            .fixedSize()
    }

    private func legendChip(_ title: String, count: Int, pct: Double, color: Color) -> some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(verbatim: String(format: "%@: %@ (%.1f%%)", title, Fmt.grouped(count), pct))
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(Darkroom.secondary)
        }
    }
}
