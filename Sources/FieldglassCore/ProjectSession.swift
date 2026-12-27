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
        layerID: UUID? = nil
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
    }
}

public struct FieldglassProjectSession: Codable, Sendable, Equatable {
    public static let currentSchemaVersion = 4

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
        removedMaskLayerPaths: [String]? = nil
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

        let hasCal = (physicalSizeXUm ?? 0) > 0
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

        if hasCal, let umX = physicalSizeXUm, umX.isFinite, umX > 0 {
            let umY = (physicalSizeYUm.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }) ?? umX
            header.append(contentsOf: descBytes)
            let denom: UInt32 = 1_000_000
            let numX = UInt32(clamping: Int64(((1.0 / umX) * Double(denom)).rounded()))
            let numY = UInt32(clamping: Int64(((1.0 / umY) * Double(denom)).rounded()))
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
                try? ImageJROICodec.save(baseSession.managedROIs, to: roisZip)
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
                            channels: [ch], physicalSizeXUm: primaryBundle?.physicalSizeXUm,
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
                        layerID: layer.id
                    ))
                }
            }

            var spotRecords: [SavedSpotLayerRecord] = []
            if !spotRuns.isEmpty {
                let spotsDir = tempDir.appendingPathComponent("spots", isDirectory: true)
                try fm.createDirectory(at: spotsDir, withIntermediateDirectories: true)
                for (idx, entry) in spotRuns.enumerated() {
                    let safe = FilenameSlugifier.slug(from: entry.displayName, fallback: "spots")
                    let fname = String(format: "%02d_%@_spots.csv", idx + 1, safe)
                    let rel = "spots/\(fname)"
                    let dest = tempDir.appendingPathComponent(rel)
                    try SpotiflowReader.exportFilteredCSV(spots: entry.run.dataset.spots, to: dest)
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
                removedMaskLayerPaths: baseSession.removedMaskLayerPaths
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
                let candidateURL: URL? = {
                    if let rel = rec.relativePath {
                        let u = url.appendingPathComponent(rel)
                        if fm.fileExists(atPath: u.path) { return u }
                    }
                    if let ext = rec.externalPath {
                        let u = URL(fileURLWithPath: ext)
                        if fm.fileExists(atPath: u.path) { return u }
                    }
                    return nil
                }()
                let displayRef = rec.relativePath ?? rec.externalPath ?? rec.name
                guard let mURL = candidateURL else {
                    let filename = URL(fileURLWithPath: displayRef).lastPathComponent
                    warnings.append("Missing mask layer “\(rec.name)” (\(filename)).")
                    continue
                }
                if let plane = (try? TIFFReader.readMaskUInt32(url: mURL))
                    ?? (try? MaskReader.read(url: mURL)) {
                    maskPlanes.append((record: rec, plane: plane))
                    if let lid = rec.layerID {
                        maskPlanes32ByID[lid] = plane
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

    /// Resolves embedded or linked primary image URLs for a loaded project.
    public func resolvedPrimaryURLs(projectURL: URL) -> [URL] {
        var isDir: ObjCBool = false
        FileManager.default.fileExists(atPath: projectURL.path, isDirectory: &isDir)
        if isDir.boolValue, let rel = embeddedPrimaryRelativePath {
            let embedded = projectURL.appendingPathComponent(rel)
            if FileManager.default.fileExists(atPath: embedded.path) {
                return [embedded]
            }
        }
        return primaryPaths.map { URL(fileURLWithPath: $0) }
    }

    /// Resolves embedded or linked partner image URL for a loaded project.
    public func resolvedPartnerURL(projectURL: URL) -> URL? {
        var isDir: ObjCBool = false
        FileManager.default.fileExists(atPath: projectURL.path, isDirectory: &isDir)
        if isDir.boolValue, let rel = embeddedPartnerRelativePath {
            let embedded = projectURL.appendingPathComponent(rel)
            if FileManager.default.fileExists(atPath: embedded.path) {
                return embedded
            }
        }
        return partnerPath.map { URL(fileURLWithPath: $0) }
    }
}
