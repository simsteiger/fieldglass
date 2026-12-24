import CoreGraphics
import Foundation

// MARK: - Complete Multimodal Imaging Project Format (.fgproject Package OR Legacy JSON)
//
// Supports BOTH:
//   1. Self-contained `.fgproject/` directory packages containing:
//        - `project.json`          (schema v2 session state, recipes, viewport, Z/T, masks manifest)
//        - `images/primary.tif`    (optional embedded lossless 16-bit calibrated ImageJ TIFF with all channels & IJMetadata!)
//        - `images/partner.tif`    (optional embedded partner image)
//        - `rois.zip`              (lossless ImageJ RoiSet.zip — opens in Fiji too!)
//        - `masks/<slug>_mask.tif` (every segmentation mask layer: DIPS, CellposeSAM, Threshold, Imported!)
//   2. Backward-compatible single-file `.fgproject` JSON sessions linking original paths on disk.

public struct SavedMaskLayerRecord: Codable, Sendable, Equatable {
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

    public init(
        name: String,
        source: MaskLayerSource,
        relativePath: String? = nil,
        externalPath: String? = nil,
        objectCount: Int,
        isVisible: Bool = true,
        colorARGB: UInt32 = 0xFF34D399,
        roiScopeLabel: String? = nil,
        modelLabel: String? = nil
    ) {
        self.name = name
        self.source = source
        self.relativePath = relativePath
        self.externalPath = externalPath
        self.objectCount = objectCount
        self.isVisible = isVisible
        self.colorARGB = colorARGB
        self.roiScopeLabel = roiScopeLabel
        self.modelLabel = modelLabel
    }
}

public struct FieldglassProjectSession: Codable, Sendable, Equatable {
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
    public let bigWarpLandmarks: [BigWarpLandmark]
    public let viewportCenterX: Double?
    public let viewportCenterY: Double?
    public let viewportScale: Double?
    public let zIndex: Int?
    public let tIndex: Int?
    public let isMIP: Bool?

    public init(
        schemaVersion: Int = 2,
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
        bigWarpLandmarks: [BigWarpLandmark] = [],
        viewportCenterX: Double? = nil,
        viewportCenterY: Double? = nil,
        viewportScale: Double? = nil,
        zIndex: Int? = nil,
        tIndex: Int? = nil,
        isMIP: Bool? = nil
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
        self.bigWarpLandmarks = bigWarpLandmarks
        self.viewportCenterX = viewportCenterX
        self.viewportCenterY = viewportCenterY
        self.viewportScale = viewportScale
        self.zIndex = zIndex
        self.tIndex = tIndex
        self.isMIP = isMIP
    }

    /// Saves a single-file `.fgproject` JSON session.
    public func save(to url: URL) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try enc.encode(self)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    /// Saves a complete `.fgproject` package directory containing `project.json`, `rois.zip`,
    /// all `masks/*.tif` layers, and optionally embedded lossless 16-bit calibrated image TIFFs (`images/primary.tif`)!
    public static func savePackage(
        session baseSession: FieldglassProjectSession,
        primaryBundle: ChannelBundle?,
        partnerBundle: ChannelBundle?,
        maskLayers: [SegmentationMaskLayer],
        embedImageData: Bool,
        to packageURL: URL
    ) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: packageURL.path) {
            try fm.removeItem(at: packageURL)
        }
        try fm.createDirectory(at: packageURL, withIntermediateDirectories: true)

        var embeddedPrimaryRel: String? = nil
        var embeddedPartnerRel: String? = nil

        if embedImageData, let pb = primaryBundle {
            let imgDir = packageURL.appendingPathComponent("images", isDirectory: true)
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
            let roisZip = packageURL.appendingPathComponent("rois.zip")
            try? ImageJROICodec.save(baseSession.managedROIs, to: roisZip)
        }

        var maskRecords: [SavedMaskLayerRecord] = []
        if !maskLayers.isEmpty {
            let masksDir = packageURL.appendingPathComponent("masks", isDirectory: true)
            try fm.createDirectory(at: masksDir, withIntermediateDirectories: true)
            for (idx, layer) in maskLayers.enumerated() {
                let safe = layer.name
                    .replacingOccurrences(of: "[^A-Za-z0-9._-]", with: "_", options: .regularExpression)
                let fname = String(format: "%02d_%@_mask.tif", idx + 1, safe.isEmpty ? "layer" : safe)
                let rel = "masks/\(fname)"
                let dest = packageURL.appendingPathComponent(rel)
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
                maskRecords.append(SavedMaskLayerRecord(
                    name: layer.name,
                    source: layer.source,
                    relativePath: rel,
                    externalPath: layer.url?.path,
                    objectCount: layer.objectCount,
                    isVisible: layer.isVisible,
                    colorARGB: layer.colorARGB,
                    roiScopeLabel: layer.roiScopeLabel,
                    modelLabel: layer.modelLabel
                ))
            }
        }

        let finalSession = FieldglassProjectSession(
            schemaVersion: 2,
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
            maskLayerRecords: maskRecords.isEmpty ? nil : maskRecords,
            activeMaskLayerName: baseSession.activeMaskLayerName,
            bigWarpLandmarks: baseSession.bigWarpLandmarks,
            viewportCenterX: baseSession.viewportCenterX,
            viewportCenterY: baseSession.viewportCenterY,
            viewportScale: baseSession.viewportScale,
            zIndex: baseSession.zIndex,
            tIndex: baseSession.tIndex,
            isMIP: baseSession.isMIP
        )

        let manifestURL = packageURL.appendingPathComponent("project.json")
        try finalSession.save(to: manifestURL)
    }

    /// Loads either a `.fgproject` directory package OR a legacy single-file `.fgproject` JSON file!
    public static func load(from url: URL) throws -> FieldglassProjectSession {
        var isDir: ObjCBool = false
        FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
        let jsonURL = isDir.boolValue ? url.appendingPathComponent("project.json") : url
        let data = try Data(contentsOf: jsonURL)
        return try JSONDecoder().decode(FieldglassProjectSession.self, from: data)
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
