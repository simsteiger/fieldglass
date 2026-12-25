import Foundation

// MARK: - Unified Custom Scientific Summarization Engine

/// Alias matching `SpotPSFFit` from `SpotPSFAnalyzer` for ergonomic spot PSF summarization.
public typealias SpotPSFResult = SpotPSFFit

public enum SummaryMetric: String, CaseIterable, Codable, Identifiable, Sendable, Hashable {
    case count = "N"
    case mean = "Mean"
    case stdDev = "SD"
    case sem = "SEM"
    case median = "Median"
    case iqr = "IQR"
    case p10 = "P10"
    case p90 = "P90"
    case min = "Min"
    case max = "Max"
    case sum = "Sum"
    case cv = "CV%"

    public var id: String { rawValue }

    public var shortLabel: String { rawValue }

    public var columnSuffix: String {
        switch self {
        case .count: return "N"
        case .mean: return "Mean"
        case .stdDev: return "SD"
        case .sem: return "SEM"
        case .median: return "Median"
        case .iqr: return "IQR"
        case .p10: return "P10"
        case .p90: return "P90"
        case .min: return "Min"
        case .max: return "Max"
        case .sum: return "Sum"
        case .cv: return "CV_pct"
        }
    }

    public var isIntegerMetric: Bool {
        self == .count
    }
}

public enum SummaryGrouping: String, CaseIterable, Codable, Identifiable, Sendable, Hashable {
    case overall = "Overall"
    case byChannel = "By Channel"
    case byROI = "By ROI"
    case byFlagStatus = "Active vs Flagged"
    case byMaskLayer = "By Mask Layer"
    case bySignalProfile = "By Signal Profile"
    case byCellMembership = "In Cell vs Outside"

    public var id: String { rawValue }
}

public struct SummaryConfig: Codable, Equatable, Hashable, Sendable {
    public var grouping: SummaryGrouping
    public var metrics: [SummaryMetric]
    public var includeGeometry: Bool
    public var includeSpots: Bool
    public var includeIntensity: Bool
    public var selectedChannelLabels: Set<String>?
    public var presetName: String?

    public static let defaultFallbackMetrics: [SummaryMetric] = [.count, .mean, .stdDev]

    public var effectiveMetrics: [SummaryMetric] {
        var seen = Set<SummaryMetric>()
        var ordered: [SummaryMetric] = []
        for m in metrics where seen.insert(m).inserted {
            ordered.append(m)
        }
        return ordered.isEmpty ? Self.defaultFallbackMetrics : ordered
    }

    public func includesChannel(_ label: String) -> Bool {
        guard let selected = selectedChannelLabels else { return true }
        return selected.contains(label)
    }

    public init(
        grouping: SummaryGrouping = .byChannel,
        metrics: [SummaryMetric] = [.count, .mean, .stdDev],
        includeGeometry: Bool = true,
        includeSpots: Bool = true,
        includeIntensity: Bool = true,
        selectedChannelLabels: Set<String>? = nil,
        presetName: String? = nil
    ) {
        self.grouping = grouping
        var seen = Set<SummaryMetric>()
        let unique = metrics.filter { seen.insert($0).inserted }
        self.metrics = unique.isEmpty ? Self.defaultFallbackMetrics : unique
        self.includeGeometry = includeGeometry
        self.includeSpots = includeSpots
        self.includeIntensity = includeIntensity
        self.selectedChannelLabels = selectedChannelLabels
        self.presetName = presetName
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let grouping = try c.decodeIfPresent(SummaryGrouping.self, forKey: .grouping) ?? .byChannel
        let decodedMetrics = try c.decodeIfPresent([SummaryMetric].self, forKey: .metrics) ?? Self.defaultFallbackMetrics
        let includeGeometry = try c.decodeIfPresent(Bool.self, forKey: .includeGeometry) ?? true
        let includeSpots = try c.decodeIfPresent(Bool.self, forKey: .includeSpots) ?? true
        let includeIntensity = try c.decodeIfPresent(Bool.self, forKey: .includeIntensity) ?? true
        let selectedChannelLabels = try c.decodeIfPresent(Set<String>.self, forKey: .selectedChannelLabels)
        let presetName = try c.decodeIfPresent(String.self, forKey: .presetName)
        self.init(
            grouping: grouping,
            metrics: decodedMetrics,
            includeGeometry: includeGeometry,
            includeSpots: includeSpots,
            includeIntensity: includeIntensity,
            selectedChannelLabels: selectedChannelLabels,
            presetName: presetName
        )
    }

    public static let publication = SummaryConfig(
        grouping: .byChannel,
        metrics: [.count, .mean, .stdDev],
        includeGeometry: true,
        includeSpots: true,
        includeIntensity: true,
        selectedChannelLabels: nil,
        presetName: "Publication"
    )

    public static let nonParametric = SummaryConfig(
        grouping: .byChannel,
        metrics: [.count, .median, .iqr, .min, .max],
        includeGeometry: true,
        includeSpots: true,
        includeIntensity: true,
        selectedChannelLabels: nil,
        presetName: "Non-Parametric"
    )

    public static let qcSpread = SummaryConfig(
        grouping: .byChannel,
        metrics: [.count, .mean, .stdDev, .cv, .p10, .p90],
        includeGeometry: true,
        includeSpots: true,
        includeIntensity: true,
        selectedChannelLabels: nil,
        presetName: "QC & Spread"
    )

    public static let totals = SummaryConfig(
        grouping: .byChannel,
        metrics: [.count, .sum, .mean, .median],
        includeGeometry: true,
        includeSpots: true,
        includeIntensity: true,
        selectedChannelLabels: nil,
        presetName: "Totals"
    )
}

public struct SummaryPreset: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public var name: String
    public let isBuiltIn: Bool
    public var config: SummaryConfig

    public init(id: String = UUID().uuidString, name: String, isBuiltIn: Bool = false, config: SummaryConfig) {
        self.id = id
        self.name = name
        self.isBuiltIn = isBuiltIn
        self.config = config
    }
}

public enum SummaryPresetStore {
    public static let userDefaultsKey = "FGCustomSummaryPresetsV1"

    public static let builtInPresets: [SummaryPreset] = [
        SummaryPreset(id: "builtin.publication", name: "Publication", isBuiltIn: true, config: .publication),
        SummaryPreset(id: "builtin.nonParametric", name: "Non-Parametric", isBuiltIn: true, config: .nonParametric),
        SummaryPreset(id: "builtin.qcSpread", name: "QC & Spread", isBuiltIn: true, config: .qcSpread),
        SummaryPreset(id: "builtin.totals", name: "Totals", isBuiltIn: true, config: .totals),
    ]

    public static func allPresets(from defaults: UserDefaults = .standard) -> [SummaryPreset] {
        builtInPresets + loadCustomPresets(from: defaults)
    }

    public static func loadCustomPresets(from defaults: UserDefaults = .standard) -> [SummaryPreset] {
        guard let data = defaults.data(forKey: userDefaultsKey) else { return [] }
        return (try? JSONDecoder().decode([SummaryPreset].self, from: data)) ?? []
    }

    @discardableResult
    public static func saveCustomPreset(
        name: String,
        config: SummaryConfig,
        to defaults: UserDefaults = .standard
    ) -> SummaryPreset {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = trimmed.isEmpty ? "Custom Preset" : trimmed
        var updatedConfig = config
        updatedConfig.presetName = finalName

        var existing = loadCustomPresets(from: defaults)
        if let idx = existing.firstIndex(where: { $0.name.caseInsensitiveCompare(finalName) == .orderedSame }) {
            let preset = SummaryPreset(id: existing[idx].id, name: finalName, isBuiltIn: false, config: updatedConfig)
            existing[idx] = preset
            persist(existing, to: defaults)
            return preset
        } else {
            let preset = SummaryPreset(id: UUID().uuidString, name: finalName, isBuiltIn: false, config: updatedConfig)
            existing.append(preset)
            persist(existing, to: defaults)
            return preset
        }
    }

    public static func deleteCustomPreset(id: String, from defaults: UserDefaults = .standard) {
        var existing = loadCustomPresets(from: defaults)
        existing.removeAll { $0.id == id }
        persist(existing, to: defaults)
    }

    private static func persist(_ presets: [SummaryPreset], to defaults: UserDefaults) {
        if let data = try? JSONEncoder().encode(presets) {
            defaults.set(data, forKey: userDefaultsKey)
        }
    }
}

public struct SummaryColumn: Identifiable, Sendable, Equatable {
    public let id: String
    public let title: String
    public let isNumeric: Bool
    public let accentARGB: UInt32?

    public init(id: String, title: String, isNumeric: Bool = false, accentARGB: UInt32? = nil) {
        self.id = id
        self.title = title
        self.isNumeric = isNumeric
        self.accentARGB = accentARGB
    }
}

public struct SummaryRow: Identifiable, Sendable, Equatable {
    public let id: String
    public let groupLabel: String
    public let metricLabel: String
    public let cells: [String]
    public let sortValues: [Double?]

    public init(
        id: String,
        groupLabel: String,
        metricLabel: String,
        cells: [String],
        sortValues: [Double?]
    ) {
        self.id = id
        self.groupLabel = groupLabel
        self.metricLabel = metricLabel
        self.cells = cells
        self.sortValues = sortValues
    }
}

public struct SummaryTableResult: Sendable, Equatable {
    public let title: String
    public let subtitle: String
    public let columns: [SummaryColumn]
    public let rows: [SummaryRow]
    public let notes: [String]

    public init(
        title: String,
        subtitle: String,
        columns: [SummaryColumn],
        rows: [SummaryRow],
        notes: [String] = []
    ) {
        self.title = title
        self.subtitle = subtitle
        self.columns = columns
        self.rows = rows
        self.notes = notes
    }

    public func format(delimiter: String) -> String {
        func escape(_ raw: String) -> String {
            if delimiter == "," {
                if raw.contains(",") || raw.contains("\"") || raw.contains("\n") || raw.contains("\r") {
                    return "\"\(raw.replacingOccurrences(of: "\"", with: "\"\""))\""
                }
                return raw
            }
            return raw
                .replacingOccurrences(of: "\t", with: " ")
                .replacingOccurrences(of: "\r", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
        }

        let colCount = columns.count
        var lines: [String] = [columns.map { escape($0.title) }.joined(separator: delimiter)]
        lines.reserveCapacity(rows.count + 1)
        for row in rows {
            var padded = Array(row.cells.prefix(colCount))
            if padded.count < colCount {
                padded.append(contentsOf: repeatElement("", count: colCount - padded.count))
            }
            lines.append(padded.map(escape).joined(separator: delimiter))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    public func formatCSV() -> String {
        format(delimiter: ",")
    }

    public func formatTSV() -> String {
        format(delimiter: "\t")
    }

    public func formatMarkdown() -> String {
        func escMD(_ raw: String) -> String {
            raw
                .replacingOccurrences(of: "|", with: "\\|")
                .replacingOccurrences(of: "\r", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
        }

        var parts: [String] = []
        if !title.isEmpty {
            parts.append("### \(title)")
        }
        if !subtitle.isEmpty {
            parts.append("_\(subtitle)_")
        }

        if !columns.isEmpty {
            let headerLine = "| " + columns.map { escMD($0.title) }.joined(separator: " | ") + " |"
            let alignLine = "| " + columns.map { $0.isNumeric ? "---:" : ":---" }.joined(separator: " | ") + " |"
            var tableLines = [headerLine, alignLine]
            let colCount = columns.count
            for row in rows {
                var padded = Array(row.cells.prefix(colCount))
                if padded.count < colCount {
                    padded.append(contentsOf: repeatElement("", count: colCount - padded.count))
                }
                tableLines.append("| " + padded.map(escMD).joined(separator: " | ") + " |")
            }
            parts.append(tableLines.joined(separator: "\n"))
        }

        if rows.isEmpty {
            parts.append("_No data available for current selection._")
        }

        if !notes.isEmpty {
            let noteBlock = notes.map { "> \($0)" }.joined(separator: "\n")
            parts.append(noteBlock)
        }

        return parts.joined(separator: "\n\n") + "\n"
    }
}

// MARK: - Exact Descriptive Statistics

public struct DescriptiveStats: Sendable, Equatable {
    public let count: Int
    public let mean: Double?
    public let stdDev: Double?
    public let sem: Double?
    public let median: Double?
    public let q25: Double?
    public let q75: Double?
    public let iqr: Double?
    public let p10: Double?
    public let p90: Double?
    public let min: Double?
    public let max: Double?
    public let sum: Double?
    public let cvPercent: Double?

    public init(
        count: Int,
        mean: Double?,
        stdDev: Double?,
        sem: Double?,
        median: Double?,
        q25: Double?,
        q75: Double?,
        iqr: Double?,
        p10: Double?,
        p90: Double?,
        min: Double?,
        max: Double?,
        sum: Double?,
        cvPercent: Double?
    ) {
        self.count = count
        self.mean = mean
        self.stdDev = stdDev
        self.sem = sem
        self.median = median
        self.q25 = q25
        self.q75 = q75
        self.iqr = iqr
        self.p10 = p10
        self.p90 = p90
        self.min = min
        self.max = max
        self.sum = sum
        self.cvPercent = cvPercent
    }

    public func value(for metric: SummaryMetric) -> Double? {
        switch metric {
        case .count: return Double(count)
        case .mean: return mean
        case .stdDev: return stdDev
        case .sem: return sem
        case .median: return median
        case .iqr: return iqr
        case .p10: return p10
        case .p90: return p90
        case .min: return min
        case .max: return max
        case .sum: return sum
        case .cv: return cvPercent
        }
    }
}

public enum SummaryTableEngine {

    // MARK: - Pure Math Helper

    /// Computes exact descriptive statistics over finite values:
    /// - Sample SD (`n - 1`) and SEM (`sd / sqrt(n)`) via numerically stable two-pass sum of squares.
    /// - Linear-interpolated quantiles (R type 7 / NumPy linear / Excel PERCENTILE.INC) for Median, Q25, Q75, IQR, P10, P90.
    /// - `cvPercent = mean != 0 ? 100 * sd / abs(mean) : nil`.
    public static func computeStats(_ values: [Double]) -> DescriptiveStats {
        var sorted = values.filter(\.isFinite)
        let n = sorted.count
        guard n > 0 else {
            return DescriptiveStats(
                count: 0, mean: nil, stdDev: nil, sem: nil,
                median: nil, q25: nil, q75: nil, iqr: nil,
                p10: nil, p90: nil, min: nil, max: nil,
                sum: nil, cvPercent: nil
            )
        }
        sorted.sort()

        let sum = sorted.reduce(0.0, +)
        let mean = sum / Double(n)
        let sd: Double?
        let sem: Double?
        if n > 1 {
            var m2 = 0.0
            for x in sorted {
                let d = x - mean
                m2 += d * d
            }
            let s = sqrt(max(0.0, m2 / Double(n - 1)))
            sd = s
            sem = s / sqrt(Double(n))
        } else {
            sd = nil
            sem = nil
        }

        let median = linearPercentile(sorted: sorted, fraction: 0.50)
        let q25 = linearPercentile(sorted: sorted, fraction: 0.25)
        let q75 = linearPercentile(sorted: sorted, fraction: 0.75)
        let iqr = q75 - q25
        let p10 = linearPercentile(sorted: sorted, fraction: 0.10)
        let p90 = linearPercentile(sorted: sorted, fraction: 0.90)
        let minVal = sorted[0]
        let maxVal = sorted[n - 1]
        let cv: Double? = (sd != nil && mean != 0.0) ? (100.0 * sd! / abs(mean)) : nil

        return DescriptiveStats(
            count: n,
            mean: mean,
            stdDev: sd,
            sem: sem,
            median: median,
            q25: q25,
            q75: q75,
            iqr: iqr,
            p10: p10,
            p90: p90,
            min: minVal,
            max: maxVal,
            sum: sum,
            cvPercent: cv
        )
    }

    private static func linearPercentile(sorted: [Double], fraction: Double) -> Double {
        guard !sorted.isEmpty else { return .nan }
        if sorted.count == 1 { return sorted[0] }
        let p = Swift.min(1.0, Swift.max(0.0, fraction))
        let pos = p * Double(sorted.count - 1)
        let lo = Int(floor(pos))
        let hi = Int(ceil(pos))
        if lo == hi { return sorted[lo] }
        let w = pos - Double(lo)
        return sorted[lo] + w * (sorted[hi] - sorted[lo])
    }

    // MARK: - Formatting & Row Builders

    private static func makeColumns(groupTitle: String, metrics: [SummaryMetric]) -> [SummaryColumn] {
        var cols: [SummaryColumn] = [
            SummaryColumn(id: "group", title: groupTitle, isNumeric: false),
            SummaryColumn(id: "measure", title: "Measure", isNumeric: false),
        ]
        for m in metrics {
            cols.append(SummaryColumn(id: "metric_\(m.columnSuffix)", title: m.shortLabel, isNumeric: true))
        }
        return cols
    }

    private static func formatStatValue(
        _ value: Double?,
        metric: SummaryMetric,
        decimals: Int,
        isIntegerQuantity: Bool
    ) -> String {
        guard let v = value, v.isFinite else { return "" }
        if metric.isIntegerMetric {
            return String(Int(v.rounded()))
        }
        if metric == .cv {
            return String(format: "%.1f", v)
        }
        if isIntegerQuantity {
            switch metric {
            case .min, .max, .sum:
                return String(format: "%.0f", v)
            default:
                return String(format: "%.\(decimals)f", v)
            }
        }
        return String(format: "%.\(decimals)f", v)
    }

    private static func makeDistributionRow(
        id: String,
        groupLabel: String,
        metricLabel: String,
        values: [Double],
        metrics: [SummaryMetric],
        decimals: Int = 2,
        isIntegerQuantity: Bool = false
    ) -> SummaryRow {
        let stats = computeStats(values)
        var cells = [groupLabel, metricLabel]
        var sortValues: [Double?] = [nil, nil]
        for m in metrics {
            let v = stats.value(for: m)
            cells.append(formatStatValue(v, metric: m, decimals: decimals, isIntegerQuantity: isIntegerQuantity))
            sortValues.append(v)
        }
        return SummaryRow(id: id, groupLabel: groupLabel, metricLabel: metricLabel, cells: cells, sortValues: sortValues)
    }

    private static func makeScalarRow(
        id: String,
        groupLabel: String,
        metricLabel: String,
        sampleCount: Int,
        scalarValue: Double,
        metrics: [SummaryMetric],
        decimals: Int = 2,
        isCountOnly: Bool = false
    ) -> SummaryRow {
        var cells = [groupLabel, metricLabel]
        var sortValues: [Double?] = [nil, nil]

        let hasCountCol = metrics.contains(.count)
        let hasSumCol = metrics.contains(.sum)
        let hasMeanCol = metrics.contains(.mean)
        let firstNonCountMetric = metrics.first(where: { $0 != .count }) ?? metrics.first

        for (idx, m) in metrics.enumerated() {
            if isCountOnly {
                if m == .count || m == .sum || (!hasCountCol && !hasSumCol && idx == 0) {
                    cells.append(String(sampleCount))
                    sortValues.append(Double(sampleCount))
                } else {
                    cells.append("")
                    sortValues.append(nil)
                }
            } else {
                if m == .count {
                    cells.append(String(sampleCount))
                    sortValues.append(Double(sampleCount))
                } else if (hasMeanCol && m == .mean) || (!hasMeanCol && m == firstNonCountMetric) {
                    cells.append(String(format: "%.\(decimals)f", scalarValue))
                    sortValues.append(scalarValue)
                } else {
                    cells.append("")
                    sortValues.append(nil)
                }
            }
        }
        return SummaryRow(id: id, groupLabel: groupLabel, metricLabel: metricLabel, cells: cells, sortValues: sortValues)
    }

    // MARK: - 1. ROI Measurements Summary

    public static func summarizeROIs(
        _ results: [ROIMeasurementResult],
        config: SummaryConfig,
        flaggedROIIDs: Set<UUID> = []
    ) -> SummaryTableResult {
        let metrics = config.effectiveMetrics
        var notes: [String] = []

        // Deduplicate strictly by unique roiID (preserving encounter order).
        var seenROIs = Set<UUID>()
        var uniqueROIs: [ROIMeasurementResult] = []
        uniqueROIs.reserveCapacity(results.count)
        for r in results where seenROIs.insert(r.roiID).inserted {
            uniqueROIs.append(r)
        }

        let effectiveGrouping: SummaryGrouping
        switch config.grouping {
        case .overall, .byChannel, .byROI, .byFlagStatus:
            effectiveGrouping = config.grouping
        case .byMaskLayer, .bySignalProfile, .byCellMembership:
            effectiveGrouping = .byChannel
            notes.append("Grouping '\(config.grouping.rawValue)' is not applicable to ROIs; displaying By Channel.")
        }

        let groupTitle: String = {
            switch effectiveGrouping {
            case .overall: return "Group"
            case .byChannel: return "Channel"
            case .byROI: return "ROI"
            case .byFlagStatus: return "Flag Status"
            default: return "Channel"
            }
        }()
        let columns = makeColumns(groupTitle: groupTitle, metrics: metrics)

        guard !uniqueROIs.isEmpty else {
            notes.append("No ROI measurements available.")
            return SummaryTableResult(
                title: "ROI Measurements Summary",
                subtitle: "0 ROIs",
                columns: columns,
                rows: [],
                notes: notes
            )
        }

        // Preserve deterministic channel order across unique ROIs.
        var orderedChannelLabels: [String] = []
        var seenChannels = Set<String>()
        for r in uniqueROIs {
            for ch in r.channels where config.includesChannel(ch.channelLabel) {
                if seenChannels.insert(ch.channelLabel).inserted {
                    orderedChannelLabels.append(ch.channelLabel)
                }
            }
        }

        let hasCalibratedArea = uniqueROIs.contains { $0.areaUm2 != nil }
        let hasCells = uniqueROIs.contains { $0.cellCount != nil }
        let hasROISpots = uniqueROIs.contains { $0.spotCount != nil }
        var rows: [SummaryRow] = []

        switch effectiveGrouping {
        case .byChannel:
            let geomGroup = "All ROIs (Deduplicated)"
            if config.includeGeometry {
                if hasCalibratedArea {
                    let areas = uniqueROIs.compactMap(\.areaUm2)
                    rows.append(makeDistributionRow(
                        id: "roi.dedup.area_um2",
                        groupLabel: geomGroup,
                        metricLabel: "Area (µm²)",
                        values: areas,
                        metrics: metrics,
                        decimals: 2
                    ))
                }
                rows.append(makeDistributionRow(
                    id: "roi.dedup.pixels",
                    groupLabel: geomGroup,
                    metricLabel: "Pixels",
                    values: uniqueROIs.map { Double($0.pixelCount) },
                    metrics: metrics,
                    decimals: 1,
                    isIntegerQuantity: true
                ))
                if hasCells {
                    let cells = uniqueROIs.compactMap { $0.cellCount.map(Double.init) }
                    rows.append(makeDistributionRow(
                        id: "roi.dedup.cells",
                        groupLabel: geomGroup,
                        metricLabel: "Mask Cells",
                        values: cells,
                        metrics: metrics,
                        decimals: 2,
                        isIntegerQuantity: true
                    ))
                }
            }
            if config.includeSpots, hasROISpots {
                let totalSpots = uniqueROIs.compactMap { $0.spotCount.map(Double.init) }
                rows.append(makeDistributionRow(
                    id: "roi.dedup.total_spots",
                    groupLabel: geomGroup,
                    metricLabel: "ROI Total Spots",
                    values: totalSpots,
                    metrics: metrics,
                    decimals: 2,
                    isIntegerQuantity: true
                ))
            }

            for chLabel in orderedChannelLabels {
                let matching = uniqueROIs.flatMap { r in r.channels.filter { $0.channelLabel == chLabel } }
                guard !matching.isEmpty else { continue }
                if config.includeIntensity {
                    rows.append(makeDistributionRow(
                        id: "roi.ch.\(chLabel).mean",
                        groupLabel: chLabel,
                        metricLabel: "Mean Intensity",
                        values: matching.map(\.mean),
                        metrics: metrics,
                        decimals: 2
                    ))
                    rows.append(makeDistributionRow(
                        id: "roi.ch.\(chLabel).median",
                        groupLabel: chLabel,
                        metricLabel: "Median Intensity",
                        values: matching.map(\.median),
                        metrics: metrics,
                        decimals: 1
                    ))
                    rows.append(makeDistributionRow(
                        id: "roi.ch.\(chLabel).sd",
                        groupLabel: chLabel,
                        metricLabel: "StdDev Intensity",
                        values: matching.map(\.stdDev),
                        metrics: metrics,
                        decimals: 2
                    ))
                    rows.append(makeDistributionRow(
                        id: "roi.ch.\(chLabel).intden",
                        groupLabel: chLabel,
                        metricLabel: "IntDen",
                        values: matching.map(\.intDen),
                        metrics: metrics,
                        decimals: 1
                    ))
                }
                if config.includeSpots {
                    let chSpots = matching.compactMap { $0.spotCount.map(Double.init) }
                    if !chSpots.isEmpty {
                        rows.append(makeDistributionRow(
                            id: "roi.ch.\(chLabel).spots",
                            groupLabel: chLabel,
                            metricLabel: "Channel Spots",
                            values: chSpots,
                            metrics: metrics,
                            decimals: 2,
                            isIntegerQuantity: true
                        ))
                    }
                }
            }

        case .overall:
            let group = "Overall"
            if config.includeGeometry {
                if hasCalibratedArea {
                    rows.append(makeDistributionRow(
                        id: "roi.overall.area_um2",
                        groupLabel: group,
                        metricLabel: "Area (µm²)",
                        values: uniqueROIs.compactMap(\.areaUm2),
                        metrics: metrics,
                        decimals: 2
                    ))
                }
                rows.append(makeDistributionRow(
                    id: "roi.overall.pixels",
                    groupLabel: group,
                    metricLabel: "Pixels",
                    values: uniqueROIs.map { Double($0.pixelCount) },
                    metrics: metrics,
                    decimals: 1,
                    isIntegerQuantity: true
                ))
                if hasCells {
                    rows.append(makeDistributionRow(
                        id: "roi.overall.cells",
                        groupLabel: group,
                        metricLabel: "Mask Cells",
                        values: uniqueROIs.compactMap { $0.cellCount.map(Double.init) },
                        metrics: metrics,
                        decimals: 2,
                        isIntegerQuantity: true
                    ))
                }
            }
            if config.includeSpots, hasROISpots {
                rows.append(makeDistributionRow(
                    id: "roi.overall.total_spots",
                    groupLabel: group,
                    metricLabel: "ROI Total Spots",
                    values: uniqueROIs.compactMap { $0.spotCount.map(Double.init) },
                    metrics: metrics,
                    decimals: 2,
                    isIntegerQuantity: true
                ))
            }
            if config.includeIntensity {
                let selectedChs = uniqueROIs.flatMap { r in r.channels.filter { config.includesChannel($0.channelLabel) } }
                if !selectedChs.isEmpty {
                    rows.append(makeDistributionRow(
                        id: "roi.overall.mean",
                        groupLabel: group,
                        metricLabel: "Mean Intensity",
                        values: selectedChs.map(\.mean),
                        metrics: metrics,
                        decimals: 2
                    ))
                    rows.append(makeDistributionRow(
                        id: "roi.overall.median",
                        groupLabel: group,
                        metricLabel: "Median Intensity",
                        values: selectedChs.map(\.median),
                        metrics: metrics,
                        decimals: 1
                    ))
                    rows.append(makeDistributionRow(
                        id: "roi.overall.sd",
                        groupLabel: group,
                        metricLabel: "StdDev Intensity",
                        values: selectedChs.map(\.stdDev),
                        metrics: metrics,
                        decimals: 2
                    ))
                    rows.append(makeDistributionRow(
                        id: "roi.overall.intden",
                        groupLabel: group,
                        metricLabel: "IntDen",
                        values: selectedChs.map(\.intDen),
                        metrics: metrics,
                        decimals: 1
                    ))
                }
            }

        case .byROI:
            for (rIdx, r) in uniqueROIs.enumerated() {
                let group = r.roiName
                let prefix = "roi.\(rIdx)"
                if config.includeGeometry {
                    if let area = r.areaUm2 {
                        rows.append(makeDistributionRow(
                            id: "\(prefix).area_um2",
                            groupLabel: group,
                            metricLabel: "Area (µm²)",
                            values: [area],
                            metrics: metrics,
                            decimals: 2
                        ))
                    }
                    rows.append(makeDistributionRow(
                        id: "\(prefix).pixels",
                        groupLabel: group,
                        metricLabel: "Pixels",
                        values: [Double(r.pixelCount)],
                        metrics: metrics,
                        decimals: 1,
                        isIntegerQuantity: true
                    ))
                    if let cells = r.cellCount {
                        rows.append(makeDistributionRow(
                            id: "\(prefix).cells",
                            groupLabel: group,
                            metricLabel: "Mask Cells",
                            values: [Double(cells)],
                            metrics: metrics,
                            decimals: 2,
                            isIntegerQuantity: true
                        ))
                    }
                }
                if config.includeSpots, let total = r.spotCount {
                    rows.append(makeDistributionRow(
                        id: "\(prefix).total_spots",
                        groupLabel: group,
                        metricLabel: "ROI Total Spots",
                        values: [Double(total)],
                        metrics: metrics,
                        decimals: 2,
                        isIntegerQuantity: true
                    ))
                }
                for ch in r.channels where config.includesChannel(ch.channelLabel) {
                    if config.includeIntensity {
                        rows.append(makeDistributionRow(
                            id: "\(prefix).\(ch.channelLabel).mean",
                            groupLabel: group,
                            metricLabel: "\(ch.channelLabel) Mean",
                            values: [ch.mean],
                            metrics: metrics,
                            decimals: 2
                        ))
                        rows.append(makeDistributionRow(
                            id: "\(prefix).\(ch.channelLabel).median",
                            groupLabel: group,
                            metricLabel: "\(ch.channelLabel) Median",
                            values: [ch.median],
                            metrics: metrics,
                            decimals: 1
                        ))
                        rows.append(makeDistributionRow(
                            id: "\(prefix).\(ch.channelLabel).intden",
                            groupLabel: group,
                            metricLabel: "\(ch.channelLabel) IntDen",
                            values: [ch.intDen],
                            metrics: metrics,
                            decimals: 1
                        ))
                    }
                    if config.includeSpots, let chSpots = ch.spotCount {
                        rows.append(makeDistributionRow(
                            id: "\(prefix).\(ch.channelLabel).spots",
                            groupLabel: group,
                            metricLabel: "\(ch.channelLabel) Spots",
                            values: [Double(chSpots)],
                            metrics: metrics,
                            decimals: 2,
                            isIntegerQuantity: true
                        ))
                    }
                }
            }

        case .byFlagStatus:
            let activeROIs = uniqueROIs.filter { !($0.isFlagged || flaggedROIIDs.contains($0.roiID)) }
            let flaggedROIs = uniqueROIs.filter { $0.isFlagged || flaggedROIIDs.contains($0.roiID) }

            func appendROIGroup(
                idPrefix: String,
                groupLabel: String,
                subset: [ROIMeasurementResult]
            ) {
                guard !subset.isEmpty else { return }
                if config.includeGeometry {
                    if hasCalibratedArea {
                        let areas = subset.compactMap(\.areaUm2)
                        if !areas.isEmpty {
                            rows.append(makeDistributionRow(
                                id: "\(idPrefix).area_um2",
                                groupLabel: groupLabel,
                                metricLabel: "Area (µm²)",
                                values: areas,
                                metrics: metrics,
                                decimals: 2
                            ))
                        }
                    }
                    rows.append(makeDistributionRow(
                        id: "\(idPrefix).pixels",
                        groupLabel: groupLabel,
                        metricLabel: "Pixels",
                        values: subset.map { Double($0.pixelCount) },
                        metrics: metrics,
                        decimals: 1,
                        isIntegerQuantity: true
                    ))
                    if hasCells {
                        let cells = subset.compactMap { $0.cellCount.map(Double.init) }
                        if !cells.isEmpty {
                            rows.append(makeDistributionRow(
                                id: "\(idPrefix).cells",
                                groupLabel: groupLabel,
                                metricLabel: "Mask Cells",
                                values: cells,
                                metrics: metrics,
                                decimals: 2,
                                isIntegerQuantity: true
                            ))
                        }
                    }
                }
                if config.includeSpots, hasROISpots {
                    let totalSpots = subset.compactMap { $0.spotCount.map(Double.init) }
                    if !totalSpots.isEmpty {
                        rows.append(makeDistributionRow(
                            id: "\(idPrefix).total_spots",
                            groupLabel: groupLabel,
                            metricLabel: "ROI Total Spots",
                            values: totalSpots,
                            metrics: metrics,
                            decimals: 2,
                            isIntegerQuantity: true
                        ))
                    }
                }
                for chLabel in orderedChannelLabels {
                    let matching = subset.flatMap { r in r.channels.filter { $0.channelLabel == chLabel } }
                    guard !matching.isEmpty else { continue }
                    if config.includeIntensity {
                        rows.append(makeDistributionRow(
                            id: "\(idPrefix).\(chLabel).mean",
                            groupLabel: groupLabel,
                            metricLabel: "\(chLabel) Mean",
                            values: matching.map(\.mean),
                            metrics: metrics,
                            decimals: 2
                        ))
                        rows.append(makeDistributionRow(
                            id: "\(idPrefix).\(chLabel).median",
                            groupLabel: groupLabel,
                            metricLabel: "\(chLabel) Median",
                            values: matching.map(\.median),
                            metrics: metrics,
                            decimals: 1
                        ))
                        rows.append(makeDistributionRow(
                            id: "\(idPrefix).\(chLabel).intden",
                            groupLabel: groupLabel,
                            metricLabel: "\(chLabel) IntDen",
                            values: matching.map(\.intDen),
                            metrics: metrics,
                            decimals: 1
                        ))
                    }
                    if config.includeSpots {
                        let chSpots = matching.compactMap { $0.spotCount.map(Double.init) }
                        if !chSpots.isEmpty {
                            rows.append(makeDistributionRow(
                                id: "\(idPrefix).\(chLabel).spots",
                                groupLabel: groupLabel,
                                metricLabel: "\(chLabel) Spots",
                                values: chSpots,
                                metrics: metrics,
                                decimals: 2,
                                isIntegerQuantity: true
                            ))
                        }
                    }
                }
            }

            appendROIGroup(idPrefix: "roi.flag.active", groupLabel: "Active", subset: activeROIs)
            appendROIGroup(idPrefix: "roi.flag.flagged", groupLabel: "Flagged", subset: flaggedROIs)
            if flaggedROIs.isEmpty {
                notes.append("0 flagged ROIs in current selection.")
            }

        default:
            break
        }

        notes.append("ROI geometry (Area, Pixels, Mask Cells, ROI Total Spots) deduplicated to \(uniqueROIs.count) unique ROI\(uniqueROIs.count == 1 ? "" : "s").")
        let subtitle = "\(uniqueROIs.count) ROI\(uniqueROIs.count == 1 ? "" : "s") · \(orderedChannelLabels.count) ch · \(effectiveGrouping.rawValue)"
        return SummaryTableResult(
            title: "ROI Measurements Summary",
            subtitle: subtitle,
            columns: columns,
            rows: rows,
            notes: notes
        )
    }

    // MARK: - 2. Mask Object Statistics Summary

    public static func summarizeMaskObjects(
        _ summary: MaskStatsSummary,
        additionalLayers: [MaskStatsSummary] = [],
        cellTable: DIPSCellTable? = nil,
        config: SummaryConfig
    ) -> SummaryTableResult {
        let metrics = config.effectiveMetrics
        var notes: [String] = []
        let allSummaries = [summary] + additionalLayers
        let allObjects = allSummaries.flatMap(\.objects)

        var orderedChannelLabels: [String] = []
        var seenCh = Set<String>()
        for s in allSummaries {
            for lbl in s.channelLabels where config.includesChannel(lbl) {
                if seenCh.insert(lbl).inserted { orderedChannelLabels.append(lbl) }
            }
            for obj in s.objects {
                for ch in obj.channels where config.includesChannel(ch.channelLabel) {
                    if seenCh.insert(ch.channelLabel).inserted { orderedChannelLabels.append(ch.channelLabel) }
                }
            }
        }

        let effectiveGrouping: SummaryGrouping
        switch config.grouping {
        case .overall, .byChannel, .byROI, .byFlagStatus, .byMaskLayer, .bySignalProfile:
            effectiveGrouping = config.grouping
        case .byCellMembership:
            effectiveGrouping = .byChannel
            notes.append("Grouping '\(config.grouping.rawValue)' is only applicable to spot detections; displaying By Channel.")
        }

        let groupTitle: String = {
            switch effectiveGrouping {
            case .overall: return "Group"
            case .byChannel: return "Channel"
            case .byROI: return "ROI"
            case .byFlagStatus: return "Flag Status"
            case .byMaskLayer: return "Mask Layer"
            case .bySignalProfile: return "Signal Profile"
            case .byCellMembership: return "Channel"
            }
        }()
        let columns = makeColumns(groupTitle: groupTitle, metrics: metrics)

        guard !allObjects.isEmpty else {
            notes.append("No mask objects available to summarize.")
            return SummaryTableResult(
                title: "Mask Object Summary",
                subtitle: "0 objects",
                columns: columns,
                rows: [],
                notes: notes
            )
        }

        let hasCalibratedArea = allObjects.contains { $0.areaUm2 != nil }

        func appendObjectMetrics(
            idPrefix: String,
            groupLabel: String,
            objects: [MaskObjectStat],
            into rows: inout [SummaryRow]
        ) {
            guard !objects.isEmpty else { return }
            if config.includeGeometry {
                if hasCalibratedArea {
                    rows.append(makeDistributionRow(
                        id: "\(idPrefix).area_um2",
                        groupLabel: groupLabel,
                        metricLabel: "Area (µm²)",
                        values: objects.compactMap(\.areaUm2),
                        metrics: metrics,
                        decimals: 2
                    ))
                } else {
                    rows.append(makeDistributionRow(
                        id: "\(idPrefix).area_px",
                        groupLabel: groupLabel,
                        metricLabel: "Area (px)",
                        values: objects.map { Double($0.areaPx) },
                        metrics: metrics,
                        decimals: 1,
                        isIntegerQuantity: true
                    ))
                }
                rows.append(makeDistributionRow(
                    id: "\(idPrefix).circularity",
                    groupLabel: groupLabel,
                    metricLabel: "Circularity",
                    values: objects.map(\.circularity),
                    metrics: metrics,
                    decimals: 3
                ))
            }
            if config.includeSpots {
                let totalSpots = objects.compactMap { $0.spotCount.map(Double.init) }
                if !totalSpots.isEmpty {
                    rows.append(makeDistributionRow(
                        id: "\(idPrefix).total_spots",
                        groupLabel: groupLabel,
                        metricLabel: "Total Spots",
                        values: totalSpots,
                        metrics: metrics,
                        decimals: 2,
                        isIntegerQuantity: true
                    ))
                }
            }
            for chLabel in orderedChannelLabels {
                let chStats = objects.flatMap { obj in obj.channels.filter { $0.channelLabel == chLabel } }
                guard !chStats.isEmpty else { continue }
                if config.includeIntensity {
                    rows.append(makeDistributionRow(
                        id: "\(idPrefix).ch.\(chLabel).mean",
                        groupLabel: groupLabel,
                        metricLabel: "\(chLabel) Mean",
                        values: chStats.map(\.mean),
                        metrics: metrics,
                        decimals: 2
                    ))
                }
                if config.includeSpots {
                    let chSpots = chStats.compactMap { $0.spotCount.map(Double.init) }
                    if !chSpots.isEmpty {
                        rows.append(makeDistributionRow(
                            id: "\(idPrefix).ch.\(chLabel).spots",
                            groupLabel: groupLabel,
                            metricLabel: "\(chLabel) Spots",
                            values: chSpots,
                            metrics: metrics,
                            decimals: 2,
                            isIntegerQuantity: true
                        ))
                    }
                }
            }
        }

        var rows: [SummaryRow] = []

        switch effectiveGrouping {
        case .overall:
            appendObjectMetrics(idPrefix: "mask.overall", groupLabel: "All Objects", objects: allObjects, into: &rows)

        case .byChannel:
            let geomGroup = "All Objects (Geometry)"
            if config.includeGeometry {
                if hasCalibratedArea {
                    rows.append(makeDistributionRow(
                        id: "mask.bych.geom.area_um2",
                        groupLabel: geomGroup,
                        metricLabel: "Area (µm²)",
                        values: allObjects.compactMap(\.areaUm2),
                        metrics: metrics,
                        decimals: 2
                    ))
                } else {
                    rows.append(makeDistributionRow(
                        id: "mask.bych.geom.area_px",
                        groupLabel: geomGroup,
                        metricLabel: "Area (px)",
                        values: allObjects.map { Double($0.areaPx) },
                        metrics: metrics,
                        decimals: 1,
                        isIntegerQuantity: true
                    ))
                }
                rows.append(makeDistributionRow(
                    id: "mask.bych.geom.circularity",
                    groupLabel: geomGroup,
                    metricLabel: "Circularity",
                    values: allObjects.map(\.circularity),
                    metrics: metrics,
                    decimals: 3
                ))
            }
            if config.includeSpots {
                let totalSpots = allObjects.compactMap { $0.spotCount.map(Double.init) }
                if !totalSpots.isEmpty {
                    rows.append(makeDistributionRow(
                        id: "mask.bych.geom.total_spots",
                        groupLabel: geomGroup,
                        metricLabel: "Total Spots",
                        values: totalSpots,
                        metrics: metrics,
                        decimals: 2,
                        isIntegerQuantity: true
                    ))
                }
            }
            for chLabel in orderedChannelLabels {
                let chStats = allObjects.flatMap { obj in obj.channels.filter { $0.channelLabel == chLabel } }
                guard !chStats.isEmpty else { continue }
                if config.includeIntensity {
                    rows.append(makeDistributionRow(
                        id: "mask.bych.\(chLabel).mean",
                        groupLabel: chLabel,
                        metricLabel: "Mean Intensity",
                        values: chStats.map(\.mean),
                        metrics: metrics,
                        decimals: 2
                    ))
                    rows.append(makeDistributionRow(
                        id: "mask.bych.\(chLabel).median",
                        groupLabel: chLabel,
                        metricLabel: "Median Intensity",
                        values: chStats.map(\.median),
                        metrics: metrics,
                        decimals: 1
                    ))
                    rows.append(makeDistributionRow(
                        id: "mask.bych.\(chLabel).sd",
                        groupLabel: chLabel,
                        metricLabel: "StdDev Intensity",
                        values: chStats.map(\.stdDev),
                        metrics: metrics,
                        decimals: 2
                    ))
                    rows.append(makeDistributionRow(
                        id: "mask.bych.\(chLabel).intden",
                        groupLabel: chLabel,
                        metricLabel: "IntDen",
                        values: chStats.map(\.intDen),
                        metrics: metrics,
                        decimals: 1
                    ))
                }
                if config.includeSpots {
                    let chSpots = chStats.compactMap { $0.spotCount.map(Double.init) }
                    if !chSpots.isEmpty {
                        rows.append(makeDistributionRow(
                            id: "mask.bych.\(chLabel).spots",
                            groupLabel: chLabel,
                            metricLabel: "Channel Spots",
                            values: chSpots,
                            metrics: metrics,
                            decimals: 2,
                            isIntegerQuantity: true
                        ))
                    }
                }
            }

        case .byROI:
            var order: [String] = []
            var buckets: [String: [MaskObjectStat]] = [:]
            for obj in allObjects {
                let key = (obj.roiName?.isEmpty == false) ? obj.roiName! : "Full Image"
                if buckets[key] == nil { order.append(key) }
                buckets[key, default: []].append(obj)
            }
            for (idx, roiName) in order.enumerated() {
                appendObjectMetrics(
                    idPrefix: "mask.roi.\(idx)",
                    groupLabel: roiName,
                    objects: buckets[roiName] ?? [],
                    into: &rows
                )
            }

        case .byFlagStatus:
            let active = allObjects.filter { !$0.isFlagged }
            let flagged = allObjects.filter { $0.isFlagged }
            appendObjectMetrics(idPrefix: "mask.flag.active", groupLabel: "Active", objects: active, into: &rows)
            appendObjectMetrics(idPrefix: "mask.flag.flagged", groupLabel: "Flagged", objects: flagged, into: &rows)
            if flagged.isEmpty {
                notes.append("0 flagged objects in current layer(s).")
            }

        case .byMaskLayer:
            var order: [String] = []
            var buckets: [String: [MaskObjectStat]] = [:]
            for obj in allObjects {
                let key = obj.layerName.isEmpty ? "Mask" : obj.layerName
                if buckets[key] == nil { order.append(key) }
                buckets[key, default: []].append(obj)
            }
            for (idx, layerName) in order.enumerated() {
                appendObjectMetrics(
                    idPrefix: "mask.layer.\(idx)",
                    groupLabel: layerName,
                    objects: buckets[layerName] ?? [],
                    into: &rows
                )
            }

        case .bySignalProfile:
            if cellTable == nil {
                notes.append("No DIPS cell table loaded; objects are grouped as 'Unclassified'.")
            }
            var buckets: [String: [MaskObjectStat]] = [:]
            for obj in allObjects {
                let raw = cellTable?[obj.id]?.signalProfile?.trimmingCharacters(in: .whitespacesAndNewlines)
                let key = (raw?.isEmpty == false) ? raw! : "Unclassified"
                buckets[key, default: []].append(obj)
            }
            let sortedProfiles = buckets.keys.sorted { a, b in
                if a == "Unclassified" { return false }
                if b == "Unclassified" { return true }
                let ca = buckets[a]?.count ?? 0
                let cb = buckets[b]?.count ?? 0
                if ca != cb { return ca > cb }
                return a < b
            }
            for (idx, profile) in sortedProfiles.enumerated() {
                appendObjectMetrics(
                    idPrefix: "mask.profile.\(idx)",
                    groupLabel: profile,
                    objects: buckets[profile] ?? [],
                    into: &rows
                )
            }

        case .byCellMembership:
            break
        }

        let layerCount = Set(allObjects.map(\.layerName)).count
        let subtitle = "\(allObjects.count) object\(allObjects.count == 1 ? "" : "s") · \(layerCount) layer\(layerCount == 1 ? "" : "s") · \(effectiveGrouping.rawValue)"
        return SummaryTableResult(
            title: "Mask Object Summary",
            subtitle: subtitle,
            columns: columns,
            rows: rows,
            notes: notes
        )
    }

    // MARK: - 3. Spot Detections Summary

    public static func summarizeSpots(
        _ spots: [SpotiflowSpot],
        physicalSizeXUm: Double? = nil,
        physicalSizeYUm: Double? = nil,
        areaUm2: Double? = nil,
        psfResults: [SpotPSFResult]? = nil,
        config: SummaryConfig
    ) -> SummaryTableResult {
        let metrics = config.effectiveMetrics
        var notes: [String] = []

        let filteredSpots = spots.filter { config.includesChannel($0.channelLabel) }

        let effectiveGrouping: SummaryGrouping
        switch config.grouping {
        case .overall, .byChannel, .byCellMembership:
            effectiveGrouping = config.grouping
        case .byFlagStatus:
            effectiveGrouping = .byCellMembership
        case .byROI, .byMaskLayer, .bySignalProfile:
            effectiveGrouping = .byChannel
            notes.append("Grouping '\(config.grouping.rawValue)' is not applicable to spot detections; displaying By Channel.")
        }

        let groupTitle: String = {
            switch effectiveGrouping {
            case .overall: return "Group"
            case .byChannel: return "Channel"
            case .byCellMembership, .byFlagStatus: return "Cell Membership"
            default: return "Channel"
            }
        }()
        let columns = makeColumns(groupTitle: groupTitle, metrics: metrics)

        guard !filteredSpots.isEmpty else {
            notes.append("No spot detections available.")
            return SummaryTableResult(
                title: "Spot Detections Summary",
                subtitle: "0 spots",
                columns: columns,
                rows: [],
                notes: notes
            )
        }

        let validAreaUm2: Double? = (areaUm2 != nil && areaUm2!.isFinite && areaUm2! > 0) ? areaUm2 : nil
        let validPxXUm: Double? = (physicalSizeXUm != nil && physicalSizeXUm!.isFinite && physicalSizeXUm! > 0) ? physicalSizeXUm : nil
        _ = physicalSizeYUm // retained in API signature for isotropic/anisotropic callers
        let hasCellIDs = filteredSpots.contains { $0.cellID != nil }

        // Index PSF results by spotID (prefer reliable fits if any are reliable).
        let usablePSFs: [SpotPSFResult] = {
            guard let psfResults, !psfResults.isEmpty else { return [] }
            let reliable = psfResults.filter(\.isReliable)
            if !reliable.isEmpty { return reliable }
            return psfResults.filter { $0.fwhmXYPx.isFinite && $0.fwhmXYPx > 0 }
        }()
        var psfBySpotID: [Int: SpotPSFResult] = [:]
        psfBySpotID.reserveCapacity(usablePSFs.count)
        for fit in usablePSFs {
            psfBySpotID[fit.spotID] = fit
        }

        func appendSpotGroup(
            idPrefix: String,
            groupLabel: String,
            groupSpots: [SpotiflowSpot],
            channelFilterForPSF: String?,
            into rows: inout [SummaryRow]
        ) {
            guard !groupSpots.isEmpty else { return }
            rows.append(makeScalarRow(
                id: "\(idPrefix).count",
                groupLabel: groupLabel,
                metricLabel: "Count",
                sampleCount: groupSpots.count,
                scalarValue: Double(groupSpots.count),
                metrics: metrics,
                decimals: 0,
                isCountOnly: true
            ))
            if let area = validAreaUm2 {
                let density = (Double(groupSpots.count) / area) * 100.0
                rows.append(makeScalarRow(
                    id: "\(idPrefix).density",
                    groupLabel: groupLabel,
                    metricLabel: "Density (/100 µm²)",
                    sampleCount: groupSpots.count,
                    scalarValue: density,
                    metrics: metrics,
                    decimals: 3
                ))
            }
            if hasCellIDs {
                let inCellCount = groupSpots.filter(\.isInsideCell).count
                let pctInCells = (Double(inCellCount) / Double(groupSpots.count)) * 100.0
                rows.append(makeScalarRow(
                    id: "\(idPrefix).pct_in_cells",
                    groupLabel: groupLabel,
                    metricLabel: "% In Cells",
                    sampleCount: groupSpots.count,
                    scalarValue: pctInCells,
                    metrics: metrics,
                    decimals: 1
                ))
            }
            rows.append(makeDistributionRow(
                id: "\(idPrefix).prob",
                groupLabel: groupLabel,
                metricLabel: "Probability",
                values: groupSpots.map(\.probability),
                metrics: metrics,
                decimals: 3
            ))
            let peaks = groupSpots.compactMap { $0.peakIntensity.map(Double.init) }
            if !peaks.isEmpty {
                rows.append(makeDistributionRow(
                    id: "\(idPrefix).peak",
                    groupLabel: groupLabel,
                    metricLabel: "Peak Intensity",
                    values: peaks,
                    metrics: metrics,
                    decimals: 1,
                    isIntegerQuantity: true
                ))
            }
            if !usablePSFs.isEmpty {
                var matchedFits = groupSpots.compactMap { psfBySpotID[$0.id] }
                if matchedFits.isEmpty {
                    if let chLabel = channelFilterForPSF {
                        matchedFits = usablePSFs.filter { $0.channelLabel == chLabel }
                    } else if effectiveGrouping == .overall {
                        matchedFits = usablePSFs
                    }
                }
                if !matchedFits.isEmpty {
                    let hasNm = (validPxXUm != nil) || matchedFits.contains { $0.fwhmXYNm != nil }
                    if hasNm {
                        let fwhmNm = matchedFits.compactMap { fit -> Double? in
                            if let nm = fit.fwhmXYNm { return nm }
                            return validPxXUm.map { fit.fwhmXYPx * $0 * 1000.0 }
                        }
                        if !fwhmNm.isEmpty {
                            rows.append(makeDistributionRow(
                                id: "\(idPrefix).fwhm_nm",
                                groupLabel: groupLabel,
                                metricLabel: "FWHM (nm)",
                                values: fwhmNm,
                                metrics: metrics,
                                decimals: 1
                            ))
                        }
                    } else {
                        rows.append(makeDistributionRow(
                            id: "\(idPrefix).fwhm_px",
                            groupLabel: groupLabel,
                            metricLabel: "FWHM (px)",
                            values: matchedFits.map(\.fwhmXYPx),
                            metrics: metrics,
                            decimals: 2
                        ))
                    }
                }
            }
        }

        var rows: [SummaryRow] = []

        switch effectiveGrouping {
        case .overall:
            appendSpotGroup(
                idPrefix: "spots.overall",
                groupLabel: "All Spots",
                groupSpots: filteredSpots,
                channelFilterForPSF: nil,
                into: &rows
            )

        case .byChannel:
            var order: [String] = []
            var buckets: [String: [SpotiflowSpot]] = [:]
            for s in filteredSpots {
                let key = s.channelLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? "Unassigned"
                    : s.channelLabel
                if buckets[key] == nil { order.append(key) }
                buckets[key, default: []].append(s)
            }
            for (idx, chLabel) in order.enumerated() {
                appendSpotGroup(
                    idPrefix: "spots.ch.\(idx)",
                    groupLabel: chLabel,
                    groupSpots: buckets[chLabel] ?? [],
                    channelFilterForPSF: chLabel,
                    into: &rows
                )
            }

        case .byCellMembership, .byFlagStatus:
            let inside = filteredSpots.filter(\.isInsideCell)
            let outside = filteredSpots.filter { !$0.isInsideCell }
            appendSpotGroup(
                idPrefix: "spots.cell.inside",
                groupLabel: "Inside Cell",
                groupSpots: inside,
                channelFilterForPSF: nil,
                into: &rows
            )
            appendSpotGroup(
                idPrefix: "spots.cell.outside",
                groupLabel: "Outside Cell",
                groupSpots: outside,
                channelFilterForPSF: nil,
                into: &rows
            )
            if !hasCellIDs {
                notes.append("Spots have no assigned cell IDs; all detections appear under 'Outside Cell'.")
            }

        default:
            break
        }

        let subtitle = "\(filteredSpots.count) spot\(filteredSpots.count == 1 ? "" : "s") · \(effectiveGrouping.rawValue)"
        return SummaryTableResult(
            title: "Spot Detections Summary",
            subtitle: subtitle,
            columns: columns,
            rows: rows,
            notes: notes
        )
    }

    // MARK: - 4. Threshold Particles Summary

    public static func summarizeParticles(
        _ particles: [DetectedParticle],
        config: SummaryConfig
    ) -> SummaryTableResult {
        let metrics = config.effectiveMetrics
        var notes: [String] = []
        let columns = makeColumns(groupTitle: "Group", metrics: metrics)

        if config.grouping != .overall {
            notes.append("Threshold particles are single-group; summarized as Overall.")
        }

        guard !particles.isEmpty else {
            notes.append("No threshold particles available.")
            return SummaryTableResult(
                title: "Threshold Particles Summary",
                subtitle: "0 particles",
                columns: columns,
                rows: [],
                notes: notes
            )
        }

        let group = "Particles"
        var rows: [SummaryRow] = []

        if config.includeGeometry {
            let areasUm2 = particles.compactMap(\.areaUm2)
            if !areasUm2.isEmpty {
                rows.append(makeDistributionRow(
                    id: "particles.area_um2",
                    groupLabel: group,
                    metricLabel: "Area (µm²)",
                    values: areasUm2,
                    metrics: metrics,
                    decimals: 3
                ))
            }
            rows.append(makeDistributionRow(
                id: "particles.area_px",
                groupLabel: group,
                metricLabel: "Area (px)",
                values: particles.map { Double($0.pixelCount) },
                metrics: metrics,
                decimals: 1,
                isIntegerQuantity: true
            ))
        }

        if config.includeIntensity {
            rows.append(makeDistributionRow(
                id: "particles.mean_intensity",
                groupLabel: group,
                metricLabel: "Mean Intensity",
                values: particles.map(\.meanIntensity),
                metrics: metrics,
                decimals: 2
            ))
            rows.append(makeDistributionRow(
                id: "particles.max_intensity",
                groupLabel: group,
                metricLabel: "Max Intensity",
                values: particles.map { Double($0.maxIntensity) },
                metrics: metrics,
                decimals: 1,
                isIntegerQuantity: true
            ))
            rows.append(makeDistributionRow(
                id: "particles.intden",
                groupLabel: group,
                metricLabel: "Integrated Density",
                values: particles.map(\.integratedDensity),
                metrics: metrics,
                decimals: 1
            ))
        }

        return SummaryTableResult(
            title: "Threshold Particles Summary",
            subtitle: "\(particles.count) particle\(particles.count == 1 ? "" : "s")",
            columns: columns,
            rows: rows,
            notes: notes
        )
    }
}
