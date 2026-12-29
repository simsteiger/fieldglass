import CoreGraphics
import Foundation

// MARK: - Unified Quantitative Data & Stats Output Layer

public enum DataStatsDatasetKind: String, CaseIterable, Identifiable, Sendable, Hashable {
    case customSummary = "Custom Summary Table"
    case roiMeasurements = "ROI Multi-Channel Stats"
    case maskObjectStats = "Mask Object Stats"
    case spotDetections = "Spot Detections"
    case compartmentAnalysis = "Compartment Breakdown"
    case spotOverlapClusters = "Multi-Color Spot Overlaps"
    case colocalization = "2D Colocalization"
    case lineProfile = "Ruler Line Profile"
    case timeSeries = "Time-Series Trajectory"
    case thresholdParticles = "Threshold Particles"
    case roiCoordinates = "ROI Coordinates (CSV + GeoJSON)"
    case roiSetZip = "ImageJ RoiSet.zip"
    case maskTIFFs = "16-bit Mask TIFFs"
    case displayRecipe = "Display Recipe JSON"
    case manifest = "Provenance Manifest JSON"

    public var id: String { rawValue }

    public var defaultFilename: String {
        switch self {
        case .customSummary: return "custom_summary.csv"
        case .roiMeasurements: return "roi_measurements.csv"
        case .maskObjectStats: return "mask_stats_<layer>.csv"
        case .spotDetections: return "spots.csv"
        case .compartmentAnalysis: return "compartment_cells.csv"
        case .spotOverlapClusters: return "spot_overlap_clusters.csv"
        case .colocalization: return "colocalization.csv"
        case .lineProfile: return "line_profile.csv"
        case .timeSeries: return "time_series.csv"
        case .thresholdParticles: return "threshold_particles.csv"
        case .roiCoordinates: return "roi_coordinates.csv"
        case .roiSetZip: return "RoiSet.zip"
        case .maskTIFFs: return "masks/<layer>_mask.tif"
        case .displayRecipe: return "display_recipe.fieldglass.json"
        case .manifest: return "dataset_manifest.json"
        }
    }

    public var isTabular: Bool {
        switch self {
        case .customSummary, .roiMeasurements, .maskObjectStats, .spotDetections,
             .compartmentAnalysis, .spotOverlapClusters, .colocalization,
             .lineProfile, .timeSeries, .thresholdParticles, .roiCoordinates:
            return true
        case .roiSetZip, .maskTIFFs, .displayRecipe, .manifest:
            return false
        }
    }
}

public typealias DataExportDatasetKind = DataStatsDatasetKind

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
    /// Configuration for `.customSummary` (`custom_summary.csv` & `custom_summary.md`).
    public var summaryConfig: SummaryConfig
    /// Optional subset of spot layer IDs (from `DataExportInput.spotRuns`) to combine/export (`nil` = default/all).
    public var selectedSpotLayerIDs: Set<String>?
    /// Optional subset of ROI IDs to filter exported ROI measurements and `RoiSet.zip` (`nil` = all ROIs).
    public var selectedROIIDs: Set<UUID>?
    /// Optional explicit spatial compartment configuration for `.compartmentAnalysis`.
    public var compartmentConfig: CompartmentSelectionConfig?

    public init(
        includedKinds: Set<DataStatsDatasetKind> = Set(DataStatsDatasetKind.allCases),
        includeTidyLongFormROI: Bool = false,
        includeManifest: Bool = true,
        selectedMaskLayerIDs: Set<UUID>? = nil,
        customChannelNames: [Int: String] = [:],
        summaryConfig: SummaryConfig = .publication,
        selectedSpotLayerIDs: Set<String>? = nil,
        selectedROIIDs: Set<UUID>? = nil,
        compartmentConfig: CompartmentSelectionConfig? = nil
    ) {
        self.includedKinds = includedKinds
        self.includeTidyLongFormROI = includeTidyLongFormROI
        self.includeManifest = includeManifest
        self.selectedMaskLayerIDs = selectedMaskLayerIDs
        self.customChannelNames = customChannelNames
        self.summaryConfig = summaryConfig
        self.selectedSpotLayerIDs = selectedSpotLayerIDs
        self.selectedROIIDs = selectedROIIDs
        self.compartmentConfig = compartmentConfig
    }
}

public struct DataExportLineProfile: Sendable, Equatable {
    public let widthPx: Int
    public let channelLabels: [String]
    public let pointsX: [Int]
    public let pointsY: [Int]
    /// Width-averaged raw uint16 values: `values[channel][pointIndex]`.
    public let values: [[UInt16]]
    /// Optional width-averaged physical intensity values: `physicalValues[channel][pointIndex]`.
    public let physicalValues: [[Double]]?
    public let physicalSizeXUm: Double?
    public let physicalSizeYUm: Double?

    public init(
        widthPx: Int,
        channelLabels: [String],
        pointsX: [Int],
        pointsY: [Int],
        values: [[UInt16]],
        physicalValues: [[Double]]? = nil,
        physicalSizeXUm: Double? = nil,
        physicalSizeYUm: Double? = nil
    ) {
        self.widthPx = widthPx
        self.channelLabels = channelLabels
        self.pointsX = pointsX
        self.pointsY = pointsY
        self.values = values
        self.physicalValues = physicalValues
        self.physicalSizeXUm = physicalSizeXUm
        self.physicalSizeYUm = physicalSizeYUm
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
    public let colocalizations: [ColocalizationResult]
    public let lineProfile: DataExportLineProfile?
    public let timeSeries: TimeSeriesProfile?
    public let thresholdParticles: ParticleAnalysisSummary?
    public let thresholdChannelLabel: String?
    public let showScaleBar: Bool
    public let showMasks: Bool
    public let showClipOverlay: Bool
    public let spotRuns: [SpotiflowRun]
    public let spotOverlapRadiusPx: Double
    public let precomputedCompartmentAnalysis: CompartmentAnalysisResult?
    public let psfResults: [SpotPSFResult]?
    public let cachedMaskStatsFingerprint: String?
    public let maskPlanes32ByID: [UUID: MaskPlane]
    public let imagePixelGeneration: Int
    public var roiMeasurementsFingerprint: String?
    public var spotCompartmentByKey: [String: String]
    public var spotOverlapByKey: [String: String]
    public var exportProvenanceNote: String?
    /// Explicit CSR spatial domain area (in px²) for multi-color spot overlap enrichment (overrides fallback heuristics).
    public var csrDomainAreaPx: Double?
    /// When `true`, spots in `DataExportInput` were filtered strictly to inside-cell detections (domain area = active mask cell pixels, never full unmasked image).
    public var inCellsOnly: Bool
    /// Monotonic spot curation version counter (included in ROI & mask fingerprints for cache invalidation).
    public var spotCurationVersion: Int
    /// Active per-channel spot probability thresholds (included in ROI & mask fingerprints).
    public var spotChannelThresholds: [String: Double]
    /// Active partner sampling transform applied during ROI measurement & provenance reporting.
    public var partnerTransform: PartnerSamplingTransform
    /// Optional explicit human-readable summary of the active partner registration transform.
    public var partnerTransformSummary: String?
    /// Custom Multi-Class Cell Counter class labels (`1...8`) for formatting `cell_class` in mask exports.
    public let counterClassNames: [Int: String]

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
        showClipOverlay: Bool = false,
        spotRuns: [SpotiflowRun] = [],
        spotOverlapRadiusPx: Double = 2.5,
        precomputedCompartmentAnalysis: CompartmentAnalysisResult? = nil,
        psfResults: [SpotPSFResult]? = nil,
        cachedMaskStatsFingerprint: String? = nil,
        maskPlanes32ByID: [UUID: MaskPlane] = [:],
        imagePixelGeneration: Int = 0,
        roiMeasurementsFingerprint: String? = nil,
        spotCompartmentByKey: [String: String] = [:],
        spotOverlapByKey: [String: String] = [:],
        exportProvenanceNote: String? = nil,
        colocalizations: [ColocalizationResult] = [],
        csrDomainAreaPx: Double? = nil,
        inCellsOnly: Bool = false,
        spotCurationVersion: Int = 0,
        spotChannelThresholds: [String: Double] = [:],
        partnerTransform: PartnerSamplingTransform = .identity,
        partnerTransformSummary: String? = nil,
        counterClassNames: [Int: String] = [:]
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
        self.colocalizations = colocalizations
        self.lineProfile = lineProfile
        self.timeSeries = timeSeries
        self.thresholdParticles = thresholdParticles
        self.thresholdChannelLabel = thresholdChannelLabel
        self.showScaleBar = showScaleBar
        self.showMasks = showMasks
        self.showClipOverlay = showClipOverlay
        self.spotRuns = spotRuns
        self.spotOverlapRadiusPx = spotOverlapRadiusPx
        self.precomputedCompartmentAnalysis = precomputedCompartmentAnalysis
        self.psfResults = psfResults
        self.cachedMaskStatsFingerprint = cachedMaskStatsFingerprint
        self.maskPlanes32ByID = maskPlanes32ByID
        self.imagePixelGeneration = imagePixelGeneration
        self.roiMeasurementsFingerprint = roiMeasurementsFingerprint
        self.spotCompartmentByKey = spotCompartmentByKey
        self.spotOverlapByKey = spotOverlapByKey
        self.exportProvenanceNote = exportProvenanceNote
        self.csrDomainAreaPx = csrDomainAreaPx
        self.inCellsOnly = inCellsOnly
        self.spotCurationVersion = spotCurationVersion
        self.spotChannelThresholds = spotChannelThresholds
        self.partnerTransform = partnerTransform
        self.partnerTransformSummary = partnerTransformSummary
        self.counterClassNames = counterClassNames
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

public struct DataExportManifestSettings: Codable, Sendable, Equatable {
    public let showRaw: Bool
    public let thresholdChannel: String?
    public let thresholdLower: UInt16?
    public let thresholdUpper: UInt16?
    public let compartmentRule: String?
    public let compartmentPrimaryMask: String?
    public let compartmentSecondaryMask: String?
    public let compartmentRimWidthPx: Int?
    public let spotOverlapRadiusPx: Double?
    public let spotModelName: String?

    public init(
        showRaw: Bool = false,
        thresholdChannel: String? = nil,
        thresholdLower: UInt16? = nil,
        thresholdUpper: UInt16? = nil,
        compartmentRule: String? = nil,
        compartmentPrimaryMask: String? = nil,
        compartmentSecondaryMask: String? = nil,
        compartmentRimWidthPx: Int? = nil,
        spotOverlapRadiusPx: Double? = nil,
        spotModelName: String? = nil
    ) {
        self.showRaw = showRaw
        self.thresholdChannel = thresholdChannel
        self.thresholdLower = thresholdLower
        self.thresholdUpper = thresholdUpper
        self.compartmentRule = compartmentRule
        self.compartmentPrimaryMask = compartmentPrimaryMask
        self.compartmentSecondaryMask = compartmentSecondaryMask
        self.compartmentRimWidthPx = compartmentRimWidthPx
        self.spotOverlapRadiusPx = spotOverlapRadiusPx
        self.spotModelName = spotModelName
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
    public let provenanceNote: String?
    public let activeSettings: DataExportManifestSettings?
    public let overviewDownsampleFactor: Int?
    public let originalWidthPx: Int?
    public let originalHeightPx: Int?
    public let intensityCalibrationNotes: [String]?
    public let partnerTransformSummary: String?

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
        files: [DataExportManifestFileEntry],
        provenanceNote: String? = nil,
        activeSettings: DataExportManifestSettings? = nil,
        overviewDownsampleFactor: Int? = nil,
        originalWidthPx: Int? = nil,
        originalHeightPx: Int? = nil,
        intensityCalibrationNotes: [String]? = nil,
        partnerTransformSummary: String? = nil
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
        self.provenanceNote = provenanceNote
        self.activeSettings = activeSettings
        self.overviewDownsampleFactor = overviewDownsampleFactor
        self.originalWidthPx = originalWidthPx
        self.originalHeightPx = originalHeightPx
        self.intensityCalibrationNotes = intensityCalibrationNotes
        self.partnerTransformSummary = partnerTransformSummary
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
            return layers.filter { filter.contains($0.id) }
        }
        return layers
    }

    public static func effectiveROIs(for input: DataExportInput, selection: DataExportSelection? = nil) -> [ImageJROI] {
        if let filter = selection?.selectedROIIDs {
            return input.managedROIs.filter { filter.contains($0.id) }
        }
        return input.managedROIs
    }

    public static func effectiveSpotSources(for input: DataExportInput, selection: DataExportSelection? = nil) -> [LabeledSpotSource] {
        let base: [LabeledSpotSource]
        if !input.spotRuns.isEmpty {
            base = input.spotRuns.map { LabeledSpotSource(id: $0.id, name: $0.name, spots: $0.dataset.spots) }
        } else if !input.spots.isEmpty {
            base = [LabeledSpotSource(id: "active", name: input.spotModelName ?? "Active Spots", spots: input.spots)]
        } else {
            base = []
        }
        if let filter = selection?.selectedSpotLayerIDs {
            return base.filter { filter.contains($0.id) }
        }
        return base
    }

    public static func effectiveSpots(for input: DataExportInput, selection: DataExportSelection? = nil) -> [SpotiflowSpot] {
        effectiveSpotSources(for: input, selection: selection).flatMap(\.spots)
    }

    public static func resolvedColocalizations(for input: DataExportInput) -> [ColocalizationResult] {
        if !input.colocalizations.isEmpty {
            return input.colocalizations
        }
        return input.colocalization.map { [$0] } ?? []
    }

    public static func availability(for input: DataExportInput, selection: DataExportSelection? = nil) -> [DataDatasetAvailability] {
        let layers = effectiveMaskLayers(for: input, selection: selection)
        let totalMaskObjects = layers.reduce(0) { $0 + $1.activeObjectCount }
        let rois = effectiveROIs(for: input, selection: selection)
        let filteredMeasCount: Int = {
            if let filter = selection?.selectedROIIDs {
                return input.roiMeasurements.filter { filter.contains($0.roiID) }.count
            }
            return input.roiMeasurements.count
        }()
        let roiCount = max(filteredMeasCount, rois.count)
        let spots = effectiveSpots(for: input, selection: selection)
        let colocs = resolvedColocalizations(for: input)
        let lineCount = input.lineProfile?.sampleCount ?? 0
        let tsFrames = input.timeSeries?.frameCount ?? 0
        let particleCount = input.thresholdParticles?.particleCount ?? 0
        let compResult = resolvedCompartmentAnalysis(for: input, selection: selection)
        let overlapResult = resolvedSpotOverlapAnalysis(for: input, selection: selection)

        let summaryCfg = selection?.summaryConfig ?? .publication
        var summarySources: [String] = []
        if roiCount > 0 { summarySources.append("ROIs") }
        if !layers.isEmpty && totalMaskObjects > 0 { summarySources.append("Masks") }
        if summaryCfg.includeSpots && !spots.isEmpty { summarySources.append("Spots") }
        if particleCount > 0 { summarySources.append("Particles") }
        if compResult != nil { summarySources.append("Compartments") }
        if summaryCfg.includeSpots && overlapResult != nil { summarySources.append("Spot Overlaps") }
        if summaryCfg.includeIntensity && !colocs.isEmpty { summarySources.append("2D Colocalization") }

        return [
            DataDatasetAvailability(
                kind: .customSummary,
                isAvailable: !summarySources.isEmpty,
                itemCount: summarySources.count,
                detail: !summarySources.isEmpty
                    ? "Summary of \(summarySources.joined(separator: " + "))"
                    : "Measure ROIs, masks, spots, compartments, overlaps, coloc, or particles first"
            ),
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
                isAvailable: !spots.isEmpty,
                itemCount: spots.count,
                detail: !spots.isEmpty
                    ? "\(spots.count) passing spots" + (input.spotModelName.map { " (\($0))" } ?? "")
                    : "No active Spotiflow / RS-FISH spots"
            ),
            DataDatasetAvailability(
                kind: .compartmentAnalysis,
                isAvailable: compResult != nil,
                itemCount: compResult.map { ($0.config.rule == .outsidePrimary || $0.cells.isEmpty) ? $0.matchingSpots.count : $0.cells.count } ?? 0,
                detail: compResult.map { res in
                    "\(res.cells.count) cells · \(res.matchingSpots.count) spots (\(res.config.rule.shortLabel))"
                } ?? "Load masks + spots or ≥2 mask layers"
            ),
            DataDatasetAvailability(
                kind: .spotOverlapClusters,
                isAvailable: !(overlapResult?.clusters.isEmpty ?? true),
                itemCount: overlapResult?.clusters.count ?? 0,
                detail: overlapResult.map { res in
                    if res.clusters.isEmpty {
                        return "0 clusters within \(String(format: "%.1f", res.radiusPx)) px across \(res.channelLabels.count) ch"
                    }
                    return "\(res.clusters.count) cluster\(res.clusters.count == 1 ? "" : "s") across \(res.channelLabels.count) ch (r=\(String(format: "%.1f", res.radiusPx)) px)"
                } ?? "Need spots in ≥2 fluorescence channels"
            ),
            DataDatasetAvailability(
                kind: .colocalization,
                isAvailable: !colocs.isEmpty,
                itemCount: colocs.count,
                detail: {
                    if colocs.count > 1 {
                        let maxR = colocs.map(\.pearsonR).max() ?? 0
                        return String(format: "%d pairs · max r=%.3f", colocs.count, maxR)
                    }
                    if let single = colocs.first {
                        return String(format: "%@ vs %@ · r=%.3f", single.channelALabel, single.channelBLabel, single.pearsonR)
                    }
                    return "Configure pairs here or run in Analysis Studio"
                }()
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
                kind: .roiCoordinates,
                isAvailable: !rois.isEmpty,
                itemCount: rois.count,
                detail: !rois.isEmpty
                    ? "\(rois.count) ROI\(rois.count == 1 ? "" : "s") · CSV pixel vertices + GeoJSON"
                    : "No managed ROIs in session"
            ),
            DataDatasetAvailability(
                kind: .roiSetZip,
                isAvailable: !rois.isEmpty,
                itemCount: rois.count,
                detail: !rois.isEmpty
                    ? "\(rois.count) ImageJ-native .roi entries"
                    : "No managed ROIs in session"
            ),
            DataDatasetAvailability(
                kind: .maskTIFFs,
                isAvailable: !layers.isEmpty,
                itemCount: layers.count,
                detail: {
                    guard !layers.isEmpty else { return "No mask layers loaded" }
                    let count32 = layers.filter { is32BitMaskLayer($0, input: input) }.count
                    let depthLabel: String
                    if count32 == layers.count {
                        depthLabel = "32-bit"
                    } else if count32 > 0 {
                        depthLabel = "16/32-bit"
                    } else {
                        depthLabel = "16-bit"
                    }
                    return "\(layers.count) lossless \(depthLabel) label TIFF\(layers.count == 1 ? "" : "s") · \(totalMaskObjects) active object\(totalMaskObjects == 1 ? "" : "s")"
                }()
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

    private static func is32BitMaskLayer(_ layer: SegmentationMaskLayer, input: DataExportInput) -> Bool {
        if input.maskPlanes32ByID[layer.id] != nil {
            return true
        }
        return layer.objectCount > Int(UInt16.max)
    }

    private static func buildROISignature(_ rois: [ImageJROI]) -> String {
        rois.map { r in
            let b = r.bounds
            let x = Int((b.minX * 100.0).rounded())
            let y = Int((b.minY * 100.0).rounded())
            let w = Int((b.width * 100.0).rounded())
            let h = Int((b.height * 100.0).rounded())
            return "\(r.id.uuidString):\(r.name):\(r.type.rawValue):\(r.isVisible ? 1 : 0):\(r.isFlagged ? 1 : 0):\(r.isBackground ? 1 : 0):\(x),\(y),\(w),\(h):\(r.points.count)"
        }.joined(separator: ";")
    }

    private static func buildBackgroundROISignature(_ rois: [ImageJROI]) -> String {
        let activeBG = rois.filter { $0.isBackground && $0.isVisible }
        guard !activeBG.isEmpty else { return "none" }
        return activeBG.map { r in
            let b = r.bounds
            let x = Int((b.minX * 100.0).rounded())
            let y = Int((b.minY * 100.0).rounded())
            let w = Int((b.width * 100.0).rounded())
            let h = Int((b.height * 100.0).rounded())
            let ptsSig = r.points.map {
                "\(Int(($0.x * 100.0).rounded())),\(Int(($0.y * 100.0).rounded()))"
            }.joined(separator: ".")
            return "\(r.id.uuidString):\(r.type.rawValue):\(x),\(y),\(w),\(h):\(r.points.count):\(ptsSig)"
        }.joined(separator: ";")
    }

    private static func formatFingerprintCal(_ value: Double?) -> String {
        guard let v = value, v.isFinite, v > 0 else { return "none" }
        return String(format: "%.6f", v)
    }

    private static func formatFingerprintChannelThresholds(_ thresholds: [String: Double]) -> String {
        guard !thresholds.isEmpty else { return "none" }
        return thresholds.keys.sorted().map { key in
            let safeKey = key
                .replacingOccurrences(of: "|", with: "%7C")
                .replacingOccurrences(of: "=", with: "%3D")
                .replacingOccurrences(of: ",", with: "%2C")
            let val = thresholds[key] ?? 0
            let valStr = val.isFinite ? String(format: "%.4f", val) : "nan"
            return "\(safeKey):\(valStr)"
        }.joined(separator: ",")
    }

    private static func formatFingerprintPartnerTransform(_ summary: String?) -> String {
        guard let trimmed = summary?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return "identity"
        }
        return trimmed
            .replacingOccurrences(of: "|", with: "%7C")
            .replacingOccurrences(of: "=", with: "%3D")
    }

    private static func resolvedPartnerTransformSummary(for input: DataExportInput) -> String? {
        if let explicit = input.partnerTransformSummary?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
            return explicit
        }
        guard !input.partnerTransform.isIdentity else { return nil }
        return input.partnerTransform.summaryDescription
    }

    private static func resolvedIntensityCalibrationNotes(
        for input: DataExportInput,
        customNames: [Int: String]
    ) -> [String]? {
        var notes: [String] = []
        for (offset, ch) in input.bundle.channels.enumerated() {
            let plane = input.showRaw ? (ch.rawPlane ?? ch.plane) : ch.plane
            let cal = plane.intensityCalibration
            if !cal.isIdentity {
                let name = resolvedCustomChannelName(channelIndex: ch.index, offset: offset, fallback: ch.label, customNames: customNames)
                notes.append("\(name): \(cal.summaryDescription)")
            }
        }
        if let partner = input.partner {
            for ch in partner.channels {
                let plane = input.showRaw ? (ch.rawPlane ?? ch.plane) : ch.plane
                let cal = plane.intensityCalibration
                if !cal.isIdentity {
                    notes.append("Partner \(ch.label): \(cal.summaryDescription)")
                }
            }
        }
        return notes.isEmpty ? nil : notes
    }

    private static func buildManifest(
        for input: DataExportInput,
        selection: DataExportSelection,
        files: [DataExportManifestFileEntry]
    ) -> DataExportManifest {
        let customNames = selection.customChannelNames
        let channelNames = input.bundle.channels.enumerated().map { offset, ch in
            resolvedCustomChannelName(channelIndex: ch.index, offset: offset, fallback: ch.label, customNames: customNames)
        }
        let dsFactor: Int? = input.bundle.overviewDownsampleFactor > 1 ? input.bundle.overviewDownsampleFactor : nil
        let origW: Int? = input.bundle.originalWidth ?? dsFactor.map { input.bundle.width * $0 }
        let origH: Int? = input.bundle.originalHeight ?? dsFactor.map { input.bundle.height * $0 }
        let calNotes = resolvedIntensityCalibrationNotes(for: input, customNames: customNames)
        let partnerSummary = resolvedPartnerTransformSummary(for: input)

        return DataExportManifest(
            imageTitle: input.bundle.title,
            widthPx: input.bundle.width,
            heightPx: input.bundle.height,
            physicalSizeXUm: input.bundle.hasValidCalibration ? input.bundle.physicalSizeXUm : nil,
            physicalSizeYUm: input.bundle.hasValidCalibration ? input.bundle.effectivePhysicalSizeYUm : nil,
            channels: channelNames,
            files: files,
            provenanceNote: input.exportProvenanceNote,
            activeSettings: buildManifestSettings(for: input, selection: selection),
            overviewDownsampleFactor: dsFactor,
            originalWidthPx: origW,
            originalHeightPx: origH,
            intensityCalibrationNotes: calNotes,
            partnerTransformSummary: partnerSummary
        )
    }

    /// Deterministic freshness fingerprint for cached ROI measurements covering ROI geometry/names/flags,
    /// image pixel generation (Z/T/projection), raw-vs-corrected mode, active mask state, calibration,
    /// spot curation/thresholds, and partner transform summary.
    public static func roiMeasurementsFingerprint(
        rois: [ImageJROI],
        imagePixelGeneration: Int,
        showRaw: Bool,
        maskFingerprint: String?,
        spotCount: Int,
        spotThreshold: Double,
        physicalSizeXUm: Double? = nil,
        physicalSizeYUm: Double? = nil,
        spotCurationVersion: Int = 0,
        spotChannelThresholds: [String: Double] = [:],
        partnerTransformSummary: String? = nil
    ) -> String {
        let roiSig = buildROISignature(rois)
        let rawMask = (maskFingerprint?.isEmpty == false ? maskFingerprint! : "none")
        let escapedMask = rawMask.replacingOccurrences(of: "|", with: "%7C")
        let thrSig = spotThreshold.isFinite ? String(format: "%.4f", spotThreshold) : "nan"
        let pxXSig = formatFingerprintCal(physicalSizeXUm)
        let pxYSig = formatFingerprintCal(physicalSizeYUm ?? physicalSizeXUm)
        let chThrSig = formatFingerprintChannelThresholds(spotChannelThresholds)
        let ptSig = formatFingerprintPartnerTransform(partnerTransformSummary)
        return "rois=\(roiSig)|gen=\(imagePixelGeneration)|raw=\(showRaw ? 1 : 0)|spots=\(spotCount)|thr=\(thrSig)|pxX=\(pxXSig)|pxY=\(pxYSig)|cur=\(spotCurationVersion)|chThr=\(chThrSig)|pt=\(ptSig)|mask=\(escapedMask)"
    }

    /// Deterministic freshness fingerprint for cached mask object stats covering layer identity,
    /// exclusions, flags, raw-vs-corrected mode, Z/T/projection generation, channel labels,
    /// physical calibration, spot curation/thresholds, partner transform, active visible background ROIs,
    /// and active spot list.
    public static func maskStatsFingerprint(
        for layer: SegmentationMaskLayer,
        bundle: ChannelBundle,
        showRaw: Bool,
        spots: [SpotiflowSpot],
        imagePixelGeneration: Int = 0,
        physicalSizeXUm: Double? = nil,
        physicalSizeYUm: Double? = nil,
        spotCurationVersion: Int = 0,
        spotChannelThresholds: [String: Double] = [:],
        partnerTransformSummary: String? = nil,
        managedROIs: [ImageJROI] = []
    ) -> String {
        let excludedSig = layer.excludedCellIDs.sorted().map(String.init).joined(separator: ",")
        let flaggedSig = layer.flaggedCellIDs.sorted().map(String.init).joined(separator: ",")
        let chLabels = bundle.channels.map(\.label).joined(separator: "|")
        let stackSig: String = {
            guard let dims = bundle.stackDimensions else { return "2d" }
            return "z\(dims.currentZ)/\(dims.sizeZ):t\(dims.currentT)/\(dims.sizeT):m\(dims.isMIP ? 1 : 0)"
        }()
        let spotSig: String = {
            if spots.isEmpty { return "0" }
            let firstID = spots.first?.id ?? 0
            let lastID = spots.last?.id ?? 0
            return "\(spots.count):\(firstID):\(lastID)"
        }()
        let effPxX = physicalSizeXUm ?? (bundle.hasValidCalibration ? bundle.physicalSizeXUm : nil)
        let effPxY = physicalSizeYUm ?? (bundle.hasValidCalibration ? bundle.effectivePhysicalSizeYUm : effPxX)
        let pxXSig = formatFingerprintCal(effPxX)
        let pxYSig = formatFingerprintCal(effPxY)
        let chThrSig = formatFingerprintChannelThresholds(spotChannelThresholds)
        let ptSig = formatFingerprintPartnerTransform(partnerTransformSummary)
        let bgSig = buildBackgroundROISignature(managedROIs)
        let classSig: String = layer.cellClasses.isEmpty
            ? ""
            : "|cc=" + layer.cellClasses.keys.sorted().map { "\($0):\(layer.cellClasses[$0]!)" }.joined(separator: ",")
        let predSig: String = layer.predictedCellIDs.isEmpty
            ? ""
            : "|pc=" + layer.predictedCellIDs.sorted().map { cid in
                if let conf = layer.predictedCellConfidences[cid], conf.isFinite {
                    return String(format: "%u:%.3f", cid, conf)
                }
                return "\(cid)"
            }.joined(separator: ",")
        return "\(layer.id.uuidString)|\(layer.name)|\(layer.objectCount)|ex=\(excludedSig)|fl=\(flaggedSig)|raw=\(showRaw ? 1 : 0)|gen=\(imagePixelGeneration)|st=\(stackSig)|pxX=\(pxXSig)|pxY=\(pxYSig)|cur=\(spotCurationVersion)|chThr=\(chThrSig)|pt=\(ptSig)|bg=\(bgSig)|ch=\(chLabels)|sp=\(spotSig)\(classSig)\(predSig)"
    }

    private static func isROIMeasurementsCacheFresh(
        for input: DataExportInput,
        filteredROIs: [ImageJROI],
        filteredCached: [ROIMeasurementResult]
    ) -> Bool {
        guard !filteredCached.isEmpty else { return false }
        if !filteredROIs.isEmpty {
            guard filteredCached.count == filteredROIs.count else { return false }
            let cachedByID = Dictionary(uniqueKeysWithValues: filteredCached.map { ($0.roiID, $0) })
            for roi in filteredROIs {
                guard let m = cachedByID[roi.id],
                      m.roiName == roi.name,
                      m.isFlagged == roi.isFlagged,
                      m.isBackground == roi.isBackground,
                      m.roiType == roi.type else {
                    return false
                }
            }
        }
        if let providedFP = input.roiMeasurementsFingerprint {
            let parts = providedFP.split(separator: "|", omittingEmptySubsequences: false)
            var fields: [String: String] = [:]
            for part in parts {
                if let eq = part.firstIndex(of: "=") {
                    let key = String(part[..<eq])
                    let val = String(part[part.index(after: eq)...])
                    fields[key] = val
                }
            }
            guard let fpROIs = fields["rois"],
                  let fpGenStr = fields["gen"], let fpGen = Int(fpGenStr),
                  let fpRawStr = fields["raw"],
                  let fpMask = fields["mask"],
                  let fpSpotsStr = fields["spots"], let fpSpots = Int(fpSpotsStr) else {
                return false
            }
            let expectedROISig = buildROISignature(input.managedROIs)
            guard fpROIs == expectedROISig,
                  fpGen == input.imagePixelGeneration,
                  fpRawStr == (input.showRaw ? "1" : "0") else {
                return false
            }
            let allSpots = effectiveSpots(for: input, selection: nil)
            guard fpSpots == input.spots.count || fpSpots == allSpots.count else {
                return false
            }
            let expectedPxX = formatFingerprintCal(input.bundle.hasValidCalibration ? input.bundle.physicalSizeXUm : nil)
            let expectedPxY = formatFingerprintCal(input.bundle.hasValidCalibration ? input.bundle.effectivePhysicalSizeYUm : nil)
            if let fpPxX = fields["pxX"], fpPxX != expectedPxX { return false }
            if let fpPxY = fields["pxY"], fpPxY != expectedPxY { return false }
            if let fpCurStr = fields["cur"], Int(fpCurStr) != input.spotCurationVersion { return false }
            let expectedChThr = formatFingerprintChannelThresholds(input.spotChannelThresholds)
            if let fpChThr = fields["chThr"], fpChThr != expectedChThr { return false }
            let partnerSummary = resolvedPartnerTransformSummary(for: input)
            let expectedPT = formatFingerprintPartnerTransform(partnerSummary)
            if let fpPT = fields["pt"], fpPT != expectedPT { return false }

            let layers = effectiveMaskLayers(for: input, selection: nil)
            if !layers.isEmpty && fpMask == "none" { return false }
            if layers.isEmpty && fpMask != "none" { return false }
            let unescapedMask = fpMask.replacingOccurrences(of: "%7C", with: "|")
            if let matchingLayer = layers.first(where: { unescapedMask.hasPrefix("\($0.id.uuidString)|") }) {
                let expectedA = maskStatsFingerprint(
                    for: matchingLayer,
                    bundle: input.bundle,
                    showRaw: input.showRaw,
                    spots: input.spots,
                    imagePixelGeneration: input.imagePixelGeneration,
                    spotCurationVersion: input.spotCurationVersion,
                    spotChannelThresholds: input.spotChannelThresholds,
                    partnerTransformSummary: partnerSummary,
                    managedROIs: input.managedROIs
                )
                let expectedB = maskStatsFingerprint(
                    for: matchingLayer,
                    bundle: input.bundle,
                    showRaw: input.showRaw,
                    spots: allSpots,
                    imagePixelGeneration: input.imagePixelGeneration,
                    spotCurationVersion: input.spotCurationVersion,
                    spotChannelThresholds: input.spotChannelThresholds,
                    partnerTransformSummary: partnerSummary,
                    managedROIs: input.managedROIs
                )
                let expectedANoBG = maskStatsFingerprint(
                    for: matchingLayer,
                    bundle: input.bundle,
                    showRaw: input.showRaw,
                    spots: input.spots,
                    imagePixelGeneration: input.imagePixelGeneration,
                    spotCurationVersion: input.spotCurationVersion,
                    spotChannelThresholds: input.spotChannelThresholds,
                    partnerTransformSummary: partnerSummary
                )
                let expectedBNoBG = maskStatsFingerprint(
                    for: matchingLayer,
                    bundle: input.bundle,
                    showRaw: input.showRaw,
                    spots: allSpots,
                    imagePixelGeneration: input.imagePixelGeneration,
                    spotCurationVersion: input.spotCurationVersion,
                    spotChannelThresholds: input.spotChannelThresholds,
                    partnerTransformSummary: partnerSummary
                )
                if unescapedMask != expectedA && unescapedMask != expectedB
                    && unescapedMask != expectedANoBG && unescapedMask != expectedBNoBG {
                    return false
                }
            }
            return true
        }
        // Without an explicit fingerprint, never serve cached measurements if showRaw is active and raw planes exist,
        // or if a non-identity partner transform is active.
        if input.showRaw && input.bundle.channels.contains(where: { $0.rawPlane != nil }) {
            return false
        }
        if resolvedPartnerTransformSummary(for: input) != nil {
            return false
        }
        return true
    }

    private static func resolvedROIMeasurements(for input: DataExportInput, selection: DataExportSelection? = nil) -> [ROIMeasurementResult] {
        let needsSubsetRecompute = (selection?.selectedMaskLayerIDs != nil || selection?.selectedSpotLayerIDs != nil)
        let rois = effectiveROIs(for: input, selection: selection)
        if !needsSubsetRecompute, !input.roiMeasurements.isEmpty {
            let filteredCached: [ROIMeasurementResult]
            if let filter = selection?.selectedROIIDs {
                filteredCached = input.roiMeasurements.filter { filter.contains($0.roiID) }
            } else {
                filteredCached = input.roiMeasurements
            }
            if isROIMeasurementsCacheFresh(for: input, filteredROIs: rois, filteredCached: filteredCached) {
                return filteredCached
            }
        }
        if !rois.isEmpty {
            let layers = effectiveMaskLayers(for: input, selection: selection)
            let firstLayer = layers.first
            let rawMask32 = firstLayer.flatMap { input.maskPlanes32ByID[$0.id] }
            let mask32 = (firstLayer != nil && rawMask32 != nil)
                ? rawMask32!.applyingExclusions(firstLayer!.excludedCellIDs)
                : nil
            let maskPlane = firstLayer?.effectivePlane(using: rawMask32)
            let spots = effectiveSpots(for: input, selection: selection)
            let spotsOpt: [SpotiflowSpot]? = spots.isEmpty ? nil : spots
            return ROIMeasurementEngine.measure(
                rois: rois,
                in: input.bundle,
                partner: input.partner,
                showRaw: input.showRaw,
                maskPlane: maskPlane,
                mask32: mask32,
                spots: spotsOpt,
                partnerTransform: input.partnerTransform
            )
        }
        if !input.roiMeasurements.isEmpty {
            if let filter = selection?.selectedROIIDs {
                return input.roiMeasurements.filter { filter.contains($0.roiID) }
            }
            return input.roiMeasurements
        }
        return []
    }

    private static func resolvedMaskStats(
        for layer: SegmentationMaskLayer,
        input: DataExportInput,
        selection: DataExportSelection? = nil
    ) -> MaskStatsSummary {
        let spots = effectiveSpots(for: input, selection: selection)
        let usingFilteredSpots = selection?.selectedSpotLayerIDs != nil
        let bgMeans = ROIMeasurementEngine.computeBackgroundMeans(
            rois: input.managedROIs,
            bundle: input.bundle,
            useRaw: input.showRaw
        )
        let bgMeansOpt: [Int: Double]? = bgMeans.isEmpty ? nil : bgMeans
        if !usingFilteredSpots,
           let cached = input.cachedMaskStats,
           cached.layerName == layer.name,
           !cached.objects.isEmpty,
           cached.objectCount == layer.activeObjectCount,
           cached.channelLabels == input.bundle.channels.map(\.label) {
            let activeFlagged = layer.flaggedCellIDs.subtracting(layer.excludedCellIDs)
            let cachedFlagged = Set(cached.objects.filter(\.isFlagged).map(\.id))
            let flagsMatch = cached.objects.filter(\.isFlagged).count == activeFlagged.count
                && cachedFlagged == activeFlagged
            let excludedClean = layer.excludedCellIDs.isEmpty
                || !cached.objects.contains(where: { layer.excludedCellIDs.contains($0.id) })

            let fingerprintAndSourceFresh: Bool = {
                if let providedFP = input.cachedMaskStatsFingerprint {
                    let expectedFP = maskStatsFingerprint(
                        for: layer,
                        bundle: input.bundle,
                        showRaw: input.showRaw,
                        spots: spots,
                        imagePixelGeneration: input.imagePixelGeneration,
                        spotCurationVersion: input.spotCurationVersion,
                        spotChannelThresholds: input.spotChannelThresholds,
                        partnerTransformSummary: resolvedPartnerTransformSummary(for: input),
                        managedROIs: input.managedROIs
                    )
                    return providedFP == expectedFP
                }
                // Without an explicit fingerprint, never serve cached stats if showRaw is enabled and raw planes exist.
                if input.showRaw && input.bundle.channels.contains(where: { $0.rawPlane != nil }) {
                    return false
                }
                if !bgMeans.isEmpty {
                    guard let firstObj = cached.objects.first,
                          firstObj.channels.allSatisfy({ ch in
                              let bundleChIdx = ch.channelIndex < input.bundle.channels.count
                                  ? input.bundle.channels[ch.channelIndex].index
                                  : ch.channelIndex
                              guard let expectedBG = bgMeans[bundleChIdx] ?? bgMeans[ch.channelIndex] else {
                                  return ch.backgroundMean == nil
                              }
                              guard let cachedBG = ch.backgroundMean else { return false }
                              return abs(cachedBG - expectedBG) <= 1e-6
                          }) else {
                        return false
                    }
                } else if cached.objects.contains(where: { $0.channels.contains(where: { $0.backgroundMean != nil }) }) {
                    return false
                }
                if spots.isEmpty {
                    return !cached.objects.contains(where: { $0.spotCount != nil })
                }
                guard !cached.objects.contains(where: { $0.spotCount == nil }) else {
                    return false
                }
                let cachedInCellTotal = cached.objects.compactMap(\.spotCount).reduce(0, +)
                let excluded = layer.excludedCellIDs
                var expectedInCellTotal = 0
                if let mask32 = input.maskPlanes32ByID[layer.id],
                   mask32.width == layer.plane.width, mask32.height == layer.plane.height {
                    let w = mask32.width
                    let h = mask32.height
                    mask32.labels.withUnsafeBufferPointer { buf in
                        guard let ptr = buf.baseAddress else { return }
                        for sp in spots {
                            guard sp.xPx.isFinite, sp.yPx.isFinite,
                                  sp.xPx >= -0.5, sp.yPx >= -0.5,
                                  sp.xPx < Double(w), sp.yPx < Double(h) else { continue }
                            let sx = Int(sp.xPx.rounded())
                            let sy = Int(sp.yPx.rounded())
                            guard sx >= 0 && sx < w && sy >= 0 && sy < h else { continue }
                            let lbl = ptr[sy * w + sx]
                            if lbl > 0 && !excluded.contains(lbl) {
                                expectedInCellTotal += 1
                            }
                        }
                    }
                } else {
                    let w = layer.plane.width
                    let h = layer.plane.height
                    layer.plane.pixels.withUnsafeBufferPointer { buf in
                        guard let ptr = buf.baseAddress else { return }
                        for sp in spots {
                            guard sp.xPx.isFinite, sp.yPx.isFinite,
                                  sp.xPx >= -0.5, sp.yPx >= -0.5,
                                  sp.xPx < Double(w), sp.yPx < Double(h) else { continue }
                            let sx = Int(sp.xPx.rounded())
                            let sy = Int(sp.yPx.rounded())
                            guard sx >= 0 && sx < w && sy >= 0 && sy < h else { continue }
                            let lbl = UInt32(ptr[sy * w + sx])
                            if lbl > 0 && !excluded.contains(lbl) {
                                expectedInCellTotal += 1
                            }
                        }
                    }
                }
                return cachedInCellTotal == expectedInCellTotal
            }()

            if flagsMatch && excludedClean && fingerprintAndSourceFresh {
                return applyingCellClasses(cached, layer: layer, counterClassNames: input.counterClassNames)
            }
        }
        let spotsOpt: [SpotiflowSpot]? = spots.isEmpty ? nil : spots
        if let mask32 = input.maskPlanes32ByID[layer.id],
           (mask32.maxLabelID > UInt32(UInt16.max) || layer.objectCount > Int(UInt16.max)) {
            return MaskStatsEngine.extract(
                maskPlane32: mask32,
                layerName: layer.name,
                bundle: input.bundle,
                showRaw: input.showRaw,
                scopeROIs: [],
                scopeLabel: layer.roiScopeLabel ?? "Full Image",
                spots: spotsOpt,
                excludedIDs: layer.excludedCellIDs,
                flaggedIDs: layer.flaggedCellIDs,
                backgroundMeanByChannel: bgMeansOpt,
                cellClasses: layer.cellClasses,
                counterClassNames: input.counterClassNames,
                predictedCellIDs: layer.predictedCellIDs,
                predictedCellConfidences: layer.predictedCellConfidences
            )
        }
        return MaskStatsEngine.extract(
            maskPlane: layer.plane,
            layerName: layer.name,
            bundle: input.bundle,
            showRaw: input.showRaw,
            scopeROIs: [],
            scopeLabel: layer.roiScopeLabel ?? "Full Image",
            spots: spotsOpt,
            excludedIDs: layer.excludedCellIDs,
            flaggedIDs: layer.flaggedCellIDs,
            backgroundMeanByChannel: bgMeansOpt,
            cellClasses: layer.cellClasses,
            counterClassNames: input.counterClassNames,
            predictedCellIDs: layer.predictedCellIDs,
            predictedCellConfidences: layer.predictedCellConfidences
        )
    }

    private static func applyingCellClasses(
        _ summary: MaskStatsSummary,
        layer: SegmentationMaskLayer,
        counterClassNames: [Int: String]
    ) -> MaskStatsSummary {
        let hasExistingAnnotation = summary.objects.contains {
            $0.cellClass != nil || $0.isPredictedClass || $0.cellClassConfidence != nil
        }
        guard !layer.cellClasses.isEmpty || !layer.predictedCellIDs.isEmpty || hasExistingAnnotation else {
            return summary
        }
        let updated = summary.objects.map { obj -> MaskObjectStat in
            let hasClass = layer.cellClasses[obj.id] != nil
            let resolved: String? = layer.cellClasses[obj.id].map { cls in
                CellCounterClassSummary.resolvedClassName(forClass: cls, customClassNames: counterClassNames)
            }
            let isPredicted = hasClass && layer.predictedCellIDs.contains(obj.id)
            let confidence: Double? = isPredicted ? layer.predictedCellConfidences[obj.id] : nil
            if resolved == obj.cellClass
                && isPredicted == obj.isPredictedClass
                && confidence == obj.cellClassConfidence {
                return obj
            }
            return MaskObjectStat(
                id: obj.id,
                layerName: obj.layerName,
                roiName: obj.roiName,
                areaPx: obj.areaPx,
                areaUm2: obj.areaUm2,
                centroidX: obj.centroidX,
                centroidY: obj.centroidY,
                bbox: obj.bbox,
                perimeterPx: obj.perimeterPx,
                circularity: obj.circularity,
                spotCount: obj.spotCount,
                channels: obj.channels,
                isFlagged: obj.isFlagged,
                perimeterUm: obj.perimeterUm,
                cellClass: resolved,
                touchesBorder: obj.touchesBorder,
                isPredictedClass: isPredicted,
                cellClassConfidence: confidence
            )
        }
        return MaskStatsSummary(
            layerName: summary.layerName,
            scopeLabel: summary.scopeLabel,
            objectCount: summary.objectCount,
            totalAreaPx: summary.totalAreaPx,
            totalAreaUm2: summary.totalAreaUm2,
            objects: updated,
            channelLabels: summary.channelLabels,
            elapsedMs: summary.elapsedMs
        )
    }

    public static func resolvedCompartmentAnalysis(
        for input: DataExportInput,
        selection: DataExportSelection? = nil
    ) -> CompartmentAnalysisResult? {
        let allLayers = effectiveMaskLayers(for: input, selection: nil)
        guard !allLayers.isEmpty else { return nil }

        var cfg = selection?.compartmentConfig ?? CompartmentSelectionConfig()
        cfg.rimWidthPx = cfg.clampedRimWidthPx
        if cfg.selectedMaskLayerIDs == nil, let maskSel = selection?.selectedMaskLayerIDs {
            cfg.selectedMaskLayerIDs = maskSel
        }
        if cfg.selectedSpotLayerIDs == nil, let spotSel = selection?.selectedSpotLayerIDs {
            cfg.selectedSpotLayerIDs = spotSel
        }
        if cfg.selectedROIIDs == nil, let roiSel = selection?.selectedROIIDs {
            cfg.selectedROIIDs = roiSel
            if selection?.compartmentConfig == nil {
                cfg.restrictToROIs = true
            }
        }

        let eligibleMasks: [SegmentationMaskLayer] = {
            if let maskSel = cfg.selectedMaskLayerIDs {
                return allLayers.filter { maskSel.contains($0.id) }
            }
            return allLayers
        }()

        let resolvedPair = CompartmentAnalysisEngine.resolvePrimaryAndSecondaryLayers(
            eligibleMasks: eligibleMasks,
            allMasks: allLayers,
            config: cfg,
            maskPlanes32ByID: input.maskPlanes32ByID
        )
        let primaryLayer = resolvedPair.primary
        let secondaryLayer = resolvedPair.secondary

        guard primaryLayer != nil else { return nil }

        let allSources = effectiveSpotSources(for: input, selection: nil)
        let activeSources: [LabeledSpotSource] = {
            if let spotSel = cfg.selectedSpotLayerIDs {
                return allSources.filter { spotSel.contains($0.id) }
            }
            return allSources
        }()
        let hasSpots = activeSources.contains { !$0.spots.isEmpty }
        guard hasSpots || secondaryLayer != nil else { return nil }

        // Reuse precomputed compartment analysis directly (zero redundant BFS) when config & mask/spot selection match.
        if let precomputed = input.precomputedCompartmentAnalysis {
            var preCfg = precomputed.config
            preCfg.rimWidthPx = preCfg.clampedRimWidthPx
            if preCfg == cfg,
               precomputed.primaryMaskName == primaryLayer?.name,
               precomputed.secondaryMaskName == secondaryLayer?.name {
                return precomputed
            }
        }

        return CompartmentAnalysisEngine.analyze(
            bundle: input.bundle,
            spotSources: allSources,
            maskLayers: allLayers,
            rois: input.managedROIs,
            config: cfg,
            maskPlanes32ByID: input.maskPlanes32ByID
        )
    }

    /// Computes the true spatial CSR domain area (in px²) matching the active filter scope.
    /// - Honors explicit `input.csrDomainAreaPx` when supplied.
    /// - When ROI-scoped, uses exact union ROI pixel area (intersected with active mask cells if `inCellsOnly`).
    /// - When `inCellsOnly` (or compartment-filtered), sums active non-excluded mask pixels; returns `nil` if unknown
    ///   (NEVER silently divides in-cell spots by the full unmasked image area).
    private static func resolvedCSRDomainAreaPx(
        for input: DataExportInput,
        selection: DataExportSelection?
    ) -> Double? {
        if let explicit = input.csrDomainAreaPx {
            return (explicit.isFinite && explicit > 0) ? explicit : nil
        }

        let w = input.bundle.width
        let h = input.bundle.height
        let fullPixels = w * h
        guard w > 0, h > 0, fullPixels > 0 else { return nil }

        let compCfg = selection?.compartmentConfig
        let isROIScoped = (selection?.selectedROIIDs != nil) || (compCfg?.restrictToROIs == true)

        func resolvedMaskPlanes() -> (
            primary: (layer: SegmentationMaskLayer, labelAt: (Int) -> UInt32, mask32: MaskPlane?, plane16: TIFFPlane?)?,
            secondary: (layer: SegmentationMaskLayer, labelAt: (Int) -> UInt32, mask32: MaskPlane?, plane16: TIFFPlane?)?
        ) {
            let allLayers = effectiveMaskLayers(for: input, selection: nil)
            guard !allLayers.isEmpty else { return (nil, nil) }
            var cfg = compCfg ?? CompartmentSelectionConfig()
            if cfg.selectedMaskLayerIDs == nil, let maskSel = selection?.selectedMaskLayerIDs {
                cfg.selectedMaskLayerIDs = maskSel
            }
            let eligibleMasks: [SegmentationMaskLayer] = {
                if let maskSel = cfg.selectedMaskLayerIDs {
                    return allLayers.filter { maskSel.contains($0.id) }
                }
                return allLayers
            }()
            let pair = CompartmentAnalysisEngine.resolvePrimaryAndSecondaryLayers(
                eligibleMasks: eligibleMasks,
                allMasks: allLayers,
                config: cfg,
                maskPlanes32ByID: input.maskPlanes32ByID
            )

            func bind(_ layer: SegmentationMaskLayer?) -> (layer: SegmentationMaskLayer, labelAt: (Int) -> UInt32, mask32: MaskPlane?, plane16: TIFFPlane?)? {
                guard let layer else { return nil }
                let excluded = layer.excludedCellIDs
                if let mask32 = input.maskPlanes32ByID[layer.id],
                   mask32.width == w, mask32.height == h, mask32.labels.count == fullPixels {
                    let eff = mask32.applyingExclusions(excluded)
                    return (layer, { idx in idx >= 0 && idx < eff.labels.count ? eff.labels[idx] : 0 }, eff, nil)
                }
                let eff16 = layer.effectivePlane()
                guard eff16.width == w, eff16.height == h, eff16.pixels.count == fullPixels else { return nil }
                return (layer, { idx in idx >= 0 && idx < eff16.pixels.count ? UInt32(eff16.pixels[idx]) : 0 }, nil, eff16)
            }

            return (bind(pair.primary), bind(pair.secondary))
        }

        func computeParentPrimaryOfSecondary(
            primaryLabelAt: (Int) -> UInt32,
            secondaryLabelAt: (Int) -> UInt32
        ) -> [UInt32: UInt32] {
            var pairOverlaps: [UInt64: Int] = [:]
            for idx in 0..<fullPixels {
                let pLbl = primaryLabelAt(idx)
                guard pLbl > 0 else { continue }
                let sLbl = secondaryLabelAt(idx)
                if sLbl > 0 {
                    let key = (UInt64(sLbl) << 32) | UInt64(pLbl)
                    pairOverlaps[key, default: 0] += 1
                }
            }
            var bestCountBySec: [UInt32: (parent: UInt32, count: Int)] = [:]
            bestCountBySec.reserveCapacity(pairOverlaps.count)
            for (key, cnt) in pairOverlaps {
                let sLbl = UInt32(key >> 32)
                let pLbl = UInt32(key & 0xFFFF_FFFF)
                if let cur = bestCountBySec[sLbl] {
                    if cnt > cur.count || (cnt == cur.count && pLbl < cur.parent) {
                        bestCountBySec[sLbl] = (pLbl, cnt)
                    }
                } else {
                    bestCountBySec[sLbl] = (pLbl, cnt)
                }
            }
            var parentMap: [UInt32: UInt32] = [:]
            parentMap.reserveCapacity(bestCountBySec.count)
            for (sLbl, win) in bestCountBySec {
                parentMap[sLbl] = win.parent
            }
            return parentMap
        }

        func primaryDistanceMap(
            mask32: MaskPlane?,
            plane16: TIFFPlane?
        ) -> [Float] {
            if let m32 = mask32 {
                return CompartmentAnalysisEngine.computeExactEuclideanDistanceMap(maskPlane32: m32)
            }
            if let p16 = plane16 {
                return CompartmentAnalysisEngine.computeExactEuclideanDistanceMap(maskPlane: p16)
            }
            return []
        }

        if isROIScoped {
            let rois: [ImageJROI] = {
                if let sel = compCfg?.selectedROIIDs {
                    return input.managedROIs.filter { sel.contains($0.id) }
                }
                return effectiveROIs(for: input, selection: selection)
            }()
            guard !rois.isEmpty else { return nil }
            var roiPixels = Set<Int>()
            for roi in rois {
                for idx in ROIMeasurementEngine.samplePixelIndices(for: roi, width: w, height: h) {
                    roiPixels.insert(idx)
                }
            }
            guard !roiPixels.isEmpty else { return nil }

            let activeRule = compCfg?.rule ?? .all
            if activeRule == .all && !input.inCellsOnly {
                return Double(roiPixels.count)
            }
            let (primary, secondary) = resolvedMaskPlanes()

            switch activeRule {
            case .all:
                guard let primary else { return nil }
                var cnt = 0
                for idx in roiPixels where primary.labelAt(idx) > 0 { cnt += 1 }
                return cnt > 0 ? Double(cnt) : nil

            case .insidePrimary:
                guard let primary else { return nil }
                var cnt = 0
                for idx in roiPixels where primary.labelAt(idx) > 0 { cnt += 1 }
                return cnt > 0 ? Double(cnt) : nil

            case .outsidePrimary:
                if input.inCellsOnly { return nil }
                guard let primary else { return Double(roiPixels.count) }
                var cnt = 0
                for idx in roiPixels where primary.labelAt(idx) == 0 { cnt += 1 }
                return cnt > 0 ? Double(cnt) : nil

            case .both:
                guard let primary, let secondary else { return nil }
                let parentMap = computeParentPrimaryOfSecondary(
                    primaryLabelAt: primary.labelAt,
                    secondaryLabelAt: secondary.labelAt
                )
                var cnt = 0
                for idx in roiPixels {
                    let pLbl = primary.labelAt(idx)
                    guard pLbl > 0 else { continue }
                    let sLbl = secondary.labelAt(idx)
                    if sLbl > 0 && parentMap[sLbl] == pLbl {
                        cnt += 1
                    }
                }
                return cnt > 0 ? Double(cnt) : nil

            case .cytoplasm:
                guard let primary, let secondary else { return nil }
                let parentMap = computeParentPrimaryOfSecondary(
                    primaryLabelAt: primary.labelAt,
                    secondaryLabelAt: secondary.labelAt
                )
                var cnt = 0
                for idx in roiPixels {
                    let pLbl = primary.labelAt(idx)
                    guard pLbl > 0 else { continue }
                    let sLbl = secondary.labelAt(idx)
                    if !(sLbl > 0 && parentMap[sLbl] == pLbl) {
                        cnt += 1
                    }
                }
                return cnt > 0 ? Double(cnt) : nil

            case .primaryRim, .primaryInterior:
                guard let primary, let compCfg else { return nil }
                let dist = primaryDistanceMap(mask32: primary.mask32, plane16: primary.plane16)
                guard dist.count == fullPixels else { return nil }
                let rimThr = Float(compCfg.clampedRimWidthPx) + 1e-5
                var cnt = 0
                for idx in roiPixels {
                    let d = dist[idx]
                    guard d > 0 else { continue }
                    if activeRule == .primaryRim ? (d <= rimThr) : (d > rimThr) {
                        cnt += 1
                    }
                }
                return cnt > 0 ? Double(cnt) : nil
            }
        }

        if let compCfg, compCfg.rule != .all {
            if input.inCellsOnly && compCfg.rule == .outsidePrimary {
                return nil
            }
            if let comp = resolvedCompartmentAnalysis(for: input, selection: selection) {
                switch compCfg.rule {
                case .all:
                    return Double(fullPixels)
                case .insidePrimary:
                    let area = comp.cells.reduce(0) { $0 + $1.areaPx }
                    return area > 0 ? Double(area) : nil
                case .outsidePrimary:
                    let inside = comp.cells.reduce(0) { $0 + $1.areaPx }
                    let outside = max(0, fullPixels - inside)
                    return outside > 0 ? Double(outside) : nil
                case .both:
                    let area = comp.cells.reduce(0) { $0 + $1.secondaryOverlapAreaPx }
                    return area > 0 ? Double(area) : nil
                case .cytoplasm:
                    let area = comp.cells.reduce(0) { $0 + max(0, $1.areaPx - $1.secondaryOverlapAreaPx) }
                    return area > 0 ? Double(area) : nil
                case .primaryRim, .primaryInterior:
                    let (primary, _) = resolvedMaskPlanes()
                    guard let primary else { return nil }
                    let dist = primaryDistanceMap(mask32: primary.mask32, plane16: primary.plane16)
                    let rimThr = Float(compCfg.clampedRimWidthPx) + 1e-5
                    var cnt = 0
                    for d in dist where d > 0 {
                        if compCfg.rule == .primaryRim ? (d <= rimThr) : (d > rimThr) { cnt += 1 }
                    }
                    return cnt > 0 ? Double(cnt) : nil
                }
            }
            return nil
        }

        if input.inCellsOnly {
            let (primary, _) = resolvedMaskPlanes()
            guard let primary else {
                // Unknown active mask area for in-cell spots: return nil rather than falsely dividing by full slide area.
                return nil
            }
            var pos = 0
            for idx in 0..<fullPixels where primary.labelAt(idx) > 0 { pos += 1 }
            return pos > 0 ? Double(pos) : nil
        }

        return Double(fullPixels)
    }

    public static func resolvedSpotOverlapAnalysis(
        for input: DataExportInput,
        selection: DataExportSelection? = nil
    ) -> SpotOverlapAnalysisResult? {
        let spots = effectiveSpots(for: input, selection: selection)
        guard spots.count >= 2 else { return nil }
        var distinctChannels = Set<String>()
        for s in spots {
            let trimmed = s.channelLabel.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = !trimmed.isEmpty
                ? trimmed
                : (s.wavelengthNm.flatMap { $0 > 0 ? "\($0) nm" : nil } ?? "Unassigned")
            distinctChannels.insert(key)
            if distinctChannels.count >= 2 { break }
        }
        guard distinctChannels.count >= 2 else { return nil }
        let domainAreaPx = resolvedCSRDomainAreaPx(for: input, selection: selection)
        return SpotOverlapClusterEngine.analyze(
            spots: spots,
            maxDistancePx: input.spotOverlapRadiusPx,
            physicalSizeXUm: input.bundle.hasValidCalibration ? input.bundle.physicalSizeXUm : nil,
            physicalSizeYUm: input.bundle.hasValidCalibration ? input.bundle.effectivePhysicalSizeYUm : nil,
            scopeAreaPx2: domainAreaPx,
            channelOrder: input.bundle.channels.map(\.label)
        )
    }

    // MARK: - Custom Channel Name Remapping Helpers

    private static func resolvedCustomChannelName(
        channelIndex: Int,
        offset: Int? = nil,
        fallback: String,
        customNames: [Int: String]
    ) -> String {
        let raw = customNames[channelIndex] ?? (offset.flatMap { customNames[$0] })
        if let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
            return trimmed
        }
        return fallback
    }

    private static func channelLabelMap(for bundle: ChannelBundle, customNames: [Int: String]) -> [String: String] {
        guard !customNames.isEmpty else { return [:] }
        var map: [String: String] = [:]
        for (offset, ch) in bundle.channels.enumerated() {
            let custom = resolvedCustomChannelName(channelIndex: ch.index, offset: offset, fallback: ch.label, customNames: customNames)
            guard custom != ch.label else { continue }
            map[ch.label] = custom
            map[ch.label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()] = custom
            if let nm = ch.wavelengthNm {
                map["\(nm) nm"] = custom
                map["\(nm)nm"] = custom
                map["\(nm)"] = custom
            }
        }
        return map
    }

    private static func customDisplayName(for spot: SpotiflowSpot, bundle: ChannelBundle, customNames: [Int: String]) -> String {
        guard !customNames.isEmpty else { return spot.channelLabel }
        for (offset, ch) in bundle.channels.enumerated() {
            if SpotiflowReader.spotMatchesChannel(spot, channel: ch) {
                return resolvedCustomChannelName(channelIndex: ch.index, offset: offset, fallback: spot.channelLabel, customNames: customNames)
            }
        }
        return spot.channelLabel
    }

    private static func applyingCustomChannelNames(
        _ results: [ROIMeasurementResult],
        bundle: ChannelBundle,
        customNames: [Int: String]
    ) -> [ROIMeasurementResult] {
        guard !customNames.isEmpty else { return results }
        return results.map { r in
            let mapped = r.channels.map { ch -> ChannelROIMeasurement in
                guard !ch.isPartner else { return ch }
                let offset = bundle.channels.firstIndex(where: { $0.index == ch.channelIndex })
                let name = resolvedCustomChannelName(channelIndex: ch.channelIndex, offset: offset, fallback: ch.channelLabel, customNames: customNames)
                guard name != ch.channelLabel else { return ch }
                return ChannelROIMeasurement(
                    channelIndex: ch.channelIndex,
                    channelLabel: name,
                    isPartner: ch.isPartner,
                    pixelCount: ch.pixelCount,
                    mean: ch.mean,
                    stdDev: ch.stdDev,
                    median: ch.median,
                    minValue: ch.minValue,
                    maxValue: ch.maxValue,
                    intDen: ch.intDen,
                    rawIntDen: ch.rawIntDen,
                    spotCount: ch.spotCount,
                    minPhysical: ch.minPhysical,
                    maxPhysical: ch.maxPhysical,
                    partnerTransformSummary: ch.partnerTransformSummary,
                    backgroundMean: ch.backgroundMean,
                    correctedMean: ch.correctedMean,
                    ctcf: ch.ctcf
                )
            }
            return ROIMeasurementResult(
                id: r.id,
                roiID: r.roiID,
                roiName: r.roiName,
                roiType: r.roiType,
                pixelCount: r.pixelCount,
                areaUm2: r.areaUm2,
                perimeterPx: r.perimeterPx,
                perimeterUm: r.perimeterUm,
                centroidX: r.centroidX,
                centroidY: r.centroidY,
                cellCount: r.cellCount,
                spotCount: r.spotCount,
                channels: mapped,
                isFlagged: r.isFlagged,
                partnerTransformSummary: r.partnerTransformSummary,
                isBackground: r.isBackground
            )
        }
    }

    private static func applyingCustomChannelNames(
        _ summary: MaskStatsSummary,
        bundle: ChannelBundle,
        customNames: [Int: String]
    ) -> MaskStatsSummary {
        guard !customNames.isEmpty else { return summary }
        let newLabels: [String] = summary.channelLabels.enumerated().map { offset, lbl in
            let chIdx = offset < bundle.channels.count ? bundle.channels[offset].index : offset
            return resolvedCustomChannelName(channelIndex: chIdx, offset: offset, fallback: lbl, customNames: customNames)
        }
        guard newLabels != summary.channelLabels else { return summary }
        let newObjects: [MaskObjectStat] = summary.objects.map { obj in
            let newChs = obj.channels.enumerated().map { offset, c -> MaskObjectChannelStat in
                let chIdx = c.channelIndex < bundle.channels.count ? bundle.channels[c.channelIndex].index : c.channelIndex
                let lbl = resolvedCustomChannelName(channelIndex: chIdx, offset: offset, fallback: c.channelLabel, customNames: customNames)
                return MaskObjectChannelStat(
                    channelIndex: c.channelIndex,
                    channelLabel: lbl,
                    mean: c.mean,
                    stdDev: c.stdDev,
                    median: c.median,
                    minValue: c.minValue,
                    maxValue: c.maxValue,
                    intDen: c.intDen,
                    rawIntDen: c.rawIntDen,
                    spotCount: c.spotCount,
                    minPhysical: c.minPhysical,
                    maxPhysical: c.maxPhysical,
                    backgroundMean: c.backgroundMean,
                    correctedMean: c.correctedMean,
                    ctcf: c.ctcf
                )
            }
            return MaskObjectStat(
                id: obj.id,
                layerName: obj.layerName,
                roiName: obj.roiName,
                areaPx: obj.areaPx,
                areaUm2: obj.areaUm2,
                centroidX: obj.centroidX,
                centroidY: obj.centroidY,
                bbox: obj.bbox,
                perimeterPx: obj.perimeterPx,
                circularity: obj.circularity,
                spotCount: obj.spotCount,
                channels: newChs,
                isFlagged: obj.isFlagged,
                perimeterUm: obj.perimeterUm,
                cellClass: obj.cellClass,
                touchesBorder: obj.touchesBorder,
                isPredictedClass: obj.isPredictedClass,
                cellClassConfidence: obj.cellClassConfidence
            )
        }
        return MaskStatsSummary(
            layerName: summary.layerName,
            scopeLabel: summary.scopeLabel,
            objectCount: summary.objectCount,
            totalAreaPx: summary.totalAreaPx,
            totalAreaUm2: summary.totalAreaUm2,
            objects: newObjects,
            channelLabels: newLabels,
            elapsedMs: summary.elapsedMs
        )
    }

    private static func applyingCustomChannelNames(
        _ coloc: ColocalizationResult,
        bundle: ChannelBundle,
        customNames: [Int: String]
    ) -> ColocalizationResult {
        guard !customNames.isEmpty else { return coloc }
        let map = channelLabelMap(for: bundle, customNames: customNames)
        let labelA = map[coloc.channelALabel] ?? map[coloc.channelALabel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()] ?? coloc.channelALabel
        let labelB = map[coloc.channelBLabel] ?? map[coloc.channelBLabel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()] ?? coloc.channelBLabel
        guard labelA != coloc.channelALabel || labelB != coloc.channelBLabel else { return coloc }
        return ColocalizationResult(
            channelALabel: labelA,
            channelBLabel: labelB,
            pixelCount: coloc.pixelCount,
            pearsonR: coloc.pearsonR,
            pearsonAboveThreshold: coloc.pearsonAboveThreshold,
            mandersM1: coloc.mandersM1,
            mandersM2: coloc.mandersM2,
            liICQ: coloc.liICQ,
            thresholdA: coloc.thresholdA,
            thresholdB: coloc.thresholdB,
            regressionSlope: coloc.regressionSlope,
            regressionIntercept: coloc.regressionIntercept,
            gridSize: coloc.gridSize,
            cytofluorogram: coloc.cytofluorogram,
            axisAMin: coloc.axisAMin,
            axisAMax: coloc.axisAMax,
            axisBMin: coloc.axisBMin,
            axisBMax: coloc.axisBMax,
            doublePositivePixels: coloc.doublePositivePixels,
            aOnlyPixels: coloc.aOnlyPixels,
            bOnlyPixels: coloc.bOnlyPixels,
            doubleNegativePixels: coloc.doubleNegativePixels,
            thresholdMethodUsed: coloc.thresholdMethodUsed,
            thresholdAPhysical: coloc.thresholdAPhysical,
            thresholdBPhysical: coloc.thresholdBPhysical,
            axisAPhysicalMin: coloc.axisAPhysicalMin,
            axisAPhysicalMax: coloc.axisAPhysicalMax,
            axisBPhysicalMin: coloc.axisBPhysicalMin,
            axisBPhysicalMax: coloc.axisBPhysicalMax
        )
    }

    private static func resolvedLineProfile(
        for input: DataExportInput,
        customNames: [Int: String]
    ) -> DataExportLineProfile? {
        guard let lp = input.lineProfile, lp.sampleCount > 0 else { return nil }
        let map = channelLabelMap(for: input.bundle, customNames: customNames)
        let newLabels: [String] = lp.channelLabels.enumerated().map { idx, lbl in
            if let mapped = map[lbl] ?? map[lbl.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()] {
                return mapped
            }
            if idx < input.bundle.channels.count {
                let ch = input.bundle.channels[idx]
                if ch.label == lbl {
                    return resolvedCustomChannelName(channelIndex: ch.index, offset: idx, fallback: lbl, customNames: customNames)
                }
            }
            return resolvedCustomChannelName(channelIndex: idx, offset: idx, fallback: lbl, customNames: customNames)
        }
        let resolvedPhysicalValues: [[Double]]? = {
            if let existing = lp.physicalValues, existing.count == lp.values.count {
                return existing
            }
            let channels = input.bundle.channels
            var matchedCals: [IntensityCalibration] = []
            matchedCals.reserveCapacity(lp.values.count)
            var hasNonIdentity = false
            for idx in 0..<lp.values.count {
                let lbl = idx < lp.channelLabels.count ? lp.channelLabels[idx] : ""
                let trimmedLower = lbl.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let ch: LoadedChannel? = {
                    if idx < channels.count && channels[idx].label == lbl {
                        return channels[idx]
                    }
                    if !trimmedLower.isEmpty,
                       let byLabel = channels.first(where: { $0.label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == trimmedLower }) {
                        return byLabel
                    }
                    if idx < channels.count {
                        return channels[idx]
                    }
                    return nil
                }()
                let cal = ch?.plane.intensityCalibration ?? .identity
                if !cal.isIdentity { hasNonIdentity = true }
                matchedCals.append(cal)
            }
            guard hasNonIdentity else { return nil }
            return lp.values.enumerated().map { idx, row in
                let cal = matchedCals[idx]
                if cal.isIdentity { return row.map(Double.init) }
                return row.map { cal.physicalValue(forUInt16: $0) }
            }
        }()
        let effY = lp.physicalSizeYUm ?? (input.bundle.hasValidCalibration ? input.bundle.effectivePhysicalSizeYUm : nil)
        return DataExportLineProfile(
            widthPx: lp.widthPx,
            channelLabels: newLabels,
            pointsX: lp.pointsX,
            pointsY: lp.pointsY,
            values: lp.values,
            physicalValues: resolvedPhysicalValues,
            physicalSizeXUm: lp.physicalSizeXUm ?? (input.bundle.hasValidCalibration ? input.bundle.physicalSizeXUm : nil),
            physicalSizeYUm: effY
        )
    }

    private static func applyingCustomChannelNames(
        _ ts: TimeSeriesProfile,
        bundle: ChannelBundle,
        customNames: [Int: String]
    ) -> TimeSeriesProfile {
        guard !customNames.isEmpty else { return ts }
        let newCurves = ts.curves.enumerated().map { offset, curve -> TimeSeriesChannelCurve in
            let chIdx = curve.channelIndex < bundle.channels.count ? bundle.channels[curve.channelIndex].index : curve.channelIndex
            let lbl = resolvedCustomChannelName(channelIndex: chIdx, offset: offset, fallback: curve.label, customNames: customNames)
            guard lbl != curve.label else { return curve }
            return TimeSeriesChannelCurve(channelIndex: curve.channelIndex, label: lbl, tint: curve.tint, meanByT: curve.meanByT)
        }
        return TimeSeriesProfile(sourceLabel: ts.sourceLabel, scopeLabel: ts.scopeLabel, frameCount: ts.frameCount, curves: newCurves)
    }

    private static func remappingSummaryGroupLabels(
        _ table: SummaryTableResult,
        bundle: ChannelBundle,
        customNames: [Int: String]
    ) -> SummaryTableResult {
        let map = channelLabelMap(for: bundle, customNames: customNames)
        guard !map.isEmpty else { return table }
        func remap(_ text: String) -> String {
            let parts = text.components(separatedBy: " · ")
            let mapped = parts.map { part -> String in
                if let exact = map[part] { return exact }
                let lower = part.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                return map[lower] ?? part
            }
            return mapped.joined(separator: " · ")
        }
        let newRows = table.rows.map { row -> SummaryRow in
            let newGroup = remap(row.groupLabel)
            guard newGroup != row.groupLabel else { return row }
            var newCells = row.cells
            if !newCells.isEmpty && newCells[0] == row.groupLabel {
                newCells[0] = newGroup
            }
            return SummaryRow(
                id: row.id,
                groupLabel: newGroup,
                metricLabel: row.metricLabel,
                cells: newCells,
                sortValues: row.sortValues
            )
        }
        return SummaryTableResult(
            title: table.title,
            subtitle: table.subtitle,
            columns: table.columns,
            rows: newRows,
            notes: table.notes,
            effectiveGrouping: table.effectiveGrouping
        )
    }

    private static func resolvedColocalizationScope(for coloc: ColocalizationResult, bundle: ChannelBundle) -> String {
        let fullPx = bundle.width * bundle.height
        if fullPx > 0 && coloc.pixelCount < fullPx {
            return "ROI Subset"
        }
        return "Full Image"
    }

    // MARK: - Unified Custom Publication Summary

    /// Combines custom summaries of all available quantitative datasets (ROIs, Mask Objects, Spots,
    /// Threshold Particles, Spatial Compartments, Multi-Color Spot Overlaps, and 2D Colocalization)
    /// into a single structured `SummaryTableResult` honoring `config` and layer/ROI filters.
    public static func buildCustomSummaryResult(
        for input: DataExportInput,
        config: SummaryConfig,
        selectedMaskLayerIDs: Set<UUID>? = nil,
        selectedROIIDs: Set<UUID>? = nil,
        selectedSpotLayerIDs: Set<String>? = nil,
        compartmentConfig: CompartmentSelectionConfig? = nil,
        customChannelNames: [Int: String] = [:]
    ) -> SummaryTableResult {
        let filterSelection = DataExportSelection(
            selectedMaskLayerIDs: selectedMaskLayerIDs,
            customChannelNames: customChannelNames,
            summaryConfig: config,
            selectedSpotLayerIDs: selectedSpotLayerIDs,
            selectedROIIDs: selectedROIIDs,
            compartmentConfig: compartmentConfig
        )
        // Wide per-entity pivots have dataset-specific columns (e.g. one column per channel per ROI/mask).
        // Return the matching wide pivot directly when available; otherwise fall back cleanly to `.byChannel`
        // for heterogeneous multi-dataset stacking.
        let roiResults = applyingCustomChannelNames(
            resolvedROIMeasurements(for: input, selection: filterSelection),
            bundle: input.bundle,
            customNames: customChannelNames
        )
        let layers = effectiveMaskLayers(for: input, selection: filterSelection)
        let maskSummaries = layers
            .map {
                applyingCustomChannelNames(
                    resolvedMaskStats(for: $0, input: input, selection: filterSelection),
                    bundle: input.bundle,
                    customNames: customChannelNames
                )
            }
            .filter { !$0.objects.isEmpty }

        if config.grouping == .perROIPivot, !roiResults.isEmpty {
            let flaggedROIIDs = Set(input.managedROIs.filter(\.isFlagged).map(\.id))
            return SummaryTableEngine.summarizeROIs(roiResults, config: config, flaggedROIIDs: flaggedROIIDs)
        }
        if (config.grouping == .perMaskLayerPivot || config.grouping == .perMaskObjectPivot),
           let firstMask = maskSummaries.first {
            return SummaryTableEngine.summarizeMaskObjects(
                firstMask,
                additionalLayers: Array(maskSummaries.dropFirst()),
                cellTable: input.bundle.cellTable,
                config: config
            )
        }

        var effectiveConfig = config
        if effectiveConfig.grouping.isWidePivot {
            effectiveConfig.grouping = .byChannel
        }
        let metrics = effectiveConfig.effectiveMetrics
        var subTables: [(datasetName: String, table: SummaryTableResult)] = []

        func collect(_ datasetName: String, _ sub: SummaryTableResult) {
            guard !sub.rows.isEmpty else { return }
            subTables.append((datasetName, sub))
        }

        // 1. ROIs
        if !roiResults.isEmpty {
            let flaggedROIIDs = Set(input.managedROIs.filter(\.isFlagged).map(\.id))
            collect("ROIs", SummaryTableEngine.summarizeROIs(roiResults, config: effectiveConfig, flaggedROIIDs: flaggedROIIDs))
        }

        // 2. Mask Objects (all active layers)
        if let first = maskSummaries.first {
            let extra = Array(maskSummaries.dropFirst())
            collect(
                "Mask Objects",
                SummaryTableEngine.summarizeMaskObjects(
                    first,
                    additionalLayers: extra,
                    cellTable: input.bundle.cellTable,
                    config: effectiveConfig
                )
            )
        }

        // 3. Spots (preserving per-spot layer provenance so PSF matching never collides across runs)
        if effectiveConfig.includeSpots {
            let spotSources = effectiveSpotSources(for: input, selection: filterSelection)
            var flatSpots: [SpotiflowSpot] = []
            var flatSpotLayerIDs: [String] = []
            for src in spotSources {
                flatSpots.append(contentsOf: src.spots)
                flatSpotLayerIDs.append(contentsOf: repeatElement(src.id, count: src.spots.count))
            }
            if !flatSpots.isEmpty {
                let pxX = input.bundle.hasValidCalibration ? input.bundle.physicalSizeXUm : nil
                let pxY = input.bundle.hasValidCalibration ? input.bundle.effectivePhysicalSizeYUm : nil
                let imageAreaUm2: Double? = {
                    guard let sx = pxX, sx > 0 else { return nil }
                    let sy = (pxY != nil && pxY! > 0) ? pxY! : sx
                    return Double(input.bundle.width) * sx * Double(input.bundle.height) * sy
                }()
                let spotSummary = SummaryTableEngine.summarizeSpots(
                    flatSpots,
                    physicalSizeXUm: pxX,
                    physicalSizeYUm: pxY,
                    areaUm2: imageAreaUm2,
                    psfResults: input.psfResults,
                    config: effectiveConfig,
                    spotLayerIDByIndex: flatSpotLayerIDs
                )
                collect(
                    "Spots",
                    remappingSummaryGroupLabels(spotSummary, bundle: input.bundle, customNames: customChannelNames)
                )
            }
        }

        // 4. Threshold Particles
        if let tp = input.thresholdParticles, !tp.particles.isEmpty {
            collect(
                "Particles",
                SummaryTableEngine.summarizeParticles(
                    tp.particles,
                    totalParticleCount: tp.particleCount,
                    config: effectiveConfig
                )
            )
        }

        // 5. Spatial Compartments
        if let comp = resolvedCompartmentAnalysis(for: input, selection: filterSelection) {
            collect(
                "Compartments",
                remappingSummaryGroupLabels(comp.summarize(config: effectiveConfig), bundle: input.bundle, customNames: customChannelNames)
            )
        }

        // 6. Multi-Color Spot Overlaps
        if effectiveConfig.includeSpots, let overlap = resolvedSpotOverlapAnalysis(for: input, selection: filterSelection) {
            collect("Spot Overlaps", SummaryTableEngine.summarizeSpotOverlaps(overlap, config: effectiveConfig))
        }

        // 7. 2D Colocalization
        let resolvedColocs = resolvedColocalizations(for: input)
        if effectiveConfig.includeIntensity, !resolvedColocs.isEmpty {
            if resolvedColocs.count == 1 {
                let mappedColoc = applyingCustomChannelNames(resolvedColocs[0], bundle: input.bundle, customNames: customChannelNames)
                collect("2D Colocalization", SummaryTableEngine.summarizeColocalization(mappedColoc, config: effectiveConfig))
            } else {
                var mergedRows: [SummaryRow] = []
                var mergedNotes: [String] = []
                var seenColocNotes = Set<String>()
                var cols: [SummaryColumn] = []
                for (pairIdx, rawColoc) in resolvedColocs.enumerated() {
                    let mappedColoc = applyingCustomChannelNames(rawColoc, bundle: input.bundle, customNames: customChannelNames)
                    let sub = SummaryTableEngine.summarizeColocalization(mappedColoc, config: effectiveConfig)
                    if cols.isEmpty { cols = sub.columns }
                    for r in sub.rows {
                        mergedRows.append(SummaryRow(
                            id: "p\(pairIdx).\(r.id)",
                            groupLabel: r.groupLabel,
                            metricLabel: r.metricLabel,
                            cells: r.cells,
                            sortValues: r.sortValues
                        ))
                    }
                    for n in sub.notes where seenColocNotes.insert(n).inserted {
                        mergedNotes.append(n)
                    }
                }
                if !mergedRows.isEmpty {
                    collect(
                        "2D Colocalization",
                        SummaryTableResult(
                            title: "2D Colocalization Summary",
                            subtitle: "\(resolvedColocs.count) channel pairs",
                            columns: cols,
                            rows: mergedRows,
                            notes: mergedNotes,
                            effectiveGrouping: .overall
                        )
                    )
                }
            }
        }

        let anyNeedsValueCol = subTables.contains {
            $0.table.columns.contains(where: { $0.id == SummaryColumn.scalarValueColumnID })
        }

        var columns: [SummaryColumn] = [
            SummaryColumn(id: "dataset", title: "Dataset", isNumeric: false),
            SummaryColumn(id: "group", title: "Group", isNumeric: false),
            SummaryColumn(id: "measure", title: "Measure", isNumeric: false),
        ]
        for m in metrics {
            columns.append(SummaryColumn(id: "metric_\(m.columnSuffix)", title: m.shortLabel, isNumeric: true))
        }
        if anyNeedsValueCol {
            columns.append(SummaryColumn(id: SummaryColumn.scalarValueColumnID, title: "Value", isNumeric: true))
        }

        var combinedRows: [SummaryRow] = []
        var combinedNotes: [String] = []
        var seenNotes = Set<String>()
        var includedDatasets: [String] = []

        for (datasetName, sub) in subTables {
            includedDatasets.append(datasetName)
            let subHasValueCol = sub.columns.contains(where: { $0.id == SummaryColumn.scalarValueColumnID })
            let needsTrailingPad = anyNeedsValueCol && !subHasValueCol
            for row in sub.rows {
                var cells = [datasetName] + row.cells
                var sortVals: [Double?] = [nil] + row.sortValues
                if needsTrailingPad {
                    cells.append("")
                    sortVals.append(nil)
                }
                combinedRows.append(SummaryRow(
                    id: "\(datasetName)::\(row.id)",
                    groupLabel: row.groupLabel,
                    metricLabel: row.metricLabel,
                    cells: cells,
                    sortValues: sortVals
                ))
            }
            for note in sub.notes where seenNotes.insert(note).inserted {
                combinedNotes.append(note)
            }
        }

        let presetTag = effectiveConfig.displayPresetLabel
        let subtitle = includedDatasets.isEmpty
            ? "\(presetTag) · No datasets"
            : "\(presetTag) · \(includedDatasets.joined(separator: " + "))"
        if combinedRows.isEmpty {
            combinedNotes.append("No quantitative datasets available to summarize.")
        }

        return SummaryTableResult(
            title: "\(input.bundle.title) — Custom Summary",
            subtitle: subtitle,
            columns: columns,
            rows: combinedRows,
            notes: combinedNotes,
            effectiveGrouping: effectiveConfig.grouping
        )
    }

    /// Convenience overload resolving `SummaryConfig`, layer/ROI filters, custom channel names, and compartment config from `selection`.
    public static func buildCustomSummaryResult(
        for input: DataExportInput,
        selection: DataExportSelection
    ) -> SummaryTableResult {
        buildCustomSummaryResult(
            for: input,
            config: selection.summaryConfig,
            selectedMaskLayerIDs: selection.selectedMaskLayerIDs,
            selectedROIIDs: selection.selectedROIIDs,
            selectedSpotLayerIDs: selection.selectedSpotLayerIDs,
            compartmentConfig: selection.compartmentConfig,
            customChannelNames: selection.customChannelNames
        )
    }

    /// Combines custom summaries of all available quantitative datasets into a single publication-ready
    /// `SummaryTableResult` honoring `config`.
    public static func buildCustomSummary(
        for input: DataExportInput,
        config: SummaryConfig,
        selectedMaskLayerIDs: Set<UUID>? = nil,
        selectedROIIDs: Set<UUID>? = nil,
        selectedSpotLayerIDs: Set<String>? = nil
    ) -> SummaryTableResult {
        buildCustomSummaryResult(
            for: input,
            config: config,
            selectedMaskLayerIDs: selectedMaskLayerIDs,
            selectedROIIDs: selectedROIIDs,
            selectedSpotLayerIDs: selectedSpotLayerIDs
        )
    }

    // MARK: - Formatters (CSV / TSV)

    @inline(__always)
    private static func fmt(_ v: Double, _ spec: String) -> String {
        v.isFinite ? String(format: spec, v) : ""
    }

    @inline(__always)
    private static func fmtPhysical(_ phys: Double, raw: UInt16) -> String {
        guard phys.isFinite else { return String(raw) }
        if abs(phys - Double(raw)) <= 1e-6 {
            return String(raw)
        }
        let a = abs(phys)
        if a > 0 && (a < 1e-2 || a >= 1e7) {
            return fmt(phys, "%.6g")
        }
        return fmt(phys, "%.3f")
    }

    @inline(__always)
    private static func fmtPhysicalScalar(_ phys: Double) -> String {
        guard phys.isFinite else { return "" }
        let a = abs(phys)
        if a > 0 && (a < 1e-2 || a >= 1e7) {
            return fmt(phys, "%.6g")
        }
        return fmt(phys, "%.3f")
    }

    private static func escapeCell(_ value: String, delimiter: String) -> String {
        if delimiter == "," {
            if value.contains(",") || value.contains("\"") || value.contains("\n") || value.contains("\r") {
                return "\"\(value.replacingOccurrences(of: "\"", with: "\"\""))\""
            }
            return value
        }
        return value
            .replacingOccurrences(of: delimiter, with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
    }

    public static func formatROIMeasurementsLong(_ results: [ROIMeasurementResult], delimiter: String = ",") -> String {
        let header = ["ROI", "Type", "Channel", "Source", "Metric", "Value"]
        var lines = [header.joined(separator: delimiter)]
        for r in results {
            for ch in r.channels {
                let src = ch.isPartner ? "Partner" : "Primary"
                let effectiveAreaUm2: Double? = r.areaUm2.map { area in
                    if ch.pixelCount == r.pixelCount { return area }
                    return r.pixelCount > 0 ? area * (Double(ch.pixelCount) / Double(r.pixelCount)) : 0.0
                }
                let hasPixels = ch.pixelCount > 0
                var metrics: [(String, String)] = [
                    ("Pixels", String(ch.pixelCount)),
                    ("Area_um2", effectiveAreaUm2.map { fmt($0, "%.4f") } ?? ""),
                ]
                if hasPixels {
                    metrics.append(contentsOf: [
                        ("Mean", fmt(ch.mean, "%.3f")),
                        ("StdDev", fmt(ch.stdDev, "%.3f")),
                        ("Median", fmt(ch.median, "%.1f")),
                        ("Min", fmtPhysical(ch.minPhysical, raw: ch.minValue)),
                        ("Max", fmtPhysical(ch.maxPhysical, raw: ch.maxValue)),
                        ("IntDen", fmt(ch.intDen, "%.2f")),
                        ("RawIntDen", fmt(ch.rawIntDen, "%.0f")),
                    ])
                }
                if let corrMean = ch.correctedMean {
                    metrics.append(("CorrMean", fmt(corrMean, "%.3f")))
                }
                if let ctcf = ch.ctcf {
                    metrics.append(("CTCF", fmt(ctcf, "%.2f")))
                }
                if let chSpots = ch.spotCount {
                    metrics.append(("Channel_Spots", String(chSpots)))
                }
                for (m, v) in metrics where !v.isEmpty {
                    let row = [r.roiName, r.roiType.displayName, ch.channelLabel, src, m, v]
                        .map { escapeCell($0, delimiter: delimiter) }
                    lines.append(row.joined(separator: delimiter))
                }
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private static func normalizeSpotChannelKey(_ label: String, wavelengthNm: Int?) -> String {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed.lowercased() }
        if let nm = wavelengthNm, nm > 0 { return "\(nm) nm" }
        return ""
    }

    private static func lookupSpotAnnotation(
        _ map: [String: String],
        spot: SpotiflowSpot,
        layerID: String?,
        layerName: String?
    ) -> String? {
        if let lid = layerID, !lid.isEmpty {
            if let v = map["\(lid)::\(spot.id)"] ?? map["\(lid):\(spot.id)"] ?? map["\(lid)|\(spot.id)"] {
                return v
            }
        }
        if let lname = layerName, !lname.isEmpty {
            if let v = map["\(lname)::\(spot.id)"] ?? map["\(lname):\(spot.id)"] ?? map["\(lname)|\(spot.id)"] {
                return v
            }
        }
        if let v = map["\(spot.id)|\(spot.channelLabel)"] ?? map["\(spot.channelLabel):\(spot.id)"] {
            return v
        }
        return map["\(spot.id)"]
    }

    private static func formatSpotsTableInternal(
        sources: [LabeledSpotSource],
        physicalSizeXUm: Double?,
        physicalSizeYUm: Double?,
        spotCompartmentByKey: [String: String],
        spotOverlapByKey: [String: String],
        psfResults: [SpotPSFResult]?,
        channelNameResolver: ((SpotiflowSpot) -> String)?,
        delimiter: String
    ) -> String {
        let pxX = (physicalSizeXUm ?? 0) > 0 && (physicalSizeXUm?.isFinite == true) ? physicalSizeXUm : nil
        let pxY: Double? = {
            if let y = physicalSizeYUm, y.isFinite, y > 0 { return y }
            return pxX
        }()

        let includeLayerCol = sources.count > 1
        let includeCompartment = !spotCompartmentByKey.isEmpty
        let includeOverlap = !spotOverlapByKey.isEmpty

        // Index optional PSF results by (spotID, layerID, normalizedChannelLabel) with single-layer untagged fallback
        struct PSFKey: Hashable {
            let spotID: Int
            let layerID: String
            let normCh: String
        }
        var psfByKey: [PSFKey: SpotPSFResult] = [:]
        var psfHasExplicitLayers = false
        if let psfResults, !psfResults.isEmpty {
            psfByKey.reserveCapacity(psfResults.count)
            for fit in psfResults {
                let lid = fit.layerID ?? ""
                if !lid.isEmpty { psfHasExplicitLayers = true }
                let key = PSFKey(
                    spotID: fit.spotID,
                    layerID: lid,
                    normCh: normalizeSpotChannelKey(fit.channelLabel, wavelengthNm: fit.wavelengthNm)
                )
                psfByKey[key] = fit
            }
        }
        let includePSF = !psfByKey.isEmpty

        var header = ["Spot_ID"]
        if includeLayerCol { header.append("Spot_Layer") }
        header += [
            "Channel", "Wavelength_nm", "X_px", "Y_px", "Z_px",
            "X_um", "Y_um", "Probability", "Cell_ID", "Peak_Intensity",
        ]
        if includeCompartment { header.append("Compartment") }
        if includeOverlap { header.append("Overlap_Signature") }
        if includePSF { header += ["FWHM_nm", "FWHM_px", "SNR", "Flux", "Ellip", "R2"] }

        let totalSpots = sources.reduce(0) { $0 + $1.spots.count }
        var lines = [header.map { escapeCell($0, delimiter: delimiter) }.joined(separator: delimiter)]
        lines.reserveCapacity(totalSpots + 1)

        for src in sources {
            for s in src.spots {
                let xUm = pxX.map { fmt(s.xPx * $0, "%.4f") } ?? ""
                let yUm = pxY.map { fmt(s.yPx * $0, "%.4f") } ?? ""
                let displayChannel = channelNameResolver?(s) ?? s.channelLabel
                var rawCols: [String] = [String(s.id)]
                if includeLayerCol { rawCols.append(src.name) }
                rawCols += [
                    displayChannel,
                    s.wavelengthNm.map(String.init) ?? "",
                    fmt(s.xPx, "%.3f"),
                    fmt(s.yPx, "%.3f"),
                    s.zPx.map { fmt($0, "%.3f") } ?? "",
                    xUm,
                    yUm,
                    fmt(s.probability, "%.5f"),
                    s.cellID.map(String.init) ?? "",
                    s.peakIntensity.map(String.init) ?? "",
                ]
                if includeCompartment {
                    rawCols.append(lookupSpotAnnotation(spotCompartmentByKey, spot: s, layerID: src.id, layerName: src.name) ?? "")
                }
                if includeOverlap {
                    rawCols.append(lookupSpotAnnotation(spotOverlapByKey, spot: s, layerID: src.id, layerName: src.name) ?? "")
                }
                if includePSF {
                    let normCh = normalizeSpotChannelKey(s.channelLabel, wavelengthNm: s.wavelengthNm)
                    let fit: SpotPSFResult? = psfByKey[PSFKey(spotID: s.id, layerID: src.id, normCh: normCh)]
                        ?? (!psfHasExplicitLayers ? psfByKey[PSFKey(spotID: s.id, layerID: "", normCh: normCh)] : nil)
                    if let fit {
                        rawCols += [
                            fit.fwhmXYNm.map { fmt($0, "%.1f") } ?? "",
                            fmt(fit.fwhmXYPx, "%.3f"),
                            fmt(fit.snr, "%.2f"),
                            fmt(fit.integratedFlux, "%.1f"),
                            fmt(fit.ellipticity, "%.3f"),
                            fmt(fit.rSquared, "%.4f"),
                        ]
                    } else {
                        rawCols += ["", "", "", "", "", ""]
                    }
                }
                let row = rawCols.map { escapeCell($0, delimiter: delimiter) }
                lines.append(row.joined(separator: delimiter))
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
        formatSpotsTableInternal(
            sources: [LabeledSpotSource(id: "active", name: "Active Spots", spots: spots)],
            physicalSizeXUm: physicalSizeXUm,
            physicalSizeYUm: physicalSizeYUm,
            spotCompartmentByKey: [:],
            spotOverlapByKey: [:],
            psfResults: nil,
            channelNameResolver: nil,
            delimiter: delimiter
        )
    }

    public static func formatColocalizationTable(
        _ results: [ColocalizationResult],
        scopeLabel: String = "Full Image",
        scopeLabels: [String]? = nil,
        delimiter: String = ","
    ) -> String {
        let header = [
            "Scope", "Channel_A", "Channel_B", "Pixels", "Pearson_r", "Pearson_Above_Threshold",
            "Manders_M1", "Manders_M2", "Li_ICQ", "Threshold_A", "Threshold_B",
            "Regression_Slope", "Regression_Intercept", "Double_Positive_Pct", "Jaccard_Overlap_Pct",
        ]
        var lines = [header.joined(separator: delimiter)]
        lines.reserveCapacity(results.count + 1)
        for (idx, c) in results.enumerated() {
            let rowScope = (scopeLabels != nil && idx < scopeLabels!.count) ? scopeLabels![idx] : scopeLabel
            let rawCols: [String] = [
                rowScope,
                c.channelALabel,
                c.channelBLabel,
                String(c.pixelCount),
                fmt(c.pearsonR, "%.5f"),
                fmt(c.pearsonAboveThreshold, "%.5f"),
                fmt(c.mandersM1, "%.5f"),
                fmt(c.mandersM2, "%.5f"),
                fmt(c.liICQ, "%.5f"),
                fmtPhysical(c.thresholdAPhysical, raw: c.thresholdA),
                fmtPhysical(c.thresholdBPhysical, raw: c.thresholdB),
                fmt(c.regressionSlope, "%.5f"),
                fmt(c.regressionIntercept, "%.3f"),
                fmt(c.doublePositivePercent, "%.3f"),
                fmt(c.jaccardOverlapPercent, "%.3f"),
            ]
            let row = rawCols.map { escapeCell($0, delimiter: delimiter) }
            lines.append(row.joined(separator: delimiter))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    public static func formatColocalizationTable(
        _ c: ColocalizationResult,
        scopeLabel: String = "Full Image",
        delimiter: String = ","
    ) -> String {
        formatColocalizationTable([c], scopeLabel: scopeLabel, delimiter: delimiter)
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
        let pxX = (profile.physicalSizeXUm ?? 0) > 0 && (profile.physicalSizeXUm?.isFinite == true) ? profile.physicalSizeXUm : nil
        let pxY: Double? = {
            if let y = profile.physicalSizeYUm, y.isFinite, y > 0 { return y }
            return pxX
        }()
        for i in 0..<count {
            let px = profile.pointsX[i]
            let py = profile.pointsY[i]
            let dx = Double(px) - x0
            let dy = Double(py) - y0
            let distPx = hypot(dx, dy)
            let distUm: String = {
                guard let sx = pxX, let sy = pxY else { return "" }
                return fmt(hypot(dx * sx, dy * sy), "%.4f")
            }()
            var cols = [
                String(i),
                fmt(distPx, "%.2f"),
                distUm,
                String(px),
                String(py),
            ]
            for c in 0..<profile.channelLabels.count {
                if let physMatrix = profile.physicalValues,
                   c < physMatrix.count,
                   i < physMatrix[c].count {
                    let pv = physMatrix[c][i]
                    if c < profile.values.count && i < profile.values[c].count {
                        cols.append(fmtPhysical(pv, raw: profile.values[c][i]))
                    } else {
                        cols.append(fmtPhysicalScalar(pv))
                    }
                } else if c < profile.values.count && i < profile.values[c].count {
                    cols.append(String(profile.values[c][i]))
                } else {
                    cols.append("")
                }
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
                if t < c.meanByT.count {
                    cols.append(fmt(c.meanByT[t], "%.2f"))
                } else {
                    cols.append("")
                }
                if t < c.normalizedByT.count {
                    cols.append(fmt(c.normalizedByT[t], "%.4f"))
                } else {
                    cols.append("")
                }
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
            "Area_px", "Area_um2", "Circularity", "Centroid_X", "Centroid_Y",
            "BBox_X", "BBox_Y", "BBox_W", "BBox_H",
            "Mean_Intensity", "Max_Intensity", "Integrated_Density",
        ]
        var lines = [header.joined(separator: delimiter)]
        lines.reserveCapacity(summary.particles.count + 1)
        for p in summary.particles {
            let circ = p.circularity
            let rawCols: [String] = [
                String(p.id),
                chName,
                String(summary.lowerThreshold),
                String(summary.upperThreshold),
                String(p.pixelCount),
                p.areaUm2.map { fmt($0, "%.4f") } ?? "",
                fmt(circ, "%.3f"),
                fmt(Double(p.centroid.x), "%.2f"),
                fmt(Double(p.centroid.y), "%.2f"),
                fmt(Double(p.bounds.minX), "%.1f"),
                fmt(Double(p.bounds.minY), "%.1f"),
                fmt(Double(p.bounds.width), "%.1f"),
                fmt(Double(p.bounds.height), "%.1f"),
                fmt(p.meanIntensity, "%.2f"),
                fmtPhysical(p.maxPhysical, raw: p.maxIntensity),
                fmt(p.integratedDensity, "%.2f"),
            ]
            let row = rawCols.map { escapeCell($0, delimiter: delimiter) }
            lines.append(row.joined(separator: delimiter))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private static func formatCombinedMaskStatsTables(
        _ summaries: [MaskStatsSummary],
        delimiter: String
    ) -> String? {
        let nonEmpty = summaries.filter { !$0.objects.isEmpty }
        guard let first = nonEmpty.first else { return nil }
        if nonEmpty.count == 1 {
            return MaskStatsEngine.formatTable(first, delimiter: delimiter)
        }
        let allObjects = nonEmpty.flatMap(\.objects)
        let combined = MaskStatsSummary(
            layerName: nonEmpty.map(\.layerName).joined(separator: " + "),
            scopeLabel: first.scopeLabel,
            objectCount: allObjects.count,
            totalAreaPx: nonEmpty.reduce(0) { $0 + $1.totalAreaPx },
            totalAreaUm2: nonEmpty.allSatisfy { $0.totalAreaUm2 != nil }
                ? nonEmpty.compactMap(\.totalAreaUm2).reduce(0, +)
                : nil,
            objects: allObjects,
            channelLabels: first.channelLabels,
            elapsedMs: nonEmpty.reduce(0) { $0 + $1.elapsedMs }
        )
        return MaskStatsEngine.formatTable(combined, delimiter: delimiter)
    }

    private static func buildManifestSettings(
        for input: DataExportInput,
        selection: DataExportSelection
    ) -> DataExportManifestSettings {
        let comp = resolvedCompartmentAnalysis(for: input, selection: selection)
        let compCfg = comp?.config ?? selection.compartmentConfig
        let thChannel: String? = {
            guard let raw = input.thresholdChannelLabel else { return nil }
            let map = channelLabelMap(for: input.bundle, customNames: selection.customChannelNames)
            return map[raw] ?? map[raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()] ?? raw
        }()
        return DataExportManifestSettings(
            showRaw: input.showRaw,
            thresholdChannel: input.thresholdParticles != nil ? thChannel : nil,
            thresholdLower: input.thresholdParticles?.lowerThreshold,
            thresholdUpper: input.thresholdParticles?.upperThreshold,
            compartmentRule: compCfg?.rule.rawValue,
            compartmentPrimaryMask: comp?.primaryMaskName,
            compartmentSecondaryMask: comp?.secondaryMaskName,
            compartmentRimWidthPx: compCfg?.clampedRimWidthPx,
            spotOverlapRadiusPx: input.spotOverlapRadiusPx.isFinite ? input.spotOverlapRadiusPx : nil,
            spotModelName: input.spotModelName
        )
    }

    // MARK: - Direct Full-Fidelity Single-Dataset Formatter & Bundle File Planner

    /// Directly formats any selected dataset as clean RFC-4180 CSV (`delimiter == ","`) or clean escaped TSV
    /// without routing through `previewTable` and without stripping `#`-prefixed rows.
    /// For `.maskObjectStats`, combines all selected mask layers under a unified header (with `Mask_Layer` column).
    public static func formatDataset(
        kind: DataExportDatasetKind,
        input: DataExportInput,
        selection: DataExportSelection,
        delimiter: String
    ) -> String? {
        let customNames = selection.customChannelNames
        switch kind {
        case .customSummary:
            let table = buildCustomSummaryResult(for: input, selection: selection)
            guard !table.rows.isEmpty else { return nil }
            return delimiter == "," ? table.formatCSV() : table.formatTSV()

        case .roiMeasurements:
            let results = applyingCustomChannelNames(
                resolvedROIMeasurements(for: input, selection: selection),
                bundle: input.bundle,
                customNames: customNames
            )
            guard !results.isEmpty else { return nil }
            return selection.includeTidyLongFormROI
                ? formatROIMeasurementsLong(results, delimiter: delimiter)
                : ROIMeasurementEngine.formatTable(results, delimiter: delimiter)

        case .maskObjectStats:
            let layers = effectiveMaskLayers(for: input, selection: selection)
            guard !layers.isEmpty else { return nil }
            let summaries = layers.map {
                applyingCustomChannelNames(
                    resolvedMaskStats(for: $0, input: input, selection: selection),
                    bundle: input.bundle,
                    customNames: customNames
                )
            }
            return formatCombinedMaskStatsTables(summaries, delimiter: delimiter)

        case .spotDetections:
            let sources = effectiveSpotSources(for: input, selection: selection)
            guard sources.contains(where: { !$0.spots.isEmpty }) else { return nil }
            return formatSpotsTableInternal(
                sources: sources,
                physicalSizeXUm: input.bundle.hasValidCalibration ? input.bundle.physicalSizeXUm : nil,
                physicalSizeYUm: input.bundle.hasValidCalibration ? input.bundle.effectivePhysicalSizeYUm : nil,
                spotCompartmentByKey: input.spotCompartmentByKey,
                spotOverlapByKey: input.spotOverlapByKey,
                psfResults: input.psfResults,
                channelNameResolver: customNames.isEmpty ? nil : { customDisplayName(for: $0, bundle: input.bundle, customNames: customNames) },
                delimiter: delimiter
            )

        case .compartmentAnalysis:
            guard let comp = resolvedCompartmentAnalysis(for: input, selection: selection) else { return nil }
            if comp.config.rule == .outsidePrimary {
                return comp.matchingSpots.isEmpty ? nil : comp.formatSpotsTable(delimiter: delimiter)
            }
            if !comp.cells.isEmpty {
                return comp.formatCellsTable(delimiter: delimiter)
            }
            return comp.matchingSpots.isEmpty ? nil : comp.formatSpotsTable(delimiter: delimiter)

        case .spotOverlapClusters:
            guard let overlap = resolvedSpotOverlapAnalysis(for: input, selection: selection), !overlap.clusters.isEmpty else {
                return nil
            }
            return overlap.formatTable(delimiter: delimiter)

        case .colocalization:
            let rawColocs = resolvedColocalizations(for: input)
            guard !rawColocs.isEmpty else { return nil }
            let colocs = rawColocs.map { applyingCustomChannelNames($0, bundle: input.bundle, customNames: customNames) }
            let scopes = colocs.map { resolvedColocalizationScope(for: $0, bundle: input.bundle) }
            return formatColocalizationTable(colocs, scopeLabels: scopes, delimiter: delimiter)

        case .lineProfile:
            guard let lp = resolvedLineProfile(for: input, customNames: customNames) else { return nil }
            return formatLineProfileTable(lp, delimiter: delimiter)

        case .timeSeries:
            guard let rawTS = input.timeSeries, rawTS.frameCount >= 2 else { return nil }
            let ts = applyingCustomChannelNames(rawTS, bundle: input.bundle, customNames: customNames)
            return formatTimeSeriesTable(ts, delimiter: delimiter)

        case .thresholdParticles:
            guard let tp = input.thresholdParticles, !tp.particles.isEmpty else { return nil }
            let rawLbl = input.thresholdChannelLabel
            let map = channelLabelMap(for: input.bundle, customNames: customNames)
            let mappedLbl = rawLbl.map { map[$0] ?? map[$0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()] ?? $0 }
            return formatThresholdParticlesTable(tp, channelLabel: mappedLbl, delimiter: delimiter)

        case .displayRecipe:
            guard !input.bundle.channels.isEmpty else { return nil }
            let recipe = DisplayRecipe.capture(
                from: input.bundle,
                showScaleBar: input.showScaleBar,
                showMasks: input.showMasks,
                showClipOverlay: input.showClipOverlay
            )
            guard let data = try? recipe.encodeJSON() else { return nil }
            return String(data: data, encoding: .utf8)

        case .manifest:
            let manifest = buildManifest(for: input, selection: selection, files: [])
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            guard let data = try? enc.encode(manifest) else { return nil }
            return String(data: data, encoding: .utf8)

        case .roiCoordinates:
            let rois = effectiveROIs(for: input, selection: selection)
            guard !rois.isEmpty else { return nil }
            return ROICoordinateExporter.formatTable(
                rois: rois,
                physicalSizeXUm: input.bundle.hasValidCalibration ? input.bundle.physicalSizeXUm : nil,
                physicalSizeYUm: input.bundle.hasValidCalibration ? input.bundle.effectivePhysicalSizeYUm : nil,
                delimiter: delimiter
            )

        case .roiSetZip, .maskTIFFs:
            return nil
        }
    }

    /// Returns the exact ordered list of relative filenames that `exportBundle(input:selection:to:)` will write.
    public static func plannedBundleFileNames(
        for input: DataExportInput,
        selection: DataExportSelection
    ) -> [String] {
        var files: [String] = []

        if selection.includedKinds.contains(.customSummary) {
            let summaryTable = buildCustomSummaryResult(for: input, selection: selection)
            if !summaryTable.rows.isEmpty {
                files.append("custom_summary.csv")
                files.append("custom_summary.md")
            }
        }

        if selection.includedKinds.contains(.roiMeasurements) {
            let results = resolvedROIMeasurements(for: input, selection: selection)
            if !results.isEmpty {
                files.append("roi_measurements.csv")
                if selection.includeTidyLongFormROI {
                    files.append("roi_measurements_long.csv")
                }
            }
        }

        let layers = effectiveMaskLayers(for: input, selection: selection)
        if selection.includedKinds.contains(.maskObjectStats), !layers.isEmpty {
            var usedSlugs = Set<String>()
            for (idx, layer) in layers.enumerated() {
                guard layer.activeObjectCount > 0 else { continue }
                let slug = FilenameSlugifier.uniqueSlug(from: layer.name.lowercased(), fallback: "layer_\(idx + 1)", used: &usedSlugs)
                files.append("mask_stats_\(slug).csv")
            }
        }

        if selection.includedKinds.contains(.spotDetections), !effectiveSpots(for: input, selection: selection).isEmpty {
            files.append("spots.csv")
        }

        if selection.includedKinds.contains(.compartmentAnalysis),
           let comp = resolvedCompartmentAnalysis(for: input, selection: selection) {
            if !comp.cells.isEmpty { files.append("compartment_cells.csv") }
            if !comp.matchingSpots.isEmpty { files.append("compartment_spots.csv") }
        }

        if selection.includedKinds.contains(.spotOverlapClusters),
           let overlap = resolvedSpotOverlapAnalysis(for: input, selection: selection),
           !overlap.clusters.isEmpty {
            files.append("spot_overlap_clusters.csv")
        }

        if selection.includedKinds.contains(.colocalization), !resolvedColocalizations(for: input).isEmpty {
            files.append("colocalization.csv")
        }

        if selection.includedKinds.contains(.lineProfile), let lp = input.lineProfile, lp.sampleCount > 0 {
            files.append("line_profile.csv")
        }

        if selection.includedKinds.contains(.timeSeries), let ts = input.timeSeries, ts.frameCount >= 2 {
            files.append("time_series.csv")
        }

        if selection.includedKinds.contains(.thresholdParticles), let tp = input.thresholdParticles, !tp.particles.isEmpty {
            files.append("threshold_particles.csv")
        }

        if selection.includedKinds.contains(.roiCoordinates), !effectiveROIs(for: input, selection: selection).isEmpty {
            files.append("roi_coordinates.csv")
            files.append("rois.geojson")
        }

        if selection.includedKinds.contains(.roiSetZip), !effectiveROIs(for: input, selection: selection).isEmpty {
            files.append("RoiSet.zip")
        }

        if selection.includedKinds.contains(.maskTIFFs), !layers.isEmpty {
            var usedSlugs = Set<String>()
            for (idx, layer) in layers.enumerated() {
                let slug = FilenameSlugifier.uniqueSlug(from: layer.name.lowercased(), fallback: "layer_\(idx + 1)", used: &usedSlugs)
                files.append("masks/\(slug)_mask.tif")
            }
        }

        if selection.includedKinds.contains(.displayRecipe), !input.bundle.channels.isEmpty {
            files.append("display_recipe.fieldglass.json")
        }

        if selection.includeManifest {
            files.append("dataset_manifest.json")
        }

        return files
    }

    // MARK: - Interactive Preview & Combined TSV Clipboard

    /// Builds a clean monospaced TSV (or JSON) preview capped at `maxRows` lines for the Export Studio UI.
    public static func previewTable(
        for kind: DataStatsDatasetKind,
        input: DataExportInput,
        maxRows: Int = 150,
        includeTidyLongFormROI: Bool = false,
        summaryConfig: SummaryConfig = .publication,
        selection: DataExportSelection? = nil
    ) -> String {
        let cap = max(1, maxRows)
        func truncate(_ raw: String) -> String {
            let lines = raw.split(separator: "\n", omittingEmptySubsequences: false)
            if lines.count <= cap + 1 { return raw }
            let head = lines.prefix(cap + 1).joined(separator: "\n")
            let remaining = max(0, lines.count - (cap + 1) - (lines.last?.isEmpty == true ? 1 : 0))
            return head + "\n… (\(remaining) more row\(remaining == 1 ? "" : "s") exported in full)"
        }

        let customNames = selection?.customChannelNames ?? [:]

        switch kind {
        case .customSummary:
            let table = buildCustomSummaryResult(
                for: input,
                config: selection?.summaryConfig ?? summaryConfig,
                selectedMaskLayerIDs: selection?.selectedMaskLayerIDs,
                selectedROIIDs: selection?.selectedROIIDs,
                selectedSpotLayerIDs: selection?.selectedSpotLayerIDs,
                compartmentConfig: selection?.compartmentConfig,
                customChannelNames: customNames
            )
            guard !table.rows.isEmpty else {
                return "No quantitative data available to summarize yet.\nMeasure ROIs, extract mask stats, detect spots, or run particle/colocalization analysis."
            }
            return truncate(table.formatTSV())

        case .roiMeasurements:
            let results = applyingCustomChannelNames(
                resolvedROIMeasurements(for: input, selection: selection),
                bundle: input.bundle,
                customNames: customNames
            )
            guard !results.isEmpty else { return "No ROI measurements available yet.\nDraw or import ROIs, then click Measure ROIs Now." }
            let table = includeTidyLongFormROI
                ? formatROIMeasurementsLong(results, delimiter: "\t")
                : ROIMeasurementEngine.formatTable(results, delimiter: "\t")
            return truncate(table)

        case .maskObjectStats:
            let layers = effectiveMaskLayers(for: input, selection: selection)
            guard let first = layers.first else { return "No segmentation mask layers available yet." }
            let summary = applyingCustomChannelNames(
                resolvedMaskStats(for: first, input: input, selection: selection),
                bundle: input.bundle,
                customNames: customNames
            )
            guard !summary.objects.isEmpty else { return "Mask layer \"\(first.name)\" has 0 labeled objects." }
            let prefix = layers.count > 1 ? "# Previewing layer 1 of \(layers.count): \(first.name) (export writes one CSV per layer)\n" : ""
            return prefix + truncate(MaskStatsEngine.formatTable(summary, delimiter: "\t"))

        case .spotDetections:
            let sources = effectiveSpotSources(for: input, selection: selection)
            guard sources.contains(where: { !$0.spots.isEmpty }) else { return "No active spot detections in session." }
            return truncate(formatSpotsTableInternal(
                sources: sources,
                physicalSizeXUm: input.bundle.hasValidCalibration ? input.bundle.physicalSizeXUm : nil,
                physicalSizeYUm: input.bundle.hasValidCalibration ? input.bundle.effectivePhysicalSizeYUm : nil,
                spotCompartmentByKey: input.spotCompartmentByKey,
                spotOverlapByKey: input.spotOverlapByKey,
                psfResults: input.psfResults,
                channelNameResolver: customNames.isEmpty ? nil : { customDisplayName(for: $0, bundle: input.bundle, customNames: customNames) },
                delimiter: "\t"
            ))

        case .compartmentAnalysis:
            guard let comp = resolvedCompartmentAnalysis(for: input, selection: selection) else {
                return "No compartment breakdown available yet.\nLoad masks + spots or ≥2 mask layers."
            }
            if comp.config.rule == .outsidePrimary {
                if !comp.matchingSpots.isEmpty {
                    return truncate(comp.formatSpotsTable(delimiter: "\t"))
                }
                return "Compartment analysis (Outside A) produced 0 matching spots."
            }
            if !comp.cells.isEmpty {
                return truncate(comp.formatCellsTable(delimiter: "\t"))
            }
            if !comp.matchingSpots.isEmpty {
                return truncate(comp.formatSpotsTable(delimiter: "\t"))
            }
            return "Compartment analysis produced 0 matching cells or spots."

        case .spotOverlapClusters:
            guard let overlap = resolvedSpotOverlapAnalysis(for: input, selection: selection) else {
                return "Need active spots in ≥2 fluorescence channels to detect multi-color overlaps."
            }
            if overlap.clusters.isEmpty {
                return "0 multi-color spot clusters found within \(String(format: "%.2f", overlap.radiusPx)) px across \(overlap.channelLabels.count) channels."
            }
            return truncate(overlap.formatTable(delimiter: "\t"))

        case .colocalization:
            let rawColocs = resolvedColocalizations(for: input)
            guard !rawColocs.isEmpty else { return "No 2D colocalization result computed yet." }
            let colocs = rawColocs.map { applyingCustomChannelNames($0, bundle: input.bundle, customNames: customNames) }
            let scopes = colocs.map { resolvedColocalizationScope(for: $0, bundle: input.bundle) }
            return truncate(formatColocalizationTable(colocs, scopeLabels: scopes, delimiter: "\t"))

        case .lineProfile:
            guard let lp = resolvedLineProfile(for: input, customNames: customNames) else { return "No active ruler line profile." }
            return truncate(formatLineProfileTable(lp, delimiter: "\t"))

        case .timeSeries:
            guard let rawTS = input.timeSeries, rawTS.frameCount >= 2 else { return "No multi-T time-series trajectory loaded." }
            let ts = applyingCustomChannelNames(rawTS, bundle: input.bundle, customNames: customNames)
            return truncate(formatTimeSeriesTable(ts, delimiter: "\t"))

        case .thresholdParticles:
            guard let summary = input.thresholdParticles, !summary.particles.isEmpty else {
                return "No threshold particle analysis computed yet."
            }
            let map = channelLabelMap(for: input.bundle, customNames: customNames)
            let lbl = input.thresholdChannelLabel.map { map[$0] ?? map[$0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()] ?? $0 }
            return truncate(formatThresholdParticlesTable(summary, channelLabel: lbl, delimiter: "\t"))

        case .roiCoordinates:
            let rois = effectiveROIs(for: input, selection: selection)
            guard !rois.isEmpty else { return "No managed ROIs to export coordinates for." }
            return truncate(ROICoordinateExporter.formatTable(
                rois: rois,
                physicalSizeXUm: input.bundle.hasValidCalibration ? input.bundle.physicalSizeXUm : nil,
                physicalSizeYUm: input.bundle.hasValidCalibration ? input.bundle.effectivePhysicalSizeYUm : nil,
                delimiter: "\t"
            ))

        case .roiSetZip:
            let rois = effectiveROIs(for: input, selection: selection)
            guard !rois.isEmpty else { return "No managed ROIs to archive into RoiSet.zip." }
            var lines = ["Index\tName\tType\tX_px\tY_px\tWidth_px\tHeight_px\tVisible"]
            for (i, r) in rois.prefix(cap).enumerated() {
                lines.append("\(i + 1)\t\(r.name)\t\(r.type.displayName)\t\(Int(r.bounds.minX.rounded()))\t\(Int(r.bounds.minY.rounded()))\t\(Int(r.bounds.width.rounded()))\t\(Int(r.bounds.height.rounded()))\t\(r.isVisible ? "Yes" : "No")")
            }
            if rois.count > cap {
                lines.append("… (\(rois.count - cap) more ROIs)")
            }
            return lines.joined(separator: "\n")

        case .maskTIFFs:
            let layers = effectiveMaskLayers(for: input, selection: selection)
            guard !layers.isEmpty else { return "No segmentation mask layers to write as label TIFF." }
            var lines = ["Layer\tSource\tObjects\tDepth\tDimensions\tOutput_File"]
            var usedSlugs = Set<String>()
            for (i, l) in layers.enumerated() {
                let slug = FilenameSlugifier.uniqueSlug(from: l.name.lowercased(), fallback: "layer_\(i + 1)", used: &usedSlugs)
                let depth = is32BitMaskLayer(l, input: input) ? "32-bit" : "16-bit"
                lines.append("\(l.name)\t\(l.source.rawValue)\t\(l.activeObjectCount)\t\(depth)\t\(l.plane.width)×\(l.plane.height)\tmasks/\(slug)_mask.tif")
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
            let effSelection = selection ?? DataExportSelection()
            let manifest = buildManifest(for: input, selection: effSelection, files: [])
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
        let customNames = selection.customChannelNames
        let calStr: String = {
            guard b.hasValidCalibration, let pxX = b.physicalSizeXUm else { return "uncalibrated" }
            if let pxY = b.effectivePhysicalSizeYUm, abs(pxY - pxX) > 1e-6 {
                return String(format: "%.4f × %.4f µm/px", pxX, pxY)
            }
            return String(format: "%.4f µm/px", pxX)
        }()
        var provenanceLines = ["# Fieldglass Quantitative Summary · \(b.title) · \(b.width)x\(b.height) px · \(calStr)"]
        if b.overviewDownsampleFactor > 1 {
            let origW = b.originalWidth ?? (b.width * b.overviewDownsampleFactor)
            let origH = b.originalHeight ?? (b.height * b.overviewDownsampleFactor)
            provenanceLines.append("# Overview Downsample: \(b.overviewDownsampleFactor)x (native \(origW)x\(origH) px)")
        }
        if let calNotes = resolvedIntensityCalibrationNotes(for: input, customNames: customNames), !calNotes.isEmpty {
            provenanceLines.append("# Intensity Calibration: \(calNotes.joined(separator: "; "))")
        }
        if let ptSummary = resolvedPartnerTransformSummary(for: input) {
            provenanceLines.append("# Partner Transform: \(ptSummary)")
        }
        if let note = input.exportProvenanceNote?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty {
            provenanceLines.append("# Provenance Note: \(note)")
        }
        sections.append(provenanceLines.joined(separator: "\n"))

        if selection.includedKinds.contains(.customSummary) {
            let summaryTable = buildCustomSummaryResult(for: input, selection: selection)
            if !summaryTable.rows.isEmpty {
                sections.append("# SECTION: Custom Summary Table\n" + summaryTable.formatTSV().trimmingCharacters(in: .newlines))
            }
        }

        if selection.includedKinds.contains(.roiMeasurements) {
            let results = applyingCustomChannelNames(
                resolvedROIMeasurements(for: input, selection: selection),
                bundle: b,
                customNames: customNames
            )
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
                let summary = applyingCustomChannelNames(
                    resolvedMaskStats(for: layer, input: input, selection: selection),
                    bundle: b,
                    customNames: customNames
                )
                if !summary.objects.isEmpty {
                    sections.append("# SECTION: Mask Object Stats (\(layer.name))\n" + MaskStatsEngine.formatTable(summary, delimiter: "\t").trimmingCharacters(in: .newlines))
                }
            }
        }

        let spotSources = effectiveSpotSources(for: input, selection: selection)
        if selection.includedKinds.contains(.spotDetections), spotSources.contains(where: { !$0.spots.isEmpty }) {
            let table = formatSpotsTableInternal(
                sources: spotSources,
                physicalSizeXUm: b.hasValidCalibration ? b.physicalSizeXUm : nil,
                physicalSizeYUm: b.hasValidCalibration ? b.effectivePhysicalSizeYUm : nil,
                spotCompartmentByKey: input.spotCompartmentByKey,
                spotOverlapByKey: input.spotOverlapByKey,
                psfResults: input.psfResults,
                channelNameResolver: customNames.isEmpty ? nil : { customDisplayName(for: $0, bundle: b, customNames: customNames) },
                delimiter: "\t"
            )
            sections.append("# SECTION: Spot Detections\n" + table.trimmingCharacters(in: .newlines))
        }

        if selection.includedKinds.contains(.compartmentAnalysis),
           let comp = resolvedCompartmentAnalysis(for: input, selection: selection) {
            if !comp.cells.isEmpty {
                sections.append("# SECTION: Compartment Breakdown (Cells)\n" + comp.formatCellsTable(delimiter: "\t").trimmingCharacters(in: .newlines))
            }
            if !comp.matchingSpots.isEmpty {
                sections.append("# SECTION: Compartment Breakdown (Spots)\n" + comp.formatSpotsTable(delimiter: "\t").trimmingCharacters(in: .newlines))
            }
        }

        if selection.includedKinds.contains(.spotOverlapClusters),
           let overlap = resolvedSpotOverlapAnalysis(for: input, selection: selection),
           !overlap.clusters.isEmpty {
            sections.append("# SECTION: Multi-Color Spot Overlaps\n" + overlap.formatTable(delimiter: "\t").trimmingCharacters(in: .newlines))
        }

        let rawColocs = resolvedColocalizations(for: input)
        if selection.includedKinds.contains(.colocalization), !rawColocs.isEmpty {
            let colocs = rawColocs.map { applyingCustomChannelNames($0, bundle: b, customNames: customNames) }
            let scopes = colocs.map { resolvedColocalizationScope(for: $0, bundle: b) }
            sections.append("# SECTION: 2D Colocalization\n" + formatColocalizationTable(colocs, scopeLabels: scopes, delimiter: "\t").trimmingCharacters(in: .newlines))
        }

        if selection.includedKinds.contains(.lineProfile), let lp = resolvedLineProfile(for: input, customNames: customNames) {
            sections.append("# SECTION: Ruler Line Profile\n" + formatLineProfileTable(lp, delimiter: "\t").trimmingCharacters(in: .newlines))
        }

        if selection.includedKinds.contains(.timeSeries), let rawTS = input.timeSeries, rawTS.frameCount >= 2 {
            let ts = applyingCustomChannelNames(rawTS, bundle: b, customNames: customNames)
            sections.append("# SECTION: Time-Series Trajectory\n" + formatTimeSeriesTable(ts, delimiter: "\t").trimmingCharacters(in: .newlines))
        }

        if selection.includedKinds.contains(.thresholdParticles), let tp = input.thresholdParticles, !tp.particles.isEmpty {
            let map = channelLabelMap(for: b, customNames: customNames)
            let lbl = input.thresholdChannelLabel.map { map[$0] ?? map[$0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()] ?? $0 }
            sections.append("# SECTION: Threshold Particles\n" + formatThresholdParticlesTable(tp, channelLabel: lbl, delimiter: "\t").trimmingCharacters(in: .newlines))
        }

        if selection.includedKinds.contains(.roiCoordinates) {
            let rois = effectiveROIs(for: input, selection: selection)
            if !rois.isEmpty {
                let coords = ROICoordinateExporter.formatTable(
                    rois: rois,
                    physicalSizeXUm: b.hasValidCalibration ? b.physicalSizeXUm : nil,
                    physicalSizeYUm: b.hasValidCalibration ? b.effectivePhysicalSizeYUm : nil,
                    delimiter: "\t"
                )
                sections.append("# SECTION: ROI Coordinates\n" + coords.trimmingCharacters(in: .newlines))
            }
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

        // 0. Custom Publication Summary Table (`custom_summary.csv` & `custom_summary.md`)
        if selection.includedKinds.contains(.customSummary) {
            let summaryTable = buildCustomSummaryResult(for: input, selection: selection)
            if !summaryTable.rows.isEmpty {
                let csv = summaryTable.formatCSV()
                let csvURL = directoryURL.appendingPathComponent("custom_summary.csv")
                try csv.write(to: csvURL, atomically: true, encoding: .utf8)
                record(csvURL, relativePath: "custom_summary.csv", kind: .customSummary, rowCount: summaryTable.rows.count)

                let md = summaryTable.formatMarkdown()
                let mdURL = directoryURL.appendingPathComponent("custom_summary.md")
                try md.write(to: mdURL, atomically: true, encoding: .utf8)
                record(mdURL, relativePath: "custom_summary.md", kind: .customSummary, rowCount: summaryTable.rows.count)
            }
        }

        let customNames = selection.customChannelNames

        // 1. ROI Multi-Channel Stats (+ optional tidy long-form CSV)
        if selection.includedKinds.contains(.roiMeasurements) {
            let results = applyingCustomChannelNames(
                resolvedROIMeasurements(for: input, selection: selection),
                bundle: input.bundle,
                customNames: customNames
            )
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
                let summary = applyingCustomChannelNames(
                    resolvedMaskStats(for: layer, input: input, selection: selection),
                    bundle: input.bundle,
                    customNames: customNames
                )
                guard !summary.objects.isEmpty else { continue }
                let slug = FilenameSlugifier.uniqueSlug(from: layer.name.lowercased(), fallback: "layer_\(idx + 1)", used: &usedSlugs)
                let filename = "mask_stats_\(slug).csv"
                let url = directoryURL.appendingPathComponent(filename)
                let csv = MaskStatsEngine.formatTable(summary, delimiter: ",")
                try csv.write(to: url, atomically: true, encoding: .utf8)
                record(url, relativePath: filename, kind: .maskObjectStats, rowCount: summary.objects.count)
            }
        }

        // 3. Spot Detections
        let exportSpotSources = effectiveSpotSources(for: input, selection: selection)
        let exportSpotCount = exportSpotSources.reduce(0) { $0 + $1.spots.count }
        if selection.includedKinds.contains(.spotDetections), exportSpotCount > 0 {
            let csv = formatSpotsTableInternal(
                sources: exportSpotSources,
                physicalSizeXUm: input.bundle.hasValidCalibration ? input.bundle.physicalSizeXUm : nil,
                physicalSizeYUm: input.bundle.hasValidCalibration ? input.bundle.effectivePhysicalSizeYUm : nil,
                spotCompartmentByKey: input.spotCompartmentByKey,
                spotOverlapByKey: input.spotOverlapByKey,
                psfResults: input.psfResults,
                channelNameResolver: customNames.isEmpty ? nil : { customDisplayName(for: $0, bundle: input.bundle, customNames: customNames) },
                delimiter: ","
            )
            let url = directoryURL.appendingPathComponent("spots.csv")
            try csv.write(to: url, atomically: true, encoding: .utf8)
            record(url, relativePath: "spots.csv", kind: .spotDetections, rowCount: exportSpotCount)
        }

        // 3b. Spatial Compartment Breakdown (`compartment_cells.csv` & `compartment_spots.csv`)
        if selection.includedKinds.contains(.compartmentAnalysis),
           let comp = resolvedCompartmentAnalysis(for: input, selection: selection) {
            if !comp.cells.isEmpty {
                let cellsCSV = comp.formatCellsTable(delimiter: ",")
                let cellsURL = directoryURL.appendingPathComponent("compartment_cells.csv")
                try cellsCSV.write(to: cellsURL, atomically: true, encoding: .utf8)
                record(cellsURL, relativePath: "compartment_cells.csv", kind: .compartmentAnalysis, rowCount: comp.cells.count)
            }
            if !comp.matchingSpots.isEmpty {
                let spotsCSV = comp.formatSpotsTable(delimiter: ",")
                let spotsURL = directoryURL.appendingPathComponent("compartment_spots.csv")
                try spotsCSV.write(to: spotsURL, atomically: true, encoding: .utf8)
                record(spotsURL, relativePath: "compartment_spots.csv", kind: .compartmentAnalysis, rowCount: comp.matchingSpots.count)
            }
        }

        // 3c. Multi-Color Spot Overlap Clusters (`spot_overlap_clusters.csv`)
        if selection.includedKinds.contains(.spotOverlapClusters),
           let overlap = resolvedSpotOverlapAnalysis(for: input, selection: selection),
           !overlap.clusters.isEmpty {
            let csv = overlap.formatTable(delimiter: ",")
            let url = directoryURL.appendingPathComponent("spot_overlap_clusters.csv")
            try csv.write(to: url, atomically: true, encoding: .utf8)
            record(url, relativePath: "spot_overlap_clusters.csv", kind: .spotOverlapClusters, rowCount: overlap.clusters.count)
        }

        // 4. 2D Colocalization
        let rawColocs = resolvedColocalizations(for: input)
        if selection.includedKinds.contains(.colocalization), !rawColocs.isEmpty {
            let colocs = rawColocs.map { applyingCustomChannelNames($0, bundle: input.bundle, customNames: customNames) }
            let scopes = colocs.map { resolvedColocalizationScope(for: $0, bundle: input.bundle) }
            let csv = formatColocalizationTable(colocs, scopeLabels: scopes, delimiter: ",")
            let url = directoryURL.appendingPathComponent("colocalization.csv")
            try csv.write(to: url, atomically: true, encoding: .utf8)
            record(url, relativePath: "colocalization.csv", kind: .colocalization, rowCount: colocs.count)
        }

        // 5. Ruler Line Profile
        if selection.includedKinds.contains(.lineProfile), let lp = resolvedLineProfile(for: input, customNames: customNames) {
            let csv = formatLineProfileTable(lp, delimiter: ",")
            let url = directoryURL.appendingPathComponent("line_profile.csv")
            try csv.write(to: url, atomically: true, encoding: .utf8)
            record(url, relativePath: "line_profile.csv", kind: .lineProfile, rowCount: lp.sampleCount)
        }

        // 6. Time-Series / Photobleaching Trajectory
        if selection.includedKinds.contains(.timeSeries), let rawTS = input.timeSeries, rawTS.frameCount >= 2 {
            let ts = applyingCustomChannelNames(rawTS, bundle: input.bundle, customNames: customNames)
            let csv = formatTimeSeriesTable(ts, delimiter: ",")
            let url = directoryURL.appendingPathComponent("time_series.csv")
            try csv.write(to: url, atomically: true, encoding: .utf8)
            record(url, relativePath: "time_series.csv", kind: .timeSeries, rowCount: ts.frameCount)
        }

        // 7. Threshold Particles
        if selection.includedKinds.contains(.thresholdParticles), let tp = input.thresholdParticles, !tp.particles.isEmpty {
            let map = channelLabelMap(for: input.bundle, customNames: customNames)
            let lbl = input.thresholdChannelLabel.map { map[$0] ?? map[$0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()] ?? $0 }
            let csv = formatThresholdParticlesTable(tp, channelLabel: lbl, delimiter: ",")
            let url = directoryURL.appendingPathComponent("threshold_particles.csv")
            try csv.write(to: url, atomically: true, encoding: .utf8)
            record(url, relativePath: "threshold_particles.csv", kind: .thresholdParticles, rowCount: tp.particles.count)
        }

        // 7b. ROI Pixel Coordinates (CSV + GeoJSON)
        let exportROIs = effectiveROIs(for: input, selection: selection)
        if selection.includedKinds.contains(.roiCoordinates), !exportROIs.isEmpty {
            let pxX = input.bundle.hasValidCalibration ? input.bundle.physicalSizeXUm : nil
            let pxY = input.bundle.hasValidCalibration ? input.bundle.effectivePhysicalSizeYUm : nil
            let csv = ROICoordinateExporter.formatTable(
                rois: exportROIs,
                physicalSizeXUm: pxX,
                physicalSizeYUm: pxY,
                delimiter: ","
            )
            let csvURL = directoryURL.appendingPathComponent("roi_coordinates.csv")
            try csv.write(to: csvURL, atomically: true, encoding: .utf8)
            record(csvURL, relativePath: "roi_coordinates.csv", kind: .roiCoordinates, rowCount: exportROIs.count)

            let geojson = ROICoordinateExporter.formatGeoJSON(
                rois: exportROIs,
                imageWidth: input.bundle.width,
                imageHeight: input.bundle.height,
                physicalSizeXUm: pxX,
                physicalSizeYUm: pxY
            )
            let geoURL = directoryURL.appendingPathComponent("rois.geojson")
            try geojson.write(to: geoURL, atomically: true, encoding: .utf8)
            record(geoURL, relativePath: "rois.geojson", kind: .roiCoordinates, rowCount: exportROIs.count)
        }

        // 8. ImageJ RoiSet.zip
        if selection.includedKinds.contains(.roiSetZip), !exportROIs.isEmpty {
            let url = directoryURL.appendingPathComponent("RoiSet.zip")
            try ImageJROICodec.save(exportROIs, to: url)
            record(url, relativePath: "RoiSet.zip", kind: .roiSetZip, rowCount: exportROIs.count)
        }

        // 9. Lossless Mask TIFFs (`masks/<slug>_mask.tif`; 32-bit UInt32 when >65,535 labels or 32-bit MaskPlane provided)
        if selection.includedKinds.contains(.maskTIFFs), !layers.isEmpty {
            let masksDir = directoryURL.appendingPathComponent("masks", isDirectory: true)
            try FileManager.default.createDirectory(at: masksDir, withIntermediateDirectories: true)
            var usedSlugs = Set<String>()
            for (idx, layer) in layers.enumerated() {
                let slug = FilenameSlugifier.uniqueSlug(from: layer.name.lowercased(), fallback: "layer_\(idx + 1)", used: &usedSlugs)
                let filename = "\(slug)_mask.tif"
                let url = masksDir.appendingPathComponent(filename)

                var highBitMask: MaskPlane? = input.maskPlanes32ByID[layer.id]
                if highBitMask == nil,
                   let srcURL = layer.url,
                   (layer.objectCount > Int(UInt16.max) || layer.plane.pixels.contains(UInt16.max)),
                   let loaded32 = try? MaskReader.read(url: srcURL, expectedWidth: layer.plane.width, expectedHeight: layer.plane.height),
                   loaded32.maxLabelID > UInt32(UInt16.max) {
                    highBitMask = loaded32
                }

                if let mask32 = highBitMask,
                   (input.maskPlanes32ByID[layer.id] != nil || mask32.maxLabelID > UInt32(UInt16.max)) {
                    let effective32 = mask32.applyingExclusions(layer.excludedCellIDs)
                    try FieldglassProjectSession.writeUInt32LabelTIFF(
                        labels: effective32.labels,
                        width: effective32.width,
                        height: effective32.height,
                        physicalSizeXUm: input.bundle.hasValidCalibration ? input.bundle.physicalSizeXUm : nil,
                        physicalSizeYUm: input.bundle.hasValidCalibration ? input.bundle.effectivePhysicalSizeYUm : nil,
                        to: url
                    )
                    let activeCount = layer.excludedCellIDs.isEmpty
                        ? max(layer.activeObjectCount, effective32.uniqueCellCount)
                        : effective32.uniqueCellCount
                    record(url, relativePath: "masks/\(filename)", kind: .maskTIFFs, rowCount: activeCount)
                    continue
                }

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

        // 11. Analysis Provenance Manifest JSON (always written whenever selection.includeManifest == true!)
        if selection.includeManifest {
            let manifest = buildManifest(for: input, selection: selection, files: manifestFiles)
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try enc.encode(manifest)
            let url = directoryURL.appendingPathComponent("dataset_manifest.json")
            try data.write(to: url, options: .atomic)
            written.append(url)
        }

        return written
    }
}
