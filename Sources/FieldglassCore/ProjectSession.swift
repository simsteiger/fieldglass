import CoreGraphics
import Foundation
import OSLog

// MARK: - Complete Multimodal Imaging Project Format (.fgproject Package OR Legacy JSON)
//
// Supports BOTH:
//   1. Self-contained `.fgproject/` directory packages containing:
//        - `project.json`          (schema v3 session state, recipes, viewport, Z/T, masks & spots manifest)
//        - `images/primary.tif`    (optional embedded lossless 16-bit calibrated ImageJ TIFF with all channels & IJMetadata!)
//        - `images/partner.tif`    (optional embedded partner image)
//        - `rois.zip`              (lossless ImageJ RoiSet.zip — opens in Fiji too!)
//        - `masks/<slug>_mask.tif` (every segmentation mask layer: DIPS, CellposeSAM, Threshold, Imported!)
//        - `spots/<slug>_spots.csv` (every saved custom Spotiflow / RS-FISH spot layer!)
//   2. Backward-compatible single-file `.fgproject` JSON sessions linking original paths on disk.

public struct SavedSpotLayerRecord: Codable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let modelName: String?
    /// Relative path inside `.fgproject/spots/...` for custom/embedded spot layers.
    public let relativePath: String?
    public let isVisible: Bool
    public let colorARGB: UInt32
    public let spotCount: Int

    public init(
        id: String,
        name: String,
        modelName: String? = nil,
        relativePath: String? = nil,
        isVisible: Bool = true,
        colorARGB: UInt32 = 0xFF34D399,
        spotCount: Int = 0
    ) {
        self.id = id
        self.name = name
        self.modelName = modelName
        self.relativePath = relativePath
        self.isVisible = isVisible
        self.colorARGB = colorARGB
        self.spotCount = spotCount
    }
}

public struct SavedMaskLayerRecord: Codable, Sendable, Equatable {
    public static let currentLabelProvenanceVersion = 1

    public let layerID: UUID?
    public let name: String
    public let source: MaskLayerSource
    /// Relative path inside `.fgproject/masks/...` OR absolute path on disk.
    public let relativePath: String?
    public let externalPath: String?
    public let objectCount: Int
    public let isVisible: Bool
    public let colorARGB: UInt32
    public let roiScopeLabel: String?
    public let modelLabel: String?
    public let excludedCellIDs: [UInt32]?
    public let flaggedCellIDs: [UInt32]?
    /// Multi-Class Cell Counter assignments (`cellID -> counterClass 1...8`), serialized as string-keyed JSON object.
    public let cellClasses: [UInt32: Int]?
    /// Object IDs whose class in `cellClasses` was assigned by the interactive phenotype classifier.
    public let predictedCellIDs: [UInt32]?
    /// Posterior probability confidence in `[0, 1]` for predicted cell IDs, serialized as string-keyed JSON object.
    public let predictedCellConfidences: [UInt32: Double]?
    /// Schema provenance version (`1` when manual vs predicted labels were separated at save time; `nil` for legacy files).
    public let labelProvenanceVersion: Int?

    /// True when this record holds `cellClasses` saved by an older build before manual/predicted provenance tracking.
    public var hasUnverifiedLegacyCellClasses: Bool {
        !(cellClasses?.isEmpty ?? true) && labelProvenanceVersion == nil && predictedCellIDs == nil
    }

    private enum CodingKeys: String, CodingKey {
        case layerID, name, source, relativePath, externalPath
        case objectCount, isVisible, colorARGB, roiScopeLabel, modelLabel
        case excludedCellIDs, flaggedCellIDs, cellClasses
        case predictedCellIDs, predictedCellConfidences, labelProvenanceVersion
    }

    public init(
        name: String,
        source: MaskLayerSource,
        relativePath: String? = nil,
        externalPath: String? = nil,
        objectCount: Int,
        isVisible: Bool = true,
        colorARGB: UInt32 = 0xFF34D399,
        roiScopeLabel: String? = nil,
        modelLabel: String? = nil,
        excludedCellIDs: [UInt32]? = nil,
        flaggedCellIDs: [UInt32]? = nil,
        layerID: UUID? = nil,
        cellClasses: [UInt32: Int]? = nil,
        predictedCellIDs: [UInt32]? = nil,
        predictedCellConfidences: [UInt32: Double]? = nil,
        labelProvenanceVersion: Int? = nil
    ) {
        self.layerID = layerID
        self.name = name
        self.source = source
        self.relativePath = relativePath
        self.externalPath = externalPath
        self.objectCount = objectCount
        self.isVisible = isVisible
        self.colorARGB = colorARGB
        self.roiScopeLabel = roiScopeLabel
        self.modelLabel = modelLabel
        self.excludedCellIDs = excludedCellIDs
        self.flaggedCellIDs = flaggedCellIDs
        self.cellClasses = cellClasses
        self.predictedCellIDs = predictedCellIDs
        self.predictedCellConfidences = predictedCellConfidences
        self.labelProvenanceVersion = labelProvenanceVersion
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        layerID = try c.decodeIfPresent(UUID.self, forKey: .layerID)
        name = try c.decode(String.self, forKey: .name)
        source = try c.decode(MaskLayerSource.self, forKey: .source)
        relativePath = try c.decodeIfPresent(String.self, forKey: .relativePath)
        externalPath = try c.decodeIfPresent(String.self, forKey: .externalPath)
        objectCount = try c.decodeIfPresent(Int.self, forKey: .objectCount) ?? 0
        isVisible = try c.decodeIfPresent(Bool.self, forKey: .isVisible) ?? true
        colorARGB = try c.decodeIfPresent(UInt32.self, forKey: .colorARGB) ?? 0xFF34D399
        roiScopeLabel = try c.decodeIfPresent(String.self, forKey: .roiScopeLabel)
        modelLabel = try c.decodeIfPresent(String.self, forKey: .modelLabel)
        excludedCellIDs = try c.decodeIfPresent([UInt32].self, forKey: .excludedCellIDs)
        flaggedCellIDs = try c.decodeIfPresent([UInt32].self, forKey: .flaggedCellIDs)
        if c.contains(.cellClasses), try !c.decodeNil(forKey: .cellClasses) {
            if let rawMap = try? c.decode([String: Int].self, forKey: .cellClasses) {
                var parsed: [UInt32: Int] = [:]
                parsed.reserveCapacity(rawMap.count)
                for (k, v) in rawMap {
                    if let id = UInt32(k) {
                        parsed[id] = v
                    }
                }
                cellClasses = parsed
            } else {
                cellClasses = try c.decode([UInt32: Int].self, forKey: .cellClasses)
            }
        } else {
            cellClasses = nil
        }
        predictedCellIDs = try c.decodeIfPresent([UInt32].self, forKey: .predictedCellIDs)
        if c.contains(.predictedCellConfidences), try !c.decodeNil(forKey: .predictedCellConfidences) {
            if let rawMap = try? c.decode([String: Double].self, forKey: .predictedCellConfidences) {
                var parsed: [UInt32: Double] = [:]
                parsed.reserveCapacity(rawMap.count)
                for (k, v) in rawMap where v.isFinite {
                    if let id = UInt32(k) {
                        parsed[id] = v
                    }
                }
                predictedCellConfidences = parsed
            } else {
                let direct = try c.decode([UInt32: Double].self, forKey: .predictedCellConfidences)
                predictedCellConfidences = direct.filter { $0.value.isFinite }
            }
        } else {
            predictedCellConfidences = nil
        }
        labelProvenanceVersion = try c.decodeIfPresent(Int.self, forKey: .labelProvenanceVersion)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(layerID, forKey: .layerID)
        try c.encode(name, forKey: .name)
        try c.encode(source, forKey: .source)
        try c.encodeIfPresent(relativePath, forKey: .relativePath)
        try c.encodeIfPresent(externalPath, forKey: .externalPath)
        try c.encode(objectCount, forKey: .objectCount)
        try c.encode(isVisible, forKey: .isVisible)
        try c.encode(colorARGB, forKey: .colorARGB)
        try c.encodeIfPresent(roiScopeLabel, forKey: .roiScopeLabel)
        try c.encodeIfPresent(modelLabel, forKey: .modelLabel)
        try c.encodeIfPresent(excludedCellIDs, forKey: .excludedCellIDs)
        try c.encodeIfPresent(flaggedCellIDs, forKey: .flaggedCellIDs)
        if let cellClasses {
            let stringKeyed = Dictionary(uniqueKeysWithValues: cellClasses.map { (String($0.key), $0.value) })
            try c.encode(stringKeyed, forKey: .cellClasses)
        }
        try c.encodeIfPresent(predictedCellIDs, forKey: .predictedCellIDs)
        if let predictedCellConfidences {
            var stringKeyed: [String: Double] = [:]
            stringKeyed.reserveCapacity(predictedCellConfidences.count)
            for (k, v) in predictedCellConfidences where v.isFinite {
                stringKeyed[String(k)] = v
            }
            try c.encode(stringKeyed, forKey: .predictedCellConfidences)
        }
        try c.encodeIfPresent(labelProvenanceVersion, forKey: .labelProvenanceVersion)
    }
}

public struct FieldglassProjectSession: Codable, Sendable, Equatable {
    public static let currentSchemaVersion = 4
    public static let currentSpotExclusionIDScheme = "csv_spot_id"

    private static let logger = Logger(subsystem: "de.simonsteiger.fieldglass", category: "ProjectSession")

    /// Non-nil advisory warning when a loaded project was saved by a newer schema version.
    public var schemaVersionWarning: String? {
        guard schemaVersion > Self.currentSchemaVersion else { return nil }
        return "Project uses schema v\(schemaVersion), newer than supported v\(Self.currentSchemaVersion); some newer fields may not be restored."
    }

    public let schemaVersion: Int
    public let savedAt: String
    public let primaryPaths: [String]
    /// Relative path inside `.fgproject` package when image data is embedded (`"images/primary.tif"`).
    public let embeddedPrimaryRelativePath: String?
    public let partnerPath: String?
    public let embeddedPartnerRelativePath: String?
    public let partnerLabel: String?
    public let spatialBundlePath: String?
    public let primaryRecipe: DisplayRecipe?
    public let partnerNudge: SpatialManualNudge?
    public let compareModeRaw: String?
    public let wipePosition: Double?
    public let managedROIs: [ImageJROI]
    public let maskLayerRecords: [SavedMaskLayerRecord]?
    public let activeMaskLayerName: String?
    public let spotLayerRecords: [SavedSpotLayerRecord]?
    public let activeSpotLayerName: String?
    public let spotThreshold: Double?
    public let showSpotOverlay: Bool?
    public let bigWarpLandmarks: [BigWarpLandmark]
    public let viewportCenterX: Double?
    public let viewportCenterY: Double?
    public let viewportScale: Double?
    public let zIndex: Int?
    public let tIndex: Int?
    public let isMIP: Bool?
    // Schema v4 session state extensions (all optional for full v1–v3 backward compatibility)
    public let summaryConfig: SummaryConfig?
    public let compartmentConfig: CompartmentSelectionConfig?
    public let spotChannelThresholds: [String: Double]?
    public let hiddenSpotChannels: [String]?
    public let spotCellFilterRaw: String?
    public let spotSyncWithImageChannels: Bool?
    public let spotMatchRadiusPx: Double?
    public let spotOverlapRadiusPx: Double?
    public let spotMarkerStyle: Int?
    public let spotColorModeRaw: String?
    public let maskRenderStyleRaw: String?
    public let maskOpacity: Double?
    public let showManagedROIs: Bool?
    public let activeMaskLayerID: UUID?
    public let activeSpotLayerID: String?
    public let removedSpotLayerIDs: [String]?
    public var removedMaskLayerPaths: [String]? = nil
    // Schema v4+ calibration override & non-destructive spot curation (all optional for full backward compatibility)
    public let manualCalibrationXYUm: Double?
    public let manualCalibrationZUm: Double?
    public var channelCalibrations: [IntensityCalibration]? = nil
    public var calibrationExplicitlyCleared: Bool? = nil
    public let excludedSpotIDsByRunID: [String: [Int]]?
    public var spotExclusionIDScheme: String?
    public let manualAddedSpotsByRunID: [String: [SpotiflowSpot]]?

    public init(
        schemaVersion: Int = FieldglassProjectSession.currentSchemaVersion,
        savedAt: String = ISO8601DateFormatter().string(from: Date()),
        primaryPaths: [String],
        embeddedPrimaryRelativePath: String? = nil,
        partnerPath: String? = nil,
        embeddedPartnerRelativePath: String? = nil,
        partnerLabel: String? = nil,
        spatialBundlePath: String? = nil,
        primaryRecipe: DisplayRecipe? = nil,
        partnerNudge: SpatialManualNudge? = nil,
        compareModeRaw: String? = nil,
        wipePosition: Double? = nil,
        managedROIs: [ImageJROI] = [],
        maskLayerRecords: [SavedMaskLayerRecord]? = nil,
        activeMaskLayerName: String? = nil,
        spotLayerRecords: [SavedSpotLayerRecord]? = nil,
        activeSpotLayerName: String? = nil,
        spotThreshold: Double? = nil,
        showSpotOverlay: Bool? = nil,
        bigWarpLandmarks: [BigWarpLandmark] = [],
        viewportCenterX: Double? = nil,
        viewportCenterY: Double? = nil,
        viewportScale: Double? = nil,
        zIndex: Int? = nil,
        tIndex: Int? = nil,
        isMIP: Bool? = nil,
        summaryConfig: SummaryConfig? = nil,
        compartmentConfig: CompartmentSelectionConfig? = nil,
        spotChannelThresholds: [String: Double]? = nil,
        hiddenSpotChannels: [String]? = nil,
        spotCellFilterRaw: String? = nil,
        spotSyncWithImageChannels: Bool? = nil,
        spotMatchRadiusPx: Double? = nil,
        spotOverlapRadiusPx: Double? = nil,
        spotMarkerStyle: Int? = nil,
        spotColorModeRaw: String? = nil,
        maskRenderStyleRaw: String? = nil,
        maskOpacity: Double? = nil,
        showManagedROIs: Bool? = nil,
        activeMaskLayerID: UUID? = nil,
        activeSpotLayerID: String? = nil,
        removedSpotLayerIDs: [String]? = nil,
        removedMaskLayerPaths: [String]? = nil,
        manualCalibrationXYUm: Double? = nil,
        manualCalibrationZUm: Double? = nil,
        excludedSpotIDsByRunID: [String: [Int]]? = nil,
        manualAddedSpotsByRunID: [String: [SpotiflowSpot]]? = nil,
        channelCalibrations: [IntensityCalibration]? = nil,
        calibrationExplicitlyCleared: Bool? = nil,
        spotExclusionIDScheme: String? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.savedAt = savedAt
        self.primaryPaths = primaryPaths
        self.embeddedPrimaryRelativePath = embeddedPrimaryRelativePath
        self.partnerPath = partnerPath
        self.embeddedPartnerRelativePath = embeddedPartnerRelativePath
        self.partnerLabel = partnerLabel
        self.spatialBundlePath = spatialBundlePath
        self.primaryRecipe = primaryRecipe
        self.partnerNudge = partnerNudge
        self.compareModeRaw = compareModeRaw
        self.wipePosition = wipePosition
        self.managedROIs = managedROIs
        self.maskLayerRecords = maskLayerRecords
        self.activeMaskLayerName = activeMaskLayerName
        self.spotLayerRecords = spotLayerRecords
        self.activeSpotLayerName = activeSpotLayerName
        self.spotThreshold = spotThreshold
        self.showSpotOverlay = showSpotOverlay
        self.bigWarpLandmarks = bigWarpLandmarks
        self.viewportCenterX = viewportCenterX
        self.viewportCenterY = viewportCenterY
        self.viewportScale = viewportScale
        self.zIndex = zIndex
        self.tIndex = tIndex
        self.isMIP = isMIP
        self.summaryConfig = summaryConfig
        self.compartmentConfig = compartmentConfig
        self.spotChannelThresholds = spotChannelThresholds
        self.hiddenSpotChannels = hiddenSpotChannels
        self.spotCellFilterRaw = spotCellFilterRaw
        self.spotSyncWithImageChannels = spotSyncWithImageChannels
        self.spotMatchRadiusPx = spotMatchRadiusPx
        self.spotOverlapRadiusPx = spotOverlapRadiusPx
        self.spotMarkerStyle = spotMarkerStyle
        self.spotColorModeRaw = spotColorModeRaw
        self.maskRenderStyleRaw = maskRenderStyleRaw
        self.maskOpacity = maskOpacity
        self.showManagedROIs = showManagedROIs
        self.activeMaskLayerID = activeMaskLayerID
        self.activeSpotLayerID = activeSpotLayerID
        self.removedSpotLayerIDs = removedSpotLayerIDs
        self.removedMaskLayerPaths = removedMaskLayerPaths
        self.manualCalibrationXYUm = manualCalibrationXYUm
        self.manualCalibrationZUm = manualCalibrationZUm
        self.channelCalibrations = channelCalibrations
        self.calibrationExplicitlyCleared = calibrationExplicitlyCleared
        self.excludedSpotIDsByRunID = excludedSpotIDsByRunID
        self.spotExclusionIDScheme = spotExclusionIDScheme
        self.manualAddedSpotsByRunID = manualAddedSpotsByRunID
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        savedAt = try c.decodeIfPresent(String.self, forKey: .savedAt) ?? ""
        primaryPaths = try c.decodeIfPresent([String].self, forKey: .primaryPaths) ?? []
        embeddedPrimaryRelativePath = try c.decodeIfPresent(String.self, forKey: .embeddedPrimaryRelativePath)
        partnerPath = try c.decodeIfPresent(String.self, forKey: .partnerPath)
        embeddedPartnerRelativePath = try c.decodeIfPresent(String.self, forKey: .embeddedPartnerRelativePath)
        partnerLabel = try c.decodeIfPresent(String.self, forKey: .partnerLabel)
        spatialBundlePath = try c.decodeIfPresent(String.self, forKey: .spatialBundlePath)
        primaryRecipe = try c.decodeIfPresent(DisplayRecipe.self, forKey: .primaryRecipe)
        partnerNudge = try c.decodeIfPresent(SpatialManualNudge.self, forKey: .partnerNudge)
        compareModeRaw = try c.decodeIfPresent(String.self, forKey: .compareModeRaw)
        wipePosition = try c.decodeIfPresent(Double.self, forKey: .wipePosition)
        managedROIs = try c.decodeIfPresent([ImageJROI].self, forKey: .managedROIs) ?? []
        maskLayerRecords = try c.decodeIfPresent([SavedMaskLayerRecord].self, forKey: .maskLayerRecords)
        activeMaskLayerName = try c.decodeIfPresent(String.self, forKey: .activeMaskLayerName)
        spotLayerRecords = try c.decodeIfPresent([SavedSpotLayerRecord].self, forKey: .spotLayerRecords)
        activeSpotLayerName = try c.decodeIfPresent(String.self, forKey: .activeSpotLayerName)
        spotThreshold = try c.decodeIfPresent(Double.self, forKey: .spotThreshold)
        showSpotOverlay = try c.decodeIfPresent(Bool.self, forKey: .showSpotOverlay)
        bigWarpLandmarks = try c.decodeIfPresent([BigWarpLandmark].self, forKey: .bigWarpLandmarks) ?? []
        viewportCenterX = try c.decodeIfPresent(Double.self, forKey: .viewportCenterX)
        viewportCenterY = try c.decodeIfPresent(Double.self, forKey: .viewportCenterY)
        viewportScale = try c.decodeIfPresent(Double.self, forKey: .viewportScale)
        zIndex = try c.decodeIfPresent(Int.self, forKey: .zIndex)
        tIndex = try c.decodeIfPresent(Int.self, forKey: .tIndex)
        isMIP = try c.decodeIfPresent(Bool.self, forKey: .isMIP)
        summaryConfig = try c.decodeIfPresent(SummaryConfig.self, forKey: .summaryConfig)
        compartmentConfig = try c.decodeIfPresent(CompartmentSelectionConfig.self, forKey: .compartmentConfig)
        spotChannelThresholds = try c.decodeIfPresent([String: Double].self, forKey: .spotChannelThresholds)
        hiddenSpotChannels = try c.decodeIfPresent([String].self, forKey: .hiddenSpotChannels)
        spotCellFilterRaw = try c.decodeIfPresent(String.self, forKey: .spotCellFilterRaw)
        spotSyncWithImageChannels = try c.decodeIfPresent(Bool.self, forKey: .spotSyncWithImageChannels)
        spotMatchRadiusPx = try c.decodeIfPresent(Double.self, forKey: .spotMatchRadiusPx)
        spotOverlapRadiusPx = try c.decodeIfPresent(Double.self, forKey: .spotOverlapRadiusPx)
        spotMarkerStyle = try c.decodeIfPresent(Int.self, forKey: .spotMarkerStyle)
        spotColorModeRaw = try c.decodeIfPresent(String.self, forKey: .spotColorModeRaw)
        maskRenderStyleRaw = try c.decodeIfPresent(String.self, forKey: .maskRenderStyleRaw)
        maskOpacity = try c.decodeIfPresent(Double.self, forKey: .maskOpacity)
        showManagedROIs = try c.decodeIfPresent(Bool.self, forKey: .showManagedROIs)
        activeMaskLayerID = try c.decodeIfPresent(UUID.self, forKey: .activeMaskLayerID)
        activeSpotLayerID = try c.decodeIfPresent(String.self, forKey: .activeSpotLayerID)
        removedSpotLayerIDs = try c.decodeIfPresent([String].self, forKey: .removedSpotLayerIDs)
        removedMaskLayerPaths = try c.decodeIfPresent([String].self, forKey: .removedMaskLayerPaths)
        manualCalibrationXYUm = try c.decodeIfPresent(Double.self, forKey: .manualCalibrationXYUm)
        manualCalibrationZUm = try c.decodeIfPresent(Double.self, forKey: .manualCalibrationZUm)
        channelCalibrations = try c.decodeIfPresent([IntensityCalibration].self, forKey: .channelCalibrations)
        calibrationExplicitlyCleared = try c.decodeIfPresent(Bool.self, forKey: .calibrationExplicitlyCleared)
        excludedSpotIDsByRunID = try c.decodeIfPresent([String: [Int]].self, forKey: .excludedSpotIDsByRunID)
        spotExclusionIDScheme = try c.decodeIfPresent(String.self, forKey: .spotExclusionIDScheme)
        manualAddedSpotsByRunID = try c.decodeIfPresent([String: [SpotiflowSpot]].self, forKey: .manualAddedSpotsByRunID)
    }

    /// Saves a single-file `.fgproject` JSON session.
    public func save(to url: URL) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try enc.encode(self)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    /// Result of loading a `.fgproject` package with full 32-bit label mask fidelity and non-fatal warnings.
    public struct LoadedProjectPackage: Sendable {
        public let session: FieldglassProjectSession
        public let primaryURLs: [URL]
        public let partnerURL: URL?
        public let maskPlanes: [(record: SavedMaskLayerRecord, plane: MaskPlane)]
        public let maskPlanes32ByID: [UUID: MaskPlane]
        public let warnings: [String]

        public init(
            session: FieldglassProjectSession,
            primaryURLs: [URL],
            partnerURL: URL?,
            maskPlanes: [(record: SavedMaskLayerRecord, plane: MaskPlane)],
            warnings: [String],
            maskPlanes32ByID: [UUID: MaskPlane] = [:]
        ) {
            self.session = session
            self.primaryURLs = primaryURLs
            self.partnerURL = partnerURL
            self.maskPlanes = maskPlanes
            self.maskPlanes32ByID = maskPlanes32ByID
            self.warnings = warnings
        }
    }

    /// Writes a lossless uncompressed 32-bit unsigned integer (`UInt32`) grayscale label TIFF
    /// so whole-slide segmentation masks with >65,535 objects round-trip with zero merged IDs.
    public static func writeUInt32LabelTIFF(
        labels: [UInt32],
        width: Int,
        height: Int,
        physicalSizeXUm: Double? = nil,
        physicalSizeYUm: Double? = nil,
        to outputURL: URL
    ) throws {
        guard width > 0, height > 0, labels.count == width * height else {
            throw FieldglassError.exportFailed("Invalid 32-bit label mask dimensions (\(width)×\(height), \(labels.count) pixels).")
        }
        let pixelByteCount = UInt64(width) * UInt64(height) * 4
        guard pixelByteCount < 3_900_000_000 else {
            throw FieldglassError.exportFailed("32-bit label mask TIFF exceeds 4 GB classic TIFF limit.")
        }

        try FileManager.default.createDirectory(at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        func appendLE16(_ v: UInt16, to data: inout Data) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        func appendLE32(_ v: UInt32, to data: inout Data) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }

        let validCalX: Double? = physicalSizeXUm.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }
        let validCalY: Double? = {
            if let py = physicalSizeYUm {
                return (py.isFinite && py > 0) ? py : nil
            }
            return validCalX
        }()
        let hasCal: Bool = {
            guard let px = validCalX, let py = validCalY else { return false }
            return px.isFinite && py.isFinite && px > 0 && py > 0
        }()
        let descBytes: [UInt8] = hasCal ? Array("ImageJ=1.54p\nimages=1\nunit=um\n\0".utf8) : []
        let softwareBytes = Array("Fieldglass\0".utf8)

        // Tag count: 256, 257, 258, 259, 262, [270], 273, 277, 278, 279, [282, 283, 296], 305, 339
        let entryCount: UInt16 = hasCal ? 15 : 11
        let ifdOffset: UInt32 = 8
        let ifdSize: UInt32 = 2 + UInt32(entryCount) * 12 + 4
        var cursor: UInt32 = ifdOffset + ifdSize

        let descOffset = cursor
        if hasCal { cursor += UInt32(descBytes.count) }
        let xResOffset = cursor
        if hasCal { cursor += 8 }
        let yResOffset = cursor
        if hasCal { cursor += 8 }
        let softwareOffset = cursor
        cursor += UInt32(softwareBytes.count)
        let pixelOffset = cursor

        var header = Data()
        header.reserveCapacity(Int(pixelOffset))
        header.append(contentsOf: [0x49, 0x49]) // Little-endian "II"
        appendLE16(42, to: &header)
        appendLE32(ifdOffset, to: &header)

        func writeEntry(tag: UInt16, type: UInt16, count: UInt32, value: UInt32) {
            appendLE16(tag, to: &header)
            appendLE16(type, to: &header)
            appendLE32(count, to: &header)
            appendLE32(value, to: &header)
        }

        appendLE16(entryCount, to: &header)
        writeEntry(tag: 256, type: 4, count: 1, value: UInt32(width))
        writeEntry(tag: 257, type: 4, count: 1, value: UInt32(height))
        writeEntry(tag: 258, type: 3, count: 1, value: 32) // BitsPerSample = 32
        writeEntry(tag: 259, type: 3, count: 1, value: 1)  // Compression = None
        writeEntry(tag: 262, type: 3, count: 1, value: 1)  // BlackIsZero
        if hasCal {
            writeEntry(tag: 270, type: 2, count: UInt32(descBytes.count), value: descOffset)
        }
        writeEntry(tag: 273, type: 4, count: 1, value: pixelOffset)
        writeEntry(tag: 277, type: 3, count: 1, value: 1)  // SamplesPerPixel = 1
        writeEntry(tag: 278, type: 4, count: 1, value: UInt32(height))
        writeEntry(tag: 279, type: 4, count: 1, value: UInt32(pixelByteCount))
        if hasCal {
            writeEntry(tag: 282, type: 5, count: 1, value: xResOffset)
            writeEntry(tag: 283, type: 5, count: 1, value: yResOffset)
            writeEntry(tag: 296, type: 3, count: 1, value: 1) // ResolutionUnit = None (ImageJ um)
        }
        writeEntry(tag: 305, type: 2, count: UInt32(softwareBytes.count), value: softwareOffset)
        writeEntry(tag: 339, type: 3, count: 1, value: 1) // SampleFormat = unsigned integer
        appendLE32(0, to: &header) // Next IFD = 0

        if hasCal, let umX = validCalX, let umY = validCalY {
            header.append(contentsOf: descBytes)
            let denom: UInt32 = 1_000_000
            let rawX = min(Double(UInt32.max), max(1.0, ((1.0 / umX) * Double(denom)).rounded()))
            let rawY = min(Double(UInt32.max), max(1.0, ((1.0 / umY) * Double(denom)).rounded()))
            let numX = UInt32(clamping: Int64(rawX))
            let numY = UInt32(clamping: Int64(rawY))
            appendLE32(max(1, numX), to: &header)
            appendLE32(denom, to: &header)
            appendLE32(max(1, numY), to: &header)
            appendLE32(denom, to: &header)
        }
        header.append(contentsOf: softwareBytes)

        var fileData = Data()
        fileData.reserveCapacity(header.count + Int(pixelByteCount))
        fileData.append(header)
        if UInt32(littleEndian: 1) == 1 {
            labels.withUnsafeBytes { fileData.append(contentsOf: $0) }
        } else {
            for label in labels { appendLE32(label, to: &fileData) }
        }
        try fileData.write(to: outputURL, options: .atomic)
    }

    /// Saves a complete `.fgproject` package directory atomically via a sibling staging directory
    /// containing `project.json`, `rois.zip`, all `masks/*.tif` layers (16-bit or 32-bit UInt32 when >65,535 labels),
    /// and optionally embedded lossless 16-bit calibrated image TIFFs (`images/primary.tif`).
    public static func savePackage(
        session baseSession: FieldglassProjectSession,
        primaryBundle: ChannelBundle?,
        partnerBundle: ChannelBundle?,
        maskLayers: [SegmentationMaskLayer],
        maskPlanes32: [String: MaskPlane] = [:],
        maskPlanes32ByID: [UUID: MaskPlane] = [:],
        spotRuns: [(run: SpotiflowRun, displayName: String, isVisible: Bool, colorARGB: UInt32)] = [],
        embedImageData: Bool,
        to packageURL: URL
    ) throws {
        let fm = FileManager.default
        let parentDir = packageURL.deletingLastPathComponent()
        try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)
        let tempDir = parentDir.appendingPathComponent(
            ".\(packageURL.lastPathComponent).tmp-\(UUID().uuidString)",
            isDirectory: true
        )
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)

        do {
            var embeddedPrimaryRel: String? = nil
            var embeddedPartnerRel: String? = nil

            if embedImageData, let pb = primaryBundle {
                let imgDir = tempDir.appendingPathComponent("images", isDirectory: true)
                try fm.createDirectory(at: imgDir, withIntermediateDirectories: true)
                let pURL = imgDir.appendingPathComponent("primary.tif")
                try HeadlessExporter.writeRaw16BitTIFF(bundle: pb, to: pURL, showRaw: false, preserveAllChannels: true)
                embeddedPrimaryRel = "images/primary.tif"
                if let partner = partnerBundle {
                    let partURL = imgDir.appendingPathComponent("partner.tif")
                    try HeadlessExporter.writeRaw16BitTIFF(bundle: partner, to: partURL, showRaw: false, preserveAllChannels: true)
                    embeddedPartnerRel = "images/partner.tif"
                }
            }

            if !baseSession.managedROIs.isEmpty {
                let roisZip = tempDir.appendingPathComponent("rois.zip")
                try ImageJROICodec.save(baseSession.managedROIs, to: roisZip)
            }

            var maskRecords: [SavedMaskLayerRecord] = []
            if !maskLayers.isEmpty {
                let masksDir = tempDir.appendingPathComponent("masks", isDirectory: true)
                try fm.createDirectory(at: masksDir, withIntermediateDirectories: true)
                for (idx, layer) in maskLayers.enumerated() {
                    let safe = FilenameSlugifier.slug(from: layer.name, fallback: "layer")
                    let fname = String(format: "%02d_%@_mask.tif", idx + 1, safe)
                    let rel = "masks/\(fname)"
                    let dest = tempDir.appendingPathComponent(rel)

                    // Preserve full 32-bit label fidelity whenever labels exceed 65,535.
                    // Key by UUID first (`maskPlanes32ByID`) so duplicate layer names never collide,
                    // falling back to legacy name-keyed `maskPlanes32`.
                    var highBitMask: MaskPlane? = maskPlanes32ByID[layer.id] ?? maskPlanes32[layer.name]
                    if highBitMask == nil,
                       let srcURL = layer.url,
                       (layer.objectCount > Int(UInt16.max) || layer.plane.pixels.contains(UInt16.max)),
                       let loaded32 = try? MaskReader.read(url: srcURL, expectedWidth: layer.plane.width, expectedHeight: layer.plane.height),
                       loaded32.maxLabelID > UInt32(UInt16.max) {
                        highBitMask = loaded32
                    }

                    let recordedObjectCount: Int
                    if let mask32 = highBitMask, mask32.maxLabelID > UInt32(UInt16.max) {
                        try writeUInt32LabelTIFF(
                            labels: mask32.labels,
                            width: mask32.width,
                            height: mask32.height,
                            physicalSizeXUm: primaryBundle?.physicalSizeXUm,
                            physicalSizeYUm: primaryBundle?.physicalSizeYUm,
                            to: dest
                        )
                        recordedObjectCount = max(layer.objectCount, mask32.uniqueCellCount)
                    } else {
                        let ch = LoadedChannel(
                            index: 0, label: layer.name, wavelengthNm: nil, plane: layer.plane,
                            stats: HistogramMath.computeStats(pixels: layer.plane.pixels),
                            rawSiblingURL: nil, rawPlane: nil,
                            display: ChannelDisplaySettings(blackPoint: 0, whitePoint: 65535, gamma: 1, tint: .gray, lut: .grayscale)
                        )
                        let maskBundle = ChannelBundle(
                            title: fname, sourceDirectory: masksDir,
                            width: layer.plane.width, height: layer.plane.height,
                            channels: [ch],
                            physicalSizeXUm: primaryBundle?.physicalSizeXUm,
                            physicalSizeYUm: primaryBundle?.physicalSizeYUm,
                            isLabelMask: true, maskCellCount: layer.objectCount
                        )
                        try HeadlessExporter.writeRaw16BitTIFF(bundle: maskBundle, to: dest, showRaw: false, preserveAllChannels: true)
                        recordedObjectCount = layer.objectCount
                    }

                    maskRecords.append(SavedMaskLayerRecord(
                        name: layer.name,
                        source: layer.source,
                        relativePath: rel,
                        externalPath: layer.url?.path,
                        objectCount: recordedObjectCount,
                        isVisible: layer.isVisible,
                        colorARGB: layer.colorARGB,
                        roiScopeLabel: layer.roiScopeLabel,
                        modelLabel: layer.modelLabel,
                        excludedCellIDs: layer.excludedCellIDs.isEmpty ? nil : layer.excludedCellIDs.sorted(),
                        flaggedCellIDs: layer.flaggedCellIDs.isEmpty ? nil : layer.flaggedCellIDs.sorted(),
                        layerID: layer.id,
                        cellClasses: layer.cellClasses.isEmpty ? nil : layer.cellClasses,
                        predictedCellIDs: layer.predictedCellIDs.isEmpty ? nil : layer.predictedCellIDs.sorted(),
                        predictedCellConfidences: layer.predictedCellConfidences.isEmpty ? nil : layer.predictedCellConfidences,
                        labelProvenanceVersion: (layer.cellClasses.isEmpty || layer.hasUnverifiedLegacyCellClasses)
                            ? nil
                            : SavedMaskLayerRecord.currentLabelProvenanceVersion
                    ))
                }
            }

            var spotRecords: [SavedSpotLayerRecord] = []
            if !spotRuns.isEmpty {
                let spotsDir = tempDir.appendingPathComponent("spots", isDirectory: true)
                try fm.createDirectory(at: spotsDir, withIntermediateDirectories: true)
                for (idx, entry) in spotRuns.enumerated() {
                    let rel: String?
                    if !entry.run.dataset.spots.isEmpty {
                        let safe = FilenameSlugifier.slug(from: entry.displayName, fallback: "spots")
                        let fname = String(format: "%02d_%@_spots.csv", idx + 1, safe)
                        let r = "spots/\(fname)"
                        let dest = tempDir.appendingPathComponent(r)
                        try SpotiflowReader.exportFilteredCSV(spots: entry.run.dataset.spots, to: dest)
                        rel = r
                    } else {
                        rel = nil
                    }
                    spotRecords.append(SavedSpotLayerRecord(
                        id: entry.run.id,
                        name: entry.displayName,
                        modelName: entry.run.modelName,
                        relativePath: rel,
                        isVisible: entry.isVisible,
                        colorARGB: entry.colorARGB,
                        spotCount: entry.run.dataset.spots.count
                    ))
                }
            }

            let finalSession = FieldglassProjectSession(
                schemaVersion: Self.currentSchemaVersion,
                savedAt: baseSession.savedAt,
                primaryPaths: baseSession.primaryPaths,
                embeddedPrimaryRelativePath: embeddedPrimaryRel,
                partnerPath: baseSession.partnerPath,
                embeddedPartnerRelativePath: embeddedPartnerRel,
                partnerLabel: baseSession.partnerLabel,
                spatialBundlePath: baseSession.spatialBundlePath,
                primaryRecipe: baseSession.primaryRecipe,
                partnerNudge: baseSession.partnerNudge,
                compareModeRaw: baseSession.compareModeRaw,
                wipePosition: baseSession.wipePosition,
                managedROIs: baseSession.managedROIs,
                maskLayerRecords: maskRecords,
                activeMaskLayerName: baseSession.activeMaskLayerName,
                spotLayerRecords: spotRecords.isEmpty ? baseSession.spotLayerRecords : spotRecords,
                activeSpotLayerName: baseSession.activeSpotLayerName,
                spotThreshold: baseSession.spotThreshold,
                showSpotOverlay: baseSession.showSpotOverlay,
                bigWarpLandmarks: baseSession.bigWarpLandmarks,
                viewportCenterX: baseSession.viewportCenterX,
                viewportCenterY: baseSession.viewportCenterY,
                viewportScale: baseSession.viewportScale,
                zIndex: baseSession.zIndex,
                tIndex: baseSession.tIndex,
                isMIP: baseSession.isMIP,
                summaryConfig: baseSession.summaryConfig,
                compartmentConfig: baseSession.compartmentConfig,
                spotChannelThresholds: baseSession.spotChannelThresholds,
                hiddenSpotChannels: baseSession.hiddenSpotChannels,
                spotCellFilterRaw: baseSession.spotCellFilterRaw,
                spotSyncWithImageChannels: baseSession.spotSyncWithImageChannels,
                spotMatchRadiusPx: baseSession.spotMatchRadiusPx,
                spotOverlapRadiusPx: baseSession.spotOverlapRadiusPx,
                spotMarkerStyle: baseSession.spotMarkerStyle,
                spotColorModeRaw: baseSession.spotColorModeRaw,
                maskRenderStyleRaw: baseSession.maskRenderStyleRaw,
                maskOpacity: baseSession.maskOpacity,
                showManagedROIs: baseSession.showManagedROIs,
                activeMaskLayerID: baseSession.activeMaskLayerID,
                activeSpotLayerID: baseSession.activeSpotLayerID,
                removedSpotLayerIDs: baseSession.removedSpotLayerIDs,
                removedMaskLayerPaths: baseSession.removedMaskLayerPaths,
                manualCalibrationXYUm: baseSession.manualCalibrationXYUm,
                manualCalibrationZUm: baseSession.manualCalibrationZUm,
                excludedSpotIDsByRunID: baseSession.excludedSpotIDsByRunID,
                manualAddedSpotsByRunID: baseSession.manualAddedSpotsByRunID,
                channelCalibrations: baseSession.channelCalibrations,
                calibrationExplicitlyCleared: baseSession.calibrationExplicitlyCleared,
                spotExclusionIDScheme: baseSession.spotExclusionIDScheme
            )

            let manifestURL = tempDir.appendingPathComponent("project.json")
            try finalSession.save(to: manifestURL)

            if fm.fileExists(atPath: packageURL.path) {
                _ = try fm.replaceItemAt(packageURL, withItemAt: tempDir)
            } else {
                try fm.moveItem(at: tempDir, to: packageURL)
            }
        } catch {
            try? fm.removeItem(at: tempDir)
            throw error
        }
    }

    /// Loads either a `.fgproject` directory package OR a legacy single-file `.fgproject` JSON file!
    public static func load(from url: URL) throws -> FieldglassProjectSession {
        var isDir: ObjCBool = false
        FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
        let jsonURL = isDir.boolValue ? url.appendingPathComponent("project.json") : url
        let data = try Data(contentsOf: jsonURL)
        let loaded = try JSONDecoder().decode(FieldglassProjectSession.self, from: data)
        if let warning = loaded.schemaVersionWarning {
            logger.warning("\(warning, privacy: .public)")
        }
        return loaded
    }

    /// Loads a `.fgproject` package including lossless 32-bit `MaskPlane` layers (`TIFFReader.readMaskUInt32`)
    /// and forward-compatibility schema warnings.
    public static func loadPackage(from url: URL) throws -> LoadedProjectPackage {
        let session = try load(from: url)
        var warnings: [String] = []
        if let warning = session.schemaVersionWarning {
            warnings.append(warning)
        }
        let fm = FileManager.default
        var maskPlanes: [(record: SavedMaskLayerRecord, plane: MaskPlane)] = []
        var maskPlanes32ByID: [UUID: MaskPlane] = [:]
        if let records = session.maskLayerRecords {
            for rec in records {
                var escapedRelativePath = false
                let candidateURL: URL? = {
                    if let rel = rec.relativePath {
                        if let u = Self.resolveBundleRelativePath(rel, relativeTo: url) {
                            if fm.fileExists(atPath: u.path) { return u }
                        } else {
                            escapedRelativePath = true
                        }
                    }
                    if let ext = rec.externalPath {
                        let u = Self.resolvePath(ext, relativeTo: url)
                        if fm.fileExists(atPath: u.path) { return u }
                    }
                    return nil
                }()
                if escapedRelativePath {
                    warnings.append("Rejected mask layer “\(rec.name)” relative path escaping the project bundle.")
                }
                let displayRef = rec.relativePath ?? rec.externalPath ?? rec.name
                guard let mURL = candidateURL else {
                    if !escapedRelativePath {
                        let filename = URL(fileURLWithPath: displayRef).lastPathComponent
                        warnings.append("Missing mask layer “\(rec.name)” (\(filename)).")
                    }
                    continue
                }
                if let plane = (try? TIFFReader.readMaskUInt32(url: mURL))
                    ?? (try? MaskReader.read(url: mURL)) {
                    maskPlanes.append((record: rec, plane: plane))
                    if let lid = rec.layerID {
                        maskPlanes32ByID[lid] = plane
                    }
                    if rec.hasUnverifiedLegacyCellClasses {
                        warnings.append("Mask layer “\(rec.name)” contains legacy cell classes saved before manual/predicted provenance tracking — verify labels before retraining.")
                    }
                } else {
                    warnings.append("Unreadable mask layer “\(rec.name)” (\(mURL.lastPathComponent)).")
                }
            }
        }
        return LoadedProjectPackage(
            session: session,
            primaryURLs: session.resolvedPrimaryURLs(projectURL: url),
            partnerURL: session.resolvedPartnerURL(projectURL: url),
            maskPlanes: maskPlanes,
            warnings: warnings,
            maskPlanes32ByID: maskPlanes32ByID
        )
    }

    private static func baseDirectory(for projectURL: URL) -> URL {
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: projectURL.path, isDirectory: &isDir), isDir.boolValue {
            return projectURL.standardizedFileURL
        }
        if projectURL.hasDirectoryPath {
            return projectURL.standardizedFileURL
        }
        return projectURL.deletingLastPathComponent().standardizedFileURL
    }

    private static func canonicalPathResolvingAncestors(_ url: URL, maxDepth: Int = 16) -> String {
        let fm = FileManager.default
        var current = url.standardizedFileURL
        var trailing: [String] = []
        while (try? fm.attributesOfItem(atPath: current.path)) == nil {
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { break }
            trailing.append(current.lastPathComponent)
            current = parent
        }
        var resolved = current.resolvingSymlinksInPath().standardizedFileURL
        if maxDepth > 0, let linkTarget = try? fm.destinationOfSymbolicLink(atPath: current.path) {
            let targetURL: URL
            if linkTarget.hasPrefix("/") {
                targetURL = URL(fileURLWithPath: linkTarget).standardizedFileURL
            } else {
                targetURL = current.deletingLastPathComponent().appendingPathComponent(linkTarget).standardizedFileURL
            }
            resolved = URL(
                fileURLWithPath: canonicalPathResolvingAncestors(targetURL, maxDepth: maxDepth - 1)
            ).standardizedFileURL
        }
        for component in trailing.reversed() {
            resolved.appendPathComponent(component)
        }
        return resolved.resolvingSymlinksInPath().standardizedFileURL.path
    }

    /// Resolves a bundle-internal relative path (`embeddedPrimaryRelativePath`, `embeddedPartnerRelativePath`,
    /// `SavedMaskLayerRecord.relativePath`) and enforces canonical containment strictly inside the `.fgproject`
    /// bundle root, rejecting absolute paths, tilde paths, `../` escapes, and symlinks leaving the bundle.
    public static func resolveBundleRelativePath(_ rawPath: String, relativeTo projectURL: URL) -> URL? {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let expanded = (trimmed as NSString).expandingTildeInPath
        guard !expanded.hasPrefix("/"), !trimmed.hasPrefix("~") else { return nil }
        let base = baseDirectory(for: projectURL)
        let candidate = URL(fileURLWithPath: trimmed, relativeTo: base).standardizedFileURL
        let rawRoot = canonicalPathResolvingAncestors(base)
        let bundleRootPath = rawRoot.count > 1 && rawRoot.hasSuffix("/") ? String(rawRoot.dropLast()) : rawRoot
        let rootPrefix = bundleRootPath == "/" ? "/" : (bundleRootPath + "/")
        let canonicalTarget = canonicalPathResolvingAncestors(candidate)
        guard canonicalTarget.hasPrefix(rootPrefix) else { return nil }
        return candidate
    }

    /// Resolves an absolute, tilde-expanded, or relative path against the `.fgproject` package directory
    /// or its parent directory (for legacy single-file `.fgproject` JSON), never against CWD.
    public static func resolvePath(_ rawPath: String, relativeTo projectURL: URL) -> URL {
        let expanded = (rawPath as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") {
            return URL(fileURLWithPath: expanded).standardizedFileURL
        }
        let base = baseDirectory(for: projectURL)
        return URL(fileURLWithPath: expanded, relativeTo: base).standardizedFileURL
    }

    /// Resolves embedded or linked primary image URLs for a loaded project.
    public func resolvedPrimaryURLs(projectURL: URL) -> [URL] {
        var isDir: ObjCBool = false
        let existsAsDir = FileManager.default.fileExists(atPath: projectURL.path, isDirectory: &isDir) && isDir.boolValue
        if existsAsDir, let rel = embeddedPrimaryRelativePath,
           let embedded = Self.resolveBundleRelativePath(rel, relativeTo: projectURL),
           FileManager.default.fileExists(atPath: embedded.path) {
            return [embedded]
        }
        return primaryPaths.map { Self.resolvePath($0, relativeTo: projectURL) }
    }

    /// Resolves embedded or linked partner image URL for a loaded project.
    public func resolvedPartnerURL(projectURL: URL) -> URL? {
        var isDir: ObjCBool = false
        let existsAsDir = FileManager.default.fileExists(atPath: projectURL.path, isDirectory: &isDir) && isDir.boolValue
        if existsAsDir, let rel = embeddedPartnerRelativePath,
           let embedded = Self.resolveBundleRelativePath(rel, relativeTo: projectURL),
           FileManager.default.fileExists(atPath: embedded.path) {
            return embedded
        }
        return partnerPath.map { Self.resolvePath($0, relativeTo: projectURL) }
    }
}
