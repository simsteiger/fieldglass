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
    case byLayerAndChannel = "By Layer × Channel"
    case bySignalProfile = "By Signal Profile"
    case byCellMembership = "In Cell vs Outside"
    case perROIPivot = "Per ROI"
    case perMaskLayerPivot = "Per Mask Layer"
    case perMaskObjectPivot = "Per Mask Cell"

    public var id: String { rawValue }

    /// Whether this grouping emits a wide 1-row-per-entity pivot table (distinct columns per measure/channel)
    /// rather than a tall `(Group, Measure, N, Mean, SD, ...)` distribution table.
    public var isWidePivot: Bool {
        switch self {
        case .perROIPivot, .perMaskLayerPivot, .perMaskObjectPivot:
            return true
        case .overall, .byChannel, .byROI, .byFlagStatus, .byMaskLayer, .byLayerAndChannel, .bySignalProfile, .byCellMembership:
            return false
        }
    }

    public var shortLabel: String {
        switch self {
        case .overall: return "Overall"
        case .byChannel: return "By Channel"
        case .byROI: return "By ROI"
        case .byFlagStatus: return "Active / Flagged"
        case .byMaskLayer: return "By Layer"
        case .byLayerAndChannel: return "Layer × Channel"
        case .bySignalProfile: return "Signal Profile"
        case .byCellMembership: return "In / Out Cell"
        case .perROIPivot: return "Per ROI"
        case .perMaskLayerPivot: return "Per Mask Layer"
        case .perMaskObjectPivot: return "Per Mask Cell"
        }
    }

    public var description: String {
        switch self {
        case .overall: return "Aggregate summary across all measurements"
        case .byChannel: return "Separate distribution rows per fluorescence channel"
        case .byROI: return "Tall distribution rows grouped by ROI"
        case .byFlagStatus: return "Compare active vs QC-flagged items"
        case .byMaskLayer: return "Tall distribution rows per mask layer"
        case .byLayerAndChannel: return "Stratified across every mask layer and channel"
        case .bySignalProfile: return "Group segmented cells by DIPS signal profile"
        case .byCellMembership: return "Compare spots inside vs outside segmented cells"
        case .perROIPivot: return "One row per ROI with wide geometry, spot, and channel columns"
        case .perMaskLayerPivot: return "One row per mask layer with object counts, area, spots, and channel means"
        case .perMaskObjectPivot: return "One row per segmented cell with area, spots, and channel columns"
        }
    }
}

/// Distinguishes exact integer count scalars from single-value ratios, densities, or correlation coefficients
/// so scalar rows NEVER leak into incompatible distribution columns (`SD`, `SEM`, `Median`, `IQR`, `CV%`, etc.).
public enum SummaryScalarKind: Sendable, Equatable {
    /// Exact integer count (e.g. `"Count"`, `"Overlap Cluster Count"`, `"Sampled Pixels"`).
    /// Populates `N` (when active) and `Sum` (when active), or the dedicated `Value` column if neither is active.
    case count
    /// Single ratio, density, fraction, or correlation (e.g. `"Density (/100 µm²)"`, `"% In Cells"`, `"Pearson r"`, `"Manders M1"`).
    /// Populates `Mean` (when active) or the dedicated `Value` column; `N` carries `sampleCount` when active and `> 0`.
    case ratioOrValue
}

public struct SummaryConfig: Codable, Equatable, Hashable, Sendable {
    public var grouping: SummaryGrouping
    public var metrics: [SummaryMetric]
    public var includeGeometry: Bool
    public var includeSpots: Bool
    public var includeIntensity: Bool
    public var selectedChannelLabels: Set<String>?
    public var presetName: String?
    /// Include per-channel SD / area spread columns in wide per-entity pivot summaries.
    public var includeSpreadMetrics: Bool
    /// Include per-channel Integrated Density (`IntDen`) columns in wide per-entity pivot summaries.
    public var includeIntDen: Bool
    /// Include calibrated spot density (`Spots/100µm²`) column in wide per-entity pivot summaries.
    public var includeSpotDensity: Bool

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

    /// Deterministic cache key capturing every configuration knob that affects `SummaryTableEngine` output.
    public var cacheSignature: String {
        let metricsSig = effectiveMetrics.map(\.rawValue).joined(separator: ",")
        let chSig = selectedChannelLabels.map { $0.sorted().joined(separator: ",") } ?? "all"
        return "\(grouping.rawValue)|\(metricsSig)|g=\(includeGeometry ? 1 : 0)|i=\(includeIntensity ? 1 : 0)|s=\(includeSpots ? 1 : 0)|sp=\(includeSpreadMetrics ? 1 : 0)|id=\(includeIntDen ? 1 : 0)|sd=\(includeSpotDensity ? 1 : 0)|ch=\(chSig)"
    }

    /// Human-readable preset label for UI surfaces (maps legacy `"Publication"` to `"Mean ± SD"`
    /// while preserving `"Publication"` in `presetName` for Codable & saved-preset compatibility).
    public static func displayPresetName(for presetName: String?, metrics: [SummaryMetric]) -> String {
        if let raw = presetName?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            switch raw.lowercased() {
            case "publication":
                return "Mean ± SD"
            case "non-parametric":
                return "Median (IQR)"
            case "qc & spread", "qc spread":
                return "Spread / QC"
            case "totals":
                return "Totals"
            default:
                return raw
            }
        }
        if metrics == [.count, .mean, .stdDev] { return "Mean ± SD" }
        if metrics == [.count, .median, .iqr, .min, .max] { return "Median (IQR)" }
        if metrics == [.count, .mean, .stdDev, .cv, .p10, .p90] { return "Spread / QC" }
        if metrics == [.count, .sum, .mean, .median] { return "Totals" }
        let joined = metrics.prefix(3).map(\.shortLabel).joined(separator: " · ")
        if joined.isEmpty { return "Custom" }
        return metrics.count > 3 ? "\(joined) +\(metrics.count - 3)" : joined
    }

    public var displayPresetLabel: String {
        Self.displayPresetName(for: presetName, metrics: effectiveMetrics)
    }

    public init(
        grouping: SummaryGrouping = .byChannel,
        metrics: [SummaryMetric] = [.count, .mean, .stdDev],
        includeGeometry: Bool = true,
        includeSpots: Bool = true,
        includeIntensity: Bool = true,
        selectedChannelLabels: Set<String>? = nil,
        presetName: String? = nil,
        includeSpreadMetrics: Bool = true,
        includeIntDen: Bool = false,
        includeSpotDensity: Bool = false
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
        self.includeSpreadMetrics = includeSpreadMetrics
        self.includeIntDen = includeIntDen
        self.includeSpotDensity = includeSpotDensity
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
        let includeSpreadMetrics = try c.decodeIfPresent(Bool.self, forKey: .includeSpreadMetrics) ?? true
        let includeIntDen = try c.decodeIfPresent(Bool.self, forKey: .includeIntDen) ?? false
        let includeSpotDensity = try c.decodeIfPresent(Bool.self, forKey: .includeSpotDensity) ?? false
        self.init(
            grouping: grouping,
            metrics: decodedMetrics,
            includeGeometry: includeGeometry,
            includeSpots: includeSpots,
            includeIntensity: includeIntensity,
            selectedChannelLabels: selectedChannelLabels,
            presetName: presetName,
            includeSpreadMetrics: includeSpreadMetrics,
            includeIntDen: includeIntDen,
            includeSpotDensity: includeSpotDensity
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

    public var displayName: String {
        SummaryConfig.displayPresetName(for: name, metrics: config.effectiveMetrics)
    }

    public var displayDescription: String {
        switch id {
        case "builtin.publication":
            return "N, Mean, SD — standard parametric summary"
        case "builtin.nonParametric":
            return "N, Median, IQR, Min, Max — robust to skewed data"
        case "builtin.qcSpread":
            return "N, Mean, SD, CV%, P10, P90 — dispersion & QC"
        case "builtin.totals":
            return "N, Sum, Mean, Median — counts & totals"
        default:
            return config.effectiveMetrics.map(\.shortLabel).joined(separator: ", ")
        }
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
        let baseName = trimmed.isEmpty ? "Custom Preset" : trimmed
        let collidesWithBuiltIn = builtInPresets.contains {
            $0.name.caseInsensitiveCompare(baseName) == .orderedSame
                || $0.displayName.caseInsensitiveCompare(baseName) == .orderedSame
        }
        let finalName = collidesWithBuiltIn ? "\(baseName) (Custom)" : baseName
        var updatedConfig = config
        updatedConfig.presetName = finalName
        // Strip image-specific channel selections so a preset saved on Image A never poisons Image B.
        updatedConfig.selectedChannelLabels = nil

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
    public static let scalarValueColumnID = "scalar_value"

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

    /// UI display helper rendering empty/NA cells cleanly as `"—"` while keeping raw `cells` CSV/TSV-clean (`""`).
    public func displayValue(at columnIndex: Int, placeholder: String = "—") -> String {
        guard columnIndex >= 0, columnIndex < cells.count else { return placeholder }
        let raw = cells[columnIndex]
        return raw.isEmpty ? placeholder : raw
    }
}

public struct SummaryTableResult: Sendable, Equatable {
    public let title: String
    public let subtitle: String
    public let columns: [SummaryColumn]
    public let rows: [SummaryRow]
    public let effectiveGrouping: SummaryGrouping
    public var notes: [String]

    public init(
        title: String,
        subtitle: String,
        columns: [SummaryColumn],
        rows: [SummaryRow],
        notes: [String] = [],
        effectiveGrouping: SummaryGrouping = .overall
    ) {
        self.title = title
        self.subtitle = subtitle
        self.columns = columns
        self.rows = rows
        self.effectiveGrouping = effectiveGrouping
        self.notes = notes
    }

    /// Inserts thousands separators into raw numeric strings with `>= 5` integer digits (`|v| >= 10,000`)
    /// for clean UI and Markdown readability while keeping raw `row.cells` / CSV / TSV machine-readable.
    public static func formatGroupedNumericString(_ raw: String) -> String {
        guard !raw.isEmpty else { return raw }
        let isNegative = raw.hasPrefix("-")
        let body = isNegative ? raw.dropFirst() : raw[...]
        let dotIdx = body.firstIndex(of: ".")
        let intPart = dotIdx.map { body[..<$0] } ?? body
        guard intPart.count >= 5, intPart.allSatisfy(\.isASCII), intPart.allSatisfy(\.isNumber) else {
            return raw
        }
        let fracPart: Substring
        if let dotIdx {
            let afterDot = body[body.index(after: dotIdx)...]
            guard afterDot.allSatisfy(\.isASCII), afterDot.allSatisfy(\.isNumber) else { return raw }
            fracPart = body[dotIdx...]
        } else {
            fracPart = ""
        }
        var grouped = String()
        grouped.reserveCapacity(raw.count + (intPart.count - 1) / 3)
        if isNegative { grouped.append("-") }
        let totalDigits = intPart.count
        for (offset, ch) in intPart.enumerated() {
            let remaining = totalDigits - offset
            if offset > 0 && remaining % 3 == 0 {
                grouped.append(",")
            }
            grouped.append(ch)
        }
        grouped.append(contentsOf: fracPart)
        return grouped
    }

    /// UI display helper rendering `nil` / empty numeric cells as `"—"` and grouping large numbers (`>= 10,000`)
    /// while preserving raw empty strings and ungrouped numbers in CSV/TSV.
    public func displayCell(for row: SummaryRow, at columnIndex: Int, placeholder: String = "—") -> String {
        let val = row.displayValue(at: columnIndex, placeholder: placeholder)
        guard val != placeholder,
              columnIndex >= 0,
              columnIndex < columns.count,
              columns[columnIndex].isNumeric,
              columns[columnIndex].id != "cell_id" else {
            return val
        }
        return Self.formatGroupedNumericString(val)
    }

    public func formattedDisplayValue(rowIndex: Int, columnIndex: Int, placeholder: String = "—") -> String {
        guard rowIndex >= 0, rowIndex < rows.count else { return placeholder }
        return displayCell(for: rows[rowIndex], at: columnIndex, placeholder: placeholder)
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
                var formattedCells: [String] = []
                formattedCells.reserveCapacity(colCount)
                for idx in 0..<colCount {
                    let raw = idx < row.cells.count ? row.cells[idx] : ""
                    if raw.isEmpty && columns[idx].isNumeric {
                        formattedCells.append("—")
                    } else if columns[idx].isNumeric && columns[idx].id != "cell_id" {
                        formattedCells.append(escMD(Self.formatGroupedNumericString(raw)))
                    } else {
                        formattedCells.append(escMD(raw))
                    }
                }
                tableLines.append("| " + formattedCells.joined(separator: " | ") + " |")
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

    // MARK: - Canonical Normalization Helpers

    internal static func normalizeChannelLabel(_ raw: String, index: Int? = nil, wavelengthNm: Int? = nil) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        if let nm = wavelengthNm, nm > 0 { return "\(nm) nm" }
        if let index { return "Channel \(index + 1)" }
        return "Unassigned"
    }

    internal static func normalizeROIName(_ raw: String, fallbackIndex: Int) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "ROI \(fallbackIndex + 1)" : trimmed
    }

    internal static func normalizeLayerName(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Mask" : trimmed
    }

    // MARK: - Formatting & Row Builders

    internal static func needsScalarValueColumn(
        metrics: [SummaryMetric],
        hasCountScalars: Bool,
        hasRatioScalars: Bool
    ) -> Bool {
        let countUncovered = hasCountScalars && !metrics.contains(.count) && !metrics.contains(.sum)
        let ratioUncovered = hasRatioScalars && !metrics.contains(.mean)
        return countUncovered || ratioUncovered
    }

    internal static func makeColumns(
        groupTitle: String,
        metrics: [SummaryMetric],
        includeValueColumn: Bool = false
    ) -> [SummaryColumn] {
        var cols: [SummaryColumn] = [
            SummaryColumn(id: "group", title: groupTitle, isNumeric: false),
            SummaryColumn(id: "measure", title: "Measure", isNumeric: false),
        ]
        for m in metrics {
            cols.append(SummaryColumn(id: "metric_\(m.columnSuffix)", title: m.shortLabel, isNumeric: true))
        }
        if includeValueColumn {
            cols.append(SummaryColumn(id: SummaryColumn.scalarValueColumnID, title: "Value", isNumeric: true))
        }
        return cols
    }

    internal static func formatStatValue(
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
                if abs(v - v.rounded()) < 1e-9 {
                    return String(format: "%.0f", v)
                }
                return String(format: "%.\(decimals)f", v)
            }
        }
        return String(format: "%.\(decimals)f", v)
    }

    internal static func makeDistributionRow(
        id: String,
        groupLabel: String,
        metricLabel: String,
        values: [Double],
        metrics: [SummaryMetric],
        decimals: Int = 2,
        isIntegerQuantity: Bool = false,
        includeValueColumn: Bool = false
    ) -> SummaryRow {
        let stats = computeStats(values)
        var cells = [groupLabel, metricLabel]
        var sortValues: [Double?] = [nil, nil]
        for m in metrics {
            let v = stats.value(for: m)
            cells.append(formatStatValue(v, metric: m, decimals: decimals, isIntegerQuantity: isIntegerQuantity))
            sortValues.append(v)
        }
        if includeValueColumn {
            cells.append("")
            sortValues.append(nil)
        }
        return SummaryRow(id: id, groupLabel: groupLabel, metricLabel: metricLabel, cells: cells, sortValues: sortValues)
    }

    /// Builds a statistically sound scalar row that NEVER places counts, densities, fractions, or correlation
    /// coefficients into incompatible spread/quantile columns (`SD`, `SEM`, `Median`, `IQR`, `P10`, `P90`, `Min`, `Max`, `CV%`).
    internal static func makeScalarRow(
        id: String,
        groupLabel: String,
        metricLabel: String,
        sampleCount: Int,
        scalarValue: Double,
        metrics: [SummaryMetric],
        decimals: Int = 2,
        kind: SummaryScalarKind = .ratioOrValue,
        includeValueColumn: Bool = false
    ) -> SummaryRow {
        var cells = [groupLabel, metricLabel]
        var sortValues: [Double?] = [nil, nil]

        let hasCountCol = metrics.contains(.count)
        let hasSumCol = metrics.contains(.sum)
        let hasMeanCol = metrics.contains(.mean)
        let finiteScalar: Double? = scalarValue.isFinite ? scalarValue : nil

        switch kind {
        case .count:
            for m in metrics {
                if m == .count || m == .sum {
                    cells.append(String(sampleCount))
                    sortValues.append(Double(sampleCount))
                } else {
                    cells.append("")
                    sortValues.append(nil)
                }
            }
            if includeValueColumn {
                if !hasCountCol && !hasSumCol {
                    cells.append(String(sampleCount))
                    sortValues.append(Double(sampleCount))
                } else {
                    cells.append("")
                    sortValues.append(nil)
                }
            }

        case .ratioOrValue:
            for m in metrics {
                if m == .count {
                    if sampleCount > 0 {
                        cells.append(String(sampleCount))
                        sortValues.append(Double(sampleCount))
                    } else {
                        cells.append("")
                        sortValues.append(nil)
                    }
                } else if m == .mean {
                    if let v = finiteScalar {
                        cells.append(String(format: "%.\(decimals)f", v))
                        sortValues.append(v)
                    } else {
                        cells.append("")
                        sortValues.append(nil)
                    }
                } else {
                    // Strictly nil for SD, SEM, Median, IQR, P10, P90, Min, Max, Sum, CV%
                    cells.append("")
                    sortValues.append(nil)
                }
            }
            if includeValueColumn {
                if !hasMeanCol, let v = finiteScalar {
                    cells.append(String(format: "%.\(decimals)f", v))
                    sortValues.append(v)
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
        case .overall, .byChannel, .byROI, .byFlagStatus, .perROIPivot:
            effectiveGrouping = config.grouping
        case .perMaskLayerPivot, .perMaskObjectPivot:
            effectiveGrouping = .perROIPivot
            notes.append("Grouping '\(config.grouping.rawValue)' is for masks; displaying Per ROI.")
        case .byMaskLayer, .byLayerAndChannel, .bySignalProfile, .byCellMembership:
            effectiveGrouping = .byChannel
            notes.append("Grouping '\(config.grouping.rawValue)' is not applicable to ROIs; displaying By Channel.")
        }

        let groupTitle: String = {
            switch effectiveGrouping {
            case .overall: return "Group"
            case .byChannel: return "Channel"
            case .byROI, .perROIPivot: return "ROI"
            case .byFlagStatus: return "Flag Status"
            default: return "Channel"
            }
        }()
        let columns = makeColumns(groupTitle: groupTitle, metrics: metrics)

        guard !uniqueROIs.isEmpty else {
            notes.append("No ROI measurements available.")
            let emptyCols: [SummaryColumn] = (effectiveGrouping == .perROIPivot)
                ? [SummaryColumn(id: "roi", title: "ROI", isNumeric: false), SummaryColumn(id: "type", title: "Type", isNumeric: false)]
                : columns
            return SummaryTableResult(
                title: "ROI Measurements Summary",
                subtitle: "0 ROIs",
                columns: emptyCols,
                rows: [],
                notes: notes,
                effectiveGrouping: effectiveGrouping
            )
        }

        // Normalize ROI names and channel labels BEFORE applying selectedChannelLabels filtering!
        struct NormalizedROI {
            let result: ROIMeasurementResult
            let name: String
            let channels: [(label: String, stat: ChannelROIMeasurement)]
        }

        var orderedChannelLabels: [String] = []
        var seenChannels = Set<String>()
        var normalizedROIs: [NormalizedROI] = []
        normalizedROIs.reserveCapacity(uniqueROIs.count)

        for (idx, r) in uniqueROIs.enumerated() {
            let cleanName = normalizeROIName(r.roiName, fallbackIndex: idx)
            var cleanChannels: [(label: String, stat: ChannelROIMeasurement)] = []
            cleanChannels.reserveCapacity(r.channels.count)
            for ch in r.channels {
                let normCh = normalizeChannelLabel(ch.channelLabel, index: ch.channelIndex)
                guard config.includesChannel(normCh) else { continue }
                cleanChannels.append((normCh, ch))
                if seenChannels.insert(normCh).inserted {
                    orderedChannelLabels.append(normCh)
                }
            }
            normalizedROIs.append(NormalizedROI(result: r, name: cleanName, channels: cleanChannels))
        }

        let isMultiChannel = orderedChannelLabels.count > 1
        let hasCalibratedArea = uniqueROIs.contains { $0.areaUm2 != nil }
        let hasCalibratedPerim = uniqueROIs.contains { $0.perimeterUm != nil }
        let hasCells = uniqueROIs.contains { $0.cellCount != nil }
        let hasROISpots = uniqueROIs.contains { $0.spotCount != nil }
        let hasAnyFlaggedROI = uniqueROIs.contains { $0.isFlagged || flaggedROIIDs.contains($0.roiID) }

        if effectiveGrouping == .perROIPivot {
            let showMedianCol = metrics.contains(.median)
            let showMinCol = metrics.contains(.min)
            let showMaxCol = metrics.contains(.max)
            let chHasCorrMean = Set(orderedChannelLabels.filter { chLabel in
                normalizedROIs.contains { r in
                    r.channels.contains { $0.label == chLabel && $0.stat.correctedMean != nil }
                }
            })
            let chHasCTCF = Set(orderedChannelLabels.filter { chLabel in
                normalizedROIs.contains { r in
                    r.channels.contains { $0.label == chLabel && $0.stat.ctcf != nil }
                }
            })
            let channelsWithSpots: [String] = {
                guard config.includeSpots, hasROISpots, isMultiChannel else { return [] }
                return orderedChannelLabels.filter { chLabel in
                    normalizedROIs.contains { r in
                        r.channels.contains { $0.label == chLabel && ($0.stat.spotCount ?? 0) > 0 }
                    }
                }
            }()

            var pivotCols: [SummaryColumn] = [
                SummaryColumn(id: "roi", title: "ROI", isNumeric: false),
                SummaryColumn(id: "type", title: "Type", isNumeric: false),
            ]
            if config.includeGeometry {
                if hasCalibratedArea {
                    pivotCols.append(SummaryColumn(id: "area_um2", title: "Area (µm²)", isNumeric: true))
                } else {
                    pivotCols.append(SummaryColumn(id: "pixels", title: "Pixels", isNumeric: true))
                }
                if hasCalibratedPerim {
                    pivotCols.append(SummaryColumn(id: "perim_um", title: "Perim (µm)", isNumeric: true))
                } else {
                    pivotCols.append(SummaryColumn(id: "perim_px", title: "Perim (px)", isNumeric: true))
                }
                if hasCells {
                    pivotCols.append(SummaryColumn(id: "cells", title: "Cells", isNumeric: true))
                }
            }
            if config.includeSpots && hasROISpots {
                pivotCols.append(SummaryColumn(id: "spots", title: "Spots", isNumeric: true))
                if config.includeSpotDensity && hasCalibratedArea {
                    pivotCols.append(SummaryColumn(id: "spot_density", title: "Spots/100µm²", isNumeric: true))
                }
                for (cIdx, chLabel) in channelsWithSpots.enumerated() {
                    pivotCols.append(SummaryColumn(id: "ch_spots_\(cIdx)", title: "\(chLabel) Spots", isNumeric: true))
                }
            }
            if config.includeIntensity {
                for (cIdx, chLabel) in orderedChannelLabels.enumerated() {
                    pivotCols.append(SummaryColumn(id: "ch_\(cIdx)_mean", title: "\(chLabel) Mean", isNumeric: true))
                    if config.includeSpreadMetrics {
                        pivotCols.append(SummaryColumn(id: "ch_\(cIdx)_sd", title: "\(chLabel) SD", isNumeric: true))
                    }
                    if showMedianCol {
                        pivotCols.append(SummaryColumn(id: "ch_\(cIdx)_med", title: "\(chLabel) Med", isNumeric: true))
                    }
                    if showMinCol {
                        pivotCols.append(SummaryColumn(id: "ch_\(cIdx)_min", title: "\(chLabel) Min", isNumeric: true))
                    }
                    if showMaxCol {
                        pivotCols.append(SummaryColumn(id: "ch_\(cIdx)_max", title: "\(chLabel) Max", isNumeric: true))
                    }
                    if config.includeIntDen {
                        pivotCols.append(SummaryColumn(id: "ch_\(cIdx)_intden", title: "\(chLabel) IntDen", isNumeric: true))
                    }
                    if chHasCorrMean.contains(chLabel) {
                        pivotCols.append(SummaryColumn(id: "ch_\(cIdx)_corr_mean", title: "\(chLabel) Corr Mean", isNumeric: true))
                    }
                    if chHasCTCF.contains(chLabel) {
                        pivotCols.append(SummaryColumn(id: "ch_\(cIdx)_ctcf", title: "\(chLabel) CTCF", isNumeric: true))
                    }
                }
            }
            if hasAnyFlaggedROI {
                pivotCols.append(SummaryColumn(id: "flagged", title: "Flagged", isNumeric: false))
            }

            var pivotRows: [SummaryRow] = []
            pivotRows.reserveCapacity(normalizedROIs.count)
            for (rIdx, item) in normalizedROIs.enumerated() {
                let r = item.result
                var cells: [String] = [item.name, r.roiType.displayName]
                var sortValues: [Double?] = [nil, nil]
                cells.reserveCapacity(pivotCols.count)
                sortValues.reserveCapacity(pivotCols.count)

                if config.includeGeometry {
                    if hasCalibratedArea {
                        if let a = r.areaUm2, a.isFinite {
                            cells.append(String(format: "%.2f", a))
                            sortValues.append(a)
                        } else {
                            cells.append("")
                            sortValues.append(nil)
                        }
                    } else {
                        cells.append(String(r.pixelCount))
                        sortValues.append(Double(r.pixelCount))
                    }
                    if hasCalibratedPerim {
                        if let p = r.perimeterUm, p.isFinite {
                            cells.append(String(format: "%.2f", p))
                            sortValues.append(p)
                        } else {
                            cells.append("")
                            sortValues.append(nil)
                        }
                    } else {
                        cells.append(String(format: "%.1f", r.perimeterPx))
                        sortValues.append(r.perimeterPx)
                    }
                    if hasCells {
                        if let c = r.cellCount {
                            cells.append(String(c))
                            sortValues.append(Double(c))
                        } else {
                            cells.append("")
                            sortValues.append(nil)
                        }
                    }
                }

                if config.includeSpots && hasROISpots {
                    if let s = r.spotCount {
                        cells.append(String(s))
                        sortValues.append(Double(s))
                    } else {
                        cells.append("")
                        sortValues.append(nil)
                    }
                    if config.includeSpotDensity && hasCalibratedArea {
                        if let s = r.spotCount, let a = r.areaUm2, a.isFinite, a > 0 {
                            let dens = (Double(s) / a) * 100.0
                            cells.append(String(format: "%.2f", dens))
                            sortValues.append(dens)
                        } else {
                            cells.append("")
                            sortValues.append(nil)
                        }
                    }
                    for chLabel in channelsWithSpots {
                        if let chStat = item.channels.first(where: { $0.label == chLabel })?.stat,
                           let sc = chStat.spotCount {
                            cells.append(String(sc))
                            sortValues.append(Double(sc))
                        } else {
                            cells.append("")
                            sortValues.append(nil)
                        }
                    }
                }

                if config.includeIntensity {
                    for chLabel in orderedChannelLabels {
                        let chStat = item.channels.first(where: { $0.label == chLabel })?.stat
                        if let ch = chStat {
                            cells.append(ch.mean.isFinite ? String(format: "%.2f", ch.mean) : "")
                            sortValues.append(ch.mean.isFinite ? ch.mean : nil)
                            if config.includeSpreadMetrics {
                                cells.append(ch.stdDev.isFinite ? String(format: "%.2f", ch.stdDev) : "")
                                sortValues.append(ch.stdDev.isFinite ? ch.stdDev : nil)
                            }
                            if showMedianCol {
                                cells.append(ch.median.isFinite ? String(format: "%.1f", ch.median) : "")
                                sortValues.append(ch.median.isFinite ? ch.median : nil)
                            }
                            if showMinCol {
                                if ch.minPhysical.isFinite {
                                    let str = abs(ch.minPhysical - Double(ch.minValue)) > 1e-6
                                        ? (abs(ch.minPhysical) > 0 && (abs(ch.minPhysical) < 1e-2 || abs(ch.minPhysical) >= 1e7)
                                            ? String(format: "%.6g", ch.minPhysical)
                                            : String(format: "%.3f", ch.minPhysical))
                                        : String(ch.minValue)
                                    cells.append(str)
                                    sortValues.append(ch.minPhysical)
                                } else {
                                    cells.append(String(ch.minValue))
                                    sortValues.append(Double(ch.minValue))
                                }
                            }
                            if showMaxCol {
                                if ch.maxPhysical.isFinite {
                                    let str = abs(ch.maxPhysical - Double(ch.maxValue)) > 1e-6
                                        ? (abs(ch.maxPhysical) > 0 && (abs(ch.maxPhysical) < 1e-2 || abs(ch.maxPhysical) >= 1e7)
                                            ? String(format: "%.6g", ch.maxPhysical)
                                            : String(format: "%.3f", ch.maxPhysical))
                                        : String(ch.maxValue)
                                    cells.append(str)
                                    sortValues.append(ch.maxPhysical)
                                } else {
                                    cells.append(String(ch.maxValue))
                                    sortValues.append(Double(ch.maxValue))
                                }
                            }
                            if config.includeIntDen {
                                cells.append(ch.intDen.isFinite ? String(format: "%.1f", ch.intDen) : "")
                                sortValues.append(ch.intDen.isFinite ? ch.intDen : nil)
                            }
                            if chHasCorrMean.contains(chLabel) {
                                if let cm = ch.correctedMean, cm.isFinite {
                                    cells.append(String(format: "%.2f", cm))
                                    sortValues.append(cm)
                                } else {
                                    cells.append("")
                                    sortValues.append(nil)
                                }
                            }
                            if chHasCTCF.contains(chLabel) {
                                if let ctcf = ch.ctcf, ctcf.isFinite {
                                    cells.append(String(format: "%.1f", ctcf))
                                    sortValues.append(ctcf)
                                } else {
                                    cells.append("")
                                    sortValues.append(nil)
                                }
                            }
                        } else {
                            cells.append(""); sortValues.append(nil)
                            if config.includeSpreadMetrics { cells.append(""); sortValues.append(nil) }
                            if showMedianCol { cells.append(""); sortValues.append(nil) }
                            if showMinCol { cells.append(""); sortValues.append(nil) }
                            if showMaxCol { cells.append(""); sortValues.append(nil) }
                            if config.includeIntDen { cells.append(""); sortValues.append(nil) }
                            if chHasCorrMean.contains(chLabel) { cells.append(""); sortValues.append(nil) }
                            if chHasCTCF.contains(chLabel) { cells.append(""); sortValues.append(nil) }
                        }
                    }
                }

                if hasAnyFlaggedROI {
                    let flagged = r.isFlagged || flaggedROIIDs.contains(r.roiID)
                    cells.append(flagged ? "Yes" : "")
                    sortValues.append(flagged ? 1.0 : 0.0)
                }

                pivotRows.append(SummaryRow(
                    id: "roi.pivot.\(rIdx).\(r.roiID.uuidString)",
                    groupLabel: item.name,
                    metricLabel: "",
                    cells: cells,
                    sortValues: sortValues
                ))
            }

            let subtitle = "\(uniqueROIs.count) ROI\(uniqueROIs.count == 1 ? "" : "s") · \(orderedChannelLabels.count) ch · Per ROI"
            return SummaryTableResult(
                title: "ROI Measurements Summary",
                subtitle: subtitle,
                columns: pivotCols,
                rows: pivotRows,
                notes: notes,
                effectiveGrouping: .perROIPivot
            )
        }

        var rows: [SummaryRow] = []

        func appendGeometryAndTotalSpots(
            idPrefix: String,
            groupLabel: String,
            subset: [NormalizedROI]
        ) {
            guard !subset.isEmpty else { return }
            if config.includeGeometry {
                if hasCalibratedArea {
                    let areas = subset.compactMap(\.result.areaUm2)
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
                } else {
                    rows.append(makeDistributionRow(
                        id: "\(idPrefix).pixels",
                        groupLabel: groupLabel,
                        metricLabel: "Pixels",
                        values: subset.map { Double($0.result.pixelCount) },
                        metrics: metrics,
                        decimals: 1,
                        isIntegerQuantity: true
                    ))
                }
                if hasCalibratedPerim {
                    let perims = subset.compactMap(\.result.perimeterUm)
                    if !perims.isEmpty {
                        rows.append(makeDistributionRow(
                            id: "\(idPrefix).perim_um",
                            groupLabel: groupLabel,
                            metricLabel: "Perimeter (µm)",
                            values: perims,
                            metrics: metrics,
                            decimals: 2
                        ))
                    }
                } else {
                    rows.append(makeDistributionRow(
                        id: "\(idPrefix).perim_px",
                        groupLabel: groupLabel,
                        metricLabel: "Perimeter (px)",
                        values: subset.map(\.result.perimeterPx),
                        metrics: metrics,
                        decimals: 1
                    ))
                }
                if hasCells {
                    let cells = subset.compactMap { $0.result.cellCount.map(Double.init) }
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
                let totalSpots = subset.compactMap { $0.result.spotCount.map(Double.init) }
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
        }

        func appendChannelIntensityAndSpots(
            idPrefix: String,
            groupLabel: String,
            matching: [(isBackground: Bool, stat: ChannelROIMeasurement)],
            excludeBackgroundForCorrected: Bool = true
        ) {
            guard !matching.isEmpty else { return }
            let stats = matching.map(\.stat)
            if config.includeIntensity {
                rows.append(makeDistributionRow(
                    id: "\(idPrefix).mean",
                    groupLabel: groupLabel,
                    metricLabel: "Mean Intensity",
                    values: stats.map(\.mean),
                    metrics: metrics,
                    decimals: 2
                ))
                rows.append(makeDistributionRow(
                    id: "\(idPrefix).median",
                    groupLabel: groupLabel,
                    metricLabel: "Median Intensity",
                    values: stats.map(\.median),
                    metrics: metrics,
                    decimals: 1
                ))
                rows.append(makeDistributionRow(
                    id: "\(idPrefix).sd",
                    groupLabel: groupLabel,
                    metricLabel: "StdDev Intensity",
                    values: stats.map(\.stdDev),
                    metrics: metrics,
                    decimals: 2
                ))
                rows.append(makeDistributionRow(
                    id: "\(idPrefix).intden",
                    groupLabel: groupLabel,
                    metricLabel: "IntDen",
                    values: stats.map(\.intDen),
                    metrics: metrics,
                    decimals: 1
                ))
                let corrMeans = matching.compactMap { item -> Double? in
                    if excludeBackgroundForCorrected && item.isBackground { return nil }
                    return item.stat.correctedMean
                }
                if !corrMeans.isEmpty {
                    rows.append(makeDistributionRow(
                        id: "\(idPrefix).corr_mean",
                        groupLabel: groupLabel,
                        metricLabel: "Corr Mean",
                        values: corrMeans,
                        metrics: metrics,
                        decimals: 2
                    ))
                }
                let ctcfs = matching.compactMap { item -> Double? in
                    if excludeBackgroundForCorrected && item.isBackground { return nil }
                    return item.stat.ctcf
                }
                if !ctcfs.isEmpty {
                    rows.append(makeDistributionRow(
                        id: "\(idPrefix).ctcf",
                        groupLabel: groupLabel,
                        metricLabel: "CTCF",
                        values: ctcfs,
                        metrics: metrics,
                        decimals: 1
                    ))
                }
            }
            if config.includeSpots {
                let chSpots = stats.compactMap { $0.spotCount.map(Double.init) }
                if !chSpots.isEmpty {
                    rows.append(makeDistributionRow(
                        id: "\(idPrefix).spots",
                        groupLabel: groupLabel,
                        metricLabel: "Channel Spots",
                        values: chSpots,
                        metrics: metrics,
                        decimals: 2,
                        isIntegerQuantity: true
                    ))
                }
            }
        }

        switch effectiveGrouping {
        case .byChannel:
            appendGeometryAndTotalSpots(idPrefix: "roi.dedup", groupLabel: "All ROIs", subset: normalizedROIs)
            for chLabel in orderedChannelLabels {
                let matching = normalizedROIs.flatMap { r in
                    r.channels.filter { $0.label == chLabel }.map { (isBackground: r.result.isBackground, stat: $0.stat) }
                }
                appendChannelIntensityAndSpots(idPrefix: "roi.ch.\(chLabel)", groupLabel: chLabel, matching: matching)
            }

        case .overall:
            appendGeometryAndTotalSpots(idPrefix: "roi.overall", groupLabel: "Overall", subset: normalizedROIs)
            for chLabel in orderedChannelLabels {
                let matching = normalizedROIs.flatMap { r in
                    r.channels.filter { $0.label == chLabel }.map { (isBackground: r.result.isBackground, stat: $0.stat) }
                }
                let chGroup = isMultiChannel ? "Overall · \(chLabel)" : "Overall"
                appendChannelIntensityAndSpots(idPrefix: "roi.overall.\(chLabel)", groupLabel: chGroup, matching: matching)
            }
            if isMultiChannel && config.includeIntensity {
                notes.append("Intensity metrics stratified per channel under Overall to avoid pooling across wavelengths.")
            }

        case .byROI:
            for (rIdx, r) in normalizedROIs.enumerated() {
                let prefix = "roi.\(rIdx)"
                appendGeometryAndTotalSpots(idPrefix: prefix, groupLabel: r.name, subset: [r])
                for ch in r.channels {
                    let chGroup = isMultiChannel ? "\(r.name) · \(ch.label)" : r.name
                    appendChannelIntensityAndSpots(
                        idPrefix: "\(prefix).\(ch.label)",
                        groupLabel: chGroup,
                        matching: [(isBackground: r.result.isBackground, stat: ch.stat)],
                        excludeBackgroundForCorrected: false
                    )
                }
            }

        case .byFlagStatus:
            let activeROIs = normalizedROIs.filter { !($0.result.isFlagged || flaggedROIIDs.contains($0.result.roiID)) }
            let flaggedROIs = normalizedROIs.filter { $0.result.isFlagged || flaggedROIIDs.contains($0.result.roiID) }

            for (idPrefix, flagLabel, subset) in [
                ("roi.flag.active", "Active", activeROIs),
                ("roi.flag.flagged", "Flagged", flaggedROIs),
            ] {
                guard !subset.isEmpty else { continue }
                appendGeometryAndTotalSpots(idPrefix: idPrefix, groupLabel: flagLabel, subset: subset)
                for chLabel in orderedChannelLabels {
                    let matching = subset.flatMap { r in
                        r.channels.filter { $0.label == chLabel }.map { (isBackground: r.result.isBackground, stat: $0.stat) }
                    }
                    let chGroup = isMultiChannel ? "\(flagLabel) · \(chLabel)" : flagLabel
                    appendChannelIntensityAndSpots(idPrefix: "\(idPrefix).\(chLabel)", groupLabel: chGroup, matching: matching)
                }
            }
            if flaggedROIs.isEmpty {
                notes.append("0 flagged ROIs in current selection.")
            }

        default:
            break
        }

        notes.append("ROI geometry (Area, Pixels, Perimeter, Mask Cells, ROI Total Spots) deduplicated to \(uniqueROIs.count) unique ROI\(uniqueROIs.count == 1 ? "" : "s").")
        let subtitle = "\(uniqueROIs.count) ROI\(uniqueROIs.count == 1 ? "" : "s") · \(orderedChannelLabels.count) ch · \(effectiveGrouping.rawValue)"
        return SummaryTableResult(
            title: "ROI Measurements Summary",
            subtitle: subtitle,
            columns: columns,
            rows: rows,
            notes: notes,
            effectiveGrouping: effectiveGrouping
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

        // Normalize channel labels before applying selectedChannelLabels filter
        var orderedChannelLabels: [String] = []
        var seenCh = Set<String>()
        for s in allSummaries {
            for (idx, rawLbl) in s.channelLabels.enumerated() {
                let lbl = normalizeChannelLabel(rawLbl, index: idx)
                if config.includesChannel(lbl), seenCh.insert(lbl).inserted {
                    orderedChannelLabels.append(lbl)
                }
            }
            for obj in s.objects {
                for ch in obj.channels {
                    let lbl = normalizeChannelLabel(ch.channelLabel, index: ch.channelIndex)
                    if config.includesChannel(lbl), seenCh.insert(lbl).inserted {
                        orderedChannelLabels.append(lbl)
                    }
                }
            }
        }

        // Preserve encounter order of distinct normalized mask layers
        var distinctLayers: [String] = []
        var seenLayers = Set<String>()
        for obj in allObjects {
            let lName = normalizeLayerName(obj.layerName)
            if seenLayers.insert(lName).inserted {
                distinctLayers.append(lName)
            }
        }
        let isMultiLayer = distinctLayers.count > 1
        let isMultiChannel = orderedChannelLabels.count > 1

        let effectiveGrouping: SummaryGrouping
        switch config.grouping {
        case .overall:
            if isMultiLayer {
                effectiveGrouping = .byLayerAndChannel
                notes.append("Multiple mask layers present (\(distinctLayers.joined(separator: ", "))); stratified by Layer × Channel to prevent pooling.")
            } else {
                effectiveGrouping = .overall
            }
        case .byChannel:
            if isMultiLayer {
                effectiveGrouping = .byLayerAndChannel
                notes.append("Multiple mask layers present (\(distinctLayers.joined(separator: ", "))); stratified by Layer × Channel to prevent pooling.")
            } else {
                effectiveGrouping = .byChannel
            }
        case .byLayerAndChannel:
            effectiveGrouping = .byLayerAndChannel
        case .byROI, .byFlagStatus, .byMaskLayer, .bySignalProfile, .perMaskLayerPivot, .perMaskObjectPivot:
            effectiveGrouping = config.grouping
        case .perROIPivot:
            effectiveGrouping = .perMaskLayerPivot
            notes.append("Grouping 'Per ROI' is for ROIs; displaying Per Mask Layer.")
        case .byCellMembership:
            effectiveGrouping = isMultiLayer ? .byLayerAndChannel : .byChannel
            notes.append("Grouping '\(config.grouping.rawValue)' is only applicable to spot detections; displaying \(effectiveGrouping.rawValue).")
        }

        let groupTitle: String = {
            switch effectiveGrouping {
            case .overall: return "Group"
            case .byChannel: return "Channel"
            case .byROI: return "ROI"
            case .byFlagStatus: return "Flag Status"
            case .byMaskLayer, .perMaskLayerPivot: return "Mask Layer"
            case .byLayerAndChannel: return "Layer · Channel"
            case .bySignalProfile: return "Signal Profile"
            case .byCellMembership: return "Channel"
            case .perMaskObjectPivot: return "Cell ID"
            case .perROIPivot: return "ROI"
            }
        }()
        let columns = makeColumns(groupTitle: groupTitle, metrics: metrics)

        guard !allObjects.isEmpty else {
            notes.append("No mask objects available to summarize.")
            let emptyCols: [SummaryColumn] = {
                switch effectiveGrouping {
                case .perMaskLayerPivot:
                    return [SummaryColumn(id: "layer", title: "Mask Layer", isNumeric: false), SummaryColumn(id: "objects", title: "Objects", isNumeric: true)]
                case .perMaskObjectPivot:
                    return [SummaryColumn(id: "cell_id", title: "Cell ID", isNumeric: true)]
                default:
                    return columns
                }
            }()
            return SummaryTableResult(
                title: "Mask Object Summary",
                subtitle: "0 objects",
                columns: emptyCols,
                rows: [],
                notes: notes,
                effectiveGrouping: effectiveGrouping
            )
        }

        let hasCalibratedArea = allObjects.contains { $0.areaUm2 != nil }
        let hasAnyMaskSpots = allObjects.contains { $0.spotCount != nil }
        let hasAnyFlaggedMask = allObjects.contains(where: \.isFlagged)
        let maskChHasCorrMean = Set(orderedChannelLabels.filter { chLabel in
            allObjects.contains { obj in
                obj.channels.contains {
                    normalizeChannelLabel($0.channelLabel, index: $0.channelIndex) == chLabel
                        && $0.correctedMean != nil
                }
            }
        })
        let maskChHasCTCF = Set(orderedChannelLabels.filter { chLabel in
            allObjects.contains { obj in
                obj.channels.contains {
                    normalizeChannelLabel($0.channelLabel, index: $0.channelIndex) == chLabel
                        && $0.ctcf != nil
                }
            }
        })

        if effectiveGrouping == .perMaskLayerPivot {
            let showMedianCol = metrics.contains(.median)
            var pivotCols: [SummaryColumn] = [
                SummaryColumn(id: "layer", title: "Mask Layer", isNumeric: false),
                SummaryColumn(id: "objects", title: "Objects", isNumeric: true),
            ]
            if config.includeGeometry {
                if hasCalibratedArea {
                    pivotCols.append(SummaryColumn(id: "total_area_um2", title: "Total Area (µm²)", isNumeric: true))
                    pivotCols.append(SummaryColumn(id: "mean_area_um2", title: "Mean Area (µm²)", isNumeric: true))
                    if config.includeSpreadMetrics {
                        pivotCols.append(SummaryColumn(id: "sd_area_um2", title: "SD Area", isNumeric: true))
                    }
                    if showMedianCol {
                        pivotCols.append(SummaryColumn(id: "med_area_um2", title: "Med Area", isNumeric: true))
                    }
                } else {
                    pivotCols.append(SummaryColumn(id: "total_area_px", title: "Total Area (px)", isNumeric: true))
                    pivotCols.append(SummaryColumn(id: "mean_area_px", title: "Mean Area (px)", isNumeric: true))
                    if config.includeSpreadMetrics {
                        pivotCols.append(SummaryColumn(id: "sd_area_px", title: "SD Area (px)", isNumeric: true))
                    }
                }
                pivotCols.append(SummaryColumn(id: "mean_circ", title: "Mean Circ", isNumeric: true))
            }
            if config.includeSpots && hasAnyMaskSpots {
                pivotCols.append(SummaryColumn(id: "total_spots", title: "Total Spots", isNumeric: true))
                pivotCols.append(SummaryColumn(id: "mean_spots", title: "Spots/Cell", isNumeric: true))
                pivotCols.append(SummaryColumn(id: "pct_pos_cells", title: "% Cells w/ Spots", isNumeric: true))
                if config.includeSpotDensity && hasCalibratedArea {
                    pivotCols.append(SummaryColumn(id: "spot_density", title: "Spots/100µm²", isNumeric: true))
                }
            }
            if config.includeIntensity {
                for (cIdx, chLabel) in orderedChannelLabels.enumerated() {
                    pivotCols.append(SummaryColumn(id: "ch_\(cIdx)_mean", title: "\(chLabel) Mean", isNumeric: true))
                    if config.includeSpreadMetrics {
                        pivotCols.append(SummaryColumn(id: "ch_\(cIdx)_sd", title: "\(chLabel) SD", isNumeric: true))
                    }
                    if showMedianCol {
                        pivotCols.append(SummaryColumn(id: "ch_\(cIdx)_med", title: "\(chLabel) Med", isNumeric: true))
                    }
                    if config.includeIntDen {
                        pivotCols.append(SummaryColumn(id: "ch_\(cIdx)_intden", title: "\(chLabel) IntDen", isNumeric: true))
                    }
                    if maskChHasCorrMean.contains(chLabel) {
                        pivotCols.append(SummaryColumn(id: "ch_\(cIdx)_corr_mean", title: "\(chLabel) Corr Mean", isNumeric: true))
                    }
                    if maskChHasCTCF.contains(chLabel) {
                        pivotCols.append(SummaryColumn(id: "ch_\(cIdx)_ctcf", title: "\(chLabel) CTCF", isNumeric: true))
                    }
                }
            }
            if hasAnyFlaggedMask {
                pivotCols.append(SummaryColumn(id: "flagged", title: "Flagged", isNumeric: true))
            }

            var byLayer: [String: [MaskObjectStat]] = [:]
            for obj in allObjects {
                byLayer[normalizeLayerName(obj.layerName), default: []].append(obj)
            }

            var pivotRows: [SummaryRow] = []
            pivotRows.reserveCapacity(distinctLayers.count)
            for (lIdx, lName) in distinctLayers.enumerated() {
                let sub = byLayer[lName] ?? []
                guard !sub.isEmpty else { continue }
                var cells: [String] = [lName, String(sub.count)]
                var sortValues: [Double?] = [nil, Double(sub.count)]
                cells.reserveCapacity(pivotCols.count)
                sortValues.reserveCapacity(pivotCols.count)

                let areaUmValues = sub.compactMap(\.areaUm2)
                if config.includeGeometry {
                    if hasCalibratedArea {
                        let aStats = computeStats(areaUmValues)
                        if let tot = aStats.sum {
                            cells.append(String(format: "%.2f", tot)); sortValues.append(tot)
                        } else {
                            cells.append(""); sortValues.append(nil)
                        }
                        if let mean = aStats.mean {
                            cells.append(String(format: "%.2f", mean)); sortValues.append(mean)
                        } else {
                            cells.append(""); sortValues.append(nil)
                        }
                        if config.includeSpreadMetrics {
                            if let sd = aStats.stdDev {
                                cells.append(String(format: "%.2f", sd)); sortValues.append(sd)
                            } else {
                                cells.append(""); sortValues.append(nil)
                            }
                        }
                        if showMedianCol {
                            if let med = aStats.median {
                                cells.append(String(format: "%.2f", med)); sortValues.append(med)
                            } else {
                                cells.append(""); sortValues.append(nil)
                            }
                        }
                    } else {
                        let pxStats = computeStats(sub.map { Double($0.areaPx) })
                        if let tot = pxStats.sum {
                            cells.append(String(format: "%.0f", tot)); sortValues.append(tot)
                        } else {
                            cells.append(""); sortValues.append(nil)
                        }
                        if let mean = pxStats.mean {
                            cells.append(String(format: "%.1f", mean)); sortValues.append(mean)
                        } else {
                            cells.append(""); sortValues.append(nil)
                        }
                        if config.includeSpreadMetrics {
                            if let sd = pxStats.stdDev {
                                cells.append(String(format: "%.1f", sd)); sortValues.append(sd)
                            } else {
                                cells.append(""); sortValues.append(nil)
                            }
                        }
                    }
                    let circStats = computeStats(sub.map(\.circularity))
                    if let mc = circStats.mean {
                        cells.append(String(format: "%.3f", mc)); sortValues.append(mc)
                    } else {
                        cells.append(""); sortValues.append(nil)
                    }
                }

                if config.includeSpots && hasAnyMaskSpots {
                    let spotCounts = sub.compactMap(\.spotCount)
                    if !spotCounts.isEmpty {
                        let totalSpots = spotCounts.reduce(0, +)
                        let meanSpots = Double(totalSpots) / Double(spotCounts.count)
                        let posCells = spotCounts.filter { $0 > 0 }.count
                        let pctPos = (Double(posCells) / Double(spotCounts.count)) * 100.0
                        cells.append(String(totalSpots)); sortValues.append(Double(totalSpots))
                        cells.append(String(format: "%.2f", meanSpots)); sortValues.append(meanSpots)
                        cells.append(String(format: "%.1f", pctPos)); sortValues.append(pctPos)
                        if config.includeSpotDensity && hasCalibratedArea {
                            // Sum spots and calibrated area strictly over objects with non-nil spot counts.
                            var measuredSpots = 0
                            var measuredArea = 0.0
                            for obj in sub {
                                guard let sc = obj.spotCount, let area = obj.areaUm2, area.isFinite, area > 0 else { continue }
                                measuredSpots += sc
                                measuredArea += area
                            }
                            if measuredArea > 0 {
                                let dens = (Double(measuredSpots) / measuredArea) * 100.0
                                cells.append(String(format: "%.2f", dens)); sortValues.append(dens)
                            } else {
                                cells.append(""); sortValues.append(nil)
                            }
                        }
                    } else {
                        cells.append(""); sortValues.append(nil)
                        cells.append(""); sortValues.append(nil)
                        cells.append(""); sortValues.append(nil)
                        if config.includeSpotDensity && hasCalibratedArea {
                            cells.append(""); sortValues.append(nil)
                        }
                    }
                }

                if config.includeIntensity {
                    for chLabel in orderedChannelLabels {
                        let chStats = sub.flatMap { obj in
                            obj.channels.filter { normalizeChannelLabel($0.channelLabel, index: $0.channelIndex) == chLabel }
                        }
                        if !chStats.isEmpty {
                            let meanStats = computeStats(chStats.map(\.mean))
                            if let m = meanStats.mean {
                                cells.append(String(format: "%.2f", m)); sortValues.append(m)
                            } else {
                                cells.append(""); sortValues.append(nil)
                            }
                            if config.includeSpreadMetrics {
                                if let sd = meanStats.stdDev {
                                    cells.append(String(format: "%.2f", sd)); sortValues.append(sd)
                                } else {
                                    cells.append(""); sortValues.append(nil)
                                }
                            }
                            if showMedianCol {
                                if let med = meanStats.median {
                                    cells.append(String(format: "%.1f", med)); sortValues.append(med)
                                } else {
                                    cells.append(""); sortValues.append(nil)
                                }
                            }
                            if config.includeIntDen {
                                let intDenStats = computeStats(chStats.map(\.intDen))
                                if let mID = intDenStats.mean {
                                    cells.append(String(format: "%.1f", mID)); sortValues.append(mID)
                                } else {
                                    cells.append(""); sortValues.append(nil)
                                }
                            }
                            if maskChHasCorrMean.contains(chLabel) {
                                let corrStats = computeStats(chStats.compactMap(\.correctedMean))
                                if let mCM = corrStats.mean {
                                    cells.append(String(format: "%.2f", mCM)); sortValues.append(mCM)
                                } else {
                                    cells.append(""); sortValues.append(nil)
                                }
                            }
                            if maskChHasCTCF.contains(chLabel) {
                                let ctcfStats = computeStats(chStats.compactMap(\.ctcf))
                                if let mCTCF = ctcfStats.mean {
                                    cells.append(String(format: "%.1f", mCTCF)); sortValues.append(mCTCF)
                                } else {
                                    cells.append(""); sortValues.append(nil)
                                }
                            }
                        } else {
                            cells.append(""); sortValues.append(nil)
                            if config.includeSpreadMetrics { cells.append(""); sortValues.append(nil) }
                            if showMedianCol { cells.append(""); sortValues.append(nil) }
                            if config.includeIntDen { cells.append(""); sortValues.append(nil) }
                            if maskChHasCorrMean.contains(chLabel) { cells.append(""); sortValues.append(nil) }
                            if maskChHasCTCF.contains(chLabel) { cells.append(""); sortValues.append(nil) }
                        }
                    }
                }

                if hasAnyFlaggedMask {
                    let flaggedCount = sub.filter(\.isFlagged).count
                    cells.append(String(flaggedCount))
                    sortValues.append(Double(flaggedCount))
                }

                pivotRows.append(SummaryRow(
                    id: "mask.layer.pivot.\(lIdx).\(lName)",
                    groupLabel: lName,
                    metricLabel: "",
                    cells: cells,
                    sortValues: sortValues
                ))
            }

            let subtitle = "\(distinctLayers.count) layer\(distinctLayers.count == 1 ? "" : "s") · \(allObjects.count) object\(allObjects.count == 1 ? "" : "s") · Per Mask Layer"
            return SummaryTableResult(
                title: "Mask Object Summary",
                subtitle: subtitle,
                columns: pivotCols,
                rows: pivotRows,
                notes: notes,
                effectiveGrouping: .perMaskLayerPivot
            )
        }

        if effectiveGrouping == .perMaskObjectPivot {
            let showMedianCol = metrics.contains(.median)
            let showMinCol = metrics.contains(.min)
            let showMaxCol = metrics.contains(.max)
            let hasAnyROIName = allObjects.contains { ($0.roiName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false) }
            let hasCellTable = (cellTable != nil)
            let channelsWithSpots: [String] = {
                guard config.includeSpots, hasAnyMaskSpots, isMultiChannel else { return [] }
                return orderedChannelLabels.filter { chLabel in
                    allObjects.contains { obj in
                        obj.channels.contains {
                            normalizeChannelLabel($0.channelLabel, index: $0.channelIndex) == chLabel
                                && ($0.spotCount ?? 0) > 0
                        }
                    }
                }
            }()

            var pivotCols: [SummaryColumn] = []
            if isMultiLayer {
                pivotCols.append(SummaryColumn(id: "layer", title: "Mask Layer", isNumeric: false))
            }
            pivotCols.append(SummaryColumn(id: "cell_id", title: "Cell ID", isNumeric: true))
            if hasAnyROIName {
                pivotCols.append(SummaryColumn(id: "roi", title: "ROI", isNumeric: false))
            }
            if hasCellTable {
                pivotCols.append(SummaryColumn(id: "profile", title: "Profile", isNumeric: false))
            }
            if config.includeGeometry {
                if hasCalibratedArea {
                    pivotCols.append(SummaryColumn(id: "area_um2", title: "Area (µm²)", isNumeric: true))
                } else {
                    pivotCols.append(SummaryColumn(id: "area_px", title: "Area (px)", isNumeric: true))
                }
                pivotCols.append(SummaryColumn(id: "circ", title: "Circ", isNumeric: true))
            }
            if config.includeSpots && hasAnyMaskSpots {
                pivotCols.append(SummaryColumn(id: "spots", title: "Spots", isNumeric: true))
                if config.includeSpotDensity && hasCalibratedArea {
                    pivotCols.append(SummaryColumn(id: "spot_density", title: "Spots/100µm²", isNumeric: true))
                }
                for (cIdx, chLabel) in channelsWithSpots.enumerated() {
                    pivotCols.append(SummaryColumn(id: "ch_spots_\(cIdx)", title: "\(chLabel) Spots", isNumeric: true))
                }
            }
            if config.includeIntensity {
                for (cIdx, chLabel) in orderedChannelLabels.enumerated() {
                    pivotCols.append(SummaryColumn(id: "ch_\(cIdx)_mean", title: "\(chLabel) Mean", isNumeric: true))
                    if config.includeSpreadMetrics {
                        pivotCols.append(SummaryColumn(id: "ch_\(cIdx)_sd", title: "\(chLabel) SD", isNumeric: true))
                    }
                    if showMedianCol {
                        pivotCols.append(SummaryColumn(id: "ch_\(cIdx)_med", title: "\(chLabel) Med", isNumeric: true))
                    }
                    if showMinCol {
                        pivotCols.append(SummaryColumn(id: "ch_\(cIdx)_min", title: "\(chLabel) Min", isNumeric: true))
                    }
                    if showMaxCol {
                        pivotCols.append(SummaryColumn(id: "ch_\(cIdx)_max", title: "\(chLabel) Max", isNumeric: true))
                    }
                    if config.includeIntDen {
                        pivotCols.append(SummaryColumn(id: "ch_\(cIdx)_intden", title: "\(chLabel) IntDen", isNumeric: true))
                    }
                    if maskChHasCorrMean.contains(chLabel) {
                        pivotCols.append(SummaryColumn(id: "ch_\(cIdx)_corr_mean", title: "\(chLabel) Corr Mean", isNumeric: true))
                    }
                    if maskChHasCTCF.contains(chLabel) {
                        pivotCols.append(SummaryColumn(id: "ch_\(cIdx)_ctcf", title: "\(chLabel) CTCF", isNumeric: true))
                    }
                }
            }
            if hasAnyFlaggedMask {
                pivotCols.append(SummaryColumn(id: "flagged", title: "Flagged", isNumeric: false))
            }

            var pivotRows: [SummaryRow] = []
            pivotRows.reserveCapacity(allObjects.count)
            for (objIdx, obj) in allObjects.enumerated() {
                let lName = normalizeLayerName(obj.layerName)
                var cells: [String] = []
                var sortValues: [Double?] = []
                cells.reserveCapacity(pivotCols.count)
                sortValues.reserveCapacity(pivotCols.count)

                if isMultiLayer {
                    cells.append(lName); sortValues.append(nil)
                }
                cells.append(String(obj.id)); sortValues.append(Double(obj.id))
                if hasAnyROIName {
                    let roiTrimmed = obj.roiName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    cells.append(roiTrimmed.isEmpty ? "Full Image" : roiTrimmed)
                    sortValues.append(nil)
                }
                if hasCellTable {
                    let prof = cellTable?[obj.id]?.signalProfile?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    cells.append(prof.isEmpty ? "Unclassified" : prof)
                    sortValues.append(nil)
                }
                if config.includeGeometry {
                    if hasCalibratedArea {
                        if let a = obj.areaUm2, a.isFinite {
                            cells.append(String(format: "%.2f", a)); sortValues.append(a)
                        } else {
                            cells.append(""); sortValues.append(nil)
                        }
                    } else {
                        cells.append(String(obj.areaPx)); sortValues.append(Double(obj.areaPx))
                    }
                    cells.append(obj.circularity.isFinite ? String(format: "%.3f", obj.circularity) : "")
                    sortValues.append(obj.circularity.isFinite ? obj.circularity : nil)
                }
                if config.includeSpots && hasAnyMaskSpots {
                    if let s = obj.spotCount {
                        cells.append(String(s)); sortValues.append(Double(s))
                    } else {
                        cells.append(""); sortValues.append(nil)
                    }
                    if config.includeSpotDensity && hasCalibratedArea {
                        if let s = obj.spotCount, let a = obj.areaUm2, a.isFinite, a > 0 {
                            let dens = (Double(s) / a) * 100.0
                            cells.append(String(format: "%.2f", dens)); sortValues.append(dens)
                        } else {
                            cells.append(""); sortValues.append(nil)
                        }
                    }
                    for chLabel in channelsWithSpots {
                        let sc = obj.channels.first(where: {
                            normalizeChannelLabel($0.channelLabel, index: $0.channelIndex) == chLabel
                        })?.spotCount
                        if let sc {
                            cells.append(String(sc)); sortValues.append(Double(sc))
                        } else {
                            cells.append(""); sortValues.append(nil)
                        }
                    }
                }
                if config.includeIntensity {
                    for chLabel in orderedChannelLabels {
                        let chStat = obj.channels.first(where: {
                            normalizeChannelLabel($0.channelLabel, index: $0.channelIndex) == chLabel
                        })
                        if let ch = chStat {
                            cells.append(ch.mean.isFinite ? String(format: "%.2f", ch.mean) : "")
                            sortValues.append(ch.mean.isFinite ? ch.mean : nil)
                            if config.includeSpreadMetrics {
                                cells.append(ch.stdDev.isFinite ? String(format: "%.2f", ch.stdDev) : "")
                                sortValues.append(ch.stdDev.isFinite ? ch.stdDev : nil)
                            }
                            if showMedianCol {
                                cells.append(ch.median.isFinite ? String(format: "%.1f", ch.median) : "")
                                sortValues.append(ch.median.isFinite ? ch.median : nil)
                            }
                            if showMinCol {
                                if ch.minPhysical.isFinite {
                                    let str = abs(ch.minPhysical - Double(ch.minValue)) > 1e-6
                                        ? (abs(ch.minPhysical) > 0 && (abs(ch.minPhysical) < 1e-2 || abs(ch.minPhysical) >= 1e7)
                                            ? String(format: "%.6g", ch.minPhysical)
                                            : String(format: "%.3f", ch.minPhysical))
                                        : String(ch.minValue)
                                    cells.append(str)
                                    sortValues.append(ch.minPhysical)
                                } else {
                                    cells.append(String(ch.minValue))
                                    sortValues.append(Double(ch.minValue))
                                }
                            }
                            if showMaxCol {
                                if ch.maxPhysical.isFinite {
                                    let str = abs(ch.maxPhysical - Double(ch.maxValue)) > 1e-6
                                        ? (abs(ch.maxPhysical) > 0 && (abs(ch.maxPhysical) < 1e-2 || abs(ch.maxPhysical) >= 1e7)
                                            ? String(format: "%.6g", ch.maxPhysical)
                                            : String(format: "%.3f", ch.maxPhysical))
                                        : String(ch.maxValue)
                                    cells.append(str)
                                    sortValues.append(ch.maxPhysical)
                                } else {
                                    cells.append(String(ch.maxValue))
                                    sortValues.append(Double(ch.maxValue))
                                }
                            }
                            if config.includeIntDen {
                                cells.append(ch.intDen.isFinite ? String(format: "%.1f", ch.intDen) : "")
                                sortValues.append(ch.intDen.isFinite ? ch.intDen : nil)
                            }
                            if maskChHasCorrMean.contains(chLabel) {
                                if let cm = ch.correctedMean, cm.isFinite {
                                    cells.append(String(format: "%.2f", cm))
                                    sortValues.append(cm)
                                } else {
                                    cells.append("")
                                    sortValues.append(nil)
                                }
                            }
                            if maskChHasCTCF.contains(chLabel) {
                                if let ctcf = ch.ctcf, ctcf.isFinite {
                                    cells.append(String(format: "%.1f", ctcf))
                                    sortValues.append(ctcf)
                                } else {
                                    cells.append("")
                                    sortValues.append(nil)
                                }
                            }
                        } else {
                            cells.append(""); sortValues.append(nil)
                            if config.includeSpreadMetrics { cells.append(""); sortValues.append(nil) }
                            if showMedianCol { cells.append(""); sortValues.append(nil) }
                            if showMinCol { cells.append(""); sortValues.append(nil) }
                            if showMaxCol { cells.append(""); sortValues.append(nil) }
                            if config.includeIntDen { cells.append(""); sortValues.append(nil) }
                            if maskChHasCorrMean.contains(chLabel) { cells.append(""); sortValues.append(nil) }
                            if maskChHasCTCF.contains(chLabel) { cells.append(""); sortValues.append(nil) }
                        }
                    }
                }
                if hasAnyFlaggedMask {
                    cells.append(obj.isFlagged ? "Yes" : "")
                    sortValues.append(obj.isFlagged ? 1.0 : 0.0)
                }

                let groupLbl = isMultiLayer ? "\(lName) #\(obj.id)" : "Cell #\(obj.id)"
                pivotRows.append(SummaryRow(
                    id: "mask.obj.pivot.\(objIdx).\(lName).\(obj.id)",
                    groupLabel: groupLbl,
                    metricLabel: "",
                    cells: cells,
                    sortValues: sortValues
                ))
            }

            let subtitle = "\(allObjects.count) cell\(allObjects.count == 1 ? "" : "s") · \(distinctLayers.count) layer\(distinctLayers.count == 1 ? "" : "s") · Per Mask Cell"
            return SummaryTableResult(
                title: "Mask Object Summary",
                subtitle: subtitle,
                columns: pivotCols,
                rows: pivotRows,
                notes: notes,
                effectiveGrouping: .perMaskObjectPivot
            )
        }

        var rows: [SummaryRow] = []

        func appendGeometryAndTotalSpots(
            idPrefix: String,
            groupLabel: String,
            objects: [MaskObjectStat]
        ) {
            guard !objects.isEmpty else { return }
            if config.includeGeometry {
                if hasCalibratedArea {
                    let areas = objects.compactMap(\.areaUm2)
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
        }

        func appendChannelStats(
            idPrefix: String,
            groupLabel: String,
            objects: [MaskObjectStat],
            chLabel: String
        ) {
            let chStats = objects.flatMap { obj in
                obj.channels.filter { normalizeChannelLabel($0.channelLabel, index: $0.channelIndex) == chLabel }
            }
            guard !chStats.isEmpty else { return }
            if config.includeIntensity {
                rows.append(makeDistributionRow(
                    id: "\(idPrefix).mean",
                    groupLabel: groupLabel,
                    metricLabel: "Mean Intensity",
                    values: chStats.map(\.mean),
                    metrics: metrics,
                    decimals: 2
                ))
                rows.append(makeDistributionRow(
                    id: "\(idPrefix).median",
                    groupLabel: groupLabel,
                    metricLabel: "Median Intensity",
                    values: chStats.map(\.median),
                    metrics: metrics,
                    decimals: 1
                ))
                rows.append(makeDistributionRow(
                    id: "\(idPrefix).sd",
                    groupLabel: groupLabel,
                    metricLabel: "StdDev Intensity",
                    values: chStats.map(\.stdDev),
                    metrics: metrics,
                    decimals: 2
                ))
                rows.append(makeDistributionRow(
                    id: "\(idPrefix).intden",
                    groupLabel: groupLabel,
                    metricLabel: "IntDen",
                    values: chStats.map(\.intDen),
                    metrics: metrics,
                    decimals: 1
                ))
                let corrMeans = chStats.compactMap(\.correctedMean)
                if !corrMeans.isEmpty {
                    rows.append(makeDistributionRow(
                        id: "\(idPrefix).corr_mean",
                        groupLabel: groupLabel,
                        metricLabel: "Corr Mean",
                        values: corrMeans,
                        metrics: metrics,
                        decimals: 2
                    ))
                }
                let ctcfs = chStats.compactMap(\.ctcf)
                if !ctcfs.isEmpty {
                    rows.append(makeDistributionRow(
                        id: "\(idPrefix).ctcf",
                        groupLabel: groupLabel,
                        metricLabel: "CTCF",
                        values: ctcfs,
                        metrics: metrics,
                        decimals: 1
                    ))
                }
            }
            if config.includeSpots {
                let chSpots = chStats.compactMap { $0.spotCount.map(Double.init) }
                if !chSpots.isEmpty {
                    rows.append(makeDistributionRow(
                        id: "\(idPrefix).spots",
                        groupLabel: groupLabel,
                        metricLabel: "Channel Spots",
                        values: chSpots,
                        metrics: metrics,
                        decimals: 2,
                        isIntegerQuantity: true
                    ))
                }
            }
        }

        /// Appends a primary group (e.g. an ROI, Flag Status, or Signal Profile), automatically stratifying
        /// across mask layers when multiple layers exist and across channels when multiple channels exist.
        func appendStratifiedGroup(
            idPrefix: String,
            baseLabel: String,
            objects: [MaskObjectStat]
        ) {
            guard !objects.isEmpty else { return }
            if isMultiLayer {
                var layerOrder: [String] = []
                var byLayer: [String: [MaskObjectStat]] = [:]
                for obj in objects {
                    let lName = normalizeLayerName(obj.layerName)
                    if byLayer[lName] == nil { layerOrder.append(lName) }
                    byLayer[lName, default: []].append(obj)
                }
                for (lIdx, lName) in layerOrder.enumerated() {
                    let sub = byLayer[lName] ?? []
                    let geomLabel = "\(baseLabel) · \(lName)"
                    appendGeometryAndTotalSpots(idPrefix: "\(idPrefix).l\(lIdx)", groupLabel: geomLabel, objects: sub)
                    for chLabel in orderedChannelLabels {
                        let chGroup = isMultiChannel ? "\(baseLabel) · \(lName) · \(chLabel)" : geomLabel
                        appendChannelStats(idPrefix: "\(idPrefix).l\(lIdx).\(chLabel)", groupLabel: chGroup, objects: sub, chLabel: chLabel)
                    }
                }
            } else {
                appendGeometryAndTotalSpots(idPrefix: idPrefix, groupLabel: baseLabel, objects: objects)
                for chLabel in orderedChannelLabels {
                    let chGroup = isMultiChannel ? "\(baseLabel) · \(chLabel)" : baseLabel
                    appendChannelStats(idPrefix: "\(idPrefix).\(chLabel)", groupLabel: chGroup, objects: objects, chLabel: chLabel)
                }
            }
        }

        switch effectiveGrouping {
        case .overall:
            // Single-layer overall: geometry under "All Objects", intensities stratified per channel when >1 channel.
            appendGeometryAndTotalSpots(idPrefix: "mask.overall", groupLabel: "All Objects", objects: allObjects)
            for chLabel in orderedChannelLabels {
                let chGroup = isMultiChannel ? "All Objects · \(chLabel)" : "All Objects"
                appendChannelStats(idPrefix: "mask.overall.\(chLabel)", groupLabel: chGroup, objects: allObjects, chLabel: chLabel)
            }
            if isMultiChannel && config.includeIntensity {
                notes.append("Intensity metrics stratified per channel under Overall to prevent cross-channel pooling.")
            }

        case .byChannel:
            // Single-layer by channel: deduplicated geometry + one section per channel.
            appendGeometryAndTotalSpots(idPrefix: "mask.bych.geom", groupLabel: "All Objects", objects: allObjects)
            for chLabel in orderedChannelLabels {
                appendChannelStats(idPrefix: "mask.bych.\(chLabel)", groupLabel: chLabel, objects: allObjects, chLabel: chLabel)
            }

        case .byLayerAndChannel:
            // 2-level stratified grouping: geometry per layer ("Nuclei"), intensities per "Layer · Channel" ("Nuclei · 488 GFP").
            var byLayer: [String: [MaskObjectStat]] = [:]
            for obj in allObjects {
                byLayer[normalizeLayerName(obj.layerName), default: []].append(obj)
            }
            for (lIdx, lName) in distinctLayers.enumerated() {
                let sub = byLayer[lName] ?? []
                guard !sub.isEmpty else { continue }
                appendGeometryAndTotalSpots(idPrefix: "mask.lc.\(lIdx)", groupLabel: lName, objects: sub)
                for chLabel in orderedChannelLabels {
                    let chGroup = "\(lName) · \(chLabel)"
                    appendChannelStats(idPrefix: "mask.lc.\(lIdx).\(chLabel)", groupLabel: chGroup, objects: sub, chLabel: chLabel)
                }
            }

        case .byMaskLayer:
            var byLayer: [String: [MaskObjectStat]] = [:]
            for obj in allObjects {
                byLayer[normalizeLayerName(obj.layerName), default: []].append(obj)
            }
            for (lIdx, lName) in distinctLayers.enumerated() {
                let sub = byLayer[lName] ?? []
                guard !sub.isEmpty else { continue }
                appendGeometryAndTotalSpots(idPrefix: "mask.layer.\(lIdx)", groupLabel: lName, objects: sub)
                for chLabel in orderedChannelLabels {
                    let chGroup = isMultiChannel ? "\(lName) · \(chLabel)" : lName
                    appendChannelStats(idPrefix: "mask.layer.\(lIdx).\(chLabel)", groupLabel: chGroup, objects: sub, chLabel: chLabel)
                }
            }

        case .byROI:
            var order: [String] = []
            var buckets: [String: [MaskObjectStat]] = [:]
            for obj in allObjects {
                let raw = obj.roiName?.trimmingCharacters(in: .whitespacesAndNewlines)
                let key = (raw?.isEmpty == false) ? raw! : "Full Image"
                if buckets[key] == nil { order.append(key) }
                buckets[key, default: []].append(obj)
            }
            for (idx, roiName) in order.enumerated() {
                appendStratifiedGroup(idPrefix: "mask.roi.\(idx)", baseLabel: roiName, objects: buckets[roiName] ?? [])
            }

        case .byFlagStatus:
            let active = allObjects.filter { !$0.isFlagged }
            let flagged = allObjects.filter { $0.isFlagged }
            appendStratifiedGroup(idPrefix: "mask.flag.active", baseLabel: "Active", objects: active)
            appendStratifiedGroup(idPrefix: "mask.flag.flagged", baseLabel: "Flagged", objects: flagged)
            if flagged.isEmpty {
                notes.append("0 flagged objects in current layer(s).")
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
                appendStratifiedGroup(idPrefix: "mask.profile.\(idx)", baseLabel: profile, objects: buckets[profile] ?? [])
            }

        case .byCellMembership, .perROIPivot, .perMaskLayerPivot, .perMaskObjectPivot:
            break
        }

        let layerCount = distinctLayers.count
        let subtitle = "\(allObjects.count) object\(allObjects.count == 1 ? "" : "s") · \(layerCount) layer\(layerCount == 1 ? "" : "s") · \(effectiveGrouping.rawValue)"
        return SummaryTableResult(
            title: "Mask Object Summary",
            subtitle: subtitle,
            columns: columns,
            rows: rows,
            notes: notes,
            effectiveGrouping: effectiveGrouping
        )
    }

    // MARK: - 3. Spot Detections Summary

    public static func summarizeSpots(
        _ spots: [SpotiflowSpot],
        physicalSizeXUm: Double? = nil,
        physicalSizeYUm: Double? = nil,
        areaUm2: Double? = nil,
        psfResults: [SpotPSFResult]? = nil,
        config: SummaryConfig,
        expectedChannelLabels: [String]? = nil,
        spotLayerIDByIndex: [String]? = nil
    ) -> SummaryTableResult {
        let metrics = config.effectiveMetrics
        var notes: [String] = []

        struct AnnotatedSpot {
            let spot: SpotiflowSpot
            let channelLabel: String
            let layerID: String
        }

        var filteredSpots: [AnnotatedSpot] = []
        filteredSpots.reserveCapacity(spots.count)
        for (idx, s) in spots.enumerated() {
            let normCh = normalizeChannelLabel(s.channelLabel, wavelengthNm: s.wavelengthNm)
            guard config.includesChannel(normCh) else { continue }
            let layer = (spotLayerIDByIndex != nil && idx < spotLayerIDByIndex!.count) ? spotLayerIDByIndex![idx] : ""
            filteredSpots.append(AnnotatedSpot(spot: s, channelLabel: normCh, layerID: layer))
        }

        // Normalize optional expectedChannelLabels so 0-spot channels are preserved instead of vanishing silently.
        var orderedChannels: [String] = []
        var seenChannels = Set<String>()
        if let expected = expectedChannelLabels {
            for raw in expected {
                let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !clean.isEmpty, config.includesChannel(clean) else { continue }
                if seenChannels.insert(clean).inserted {
                    orderedChannels.append(clean)
                }
            }
        }
        for item in filteredSpots {
            if seenChannels.insert(item.channelLabel).inserted {
                orderedChannels.append(item.channelLabel)
            }
        }

        let effectiveGrouping: SummaryGrouping
        switch config.grouping {
        case .overall, .byChannel, .byCellMembership:
            effectiveGrouping = config.grouping
        case .byFlagStatus:
            effectiveGrouping = .byCellMembership
            notes.append("Spot detections do not have curation flags; displaying In Cell vs Outside.")
        case .byROI, .byMaskLayer, .byLayerAndChannel, .bySignalProfile, .perROIPivot, .perMaskLayerPivot, .perMaskObjectPivot:
            effectiveGrouping = .byChannel
            notes.append("Grouping '\(config.grouping.rawValue)' is not applicable to spot detections; displaying By Channel.")
        }

        let groupTitle: String = {
            switch effectiveGrouping {
            case .overall: return "Group"
            case .byChannel: return "Channel"
            case .byCellMembership: return "Cell Membership"
            default: return "Channel"
            }
        }()

        guard config.includeSpots else {
            notes.append("Spots category disabled in Summary settings.")
            let disabledColumns = makeColumns(groupTitle: groupTitle, metrics: metrics, includeValueColumn: false)
            return SummaryTableResult(
                title: "Spot Detections Summary",
                subtitle: "Spots disabled",
                columns: disabledColumns,
                rows: [],
                notes: notes,
                effectiveGrouping: effectiveGrouping
            )
        }

        let validAreaUm2: Double? = (areaUm2 != nil && areaUm2!.isFinite && areaUm2! > 0) ? areaUm2 : nil
        let validPxXUm: Double? = (physicalSizeXUm != nil && physicalSizeXUm!.isFinite && physicalSizeXUm! > 0) ? physicalSizeXUm : nil
        let validPxYUm: Double? = {
            if let y = physicalSizeYUm, y.isFinite, y > 0 { return y }
            return validPxXUm
        }()
        let effectiveGeoPxUm: Double? = {
            guard let sx = validPxXUm, let sy = validPxYUm else { return nil }
            return sqrt(sx * sy)
        }()
        let hasCellIDs = filteredSpots.contains { $0.spot.cellID != nil }
        let hasRatioScalars = (validAreaUm2 != nil) || hasCellIDs
        let hasAnyRows = !filteredSpots.isEmpty || (effectiveGrouping == .byChannel && !orderedChannels.isEmpty)
        let includeValueCol = hasAnyRows && needsScalarValueColumn(
            metrics: metrics,
            hasCountScalars: true,
            hasRatioScalars: hasRatioScalars
        )
        let columns = makeColumns(groupTitle: groupTitle, metrics: metrics, includeValueColumn: includeValueCol)

        guard hasAnyRows else {
            notes.append("No spot detections available.")
            return SummaryTableResult(
                title: "Spot Detections Summary",
                subtitle: "0 spots",
                columns: columns,
                rows: [],
                notes: notes,
                effectiveGrouping: effectiveGrouping
            )
        }

        // Index PSF results by safe composite key (spotID, layerID, channelLabel) so multi-layer runs
        // never collide on spotID and filtered subsets NEVER fall back to unfiltered PSF measurements.
        struct PSFSpotKey: Hashable {
            let spotID: Int
            let layerID: String
            let channelLabel: String
        }
        let usablePSFs: [SpotPSFResult] = {
            guard let psfResults, !psfResults.isEmpty else { return [] }
            let reliable = psfResults.filter(\.isReliable)
            if !reliable.isEmpty { return reliable }
            return psfResults.filter { $0.fwhmXYPx.isFinite && $0.fwhmXYPx > 0 }
        }()
        var psfByKey: [PSFSpotKey: SpotPSFResult] = [:]
        var psfHasExplicitLayers = false
        psfByKey.reserveCapacity(usablePSFs.count)
        for fit in usablePSFs {
            let normCh = normalizeChannelLabel(fit.channelLabel, wavelengthNm: fit.wavelengthNm)
            let layer = fit.layerID ?? ""
            if !layer.isEmpty { psfHasExplicitLayers = true }
            psfByKey[PSFSpotKey(spotID: fit.spotID, layerID: layer, channelLabel: normCh)] = fit
        }

        func matchedPSFs(for subset: [AnnotatedSpot]) -> [SpotPSFResult] {
            guard !psfByKey.isEmpty, !subset.isEmpty else { return [] }
            var out: [SpotPSFResult] = []
            out.reserveCapacity(subset.count)
            for item in subset {
                let exactKey = PSFSpotKey(spotID: item.spot.id, layerID: item.layerID, channelLabel: item.channelLabel)
                if let fit = psfByKey[exactKey] {
                    out.append(fit)
                } else if !psfHasExplicitLayers && !item.layerID.isEmpty {
                    // Single-layer untagged PSF results matching by (spotID, channelLabel)
                    let untaggedKey = PSFSpotKey(spotID: item.spot.id, layerID: "", channelLabel: item.channelLabel)
                    if let fit = psfByKey[untaggedKey] {
                        out.append(fit)
                    }
                }
            }
            return out
        }

        func appendOpticalMetrics(
            idPrefix: String,
            groupLabel: String,
            groupSpots: [AnnotatedSpot],
            into rows: inout [SummaryRow]
        ) {
            guard !groupSpots.isEmpty else { return }
            if config.includeIntensity {
                let peaks = groupSpots.compactMap { $0.spot.peakIntensity.map(Double.init) }
                if !peaks.isEmpty {
                    rows.append(makeDistributionRow(
                        id: "\(idPrefix).peak",
                        groupLabel: groupLabel,
                        metricLabel: "Peak Intensity",
                        values: peaks,
                        metrics: metrics,
                        decimals: 1,
                        isIntegerQuantity: true,
                        includeValueColumn: includeValueCol
                    ))
                }
            }
            let fits = matchedPSFs(for: groupSpots)
            if !fits.isEmpty {
                let hasNm = (effectiveGeoPxUm != nil) || fits.contains { $0.fwhmXYNm != nil }
                if hasNm {
                    let fwhmNm = fits.compactMap { fit -> Double? in
                        if fit.physicalSizeYUm != nil, let nm = fit.fwhmXYNm { return nm }
                        if let geoPx = effectiveGeoPxUm {
                            return fit.fwhmXYPx * geoPx * 1000.0
                        }
                        return fit.fwhmXYNm
                    }
                    if !fwhmNm.isEmpty {
                        rows.append(makeDistributionRow(
                            id: "\(idPrefix).fwhm_nm",
                            groupLabel: groupLabel,
                            metricLabel: "FWHM (nm)",
                            values: fwhmNm,
                            metrics: metrics,
                            decimals: 1,
                            includeValueColumn: includeValueCol
                        ))
                    }
                } else {
                    rows.append(makeDistributionRow(
                        id: "\(idPrefix).fwhm_px",
                        groupLabel: groupLabel,
                        metricLabel: "FWHM (px)",
                        values: fits.map(\.fwhmXYPx),
                        metrics: metrics,
                        decimals: 2,
                        includeValueColumn: includeValueCol
                    ))
                }
            }
        }

        func appendSpotGroup(
            idPrefix: String,
            groupLabel: String,
            groupSpots: [AnnotatedSpot],
            stratifyOpticsByChannel: Bool,
            emitWhenEmpty: Bool = false,
            into rows: inout [SummaryRow]
        ) {
            guard !groupSpots.isEmpty || emitWhenEmpty else { return }
            rows.append(makeScalarRow(
                id: "\(idPrefix).count",
                groupLabel: groupLabel,
                metricLabel: "Count",
                sampleCount: groupSpots.count,
                scalarValue: Double(groupSpots.count),
                metrics: metrics,
                decimals: 0,
                kind: .count,
                includeValueColumn: includeValueCol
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
                    decimals: 3,
                    kind: .ratioOrValue,
                    includeValueColumn: includeValueCol
                ))
            }
            guard !groupSpots.isEmpty else { return }

            let groupHasCellIDs = groupSpots.contains { $0.spot.cellID != nil }
            if groupHasCellIDs {
                let inCellCount = groupSpots.filter(\.spot.isInsideCell).count
                let pctInCells = (Double(inCellCount) / Double(groupSpots.count)) * 100.0
                rows.append(makeScalarRow(
                    id: "\(idPrefix).pct_in_cells",
                    groupLabel: groupLabel,
                    metricLabel: "% In Cells",
                    sampleCount: groupSpots.count,
                    scalarValue: pctInCells,
                    metrics: metrics,
                    decimals: 1,
                    kind: .ratioOrValue,
                    includeValueColumn: includeValueCol
                ))
            }
            rows.append(makeDistributionRow(
                id: "\(idPrefix).prob",
                groupLabel: groupLabel,
                metricLabel: "Probability",
                values: groupSpots.map(\.spot.probability),
                metrics: metrics,
                decimals: 3,
                includeValueColumn: includeValueCol
            ))

            if stratifyOpticsByChannel {
                var groupChOrder: [String] = []
                var byCh: [String: [AnnotatedSpot]] = [:]
                for item in groupSpots {
                    if byCh[item.channelLabel] == nil { groupChOrder.append(item.channelLabel) }
                    byCh[item.channelLabel, default: []].append(item)
                }
                let multipleCh = groupChOrder.count > 1 || orderedChannels.count > 1
                if multipleCh {
                    for (cIdx, chLabel) in groupChOrder.enumerated() {
                        appendOpticalMetrics(
                            idPrefix: "\(idPrefix).ch\(cIdx)",
                            groupLabel: "\(groupLabel) · \(chLabel)",
                            groupSpots: byCh[chLabel] ?? [],
                            into: &rows
                        )
                    }
                } else {
                    appendOpticalMetrics(
                        idPrefix: idPrefix,
                        groupLabel: groupLabel,
                        groupSpots: groupSpots,
                        into: &rows
                    )
                }
            } else {
                appendOpticalMetrics(
                    idPrefix: idPrefix,
                    groupLabel: groupLabel,
                    groupSpots: groupSpots,
                    into: &rows
                )
            }
        }

        var rows: [SummaryRow] = []

        switch effectiveGrouping {
        case .overall:
            appendSpotGroup(
                idPrefix: "spots.overall",
                groupLabel: "All Spots",
                groupSpots: filteredSpots,
                stratifyOpticsByChannel: true,
                into: &rows
            )
            if orderedChannels.count > 1 && (config.includeIntensity || !psfByKey.isEmpty) {
                notes.append("Peak Intensity and PSF FWHM stratified per channel under Overall to prevent pooling across wavelengths.")
            }

        case .byChannel:
            var buckets: [String: [AnnotatedSpot]] = [:]
            for item in filteredSpots {
                buckets[item.channelLabel, default: []].append(item)
            }
            for (idx, chLabel) in orderedChannels.enumerated() {
                let bucket = buckets[chLabel] ?? []
                appendSpotGroup(
                    idPrefix: "spots.ch.\(idx)",
                    groupLabel: chLabel,
                    groupSpots: bucket,
                    stratifyOpticsByChannel: false,
                    emitWhenEmpty: expectedChannelLabels != nil,
                    into: &rows
                )
            }

        case .byCellMembership:
            let inside = filteredSpots.filter(\.spot.isInsideCell)
            let outside = filteredSpots.filter { !$0.spot.isInsideCell }
            appendSpotGroup(
                idPrefix: "spots.cell.inside",
                groupLabel: "Inside Cell",
                groupSpots: inside,
                stratifyOpticsByChannel: true,
                into: &rows
            )
            appendSpotGroup(
                idPrefix: "spots.cell.outside",
                groupLabel: "Outside Cell",
                groupSpots: outside,
                stratifyOpticsByChannel: true,
                into: &rows
            )
            if !hasCellIDs {
                notes.append("Spots have no assigned cell IDs; all detections appear under 'Outside Cell'.")
            } else if orderedChannels.count > 1 && (config.includeIntensity || !psfByKey.isEmpty) {
                notes.append("Peak Intensity and PSF FWHM stratified per channel within cell membership groups.")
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
            notes: notes,
            effectiveGrouping: effectiveGrouping
        )
    }

    // MARK: - 4. Threshold Particles Summary

    public static func summarizeParticles(
        _ particles: [DetectedParticle],
        totalParticleCount: Int? = nil,
        config: SummaryConfig
    ) -> SummaryTableResult {
        let metrics = config.effectiveMetrics
        var notes: [String] = []
        let columns = makeColumns(groupTitle: "Group", metrics: metrics)

        if config.grouping != .overall {
            notes.append("Threshold particles are single-group; summarized as Overall.")
        }
        if let total = totalParticleCount, total > particles.count {
            notes.append("Showing summary of first \(particles.count) of \(total) detected particles (truncated).")
        }

        guard !particles.isEmpty else {
            notes.append("No threshold particles available.")
            return SummaryTableResult(
                title: "Threshold Particles Summary",
                subtitle: "0 particles",
                columns: columns,
                rows: [],
                notes: notes,
                effectiveGrouping: .overall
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
            } else {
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
            let hasNonIdentityMax = particles.contains { abs($0.maxPhysical - Double($0.maxIntensity)) > 1e-6 }
            rows.append(makeDistributionRow(
                id: "particles.max_intensity",
                groupLabel: group,
                metricLabel: "Max Intensity",
                values: particles.map(\.maxPhysical),
                metrics: metrics,
                decimals: hasNonIdentityMax ? 3 : 1,
                isIntegerQuantity: !hasNonIdentityMax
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

        let subtitle: String = {
            if let total = totalParticleCount, total > particles.count {
                return "\(particles.count) of \(total) particles (truncated)"
            }
            return "\(particles.count) particle\(particles.count == 1 ? "" : "s")"
        }()

        return SummaryTableResult(
            title: "Threshold Particles Summary",
            subtitle: subtitle,
            columns: columns,
            rows: rows,
            notes: notes,
            effectiveGrouping: .overall
        )
    }

    // MARK: - 5. Multi-Color Spot Overlaps Summary

    public static func summarizeSpotOverlaps(
        _ result: SpotOverlapAnalysisResult,
        config: SummaryConfig
    ) -> SummaryTableResult {
        let metrics = config.effectiveMetrics
        var notes: [String] = []
        let effectiveGrouping: SummaryGrouping = (config.grouping == .overall) ? .overall : .byChannel
        if config.grouping != .overall && config.grouping != .byChannel {
            notes.append("Grouping '\(config.grouping.rawValue)' is not applicable to spot overlap clusters; displaying \(effectiveGrouping.rawValue).")
        }

        let groupTitle = effectiveGrouping == .overall ? "Group" : "Combination"
        let radTag = result.radiusNm.map { String(format: "r=%.0f nm", $0) }
            ?? String(format: "r=%.2f px", result.radiusPx)

        guard config.includeSpots else {
            notes.append("Spots category disabled in Summary settings.")
            let disabledColumns = makeColumns(groupTitle: groupTitle, metrics: metrics, includeValueColumn: false)
            return SummaryTableResult(
                title: "Multi-Color Spot Overlaps Summary",
                subtitle: "Spots disabled",
                columns: disabledColumns,
                rows: [],
                notes: notes,
                effectiveGrouping: effectiveGrouping
            )
        }

        let isChannelFiltered = config.selectedChannelLabels != nil
        let selectedChannels = result.channelLabels.filter { config.includesChannel(normalizeChannelLabel($0)) }

        if isChannelFiltered && selectedChannels.count < 2 {
            notes.append("Selected channels contain fewer than 2 overlap channels; spot overlap rows omitted.")
            let emptyColumns = makeColumns(groupTitle: groupTitle, metrics: metrics, includeValueColumn: false)
            return SummaryTableResult(
                title: "Multi-Color Spot Overlaps Summary",
                subtitle: "0 clusters · \(selectedChannels.count) ch · \(radTag)",
                columns: emptyColumns,
                rows: [],
                notes: notes,
                effectiveGrouping: effectiveGrouping
            )
        }

        let matchingCombos = result.combinations.filter { combo in
            combo.channels.allSatisfy { config.includesChannel(normalizeChannelLabel($0)) }
        }
        let filteredClusters: [SpotOverlapCluster] = isChannelFiltered
            ? result.clusters.filter { cluster in
                cluster.channelsPresent.allSatisfy { config.includesChannel(normalizeChannelLabel($0)) }
            }
            : result.clusters

        if isChannelFiltered {
            notes.append("Filtered to overlap clusters whose channels all belong to the selected channels (\(selectedChannels.joined(separator: ", "))).")
        }

        let includeValueCol = needsScalarValueColumn(
            metrics: metrics,
            hasCountScalars: true,
            hasRatioScalars: true
        )
        let columns = makeColumns(
            groupTitle: groupTitle,
            metrics: metrics,
            includeValueColumn: includeValueCol
        )

        var rows: [SummaryRow] = []
        let totalClusters = filteredClusters.count
        let spotsInOverlaps = filteredClusters.reduce(0) { $0 + $1.spots.count }
        let totalSpotsConsidered: Int = {
            guard isChannelFiltered else { return result.totalSpotsConsidered }
            var total = 0
            for (ch, singleCount) in result.singleSpotCountsByChannel {
                if config.includesChannel(normalizeChannelLabel(ch)) {
                    total += singleCount
                }
            }
            for cluster in result.clusters {
                for ch in cluster.channelsPresent {
                    if config.includesChannel(normalizeChannelLabel(ch)) {
                        total += 1
                    }
                }
            }
            if total == 0 && !filteredClusters.isEmpty {
                return spotsInOverlaps
            }
            return total
        }()
        let pctInOverlaps = totalSpotsConsidered > 0
            ? (Double(spotsInOverlaps) / Double(totalSpotsConsidered)) * 100.0
            : 0.0

        rows.append(makeScalarRow(
            id: "overlap.overall.clusters",
            groupLabel: "All Overlaps",
            metricLabel: "Overlap Cluster Count",
            sampleCount: totalClusters,
            scalarValue: Double(totalClusters),
            metrics: metrics,
            decimals: 0,
            kind: .count,
            includeValueColumn: includeValueCol
        ))
        rows.append(makeScalarRow(
            id: "overlap.overall.spot_frac",
            groupLabel: "All Overlaps",
            metricLabel: "Spots in Overlaps (%)",
            sampleCount: totalSpotsConsidered,
            scalarValue: pctInOverlaps,
            metrics: metrics,
            decimals: 1,
            kind: .ratioOrValue,
            includeValueColumn: includeValueCol
        ))

        // N-way multiplicity breakdown (2-Color, 3-Color, ..., N-Color)
        let distinctCounts = Set(filteredClusters.map(\.colorCount)).sorted(by: >)
        for k in distinctCounts {
            let kCount = filteredClusters.filter { $0.colorCount == k }.count
            rows.append(makeScalarRow(
                id: "overlap.overall.\(k)way",
                groupLabel: "All Overlaps",
                metricLabel: "\(k)-Way Cluster Count",
                sampleCount: kCount,
                scalarValue: Double(kCount),
                metrics: metrics,
                decimals: 0,
                kind: .count,
                includeValueColumn: includeValueCol
            ))
        }

        // Per-combination breakdown (omitted under `.overall` so overall summary stays concise)
        if effectiveGrouping != .overall {
            let useNm = result.radiusNm != nil
            for (idx, combo) in matchingCombos.enumerated() {
                let grp = combo.signature
                let sharePct = isChannelFiltered
                    ? (totalClusters > 0 ? (Double(combo.clusterCount) / Double(totalClusters)) * 100.0 : 0.0)
                    : combo.fractionOfMultiColor * 100.0
                rows.append(makeScalarRow(
                    id: "overlap.combo.\(idx).count",
                    groupLabel: grp,
                    metricLabel: "Overlap Cluster Count",
                    sampleCount: combo.clusterCount,
                    scalarValue: Double(combo.clusterCount),
                    metrics: metrics,
                    decimals: 0,
                    kind: .count,
                    includeValueColumn: includeValueCol
                ))
                rows.append(makeScalarRow(
                    id: "overlap.combo.\(idx).share",
                    groupLabel: grp,
                    metricLabel: "Share of Overlaps (%)",
                    sampleCount: totalClusters,
                    scalarValue: sharePct,
                    metrics: metrics,
                    decimals: 1,
                    kind: .ratioOrValue,
                    includeValueColumn: includeValueCol
                ))
                if let enrich = combo.enrichmentRatio, enrich.isFinite {
                    rows.append(makeScalarRow(
                        id: "overlap.combo.\(idx).enrichment",
                        groupLabel: grp,
                        metricLabel: "CSR Enrichment (×)",
                        sampleCount: combo.clusterCount,
                        scalarValue: enrich,
                        metrics: metrics,
                        decimals: 2,
                        kind: .ratioOrValue,
                        includeValueColumn: includeValueCol
                    ))
                }
                let matchingClusters = filteredClusters.filter { $0.signature == combo.signature || $0.shortSignature == combo.signature }
                if !matchingClusters.isEmpty {
                    if useNm {
                        let distsNm = matchingClusters.compactMap(\.meanPairwiseDistanceNm)
                        if !distsNm.isEmpty {
                            rows.append(makeDistributionRow(
                                id: "overlap.combo.\(idx).dist_nm",
                                groupLabel: grp,
                                metricLabel: "Pairwise Distance (nm)",
                                values: distsNm,
                                metrics: metrics,
                                decimals: 1,
                                includeValueColumn: includeValueCol
                            ))
                        }
                    } else {
                        rows.append(makeDistributionRow(
                            id: "overlap.combo.\(idx).dist_px",
                            groupLabel: grp,
                            metricLabel: "Pairwise Distance (px)",
                            values: matchingClusters.map(\.meanPairwiseDistancePx),
                            metrics: metrics,
                            decimals: 3,
                            includeValueColumn: includeValueCol
                        ))
                    }
                }
            }
        }

        let displayedChannelCount = isChannelFiltered ? selectedChannels.count : result.channelLabels.count
        let subtitle = "\(totalClusters) cluster\(totalClusters == 1 ? "" : "s") · \(displayedChannelCount) ch · \(radTag)"
        return SummaryTableResult(
            title: "Multi-Color Spot Overlaps Summary",
            subtitle: subtitle,
            columns: columns,
            rows: rows,
            notes: notes,
            effectiveGrouping: effectiveGrouping
        )
    }

    // MARK: - 6. 2D Colocalization Summary

    public static func summarizeColocalization(
        _ result: ColocalizationResult,
        config: SummaryConfig
    ) -> SummaryTableResult {
        let metrics = config.effectiveMetrics
        var notes: [String] = []
        if config.grouping != .overall {
            notes.append("2D Colocalization compares a single channel pair; summarized as Overall.")
        }

        let chA = normalizeChannelLabel(result.channelALabel)
        let chB = normalizeChannelLabel(result.channelBLabel)
        let pairLabel = "\(chA) vs \(chB)"

        guard config.includeIntensity else {
            notes.append("Intensity category disabled in Summary settings.")
            let disabledColumns = makeColumns(groupTitle: "Channel Pair", metrics: metrics, includeValueColumn: false)
            return SummaryTableResult(
                title: "2D Colocalization Summary",
                subtitle: "Intensity disabled",
                columns: disabledColumns,
                rows: [],
                notes: notes,
                effectiveGrouping: .overall
            )
        }

        if config.selectedChannelLabels != nil {
            let includesA = config.includesChannel(chA)
            let includesB = config.includesChannel(chB)
            if !includesA && !includesB {
                notes.append("2D Colocalization pair (\(pairLabel)) excluded by selected channel filter.")
                let emptyColumns = makeColumns(groupTitle: "Channel Pair", metrics: metrics, includeValueColumn: false)
                return SummaryTableResult(
                    title: "2D Colocalization Summary",
                    subtitle: "\(pairLabel) · Filtered out",
                    columns: emptyColumns,
                    rows: [],
                    notes: notes,
                    effectiveGrouping: .overall
                )
            }
            if includesA != includesB {
                notes.append("2D Colocalization pair includes a channel outside the selected channel filter (\(pairLabel)).")
            }
        }

        let includeValueCol = needsScalarValueColumn(
            metrics: metrics,
            hasCountScalars: true,
            hasRatioScalars: true
        )
        let columns = makeColumns(groupTitle: "Channel Pair", metrics: metrics, includeValueColumn: includeValueCol)

        let unionCount = result.doublePositivePixels + result.aOnlyPixels + result.bOnlyPixels

        let rows: [SummaryRow] = [
            makeScalarRow(
                id: "coloc.pixels",
                groupLabel: pairLabel,
                metricLabel: "Sampled Pixels",
                sampleCount: result.pixelCount,
                scalarValue: Double(result.pixelCount),
                metrics: metrics,
                decimals: 0,
                kind: .count,
                includeValueColumn: includeValueCol
            ),
            makeScalarRow(
                id: "coloc.pearson_r",
                groupLabel: pairLabel,
                metricLabel: "Pearson r",
                sampleCount: result.pixelCount,
                scalarValue: result.pearsonR,
                metrics: metrics,
                decimals: 4,
                kind: .ratioOrValue,
                includeValueColumn: includeValueCol
            ),
            makeScalarRow(
                id: "coloc.pearson_thr",
                groupLabel: pairLabel,
                metricLabel: "Pearson r (Above Threshold)",
                sampleCount: result.doublePositivePixels,
                scalarValue: result.pearsonAboveThreshold,
                metrics: metrics,
                decimals: 4,
                kind: .ratioOrValue,
                includeValueColumn: includeValueCol
            ),
            makeScalarRow(
                id: "coloc.manders_m1",
                groupLabel: pairLabel,
                metricLabel: "Manders M1",
                sampleCount: result.pixelCount,
                scalarValue: result.mandersM1,
                metrics: metrics,
                decimals: 4,
                kind: .ratioOrValue,
                includeValueColumn: includeValueCol
            ),
            makeScalarRow(
                id: "coloc.manders_m2",
                groupLabel: pairLabel,
                metricLabel: "Manders M2",
                sampleCount: result.pixelCount,
                scalarValue: result.mandersM2,
                metrics: metrics,
                decimals: 4,
                kind: .ratioOrValue,
                includeValueColumn: includeValueCol
            ),
            makeScalarRow(
                id: "coloc.li_icq",
                groupLabel: pairLabel,
                metricLabel: "Li ICQ",
                sampleCount: result.pixelCount,
                scalarValue: result.liICQ,
                metrics: metrics,
                decimals: 4,
                kind: .ratioOrValue,
                includeValueColumn: includeValueCol
            ),
            makeScalarRow(
                id: "coloc.overlap_pct",
                groupLabel: pairLabel,
                metricLabel: "Overlap Fraction (%)",
                sampleCount: unionCount,
                scalarValue: result.jaccardOverlapPercent,
                metrics: metrics,
                decimals: 2,
                kind: .ratioOrValue,
                includeValueColumn: includeValueCol
            ),
            makeScalarRow(
                id: "coloc.double_pos_pct",
                groupLabel: pairLabel,
                metricLabel: "Double-Positive (%)",
                sampleCount: result.pixelCount,
                scalarValue: result.doublePositivePercent,
                metrics: metrics,
                decimals: 2,
                kind: .ratioOrValue,
                includeValueColumn: includeValueCol
            ),
        ]

        let subtitle = String(format: "%@ · r=%.3f · M1=%.3f · M2=%.3f", pairLabel, result.pearsonR, result.mandersM1, result.mandersM2)
        return SummaryTableResult(
            title: "2D Colocalization Summary",
            subtitle: subtitle,
            columns: columns,
            rows: rows,
            notes: notes,
            effectiveGrouping: .overall
        )
    }
}
