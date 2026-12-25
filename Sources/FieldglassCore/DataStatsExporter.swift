import CoreGraphics
import Foundation

// MARK: - Unified Quantitative Data & Stats Output Layer

public enum DataStatsDatasetKind: String, CaseIterable, Identifiable, Sendable, Hashable {
    case roiMeasurements = "ROI Multi-Channel Stats"
    case maskObjectStats = "Mask Object Stats"
    case spotDetections = "Spot Detections"
    case colocalization = "2D Colocalization"
    case lineProfile = "Ruler Line Profile"
    case timeSeries = "Time-Series Trajectory"
    case thresholdParticles = "Threshold Particles"
    case roiSetZip = "ImageJ RoiSet.zip"
    case maskTIFFs = "16-bit Mask TIFFs"
    case displayRecipe = "Display Recipe JSON"
    case manifest = "Provenance Manifest JSON"

    public var id: String { rawValue }

    public var defaultFilename: String {
        switch self {
        case .roiMeasurements: return "roi_measurements.csv"
        case .maskObjectStats: return "mask_stats_<layer>.csv"
        case .spotDetections: return "spots.csv"
        case .colocalization: return "colocalization.csv"
        case .lineProfile: return "line_profile.csv"
        case .timeSeries: return "time_series.csv"
        case .thresholdParticles: return "threshold_particles.csv"
        case .roiSetZip: return "RoiSet.zip"
        case .maskTIFFs: return "masks/<layer>_mask.tif"
        case .displayRecipe: return "display_recipe.fieldglass.json"
        case .manifest: return "dataset_manifest.json"
        }
    }

    public var isTabular: Bool {
        switch self {
        case .roiMeasurements, .maskObjectStats, .spotDetections, .colocalization,
             .lineProfile, .timeSeries, .thresholdParticles:
            return true
        case .roiSetZip, .maskTIFFs, .displayRecipe, .manifest:
            return false
        }
    }
}

public struct DataExportSelection: Sendable, Equatable {
    public var includedKinds: Set<DataStatsDatasetKind>
    /// Writes an additional tidy long-form `roi_measurements_long.csv` (`ROI,Type,Channel,Source,Metric,Value`) for R/ggplot2/seaborn.
    public var includeTidyLongFormROI: Bool
    /// Writes `dataset_manifest.json` with dimensions, calibration, channel labels, and file inventory + row counts.
    public var includeManifest: Bool
    /// Optional subset of mask layer IDs to export (`nil` = all mask layers in `DataExportInput.maskLayers`).
    public var selectedMaskLayerIDs: Set<UUID>?
    /// Optional custom publication channel names keyed by channel index.
    public var customChannelNames: [Int: String]

    public init(
        includedKinds: Set<DataStatsDatasetKind> = Set(DataStatsDatasetKind.allCases),
        includeTidyLongFormROI: Bool = false,
        includeManifest: Bool = true,
        selectedMaskLayerIDs: Set<UUID>? = nil,
        customChannelNames: [Int: String] = [:]
    ) {
        self.includedKinds = includedKinds
        self.includeTidyLongFormROI = includeTidyLongFormROI
        self.includeManifest = includeManifest
        self.selectedMaskLayerIDs = selectedMaskLayerIDs
        self.customChannelNames = customChannelNames
    }
}

public struct DataExportLineProfile: Sendable, Equatable {
    public let widthPx: Int
    public let channelLabels: [String]
    public let pointsX: [Int]
    public let pointsY: [Int]
    /// Width-averaged raw uint16 values: `values[channel][pointIndex]`.
    public let values: [[UInt16]]
    public let physicalSizeXUm: Double?

    public init(
        widthPx: Int,
        channelLabels: [String],
        pointsX: [Int],
        pointsY: [Int],
        values: [[UInt16]],
        physicalSizeXUm: Double? = nil
    ) {
        self.widthPx = widthPx
        self.channelLabels = channelLabels
        self.pointsX = pointsX
        self.pointsY = pointsY
        self.values = values
        self.physicalSizeXUm = physicalSizeXUm
    }

    public var sampleCount: Int { min(pointsX.count, pointsY.count) }
}

public struct DataExportInput: Sendable {
    public let bundle: ChannelBundle
    public let partner: ChannelBundle?
    public let showRaw: Bool
    public let managedROIs: [ImageJROI]
    public let roiMeasurements: [ROIMeasurementResult]
    public let maskLayers: [SegmentationMaskLayer]
    public let cachedMaskStats: MaskStatsSummary?
    public let spots: [SpotiflowSpot]
    public let spotModelName: String?
    public let colocalization: ColocalizationResult?
    public let lineProfile: DataExportLineProfile?
    public let timeSeries: TimeSeriesProfile?
    public let thresholdParticles: ParticleAnalysisSummary?
    public let thresholdChannelLabel: String?
    public let showScaleBar: Bool
    public let showMasks: Bool
    public let showClipOverlay: Bool

    public init(
        bundle: ChannelBundle,
        partner: ChannelBundle? = nil,
        showRaw: Bool = false,
        managedROIs: [ImageJROI] = [],
        roiMeasurements: [ROIMeasurementResult] = [],
        maskLayers: [SegmentationMaskLayer] = [],
        cachedMaskStats: MaskStatsSummary? = nil,
        spots: [SpotiflowSpot] = [],
        spotModelName: String? = nil,
        colocalization: ColocalizationResult? = nil,
        lineProfile: DataExportLineProfile? = nil,
        timeSeries: TimeSeriesProfile? = nil,
        thresholdParticles: ParticleAnalysisSummary? = nil,
        thresholdChannelLabel: String? = nil,
        showScaleBar: Bool = true,
        showMasks: Bool = true,
        showClipOverlay: Bool = false
    ) {
        self.bundle = bundle
        self.partner = partner
        self.showRaw = showRaw
        self.managedROIs = managedROIs
        self.roiMeasurements = roiMeasurements
        self.maskLayers = maskLayers
        self.cachedMaskStats = cachedMaskStats
        self.spots = spots
        self.spotModelName = spotModelName
        self.colocalization = colocalization
        self.lineProfile = lineProfile
        self.timeSeries = timeSeries
        self.thresholdParticles = thresholdParticles
        self.thresholdChannelLabel = thresholdChannelLabel
        self.showScaleBar = showScaleBar
        self.showMasks = showMasks
        self.showClipOverlay = showClipOverlay
    }
}

public struct DataDatasetAvailability: Identifiable, Sendable, Equatable {
    public var id: DataStatsDatasetKind { kind }
    public let kind: DataStatsDatasetKind
    public let isAvailable: Bool
    public let itemCount: Int
    public let detail: String

    public init(kind: DataStatsDatasetKind, isAvailable: Bool, itemCount: Int, detail: String) {
        self.kind = kind
        self.isAvailable = isAvailable
        self.itemCount = itemCount
        self.detail = detail
    }
}

public struct DataExportManifestFileEntry: Codable, Sendable, Equatable {
    public let relativePath: String
    public let kind: String
    public let rowCount: Int?
    public let byteCount: Int

    public init(relativePath: String, kind: String, rowCount: Int?, byteCount: Int) {
        self.relativePath = relativePath
        self.kind = kind
        self.rowCount = rowCount
        self.byteCount = byteCount
    }
}

public struct DataExportManifest: Codable, Sendable, Equatable {
    public let schemaVersion: Int
    public let createdAt: String
    public let software: String
    public let imageTitle: String
    public let widthPx: Int
    public let heightPx: Int
    public let physicalSizeXUm: Double?
    public let physicalSizeYUm: Double?
    public let channels: [String]
    public let files: [DataExportManifestFileEntry]

    public init(
        schemaVersion: Int = 1,
        createdAt: String = ISO8601DateFormatter().string(from: Date()),
        software: String = "Fieldglass",
        imageTitle: String,
        widthPx: Int,
        heightPx: Int,
        physicalSizeXUm: Double?,
        physicalSizeYUm: Double?,
        channels: [String],
        files: [DataExportManifestFileEntry]
    ) {
        self.schemaVersion = schemaVersion
        self.createdAt = createdAt
        self.software = software
        self.imageTitle = imageTitle
        self.widthPx = widthPx
        self.heightPx = heightPx
        self.physicalSizeXUm = physicalSizeXUm
        self.physicalSizeYUm = physicalSizeYUm
        self.channels = channels
        self.files = files
    }
}

public enum DataStatsExporter {

    // MARK: - Availability Discovery

    public static func effectiveMaskLayers(for input: DataExportInput, selection: DataExportSelection? = nil) -> [SegmentationMaskLayer] {
        var layers = input.maskLayers
        if layers.isEmpty, let plane = input.bundle.isLabelMask ? input.bundle.channels.first?.plane : input.bundle.maskPlane {
            layers = [
                SegmentationMaskLayer(
                    name: input.bundle.dipsOverview != nil ? "Nuclei_Cells" : "Primary_Mask",
                    source: input.bundle.dipsOverview != nil ? .dips : .imported,
                    url: input.bundle.maskURL,
                    plane: plane,
                    objectCount: input.bundle.maskCellCount > 0 ? input.bundle.maskCellCount : DIPSInspector.countUniqueLabels(in: plane.pixels)
                )
            ]
        }
        if let filter = selection?.selectedMaskLayerIDs {
            let kept = layers.filter { filter.contains($0.id) }
            if !kept.isEmpty { return kept }
        }
        return layers
    }

    public static func availability(for input: DataExportInput) -> [DataDatasetAvailability] {
        let layers = effectiveMaskLayers(for: input)
        let totalMaskObjects = layers.reduce(0) { $0 + $1.activeObjectCount }
        let roiCount = max(input.roiMeasurements.count, input.managedROIs.count)
        let lineCount = input.lineProfile?.sampleCount ?? 0
        let tsFrames = input.timeSeries?.frameCount ?? 0
        let particleCount = input.thresholdParticles?.particleCount ?? 0

        return [
            DataDatasetAvailability(
                kind: .roiMeasurements,
                isAvailable: roiCount > 0,
                itemCount: roiCount,
                detail: roiCount > 0
                    ? "\(roiCount) ROI\(roiCount == 1 ? "" : "s") × \(input.bundle.channels.count) ch"
                    : "Draw or import ROIs to measure"
            ),
            DataDatasetAvailability(
                kind: .maskObjectStats,
                isAvailable: !layers.isEmpty && totalMaskObjects > 0,
                itemCount: totalMaskObjects,
                detail: !layers.isEmpty
                    ? "\(layers.count) layer\(layers.count == 1 ? "" : "s") · \(totalMaskObjects) objects"
                    : "Run Cellpose / SAM or load a mask"
            ),
            DataDatasetAvailability(
                kind: .spotDetections,
                isAvailable: !input.spots.isEmpty,
                itemCount: input.spots.count,
                detail: !input.spots.isEmpty
                    ? "\(input.spots.count) passing spots" + (input.spotModelName.map { " (\($0))" } ?? "")
                    : "No active Spotiflow / RS-FISH spots"
            ),
            DataDatasetAvailability(
                kind: .colocalization,
                isAvailable: input.colocalization != nil,
                itemCount: input.colocalization != nil ? 1 : 0,
                detail: input.colocalization.map {
                    String(format: "%@ vs %@ · r=%.3f", $0.channelALabel, $0.channelBLabel, $0.pearsonR)
                } ?? "Run 2D Colocalization in Analysis Studio"
            ),
            DataDatasetAvailability(
                kind: .lineProfile,
                isAvailable: lineCount > 0,
                itemCount: lineCount,
                detail: input.lineProfile.map {
                    "\($0.sampleCount) samples · w=\($0.widthPx) px"
                } ?? "Draw a Ruler line (R) on canvas"
            ),
            DataDatasetAvailability(
                kind: .timeSeries,
                isAvailable: tsFrames >= 2,
                itemCount: tsFrames,
                detail: input.timeSeries.map {
                    "\($0.frameCount) frames · \($0.curves.count) ch (\($0.scopeLabel))"
                } ?? "Open a 5D multi-T stack or photobleaching JSON"
            ),
            DataDatasetAvailability(
                kind: .thresholdParticles,
                isAvailable: particleCount > 0,
                itemCount: particleCount,
                detail: input.thresholdParticles.map {
                    "\($0.particleCount) particles · \(String(format: "%.1f%%", $0.areaFractionPercent)) area"
                } ?? "Run Particle Analysis in Analysis Studio"
            ),
            DataDatasetAvailability(
                kind: .roiSetZip,
                isAvailable: !input.managedROIs.isEmpty,
                itemCount: input.managedROIs.count,
                detail: !input.managedROIs.isEmpty
                    ? "\(input.managedROIs.count) ImageJ-native .roi entries"
                    : "No managed ROIs in session"
            ),
            DataDatasetAvailability(
                kind: .maskTIFFs,
                isAvailable: !layers.isEmpty,
                itemCount: layers.count,
                detail: !layers.isEmpty
                    ? "\(layers.count) lossless uint16 label TIFF\(layers.count == 1 ? "" : "s")"
                    : "No mask layers loaded"
            ),
            DataDatasetAvailability(
                kind: .displayRecipe,
                isAvailable: !input.bundle.channels.isEmpty,
                itemCount: input.bundle.channels.count,
                detail: "\(input.bundle.channels.count) channel B/W/γ/LUT settings"
            ),
            DataDatasetAvailability(
                kind: .manifest,
                isAvailable: true,
                itemCount: 1,
                detail: "Dimensions, µm/px calibration & file inventory"
            ),
        ]
    }

    // MARK: - On-the-Fly Resolution Helpers

    private static func resolvedROIMeasurements(for input: DataExportInput) -> [ROIMeasurementResult] {
        if !input.roiMeasurements.isEmpty { return input.roiMeasurements }
        guard !input.managedROIs.isEmpty else { return [] }
        let layers = effectiveMaskLayers(for: input)
        let maskPlane = layers.first?.effectivePlane()
        let spotsOpt: [SpotiflowSpot]? = input.spots.isEmpty ? nil : input.spots
        return ROIMeasurementEngine.measure(
            rois: input.managedROIs,
            in: input.bundle,
            partner: input.partner,
            showRaw: input.showRaw,
            maskPlane: maskPlane,
            spots: spotsOpt
        )
    }

    private static func resolvedMaskStats(for layer: SegmentationMaskLayer, input: DataExportInput) -> MaskStatsSummary {
        if let cached = input.cachedMaskStats,
           cached.layerName == layer.name,
           !cached.objects.isEmpty,
           cached.objectCount == layer.activeObjectCount {
            return cached
        }
        let spotsOpt: [SpotiflowSpot]? = input.spots.isEmpty ? nil : input.spots
        return MaskStatsEngine.extract(
            maskPlane: layer.plane,
            layerName: layer.name,
            bundle: input.bundle,
            showRaw: input.showRaw,
            scopeROIs: [],
            scopeLabel: layer.roiScopeLabel ?? "Full Image",
            spots: spotsOpt,
            excludedIDs: layer.excludedCellIDs,
            flaggedIDs: layer.flaggedCellIDs
        )
    }

    // MARK: - Formatters (CSV / TSV)

    private static func escapeCell(_ value: String, delimiter: String) -> String {
        if delimiter == "," {
            if value.contains(",") || value.contains("\"") || value.contains("\n") || value.contains("\r") {
                return "\"\(value.replacingOccurrences(of: "\"", with: "\"\""))\""
            }
            return value
        }
        return value.replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: " ")
    }

    public static func formatROIMeasurementsLong(_ results: [ROIMeasurementResult], delimiter: String = ",") -> String {
        let header = ["ROI", "Type", "Channel", "Source", "Metric", "Value"]
        var lines = [header.joined(separator: delimiter)]
        for r in results {
            for ch in r.channels {
                let src = ch.isPartner ? "Partner" : "Primary"
                let metrics: [(String, String)] = [
                    ("Pixels", String(r.pixelCount)),
                    ("Area_um2", r.areaUm2.map { String(format: "%.4f", $0) } ?? ""),
                    ("Mean", String(format: "%.3f", ch.mean)),
                    ("StdDev", String(format: "%.3f", ch.stdDev)),
                    ("Median", String(format: "%.1f", ch.median)),
                    ("Min", String(ch.minValue)),
                    ("Max", String(ch.maxValue)),
                    ("IntDen", String(format: "%.2f", ch.intDen)),
                    ("RawIntDen", String(format: "%.0f", ch.rawIntDen)),
                ]
                for (m, v) in metrics where !v.isEmpty {
                    let row = [r.roiName, r.roiType.displayName, ch.channelLabel, src, m, v]
                        .map { escapeCell($0, delimiter: delimiter) }
                    lines.append(row.joined(separator: delimiter))
                }
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    public static func formatSpotsTable(
        _ spots: [SpotiflowSpot],
        physicalSizeXUm: Double?,
        physicalSizeYUm: Double?,
        delimiter: String = ","
    ) -> String {
        let pxX = (physicalSizeXUm ?? 0) > 0 ? physicalSizeXUm : nil
        let pxY = (physicalSizeYUm ?? pxX ?? 0) > 0 ? (physicalSizeYUm ?? pxX) : nil
        let header = [
            "Spot_ID", "Channel", "Wavelength_nm", "X_px", "Y_px", "Z_px",
            "X_um", "Y_um", "Probability", "Cell_ID", "Peak_Intensity",
        ]
        var lines = [header.joined(separator: delimiter)]
        lines.reserveCapacity(spots.count + 1)
        for s in spots {
            let xUm = pxX.map { String(format: "%.4f", s.xPx * $0) } ?? ""
            let yUm = pxY.map { String(format: "%.4f", s.yPx * $0) } ?? ""
            let rawCols: [String] = [
                String(s.id),
                s.channelLabel,
                s.wavelengthNm.map(String.init) ?? "",
                String(format: "%.3f", s.xPx),
                String(format: "%.3f", s.yPx),
                s.zPx.map { String(format: "%.3f", $0) } ?? "",
                xUm,
                yUm,
                String(format: "%.5f", s.probability),
                s.cellID.map(String.init) ?? "",
                s.peakIntensity.map(String.init) ?? "",
            ]
            let row = rawCols.map { escapeCell($0, delimiter: delimiter) }
            lines.append(row.joined(separator: delimiter))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    public static func formatColocalizationTable(_ c: ColocalizationResult, delimiter: String = ",") -> String {
        let header = [
            "Channel_A", "Channel_B", "Pixels", "Pearson_r", "Pearson_Above_Threshold",
            "Manders_M1", "Manders_M2", "Li_ICQ", "Threshold_A", "Threshold_B",
            "Regression_Slope", "Regression_Intercept",
        ]
        let rawCols: [String] = [
            c.channelALabel,
            c.channelBLabel,
            String(c.pixelCount),
            String(format: "%.5f", c.pearsonR),
            String(format: "%.5f", c.pearsonAboveThreshold),
            String(format: "%.5f", c.mandersM1),
            String(format: "%.5f", c.mandersM2),
            String(format: "%.5f", c.liICQ),
            String(c.thresholdA),
            String(c.thresholdB),
            String(format: "%.5f", c.regressionSlope),
            String(format: "%.3f", c.regressionIntercept),
        ]
        let row = rawCols.map { escapeCell($0, delimiter: delimiter) }
        return header.joined(separator: delimiter) + "\n" + row.joined(separator: delimiter) + "\n"
    }

    public static func formatLineProfileTable(_ profile: DataExportLineProfile, delimiter: String = ",") -> String {
        let count = profile.sampleCount
        var header = ["Index", "Distance_px", "Distance_um", "X_px", "Y_px"]
        for lbl in profile.channelLabels {
            header.append(escapeCell(lbl, delimiter: delimiter))
        }
        var lines = [header.joined(separator: delimiter)]
        lines.reserveCapacity(count + 1)
        let x0 = count > 0 ? Double(profile.pointsX[0]) : 0
        let y0 = count > 0 ? Double(profile.pointsY[0]) : 0
        let umPerPx = (profile.physicalSizeXUm ?? 0) > 0 ? profile.physicalSizeXUm : nil
        for i in 0..<count {
            let px = profile.pointsX[i]
            let py = profile.pointsY[i]
            let distPx = hypot(Double(px) - x0, Double(py) - y0)
            let distUm = umPerPx.map { String(format: "%.4f", distPx * $0) } ?? ""
            var cols = [
                String(i),
                String(format: "%.2f", distPx),
                distUm,
                String(px),
                String(py),
            ]
            for c in 0..<profile.channelLabels.count {
                let v = (c < profile.values.count && i < profile.values[c].count) ? profile.values[c][i] : 0
                cols.append(String(v))
            }
            lines.append(cols.joined(separator: delimiter))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    public static func formatTimeSeriesTable(_ profile: TimeSeriesProfile, delimiter: String = ",") -> String {
        var header = ["Frame_T"]
        for c in profile.curves {
            let safe = c.label.replacingOccurrences(of: " ", with: "_")
            header.append(escapeCell("\(safe)_Mean", delimiter: delimiter))
            header.append(escapeCell("\(safe)_F_over_F0", delimiter: delimiter))
        }
        var lines = [header.joined(separator: delimiter)]
        lines.reserveCapacity(profile.frameCount + 1)
        for t in 0..<profile.frameCount {
            var cols = ["\(t + 1)"]
            for c in profile.curves {
                let m = t < c.meanByT.count ? c.meanByT[t] : 0
                let n = t < c.normalizedByT.count ? c.normalizedByT[t] : 0
                cols.append(String(format: "%.2f", m))
                cols.append(String(format: "%.4f", n))
            }
            lines.append(cols.joined(separator: delimiter))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    public static func formatThresholdParticlesTable(
        _ summary: ParticleAnalysisSummary,
        channelLabel: String?,
        delimiter: String = ","
    ) -> String {
        let chName = channelLabel ?? "Channel"
        let header = [
            "Particle_ID", "Channel", "Lower_Threshold", "Upper_Threshold",
            "Area_px", "Area_um2", "Centroid_X", "Centroid_Y",
            "BBox_X", "BBox_Y", "BBox_W", "BBox_H", "Mean_Intensity", "Max_Intensity",
        ]
        var lines = [header.joined(separator: delimiter)]
        lines.reserveCapacity(summary.particles.count + 1)
        for p in summary.particles {
            let rawCols: [String] = [
                String(p.id),
                chName,
                String(summary.lowerThreshold),
                String(summary.upperThreshold),
                String(p.pixelCount),
                p.areaUm2.map { String(format: "%.4f", $0) } ?? "",
                String(format: "%.2f", p.centroid.x),
                String(format: "%.2f", p.centroid.y),
                String(format: "%.1f", p.bounds.minX),
                String(format: "%.1f", p.bounds.minY),
                String(format: "%.1f", p.bounds.width),
                String(format: "%.1f", p.bounds.height),
                String(format: "%.2f", p.meanIntensity),
                String(p.maxIntensity),
            ]
            let row = rawCols.map { escapeCell($0, delimiter: delimiter) }
            lines.append(row.joined(separator: delimiter))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    // MARK: - Interactive Preview & Combined TSV Clipboard

    /// Builds a clean monospaced TSV (or JSON) preview capped at `maxRows` lines for the Export Studio UI.
    public static func previewTable(
        for kind: DataStatsDatasetKind,
        input: DataExportInput,
        maxRows: Int = 150,
        includeTidyLongFormROI: Bool = false
    ) -> String {
        let cap = max(1, maxRows)
        func truncate(_ raw: String) -> String {
            let lines = raw.split(separator: "\n", omittingEmptySubsequences: false)
            if lines.count <= cap + 1 { return raw }
            let head = lines.prefix(cap + 1).joined(separator: "\n")
            let remaining = max(0, lines.count - (cap + 1) - (lines.last?.isEmpty == true ? 1 : 0))
            return head + "\n… (\(remaining) more row\(remaining == 1 ? "" : "s") exported in full)"
        }

        switch kind {
        case .roiMeasurements:
            let results = resolvedROIMeasurements(for: input)
            guard !results.isEmpty else { return "No ROI measurements available yet.\nDraw or import ROIs, then click Measure ROIs Now." }
            let table = includeTidyLongFormROI
                ? formatROIMeasurementsLong(results, delimiter: "\t")
                : ROIMeasurementEngine.formatTable(results, delimiter: "\t")
            return truncate(table)

        case .maskObjectStats:
            let layers = effectiveMaskLayers(for: input)
            guard let first = layers.first else { return "No segmentation mask layers available yet." }
            let summary = resolvedMaskStats(for: first, input: input)
            guard !summary.objects.isEmpty else { return "Mask layer \"\(first.name)\" has 0 labeled objects." }
            let prefix = layers.count > 1 ? "# Previewing layer 1 of \(layers.count): \(first.name) (export writes one CSV per layer)\n" : ""
            return prefix + truncate(MaskStatsEngine.formatTable(summary, delimiter: "\t"))

        case .spotDetections:
            guard !input.spots.isEmpty else { return "No active spot detections in session." }
            return truncate(formatSpotsTable(
                input.spots,
                physicalSizeXUm: input.bundle.hasValidCalibration ? input.bundle.physicalSizeXUm : nil,
                physicalSizeYUm: input.bundle.hasValidCalibration ? input.bundle.effectivePhysicalSizeYUm : nil,
                delimiter: "\t"
            ))

        case .colocalization:
            guard let coloc = input.colocalization else { return "No 2D colocalization result computed yet." }
            return formatColocalizationTable(coloc, delimiter: "\t")

        case .lineProfile:
            guard let lp = input.lineProfile, lp.sampleCount > 0 else { return "No active ruler line profile." }
            return truncate(formatLineProfileTable(lp, delimiter: "\t"))

        case .timeSeries:
            guard let ts = input.timeSeries, ts.frameCount >= 2 else { return "No multi-T time-series trajectory loaded." }
            return truncate(formatTimeSeriesTable(ts, delimiter: "\t"))

        case .thresholdParticles:
            guard let summary = input.thresholdParticles, !summary.particles.isEmpty else {
                return "No threshold particle analysis computed yet."
            }
            return truncate(formatThresholdParticlesTable(summary, channelLabel: input.thresholdChannelLabel, delimiter: "\t"))

        case .roiSetZip:
            guard !input.managedROIs.isEmpty else { return "No managed ROIs to archive into RoiSet.zip." }
            var lines = ["Index\tName\tType\tX_px\tY_px\tWidth_px\tHeight_px\tVisible"]
            for (i, r) in input.managedROIs.prefix(cap).enumerated() {
                lines.append("\(i + 1)\t\(r.name)\t\(r.type.displayName)\t\(Int(r.bounds.minX.rounded()))\t\(Int(r.bounds.minY.rounded()))\t\(Int(r.bounds.width.rounded()))\t\(Int(r.bounds.height.rounded()))\t\(r.isVisible ? "Yes" : "No")")
            }
            if input.managedROIs.count > cap {
                lines.append("… (\(input.managedROIs.count - cap) more ROIs)")
            }
            return lines.joined(separator: "\n")

        case .maskTIFFs:
            let layers = effectiveMaskLayers(for: input)
            guard !layers.isEmpty else { return "No segmentation mask layers to write as 16-bit TIFF." }
            var lines = ["Layer\tSource\tObjects\tDimensions\tOutput_File"]
            for (i, l) in layers.enumerated() {
                let slug = sanitizeSlug(l.name, fallback: "layer_\(i + 1)")
                lines.append("\(l.name)\t\(l.source.rawValue)\t\(l.objectCount)\t\(l.plane.width)×\(l.plane.height)\tmasks/\(slug)_mask.tif")
            }
            return lines.joined(separator: "\n")

        case .displayRecipe:
            let recipe = DisplayRecipe.capture(
                from: input.bundle,
                showScaleBar: input.showScaleBar,
                showMasks: input.showMasks,
                showClipOverlay: input.showClipOverlay
            )
            if let data = try? recipe.encodeJSON(), let text = String(data: data, encoding: .utf8) {
                return truncate(text)
            }
            return "Display recipe unavailable."

        case .manifest:
            let manifest = DataExportManifest(
                imageTitle: input.bundle.title,
                widthPx: input.bundle.width,
                heightPx: input.bundle.height,
                physicalSizeXUm: input.bundle.hasValidCalibration ? input.bundle.physicalSizeXUm : nil,
                physicalSizeYUm: input.bundle.hasValidCalibration ? input.bundle.effectivePhysicalSizeYUm : nil,
                channels: input.bundle.channels.map(\.label),
                files: []
            )
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let data = try? enc.encode(manifest), let text = String(data: data, encoding: .utf8) {
                return text
            }
            return "Manifest preview unavailable."
        }
    }

    /// Builds a clean multi-section TSV string ready for 1-click clipboard paste into Excel, Prism, or R.
    public static func buildCombinedSummaryTSV(input: DataExportInput, selection: DataExportSelection) -> String {
        var sections: [String] = []
        let b = input.bundle
        let calStr = b.hasValidCalibration ? String(format: "%.4f µm/px", b.physicalSizeXUm ?? 0) : "uncalibrated"
        sections.append("# Fieldglass Quantitative Summary · \(b.title) · \(b.width)x\(b.height) px · \(calStr)")

        if selection.includedKinds.contains(.roiMeasurements) {
            let results = resolvedROIMeasurements(for: input)
            if !results.isEmpty {
                let body = selection.includeTidyLongFormROI
                    ? formatROIMeasurementsLong(results, delimiter: "\t")
                    : ROIMeasurementEngine.formatTable(results, delimiter: "\t")
                sections.append("# SECTION: ROI Multi-Channel Stats\n" + body.trimmingCharacters(in: .newlines))
            }
        }

        if selection.includedKinds.contains(.maskObjectStats) {
            let layers = effectiveMaskLayers(for: input, selection: selection)
            for layer in layers {
                let summary = resolvedMaskStats(for: layer, input: input)
                if !summary.objects.isEmpty {
                    sections.append("# SECTION: Mask Object Stats (\(layer.name))\n" + MaskStatsEngine.formatTable(summary, delimiter: "\t").trimmingCharacters(in: .newlines))
                }
            }
        }

        if selection.includedKinds.contains(.spotDetections), !input.spots.isEmpty {
            let table = formatSpotsTable(
                input.spots,
                physicalSizeXUm: b.hasValidCalibration ? b.physicalSizeXUm : nil,
                physicalSizeYUm: b.hasValidCalibration ? b.effectivePhysicalSizeYUm : nil,
                delimiter: "\t"
            )
            sections.append("# SECTION: Spot Detections\n" + table.trimmingCharacters(in: .newlines))
        }

        if selection.includedKinds.contains(.colocalization), let coloc = input.colocalization {
            sections.append("# SECTION: 2D Colocalization\n" + formatColocalizationTable(coloc, delimiter: "\t").trimmingCharacters(in: .newlines))
        }

        if selection.includedKinds.contains(.lineProfile), let lp = input.lineProfile, lp.sampleCount > 0 {
            sections.append("# SECTION: Ruler Line Profile\n" + formatLineProfileTable(lp, delimiter: "\t").trimmingCharacters(in: .newlines))
        }

        if selection.includedKinds.contains(.timeSeries), let ts = input.timeSeries, ts.frameCount >= 2 {
            sections.append("# SECTION: Time-Series Trajectory\n" + formatTimeSeriesTable(ts, delimiter: "\t").trimmingCharacters(in: .newlines))
        }

        if selection.includedKinds.contains(.thresholdParticles), let tp = input.thresholdParticles, !tp.particles.isEmpty {
            sections.append("# SECTION: Threshold Particles\n" + formatThresholdParticlesTable(tp, channelLabel: input.thresholdChannelLabel, delimiter: "\t").trimmingCharacters(in: .newlines))
        }

        return sections.joined(separator: "\n\n") + "\n"
    }

    // MARK: - Complete Folder Bundle Export

    /// Writes every selected dataset plus an optional `dataset_manifest.json` into `directoryURL` and returns all written file URLs.
    @discardableResult
    public static func exportBundle(
        input: DataExportInput,
        selection: DataExportSelection,
        to directoryURL: URL
    ) throws -> [URL] {
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        var written: [URL] = []
        var manifestFiles: [DataExportManifestFileEntry] = []

        func record(_ url: URL, relativePath: String, kind: DataStatsDatasetKind, rowCount: Int?) {
            written.append(url)
            let bytes = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
            manifestFiles.append(DataExportManifestFileEntry(
                relativePath: relativePath,
                kind: kind.rawValue,
                rowCount: rowCount,
                byteCount: bytes
            ))
        }

        // 1. ROI Multi-Channel Stats (+ optional tidy long-form CSV)
        if selection.includedKinds.contains(.roiMeasurements) {
            let results = resolvedROIMeasurements(for: input)
            if !results.isEmpty {
                let csv = ROIMeasurementEngine.formatTable(results, delimiter: ",")
                let url = directoryURL.appendingPathComponent("roi_measurements.csv")
                try csv.write(to: url, atomically: true, encoding: .utf8)
                let rowCount = results.reduce(0) { $0 + $1.channels.count }
                record(url, relativePath: "roi_measurements.csv", kind: .roiMeasurements, rowCount: rowCount)

                if selection.includeTidyLongFormROI {
                    let longCSV = formatROIMeasurementsLong(results, delimiter: ",")
                    let longURL = directoryURL.appendingPathComponent("roi_measurements_long.csv")
                    try longCSV.write(to: longURL, atomically: true, encoding: .utf8)
                    let longRows = max(0, longCSV.split(separator: "\n").count - 1)
                    record(longURL, relativePath: "roi_measurements_long.csv", kind: .roiMeasurements, rowCount: longRows)
                }
            }
        }

        // 2. Mask Object Stats (one CSV per selected mask layer, computed on-the-fly if needed)
        let layers = effectiveMaskLayers(for: input, selection: selection)
        if selection.includedKinds.contains(.maskObjectStats), !layers.isEmpty {
            var usedSlugs = Set<String>()
            for (idx, layer) in layers.enumerated() {
                let summary = resolvedMaskStats(for: layer, input: input)
                guard !summary.objects.isEmpty else { continue }
                let slug = uniqueSlug(layer.name, fallback: "layer_\(idx + 1)", used: &usedSlugs)
                let filename = "mask_stats_\(slug).csv"
                let url = directoryURL.appendingPathComponent(filename)
                let csv = MaskStatsEngine.formatTable(summary, delimiter: ",")
                try csv.write(to: url, atomically: true, encoding: .utf8)
                record(url, relativePath: filename, kind: .maskObjectStats, rowCount: summary.objects.count)
            }
        }

        // 3. Spot Detections
        if selection.includedKinds.contains(.spotDetections), !input.spots.isEmpty {
            let csv = formatSpotsTable(
                input.spots,
                physicalSizeXUm: input.bundle.hasValidCalibration ? input.bundle.physicalSizeXUm : nil,
                physicalSizeYUm: input.bundle.hasValidCalibration ? input.bundle.effectivePhysicalSizeYUm : nil,
                delimiter: ","
            )
            let url = directoryURL.appendingPathComponent("spots.csv")
            try csv.write(to: url, atomically: true, encoding: .utf8)
            record(url, relativePath: "spots.csv", kind: .spotDetections, rowCount: input.spots.count)
        }

        // 4. 2D Colocalization
        if selection.includedKinds.contains(.colocalization), let coloc = input.colocalization {
            let csv = formatColocalizationTable(coloc, delimiter: ",")
            let url = directoryURL.appendingPathComponent("colocalization.csv")
            try csv.write(to: url, atomically: true, encoding: .utf8)
            record(url, relativePath: "colocalization.csv", kind: .colocalization, rowCount: 1)
        }

        // 5. Ruler Line Profile
        if selection.includedKinds.contains(.lineProfile), let lp = input.lineProfile, lp.sampleCount > 0 {
            let csv = formatLineProfileTable(lp, delimiter: ",")
            let url = directoryURL.appendingPathComponent("line_profile.csv")
            try csv.write(to: url, atomically: true, encoding: .utf8)
            record(url, relativePath: "line_profile.csv", kind: .lineProfile, rowCount: lp.sampleCount)
        }

        // 6. Time-Series / Photobleaching Trajectory
        if selection.includedKinds.contains(.timeSeries), let ts = input.timeSeries, ts.frameCount >= 2 {
            let csv = formatTimeSeriesTable(ts, delimiter: ",")
            let url = directoryURL.appendingPathComponent("time_series.csv")
            try csv.write(to: url, atomically: true, encoding: .utf8)
            record(url, relativePath: "time_series.csv", kind: .timeSeries, rowCount: ts.frameCount)
        }

        // 7. Threshold Particles
        if selection.includedKinds.contains(.thresholdParticles), let tp = input.thresholdParticles, !tp.particles.isEmpty {
            let csv = formatThresholdParticlesTable(tp, channelLabel: input.thresholdChannelLabel, delimiter: ",")
            let url = directoryURL.appendingPathComponent("threshold_particles.csv")
            try csv.write(to: url, atomically: true, encoding: .utf8)
            record(url, relativePath: "threshold_particles.csv", kind: .thresholdParticles, rowCount: tp.particles.count)
        }

        // 8. ImageJ RoiSet.zip
        if selection.includedKinds.contains(.roiSetZip), !input.managedROIs.isEmpty {
            let url = directoryURL.appendingPathComponent("RoiSet.zip")
            try ImageJROICodec.save(input.managedROIs, to: url)
            record(url, relativePath: "RoiSet.zip", kind: .roiSetZip, rowCount: input.managedROIs.count)
        }

        // 9. 16-bit Mask TIFFs (`masks/<slug>_mask.tif`)
        if selection.includedKinds.contains(.maskTIFFs), !layers.isEmpty {
            let masksDir = directoryURL.appendingPathComponent("masks", isDirectory: true)
            try FileManager.default.createDirectory(at: masksDir, withIntermediateDirectories: true)
            var usedSlugs = Set<String>()
            for (idx, layer) in layers.enumerated() {
                let slug = uniqueSlug(layer.name, fallback: "layer_\(idx + 1)", used: &usedSlugs)
                let filename = "\(slug)_mask.tif"
                let url = masksDir.appendingPathComponent(filename)
                let effPlane = layer.effectivePlane()
                let activeCount = layer.activeObjectCount
                let ch = LoadedChannel(
                    index: 0,
                    label: layer.name,
                    wavelengthNm: nil,
                    plane: effPlane,
                    stats: HistogramMath.computeStats(pixels: effPlane.pixels),
                    rawSiblingURL: nil,
                    rawPlane: nil,
                    display: ChannelDisplaySettings(blackPoint: 0, whitePoint: 65535, gamma: 1.0, tint: .gray, lut: .grayscale)
                )
                let maskBundle = ChannelBundle(
                    title: layer.name,
                    sourceDirectory: masksDir,
                    width: effPlane.width,
                    height: effPlane.height,
                    channels: [ch],
                    physicalSizeXUm: input.bundle.hasValidCalibration ? input.bundle.physicalSizeXUm : nil,
                    physicalSizeYUm: input.bundle.hasValidCalibration ? input.bundle.effectivePhysicalSizeYUm : nil,
                    isLabelMask: true,
                    maskCellCount: activeCount
                )
                try HeadlessExporter.writeRaw16BitTIFF(bundle: maskBundle, to: url, showRaw: false, preserveAllChannels: true)
                record(url, relativePath: "masks/\(filename)", kind: .maskTIFFs, rowCount: activeCount)
            }
        }

        // 10. Display Recipe JSON
        if selection.includedKinds.contains(.displayRecipe), !input.bundle.channels.isEmpty {
            let url = directoryURL.appendingPathComponent("display_recipe.fieldglass.json")
            let recipe = DisplayRecipe.capture(
                from: input.bundle,
                showScaleBar: input.showScaleBar,
                showMasks: input.showMasks,
                showClipOverlay: input.showClipOverlay
            )
            try recipe.save(to: url)
            record(url, relativePath: "display_recipe.fieldglass.json", kind: .displayRecipe, rowCount: input.bundle.channels.count)
        }

        // 11. Analysis Provenance Manifest JSON
        if selection.includeManifest && selection.includedKinds.contains(.manifest) {
            let channelNames = input.bundle.channels.enumerated().map { idx, ch -> String in
                let custom = selection.customChannelNames[idx]?.trimmingCharacters(in: .whitespacesAndNewlines)
                return (custom?.isEmpty == false ? custom! : ch.label)
            }
            let manifest = DataExportManifest(
                imageTitle: input.bundle.title,
                widthPx: input.bundle.width,
                heightPx: input.bundle.height,
                physicalSizeXUm: input.bundle.hasValidCalibration ? input.bundle.physicalSizeXUm : nil,
                physicalSizeYUm: input.bundle.hasValidCalibration ? input.bundle.effectivePhysicalSizeYUm : nil,
                channels: channelNames,
                files: manifestFiles
            )
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try enc.encode(manifest)
            let url = directoryURL.appendingPathComponent("dataset_manifest.json")
            try data.write(to: url, options: .atomic)
            written.append(url)
        }

        return written
    }

    private static func sanitizeSlug(_ raw: String, fallback: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let cleaned = String(raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" })
        var collapsed = cleaned
        while collapsed.contains("__") {
            collapsed = collapsed.replacingOccurrences(of: "__", with: "_")
        }
        let trimmed = collapsed.trimmingCharacters(in: CharacterSet(charactersIn: "_-")).lowercased()
        return trimmed.isEmpty ? fallback : trimmed
    }

    private static func uniqueSlug(_ raw: String, fallback: String, used: inout Set<String>) -> String {
        let base = sanitizeSlug(raw, fallback: fallback)
        if used.insert(base).inserted { return base }
        var n = 2
        while !used.insert("\(base)_\(n)").inserted { n += 1 }
        return "\(base)_\(n)"
    }
}
