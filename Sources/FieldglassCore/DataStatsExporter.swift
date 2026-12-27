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
    public let spotRuns: [SpotiflowRun]
    public let spotOverlapRadiusPx: Double
    public let precomputedCompartmentAnalysis: CompartmentAnalysisResult?
    public let psfResults: [SpotPSFResult]?
    public let cachedMaskStatsFingerprint: String?
    public let maskPlanes32ByID: [UUID: MaskPlane]
    public let imagePixelGeneration: Int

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
        imagePixelGeneration: Int = 0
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
        self.spotRuns = spotRuns
        self.spotOverlapRadiusPx = spotOverlapRadiusPx
        self.precomputedCompartmentAnalysis = precomputedCompartmentAnalysis
        self.psfResults = psfResults
        self.cachedMaskStatsFingerprint = cachedMaskStatsFingerprint
        self.maskPlanes32ByID = maskPlanes32ByID
        self.imagePixelGeneration = imagePixelGeneration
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
        if summaryCfg.includeIntensity && input.colocalization != nil { summarySources.append("2D Colocalization") }

        return [
            DataDatasetAvailability(
                kind: .customSummary,
                isAvailable: !summarySources.isEmpty,
                itemCount: summarySources.count,
                detail: !summarySources.isEmpty
                    ? "Publication summary of \(summarySources.joined(separator: " + "))"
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
                isAvailable: overlapResult != nil,
                itemCount: overlapResult?.clusters.count ?? 0,
                detail: overlapResult.map { res in
                    "\(res.clusters.count) cluster\(res.clusters.count == 1 ? "" : "s") across \(res.channelLabels.count) ch (r=\(String(format: "%.1f", res.radiusPx)) px)"
                } ?? "Need spots in ≥2 fluorescence channels"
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

    /// Deterministic freshness fingerprint for cached mask object stats covering layer identity,
    /// exclusions, flags, raw-vs-corrected mode, Z/T/projection generation, channel labels, and active spot list.
    public static func maskStatsFingerprint(
        for layer: SegmentationMaskLayer,
        bundle: ChannelBundle,
        showRaw: Bool,
        spots: [SpotiflowSpot],
        imagePixelGeneration: Int = 0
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
        return "\(layer.id.uuidString)|\(layer.name)|\(layer.objectCount)|ex=\(excludedSig)|fl=\(flaggedSig)|raw=\(showRaw ? 1 : 0)|gen=\(imagePixelGeneration)|st=\(stackSig)|ch=\(chLabels)|sp=\(spotSig)"
    }

    private static func resolvedROIMeasurements(for input: DataExportInput, selection: DataExportSelection? = nil) -> [ROIMeasurementResult] {
        let needsSubsetRecompute = (selection?.selectedMaskLayerIDs != nil || selection?.selectedSpotLayerIDs != nil)
        let rois = effectiveROIs(for: input, selection: selection)
        if !needsSubsetRecompute, !input.roiMeasurements.isEmpty {
            if let filter = selection?.selectedROIIDs {
                return input.roiMeasurements.filter { filter.contains($0.roiID) }
            }
            return input.roiMeasurements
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
                spots: spotsOpt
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
                        imagePixelGeneration: input.imagePixelGeneration
                    )
                    return providedFP == expectedFP
                }
                // Without an explicit fingerprint, never serve cached stats if showRaw is enabled and raw planes exist.
                if input.showRaw && input.bundle.channels.contains(where: { $0.rawPlane != nil }) {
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
                            let sx = Int(sp.xPx.rounded(.down))
                            let sy = Int(sp.yPx.rounded(.down))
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
                            let sx = Int(sp.xPx.rounded(.down))
                            let sy = Int(sp.yPx.rounded(.down))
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
                return cached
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
                flaggedIDs: layer.flaggedCellIDs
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
            flaggedIDs: layer.flaggedCellIDs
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

        let primaryLayer: SegmentationMaskLayer? = {
            if let pid = cfg.primaryMaskLayerID {
                return eligibleMasks.first(where: { $0.id == pid }) ?? allLayers.first(where: { $0.id == pid })
            }
            return eligibleMasks.first
        }()
        let secondaryLayer: SegmentationMaskLayer? = {
            if let sid = cfg.secondaryMaskLayerID {
                guard sid != primaryLayer?.id else { return nil }
                return eligibleMasks.first(where: { $0.id == sid }) ?? allLayers.first(where: { $0.id == sid })
            }
            if cfg.primaryMaskLayerID == nil, eligibleMasks.count >= 2 {
                return eligibleMasks[1]
            }
            return nil
        }()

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
        return SpotOverlapClusterEngine.analyze(
            spots: spots,
            maxDistancePx: input.spotOverlapRadiusPx,
            physicalSizeXUm: input.bundle.hasValidCalibration ? input.bundle.physicalSizeXUm : nil,
            scopeAreaPx2: Double(max(1, input.bundle.width * input.bundle.height)),
            channelOrder: input.bundle.channels.map(\.label)
        )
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
        compartmentConfig: CompartmentSelectionConfig? = nil
    ) -> SummaryTableResult {
        let filterSelection = DataExportSelection(
            selectedMaskLayerIDs: selectedMaskLayerIDs,
            summaryConfig: config,
            selectedSpotLayerIDs: selectedSpotLayerIDs,
            selectedROIIDs: selectedROIIDs,
            compartmentConfig: compartmentConfig
        )
        let metrics = config.effectiveMetrics
        var subTables: [(datasetName: String, table: SummaryTableResult)] = []

        func collect(_ datasetName: String, _ sub: SummaryTableResult) {
            guard !sub.rows.isEmpty else { return }
            subTables.append((datasetName, sub))
        }

        // 1. ROIs
        let roiResults = resolvedROIMeasurements(for: input, selection: filterSelection)
        if !roiResults.isEmpty {
            let flaggedROIIDs = Set(input.managedROIs.filter(\.isFlagged).map(\.id))
            collect("ROIs", SummaryTableEngine.summarizeROIs(roiResults, config: config, flaggedROIIDs: flaggedROIIDs))
        }

        // 2. Mask Objects (all active layers)
        let layers = effectiveMaskLayers(for: input, selection: filterSelection)
        if !layers.isEmpty {
            let summaries = layers.map { resolvedMaskStats(for: $0, input: input, selection: filterSelection) }.filter { !$0.objects.isEmpty }
            if let first = summaries.first {
                let extra = Array(summaries.dropFirst())
                collect(
                    "Mask Objects",
                    SummaryTableEngine.summarizeMaskObjects(
                        first,
                        additionalLayers: extra,
                        cellTable: input.bundle.cellTable,
                        config: config
                    )
                )
            }
        }

        // 3. Spots (preserving per-spot layer provenance so PSF matching never collides across runs)
        if config.includeSpots {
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
                collect(
                    "Spots",
                    SummaryTableEngine.summarizeSpots(
                        flatSpots,
                        physicalSizeXUm: pxX,
                        physicalSizeYUm: pxY,
                        areaUm2: imageAreaUm2,
                        psfResults: input.psfResults,
                        config: config,
                        spotLayerIDByIndex: flatSpotLayerIDs
                    )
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
                    config: config
                )
            )
        }

        // 5. Spatial Compartments
        if let comp = resolvedCompartmentAnalysis(for: input, selection: filterSelection) {
            collect("Compartments", comp.summarize(config: config))
        }

        // 6. Multi-Color Spot Overlaps
        if config.includeSpots, let overlap = resolvedSpotOverlapAnalysis(for: input, selection: filterSelection) {
            collect("Spot Overlaps", SummaryTableEngine.summarizeSpotOverlaps(overlap, config: config))
        }

        // 7. 2D Colocalization
        if config.includeIntensity, let coloc = input.colocalization {
            collect("2D Colocalization", SummaryTableEngine.summarizeColocalization(coloc, config: config))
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

        let presetTag = config.presetName ?? config.grouping.rawValue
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
            effectiveGrouping: config.grouping
        )
    }

    /// Convenience overload resolving `SummaryConfig`, layer/ROI filters, and compartment config from `selection`.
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
            compartmentConfig: selection.compartmentConfig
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
                var metrics: [(String, String)] = [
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

        switch kind {
        case .customSummary:
            let table = buildCustomSummaryResult(
                for: input,
                config: selection?.summaryConfig ?? summaryConfig,
                selectedMaskLayerIDs: selection?.selectedMaskLayerIDs,
                selectedROIIDs: selection?.selectedROIIDs,
                selectedSpotLayerIDs: selection?.selectedSpotLayerIDs,
                compartmentConfig: selection?.compartmentConfig
            )
            guard !table.rows.isEmpty else {
                return "No quantitative data available to summarize yet.\nMeasure ROIs, extract mask stats, detect spots, or run particle/colocalization analysis."
            }
            return truncate(table.formatTSV())

        case .roiMeasurements:
            let results = resolvedROIMeasurements(for: input, selection: selection)
            guard !results.isEmpty else { return "No ROI measurements available yet.\nDraw or import ROIs, then click Measure ROIs Now." }
            let table = includeTidyLongFormROI
                ? formatROIMeasurementsLong(results, delimiter: "\t")
                : ROIMeasurementEngine.formatTable(results, delimiter: "\t")
            return truncate(table)

        case .maskObjectStats:
            let layers = effectiveMaskLayers(for: input, selection: selection)
            guard let first = layers.first else { return "No segmentation mask layers available yet." }
            let summary = resolvedMaskStats(for: first, input: input, selection: selection)
            guard !summary.objects.isEmpty else { return "Mask layer \"\(first.name)\" has 0 labeled objects." }
            let prefix = layers.count > 1 ? "# Previewing layer 1 of \(layers.count): \(first.name) (export writes one CSV per layer)\n" : ""
            return prefix + truncate(MaskStatsEngine.formatTable(summary, delimiter: "\t"))

        case .spotDetections:
            let spots = effectiveSpots(for: input, selection: selection)
            guard !spots.isEmpty else { return "No active spot detections in session." }
            return truncate(formatSpotsTable(
                spots,
                physicalSizeXUm: input.bundle.hasValidCalibration ? input.bundle.physicalSizeXUm : nil,
                physicalSizeYUm: input.bundle.hasValidCalibration ? input.bundle.effectivePhysicalSizeYUm : nil,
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
            guard !layers.isEmpty else { return "No segmentation mask layers to write as 16-bit TIFF." }
            var lines = ["Layer\tSource\tObjects\tDimensions\tOutput_File"]
            for (i, l) in layers.enumerated() {
                let slug = FilenameSlugifier.slug(from: l.name.lowercased(), fallback: "layer_\(i + 1)")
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

        if selection.includedKinds.contains(.customSummary) {
            let summaryTable = buildCustomSummaryResult(for: input, selection: selection)
            if !summaryTable.rows.isEmpty {
                sections.append("# SECTION: Custom Summary Table\n" + summaryTable.formatTSV().trimmingCharacters(in: .newlines))
            }
        }

        if selection.includedKinds.contains(.roiMeasurements) {
            let results = resolvedROIMeasurements(for: input, selection: selection)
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
                let summary = resolvedMaskStats(for: layer, input: input, selection: selection)
                if !summary.objects.isEmpty {
                    sections.append("# SECTION: Mask Object Stats (\(layer.name))\n" + MaskStatsEngine.formatTable(summary, delimiter: "\t").trimmingCharacters(in: .newlines))
                }
            }
        }

        let effectiveSpotsList = effectiveSpots(for: input, selection: selection)
        if selection.includedKinds.contains(.spotDetections), !effectiveSpotsList.isEmpty {
            let table = formatSpotsTable(
                effectiveSpotsList,
                physicalSizeXUm: b.hasValidCalibration ? b.physicalSizeXUm : nil,
                physicalSizeYUm: b.hasValidCalibration ? b.effectivePhysicalSizeYUm : nil,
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
           let overlap = resolvedSpotOverlapAnalysis(for: input, selection: selection) {
            sections.append("# SECTION: Multi-Color Spot Overlaps\n" + overlap.formatTable(delimiter: "\t").trimmingCharacters(in: .newlines))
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

        // 1. ROI Multi-Channel Stats (+ optional tidy long-form CSV)
        if selection.includedKinds.contains(.roiMeasurements) {
            let results = resolvedROIMeasurements(for: input, selection: selection)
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
                let summary = resolvedMaskStats(for: layer, input: input, selection: selection)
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
        let exportSpots = effectiveSpots(for: input, selection: selection)
        if selection.includedKinds.contains(.spotDetections), !exportSpots.isEmpty {
            let csv = formatSpotsTable(
                exportSpots,
                physicalSizeXUm: input.bundle.hasValidCalibration ? input.bundle.physicalSizeXUm : nil,
                physicalSizeYUm: input.bundle.hasValidCalibration ? input.bundle.effectivePhysicalSizeYUm : nil,
                delimiter: ","
            )
            let url = directoryURL.appendingPathComponent("spots.csv")
            try csv.write(to: url, atomically: true, encoding: .utf8)
            record(url, relativePath: "spots.csv", kind: .spotDetections, rowCount: exportSpots.count)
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
           let overlap = resolvedSpotOverlapAnalysis(for: input, selection: selection) {
            let csv = overlap.formatTable(delimiter: ",")
            let url = directoryURL.appendingPathComponent("spot_overlap_clusters.csv")
            try csv.write(to: url, atomically: true, encoding: .utf8)
            record(url, relativePath: "spot_overlap_clusters.csv", kind: .spotOverlapClusters, rowCount: overlap.clusters.count)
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
        let exportROIs = effectiveROIs(for: input, selection: selection)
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
}
