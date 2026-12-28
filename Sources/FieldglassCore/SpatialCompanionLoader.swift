import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// MARK: - Frozen 32-byte GPU Transcript Point Contract (FGPTS001)

/// Frozen 32-byte little-endian GPU transcript record matching Python `dips-spatial`
/// (`np.dtype([('x','<f4'),('y','<f4'),('z','<f4'),('gene_id','<u2'),('qv100','<u2'),
/// ('cell_a','<u4'),('cell_b','<u4'),('stability1000','<u2'),('flags','<u2'),('reserved','<u4')])`)
/// and Metal `struct SpatialPointGPU` bit-for-bit (`stride == 32`, `alignment == 4`, zero padding).
public struct SpatialPointGPU: Sendable, Equatable {
    public static let flagReassigned: UInt16 = 1 << 0
    public static let flagOverlapsNucleus: UInt16 = 1 << 1
    public static let flagVerticalZConflict: UInt16 = 1 << 2
    public static let flagBoundaryZone: UInt16 = 1 << 3

    public var x: Float
    public var y: Float
    public var z: Float
    public var geneId: UInt16
    public var qv100: UInt16
    public var cellA: UInt32
    public var cellB: UInt32
    public var stability1000: UInt16
    public var flags: UInt16
    public var reserved: UInt32

    public var qv: Float { Float(qv100) / 100.0 }
    public var stability: Float { Float(stability1000) / 1000.0 }
    public var isReassigned: Bool { (flags & Self.flagReassigned) != 0 }
    public var overlapsNucleus: Bool { (flags & Self.flagOverlapsNucleus) != 0 }
    public var hasVerticalZConflict: Bool { (flags & Self.flagVerticalZConflict) != 0 }
    public var isInBoundaryZone: Bool { (flags & Self.flagBoundaryZone) != 0 }

    public init(
        x: Float,
        y: Float,
        z: Float = 0,
        geneId: UInt16,
        qv100: UInt16,
        cellA: UInt32,
        cellB: UInt32,
        stability1000: UInt16,
        flags: UInt16 = 0,
        reserved: UInt32 = 0
    ) {
        self.x = x
        self.y = y
        self.z = z
        self.geneId = geneId
        self.qv100 = qv100
        self.cellA = cellA
        self.cellB = cellB
        self.stability1000 = stability1000
        self.flags = flags
        self.reserved = reserved
    }
}

/// Zero-copy memory-mapped `points.fgpts` container ready for direct `MTLBuffer` upload.
public struct SpatialMappedPoints: Sendable {
    public static let magicBytes: [UInt8] = Array("FGPTS001".utf8)
    public static let headerSize = 32
    public static let recordSize = 32
    public static let expectedVersion: UInt32 = 1

    public let url: URL
    public let pointCount: Int
    public let mappedData: Data

    public var pointBytesCount: Int { pointCount * Self.recordSize }

    public init(url: URL, pointCount: Int, mappedData: Data) {
        self.url = url
        self.pointCount = pointCount
        self.mappedData = mappedData
    }

    /// Exposes the exact contiguous `pointCount * 32` byte slice after the 32-byte `FGPTS001` header
    /// for zero-copy upload to Metal (`MTLDevice.makeBuffer(bytes:length:options:)`).
    public func withRawPointBytes<R>(_ body: (UnsafeRawBufferPointer) throws -> R) rethrows -> R {
        try mappedData.withUnsafeBytes { raw in
            guard let base = raw.baseAddress, raw.count >= Self.headerSize + pointBytesCount else {
                return try body(UnsafeRawBufferPointer(start: nil, count: 0))
            }
            let slice = UnsafeRawBufferPointer(start: base.advanced(by: Self.headerSize), count: pointBytesCount)
            return try body(slice)
        }
    }

    /// Reads record `index` directly from the mapped little-endian byte buffer.
    public func point(at index: Int) -> SpatialPointGPU? {
        guard index >= 0, index < pointCount else { return nil }
        let offset = Self.headerSize + index * Self.recordSize
        guard offset + Self.recordSize <= mappedData.count else { return nil }
        return mappedData.withUnsafeBytes { raw in
            let p = raw.baseAddress!.advanced(by: offset)
            let xBits = UInt32(littleEndian: p.loadUnaligned(fromByteOffset: 0, as: UInt32.self))
            let yBits = UInt32(littleEndian: p.loadUnaligned(fromByteOffset: 4, as: UInt32.self))
            let zBits = UInt32(littleEndian: p.loadUnaligned(fromByteOffset: 8, as: UInt32.self))
            let geneId = UInt16(littleEndian: p.loadUnaligned(fromByteOffset: 12, as: UInt16.self))
            let qv100 = UInt16(littleEndian: p.loadUnaligned(fromByteOffset: 14, as: UInt16.self))
            let cellA = UInt32(littleEndian: p.loadUnaligned(fromByteOffset: 16, as: UInt32.self))
            let cellB = UInt32(littleEndian: p.loadUnaligned(fromByteOffset: 20, as: UInt32.self))
            let stab = UInt16(littleEndian: p.loadUnaligned(fromByteOffset: 24, as: UInt16.self))
            let flags = UInt16(littleEndian: p.loadUnaligned(fromByteOffset: 26, as: UInt16.self))
            let reserved = UInt32(littleEndian: p.loadUnaligned(fromByteOffset: 28, as: UInt32.self))
            return SpatialPointGPU(
                x: Float(bitPattern: xBits),
                y: Float(bitPattern: yBits),
                z: Float(bitPattern: zBits),
                geneId: geneId,
                qv100: qv100,
                cellA: cellA,
                cellB: cellB,
                stability1000: stab,
                flags: flags,
                reserved: reserved
            )
        }
    }

    /// Encodes `[SpatialPointGPU]` into the exact frozen `FGPTS001` binary format (32B header + N×32B records).
    public static func encode(_ points: [SpatialPointGPU]) -> Data {
        var data = Data(count: headerSize + points.count * recordSize)
        data.withUnsafeMutableBytes { raw in
            let base = raw.baseAddress!
            // 32-byte header: magic (8B) + version (4B) + record_size (4B) + point_count (8B) + reserved (8B)
            for (i, b) in magicBytes.enumerated() {
                base.storeBytes(of: b, toByteOffset: i, as: UInt8.self)
            }
            base.storeBytes(of: expectedVersion.littleEndian, toByteOffset: 8, as: UInt32.self)
            base.storeBytes(of: UInt32(recordSize).littleEndian, toByteOffset: 12, as: UInt32.self)
            base.storeBytes(of: UInt64(points.count).littleEndian, toByteOffset: 16, as: UInt64.self)
            base.storeBytes(of: UInt64(0), toByteOffset: 24, as: UInt64.self)

            for (i, pt) in points.enumerated() {
                let off = headerSize + i * recordSize
                base.storeBytes(of: pt.x.bitPattern.littleEndian, toByteOffset: off + 0, as: UInt32.self)
                base.storeBytes(of: pt.y.bitPattern.littleEndian, toByteOffset: off + 4, as: UInt32.self)
                base.storeBytes(of: pt.z.bitPattern.littleEndian, toByteOffset: off + 8, as: UInt32.self)
                base.storeBytes(of: pt.geneId.littleEndian, toByteOffset: off + 12, as: UInt16.self)
                base.storeBytes(of: pt.qv100.littleEndian, toByteOffset: off + 14, as: UInt16.self)
                base.storeBytes(of: pt.cellA.littleEndian, toByteOffset: off + 16, as: UInt32.self)
                base.storeBytes(of: pt.cellB.littleEndian, toByteOffset: off + 20, as: UInt32.self)
                base.storeBytes(of: pt.stability1000.littleEndian, toByteOffset: off + 24, as: UInt16.self)
                base.storeBytes(of: pt.flags.littleEndian, toByteOffset: off + 26, as: UInt16.self)
                base.storeBytes(of: pt.reserved.littleEndian, toByteOffset: off + 28, as: UInt32.self)
            }
        }
        return data
    }
}

// MARK: - fieldglass-spatial/v1 Bundle Schemas

public struct SpatialMaskDescriptor: Identifiable, Codable, Sendable, Equatable {
    public let id: String
    public let label: String
    public let tool: String
    public let path: String
    public let format: String
    public let width: Int
    public let height: Int
    public let cellCount: Int

    enum CodingKeys: String, CodingKey {
        case id, label, tool, path, format, width, height
        case cellCount = "cell_count"
    }

    public init(
        id: String,
        label: String,
        tool: String,
        path: String,
        format: String = "u32bin",
        width: Int,
        height: Int,
        cellCount: Int = 0
    ) {
        self.id = id
        self.label = label
        self.tool = tool
        self.path = path
        self.format = format
        self.width = width
        self.height = height
        self.cellCount = cellCount
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        label = (try? c.decode(String.self, forKey: .label)) ?? id
        tool = (try? c.decode(String.self, forKey: .tool)) ?? "external"
        path = try c.decode(String.self, forKey: .path)
        format = (try? c.decode(String.self, forKey: .format)) ?? URL(fileURLWithPath: path).pathExtension.lowercased()
        width = (try? c.decode(Int.self, forKey: .width)) ?? 0
        height = (try? c.decode(Int.self, forKey: .height)) ?? 0
        cellCount = (try? c.decode(Int.self, forKey: .cellCount)) ?? 0
    }
}

public struct SpatialManifest: Codable, Sendable, Equatable {
    public static let expectedSchema = "fieldglass-spatial/v1"

    public let schema: String
    public let studyName: String
    public let widthPx: Int
    public let heightPx: Int
    public let pixelSizeUm: Double
    public let zStepUm: Double?
    public let primaryImage: String?
    public let partnerImage: String?
    public let primaryLabel: String?
    public let partnerLabel: String?
    public let primaryChannels: [String]?
    public let primaryWavelengthsNm: [Int]?
    public let partnerChannels: [String]?
    public let partnerWavelengthsNm: [Int]?
    public let partnerDapiChannel: Int?
    public let bigwarpLandmarksPath: String?
    public let registrationPath: String?
    public let masks: [SpatialMaskDescriptor]
    public let defaultMaskA: String?
    public let defaultMaskB: String?
    public let maskDiffPath: String?
    public let genesPath: String?
    public let pointsPath: String?
    public let pointCount: Int
    public let priorityROIsPath: String?
    public let adjudicationsPath: String?
    public let spatialdataZarr: String?
    public let stitchingMetadataPath: String?

    enum CodingKeys: String, CodingKey {
        case schema
        case studyName = "study_name"
        case widthPx = "width_px"
        case heightPx = "height_px"
        case pixelSizeUm = "pixel_size_um"
        case zStepUm = "z_step_um"
        case primaryImage = "primary_image"
        case partnerImage = "partner_image"
        case primaryLabel = "primary_label"
        case partnerLabel = "partner_label"
        case primaryChannels = "primary_channels"
        case primaryWavelengthsNm = "primary_wavelengths_nm"
        case partnerChannels = "partner_channels"
        case partnerWavelengthsNm = "partner_wavelengths_nm"
        case partnerDapiChannel = "partner_dapi_channel"
        case bigwarpLandmarksPath = "bigwarp_landmarks_path"
        case registrationPath = "registration_path"
        case masks
        case defaultMaskA = "default_mask_a"
        case defaultMaskB = "default_mask_b"
        case maskDiffPath = "mask_diff_path"
        case genesPath = "genes_path"
        case pointsPath = "points_path"
        case pointCount = "point_count"
        case priorityROIsPath = "priority_rois_path"
        case adjudicationsPath = "adjudications_path"
        case spatialdataZarr = "spatialdata_zarr"
        case stitchingMetadataPath = "stitching_metadata_path"
    }

    public init(
        schema: String = SpatialManifest.expectedSchema,
        studyName: String,
        widthPx: Int,
        heightPx: Int,
        pixelSizeUm: Double,
        zStepUm: Double? = nil,
        primaryImage: String? = nil,
        partnerImage: String? = nil,
        primaryLabel: String? = nil,
        partnerLabel: String? = nil,
        primaryChannels: [String]? = nil,
        primaryWavelengthsNm: [Int]? = nil,
        partnerChannels: [String]? = nil,
        partnerWavelengthsNm: [Int]? = nil,
        partnerDapiChannel: Int? = nil,
        bigwarpLandmarksPath: String? = nil,
        registrationPath: String? = nil,
        masks: [SpatialMaskDescriptor] = [],
        defaultMaskA: String? = nil,
        defaultMaskB: String? = nil,
        maskDiffPath: String? = nil,
        genesPath: String? = nil,
        pointsPath: String? = nil,
        pointCount: Int = 0,
        priorityROIsPath: String? = nil,
        adjudicationsPath: String? = nil,
        spatialdataZarr: String? = nil,
        stitchingMetadataPath: String? = nil
    ) {
        self.schema = schema
        self.studyName = studyName
        self.widthPx = widthPx
        self.heightPx = heightPx
        self.pixelSizeUm = pixelSizeUm
        self.zStepUm = zStepUm
        self.primaryImage = primaryImage
        self.partnerImage = partnerImage
        self.primaryLabel = primaryLabel
        self.partnerLabel = partnerLabel
        self.primaryChannels = primaryChannels
        self.primaryWavelengthsNm = primaryWavelengthsNm
        self.partnerChannels = partnerChannels
        self.partnerWavelengthsNm = partnerWavelengthsNm
        self.partnerDapiChannel = partnerDapiChannel
        self.bigwarpLandmarksPath = bigwarpLandmarksPath
        self.registrationPath = registrationPath
        self.masks = masks
        self.defaultMaskA = defaultMaskA
        self.defaultMaskB = defaultMaskB
        self.maskDiffPath = maskDiffPath
        self.genesPath = genesPath
        self.pointsPath = pointsPath
        self.pointCount = pointCount
        self.priorityROIsPath = priorityROIsPath
        self.adjudicationsPath = adjudicationsPath
        self.spatialdataZarr = spatialdataZarr
        self.stitchingMetadataPath = stitchingMetadataPath
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schema = try c.decode(String.self, forKey: .schema)
        studyName = (try? c.decode(String.self, forKey: .studyName)) ?? "Spatial Study"
        widthPx = try c.decode(Int.self, forKey: .widthPx)
        heightPx = try c.decode(Int.self, forKey: .heightPx)
        pixelSizeUm = (try? c.decode(Double.self, forKey: .pixelSizeUm)) ?? 1.0
        zStepUm = try? c.decode(Double.self, forKey: .zStepUm)
        primaryImage = try? c.decode(String.self, forKey: .primaryImage)
        partnerImage = try? c.decode(String.self, forKey: .partnerImage)
        primaryLabel = try? c.decode(String.self, forKey: .primaryLabel)
        partnerLabel = try? c.decode(String.self, forKey: .partnerLabel)
        primaryChannels = try? c.decode([String].self, forKey: .primaryChannels)
        primaryWavelengthsNm = try? c.decode([Int].self, forKey: .primaryWavelengthsNm)
        partnerChannels = try? c.decode([String].self, forKey: .partnerChannels)
        partnerWavelengthsNm = try? c.decode([Int].self, forKey: .partnerWavelengthsNm)
        partnerDapiChannel = try? c.decode(Int.self, forKey: .partnerDapiChannel)
        bigwarpLandmarksPath = try? c.decode(String.self, forKey: .bigwarpLandmarksPath)
        registrationPath = try? c.decode(String.self, forKey: .registrationPath)
        masks = (try? c.decode([SpatialMaskDescriptor].self, forKey: .masks)) ?? []
        defaultMaskA = try? c.decode(String.self, forKey: .defaultMaskA)
        defaultMaskB = try? c.decode(String.self, forKey: .defaultMaskB)
        maskDiffPath = try? c.decode(String.self, forKey: .maskDiffPath)
        genesPath = try? c.decode(String.self, forKey: .genesPath)
        pointsPath = try? c.decode(String.self, forKey: .pointsPath)
        pointCount = (try? c.decode(Int.self, forKey: .pointCount)) ?? 0
        priorityROIsPath = try? c.decode(String.self, forKey: .priorityROIsPath)
        adjudicationsPath = try? c.decode(String.self, forKey: .adjudicationsPath)
        spatialdataZarr = try? c.decode(String.self, forKey: .spatialdataZarr)
        stitchingMetadataPath = try? c.decode(String.self, forKey: .stitchingMetadataPath)
    }
}

public struct SpatialGeneDescriptor: Identifiable, Codable, Sendable, Equatable {
    public let id: UInt16
    public let name: String
    public let totalCount: Int
    public let colorHex: UInt32

    enum CodingKeys: String, CodingKey {
        case id, name
        case totalCount = "total_count"
        case totalCountCamel = "totalCount"
        case colorHex = "color_hex"
        case colorHexCamel = "colorHex"
    }

    public init(id: UInt16, name: String, totalCount: Int, colorHex: UInt32) {
        self.id = id
        self.name = name
        self.totalCount = totalCount
        self.colorHex = colorHex
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UInt16.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        totalCount = (try? c.decode(Int.self, forKey: .totalCount))
            ?? (try? c.decode(Int.self, forKey: .totalCountCamel))
            ?? 0
        if let rawHex = (try? c.decode(UInt32.self, forKey: .colorHex))
            ?? (try? c.decode(UInt32.self, forKey: .colorHexCamel)) {
            colorHex = rawHex
        } else if let hexStr = (try? c.decode(String.self, forKey: .colorHex))
                    ?? (try? c.decode(String.self, forKey: .colorHexCamel)) {
            let trimmed = hexStr.trimmingCharacters(in: CharacterSet(charactersIn: "# "))
            colorHex = UInt32(trimmed, radix: 16) ?? 0x4CE6B8
        } else {
            colorHex = 0x4CE6B8
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(totalCount, forKey: .totalCount)
        try c.encode(colorHex, forKey: .colorHex)
    }

    public var rgbFloat: SIMD3<Float> {
        SIMD3(
            Float((colorHex >> 16) & 0xFF) / 255.0,
            Float((colorHex >> 8) & 0xFF) / 255.0,
            Float(colorHex & 0xFF) / 255.0
        )
    }
}

public typealias SpatialHeldoutLandmark = SpatialRegistrationLandmark

public struct SpatialRegistrationLandmark: Identifiable, Codable, Sendable, Equatable {
    public let id: String
    public let xPx: Double
    public let yPx: Double
    public let movingXPx: Double?
    public let movingYPx: Double?
    public let residualUm: Double
    public let status: String

    enum CodingKeys: String, CodingKey {
        case id
        case xPx = "x_px"
        case yPx = "y_px"
        case fixedXYPx = "fixed_xy_px"
        case movingXPx = "moving_x_px"
        case movingYPx = "moving_y_px"
        case movingXYPx = "moving_xy_px"
        case fixedIdx = "fixed_idx"
        case residualUm = "residual_um"
        case status
    }

    public init(
        id: String,
        xPx: Double,
        yPx: Double,
        residualUm: Double,
        status: String = "matched",
        movingXPx: Double? = nil,
        movingYPx: Double? = nil
    ) {
        self.id = id
        self.xPx = xPx
        self.yPx = yPx
        self.movingXPx = movingXPx
        self.movingYPx = movingYPx
        self.residualUm = residualUm
        self.status = status
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let sid = try? c.decode(String.self, forKey: .id) {
            id = sid
        } else if let iid = try? c.decode(Int.self, forKey: .id) {
            id = "L\(iid)"
        } else if let fid = try? c.decode(Int.self, forKey: .fixedIdx) {
            id = "L\(fid)"
        } else {
            id = UUID().uuidString
        }
        let fixedXY = try? c.decode([Double].self, forKey: .fixedXYPx)
        let movingXY = try? c.decode([Double].self, forKey: .movingXYPx)
        xPx = (try? c.decode(Double.self, forKey: .xPx))
            ?? ((fixedXY?.count ?? 0) >= 1 ? fixedXY?[0] : nil)
            ?? 0
        yPx = (try? c.decode(Double.self, forKey: .yPx))
            ?? ((fixedXY?.count ?? 0) >= 2 ? fixedXY?[1] : nil)
            ?? 0
        movingXPx = (try? c.decode(Double.self, forKey: .movingXPx))
            ?? ((movingXY?.count ?? 0) >= 1 ? movingXY?[0] : nil)
        movingYPx = (try? c.decode(Double.self, forKey: .movingYPx))
            ?? ((movingXY?.count ?? 0) >= 2 ? movingXY?[1] : nil)
        residualUm = (try? c.decode(Double.self, forKey: .residualUm)) ?? 0
        status = (try? c.decode(String.self, forKey: .status)) ?? "matched"
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(xPx, forKey: .xPx)
        try c.encode(yPx, forKey: .yPx)
        try c.encodeIfPresent(movingXPx, forKey: .movingXPx)
        try c.encodeIfPresent(movingYPx, forKey: .movingYPx)
        try c.encode(residualUm, forKey: .residualUm)
        try c.encode(status, forKey: .status)
    }
}

/// Optional 3D axial Z-alignment summary between 3D confocal Z-stacks and Xenium Z-planes / 3D transcripts.
public struct SpatialZAlignment: Codable, Sendable, Equatable {
    public let zOffsetUm: Double
    public let zTiltX: Double
    public let zTiltY: Double
    public let zCorrelation: Double
    public let movingZStepUm: Double?
    public let fixedZStepUm: Double?

    enum CodingKeys: String, CodingKey {
        case zOffsetUm = "z_offset_um"
        case zTiltX = "z_tilt_x"
        case zTiltY = "z_tilt_y"
        case zCorrelation = "z_correlation"
        case movingZStepUm = "moving_z_step_um"
        case fixedZStepUm = "fixed_z_step_um"
    }

    public init(
        zOffsetUm: Double,
        zTiltX: Double = 0,
        zTiltY: Double = 0,
        zCorrelation: Double = 0,
        movingZStepUm: Double? = nil,
        fixedZStepUm: Double? = nil
    ) {
        self.zOffsetUm = zOffsetUm
        self.zTiltX = zTiltX
        self.zTiltY = zTiltY
        self.zCorrelation = zCorrelation
        self.movingZStepUm = movingZStepUm
        self.fixedZStepUm = fixedZStepUm
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        zOffsetUm = (try? c.decode(Double.self, forKey: .zOffsetUm)) ?? 0
        zTiltX = (try? c.decode(Double.self, forKey: .zTiltX)) ?? 0
        zTiltY = (try? c.decode(Double.self, forKey: .zTiltY)) ?? 0
        zCorrelation = (try? c.decode(Double.self, forKey: .zCorrelation)) ?? 0
        movingZStepUm = try? c.decode(Double.self, forKey: .movingZStepUm)
        fixedZStepUm = try? c.decode(Double.self, forKey: .fixedZStepUm)
    }
}

/// Interactive GPU manual registration nudge applied live on top of the registered partner image.
public struct SpatialManualNudge: Codable, Sendable, Equatable {
    public var dxPx: Double
    public var dyPx: Double
    public var dthetaDeg: Double
    public var dscale: Double
    public var flipX: Bool
    public var flipY: Bool

    public static let identity = SpatialManualNudge()

    public var isIdentity: Bool {
        abs(dxPx) < 1e-6 && abs(dyPx) < 1e-6 && abs(dthetaDeg) < 1e-6
            && abs(dscale - 1.0) < 1e-6 && !flipX && !flipY
    }

    enum CodingKeys: String, CodingKey {
        case dxPx = "dx_px"
        case dyPx = "dy_px"
        case dthetaDeg = "dtheta_deg"
        case dscale
        case flipX = "flip_x"
        case flipY = "flip_y"
    }

    public init(
        dxPx: Double = 0,
        dyPx: Double = 0,
        dthetaDeg: Double = 0,
        dscale: Double = 1.0,
        flipX: Bool = false,
        flipY: Bool = false
    ) {
        self.dxPx = dxPx
        self.dyPx = dyPx
        self.dthetaDeg = dthetaDeg
        self.dscale = dscale
        self.flipX = flipX
        self.flipY = flipY
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        dxPx = (try? c.decode(Double.self, forKey: .dxPx)) ?? 0
        dyPx = (try? c.decode(Double.self, forKey: .dyPx)) ?? 0
        dthetaDeg = (try? c.decode(Double.self, forKey: .dthetaDeg)) ?? 0
        let decodedScale = (try? c.decode(Double.self, forKey: .dscale)) ?? 1.0
        dscale = (decodedScale.isFinite && decodedScale > 0.01) ? decodedScale : 1.0
        flipX = (try? c.decode(Bool.self, forKey: .flipX)) ?? false
        flipY = (try? c.decode(Bool.self, forKey: .flipY)) ?? false
    }

    /// Computes the 3×3 inverse-nudge matrix rows (`fixed_xy -> partner_src_xy`) around pixel-center extent `(W/2, H/2)`
    /// ready for 60 fps Metal fragment shader evaluation (`dot(row0.xyz, float3(x, y, 1))`) in pixel-center coordinates `(x + 0.5, y + 0.5)`.
    public func inverseMatrixRows(imageWidth: Double, imageHeight: Double) -> (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>) {
        inverseMatrixRows(
            fixedWidth: imageWidth,
            fixedHeight: imageHeight,
            partnerWidth: imageWidth,
            partnerHeight: imageHeight
        )
    }

    /// Computes the 3×3 inverse-nudge matrix rows (`fixed_xy -> partner_src_xy`) supporting independent
    /// fixed `(fixedWidth × fixedHeight)` and partner `(partnerWidth × partnerHeight)` dimensions.
    /// Pivots around exact pixel-center extent `(W * 0.5, H * 0.5)` because `MetalCompositorView`,
    /// `HeadlessExporter`, and `RegisteredPartnerSampler` evaluate in pixel-center space (`x + 0.5` in `0.5 ... W - 0.5`).
    public func inverseMatrixRows(
        fixedWidth: Double,
        fixedHeight: Double,
        partnerWidth: Double,
        partnerHeight: Double
    ) -> (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>) {
        let sameDims = abs(fixedWidth - partnerWidth) < 1e-6 && abs(fixedHeight - partnerHeight) < 1e-6
        if isIdentity && sameDims {
            return (
                SIMD4<Float>(1, 0, 0, 0),
                SIMD4<Float>(0, 1, 0, 0),
                SIMD4<Float>(0, 0, 1, 0)
            )
        }
        let cx = fixedWidth * 0.5
        let cy = fixedHeight * 0.5
        let pcx = partnerWidth * 0.5
        let pcy = partnerHeight * 0.5
        let rad = dthetaDeg * Double.pi / 180.0
        let cosT = cos(rad)
        let sinT = sin(rad)
        let invScale = 1.0 / max(1e-4, dscale)
        let sx = flipX ? -1.0 : 1.0
        let sy = flipY ? -1.0 : 1.0

        let a00 = sx * invScale * cosT
        let a01 = sx * invScale * sinT
        let a02 = pcx - a00 * (cx + dxPx) - a01 * (cy + dyPx)

        let a10 = sy * invScale * (-sinT)
        let a11 = sy * invScale * cosT
        let a12 = pcy - a10 * (cx + dxPx) - a11 * (cy + dyPx)

        return (
            SIMD4<Float>(Float(a00), Float(a01), Float(a02), 0),
            SIMD4<Float>(Float(a10), Float(a11), Float(a12), 0),
            SIMD4<Float>(0, 0, 1, 0)
        )
    }
}

public struct SpatialRegistrationReport: Codable, Sendable, Equatable {
    public let method: String?
    public let registrationMethod: String?
    public let transformModel: String?
    public let errorMapPath: String?
    public let errorMapWidth: Int?
    public let errorMapHeight: Int?
    public let medianErrorUm: Double?
    public let p95ErrorUm: Double?
    public let maxErrorUm: Double?
    public let matchedNuclei: Int?
    public let unmatchedNuclei: Int?
    public let ambiguousNuclei: Int?
    public let unresolvedFraction: Double?
    public let affineMatrix: [[Double]]?
    public let detectedRotationDeg: Double?
    public let detectedFlipX: Bool?
    public let detectedFlipY: Bool?
    public let detectedScaleRatio: Double?
    public let wholeSlideBboxPx: [Double]?
    public let bigwarpLandmarksPath: String?
    public let zAlignment: SpatialZAlignment?
    public var manualNudge: SpatialManualNudge?
    public let landmarks: [SpatialRegistrationLandmark]
    public let znccBefore: Double?
    public let znccAfter: Double?

    public var effectiveMethod: String? {
        registrationMethod ?? method
    }

    public var heldoutLandmarks: [SpatialHeldoutLandmark] {
        landmarks
    }

    public var affineMatrixFlat: [Double]? {
        affineMatrix?.flatMap { $0 }
    }

    private struct NuclearCorrespondencePayload: Decodable {
        let nMatched: Int?
        let nUnmatchedFixed: Int?
        let nUnmatched: Int?
        let nAmbiguous: Int?

        enum CodingKeys: String, CodingKey {
            case nMatched = "n_matched"
            case nUnmatchedFixed = "n_unmatched_fixed"
            case nUnmatched = "n_unmatched"
            case nAmbiguous = "n_ambiguous"
        }
    }

    enum CodingKeys: String, CodingKey {
        case method
        case registrationMethod = "registration_method"
        case transformModel = "transform_model"
        case errorMapPath = "error_map_path"
        case errorMapWidth = "error_map_width"
        case errorMapHeight = "error_map_height"
        case medianErrorUm = "median_error_um"
        case p95ErrorUm = "p95_error_um"
        case maxErrorUm = "max_error_um"
        case matchedNuclei = "matched_nuclei"
        case unmatchedNuclei = "unmatched_nuclei"
        case ambiguousNuclei = "ambiguous_nuclei"
        case nuclearCorrespondence = "nuclear_correspondence"
        case unresolvedFraction = "unresolved_fraction"
        case affineMatrix = "affine_matrix"
        case affineMovingToFixed = "affine_moving_to_fixed"
        case detectedRotationDeg = "detected_rotation_deg"
        case detectedFlipX = "detected_flip_x"
        case detectedFlipY = "detected_flip_y"
        case detectedScaleRatio = "detected_scale_ratio"
        case wholeSlideBboxPx = "whole_slide_bbox_px"
        case bigwarpLandmarksPath = "bigwarp_landmarks_path"
        case zAlignment = "z_alignment"
        case manualNudge = "manual_nudge"
        case landmarks
        case heldoutLandmarks = "heldout_landmarks"
        case znccBefore = "zncc_before"
        case znccAfter = "zncc_after"
        case globalZnccBefore = "global_zncc_before"
        case globalZnccAfter = "global_zncc_after"
    }

    public init(
        method: String? = nil,
        registrationMethod: String? = nil,
        transformModel: String? = nil,
        errorMapPath: String? = nil,
        errorMapWidth: Int? = nil,
        errorMapHeight: Int? = nil,
        medianErrorUm: Double? = nil,
        p95ErrorUm: Double? = nil,
        maxErrorUm: Double? = nil,
        matchedNuclei: Int? = nil,
        unmatchedNuclei: Int? = nil,
        ambiguousNuclei: Int? = nil,
        unresolvedFraction: Double? = nil,
        affineMatrix: [[Double]]? = nil,
        detectedRotationDeg: Double? = nil,
        detectedFlipX: Bool? = nil,
        detectedFlipY: Bool? = nil,
        detectedScaleRatio: Double? = nil,
        wholeSlideBboxPx: [Double]? = nil,
        bigwarpLandmarksPath: String? = nil,
        zAlignment: SpatialZAlignment? = nil,
        manualNudge: SpatialManualNudge? = nil,
        landmarks: [SpatialRegistrationLandmark] = [],
        znccBefore: Double? = nil,
        znccAfter: Double? = nil
    ) {
        self.method = method
        self.registrationMethod = registrationMethod
        self.transformModel = transformModel
        self.errorMapPath = errorMapPath
        self.errorMapWidth = errorMapWidth
        self.errorMapHeight = errorMapHeight
        self.medianErrorUm = medianErrorUm
        self.p95ErrorUm = p95ErrorUm
        self.maxErrorUm = maxErrorUm
        self.matchedNuclei = matchedNuclei
        self.unmatchedNuclei = unmatchedNuclei
        self.ambiguousNuclei = ambiguousNuclei
        self.unresolvedFraction = unresolvedFraction
        self.affineMatrix = affineMatrix
        self.detectedRotationDeg = detectedRotationDeg
        self.detectedFlipX = detectedFlipX
        self.detectedFlipY = detectedFlipY
        self.detectedScaleRatio = detectedScaleRatio
        self.wholeSlideBboxPx = wholeSlideBboxPx
        self.bigwarpLandmarksPath = bigwarpLandmarksPath
        self.zAlignment = zAlignment
        self.manualNudge = manualNudge
        self.landmarks = landmarks
        self.znccBefore = znccBefore
        self.znccAfter = znccAfter
    }

    private static func decodeAffineMatrix(
        from container: KeyedDecodingContainer<CodingKeys>,
        forKey key: CodingKeys
    ) -> [[Double]]? {
        if let nested = try? container.decode([[Double]].self, forKey: key), !nested.isEmpty {
            return nested
        }
        if let flat = try? container.decode([Double].self, forKey: key) {
            if flat.count == 6 {
                return [Array(flat[0..<3]), Array(flat[3..<6])]
            }
            if flat.count == 9 {
                return [Array(flat[0..<3]), Array(flat[3..<6]), Array(flat[6..<9])]
            }
        }
        return nil
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        method = try? c.decode(String.self, forKey: .method)
        registrationMethod = try? c.decode(String.self, forKey: .registrationMethod)
        transformModel = try? c.decode(String.self, forKey: .transformModel)
        errorMapPath = try? c.decode(String.self, forKey: .errorMapPath)
        errorMapWidth = try? c.decode(Int.self, forKey: .errorMapWidth)
        errorMapHeight = try? c.decode(Int.self, forKey: .errorMapHeight)
        medianErrorUm = try? c.decode(Double.self, forKey: .medianErrorUm)
        p95ErrorUm = try? c.decode(Double.self, forKey: .p95ErrorUm)
        maxErrorUm = try? c.decode(Double.self, forKey: .maxErrorUm)
        let nuclear = try? c.decode(NuclearCorrespondencePayload.self, forKey: .nuclearCorrespondence)
        matchedNuclei = (try? c.decode(Int.self, forKey: .matchedNuclei)) ?? nuclear?.nMatched
        unmatchedNuclei = (try? c.decode(Int.self, forKey: .unmatchedNuclei))
            ?? nuclear?.nUnmatchedFixed
            ?? nuclear?.nUnmatched
        ambiguousNuclei = (try? c.decode(Int.self, forKey: .ambiguousNuclei)) ?? nuclear?.nAmbiguous
        unresolvedFraction = try? c.decode(Double.self, forKey: .unresolvedFraction)
        affineMatrix = Self.decodeAffineMatrix(from: c, forKey: .affineMatrix)
            ?? Self.decodeAffineMatrix(from: c, forKey: .affineMovingToFixed)
        detectedRotationDeg = try? c.decode(Double.self, forKey: .detectedRotationDeg)
        detectedFlipX = try? c.decode(Bool.self, forKey: .detectedFlipX)
        detectedFlipY = try? c.decode(Bool.self, forKey: .detectedFlipY)
        detectedScaleRatio = try? c.decode(Double.self, forKey: .detectedScaleRatio)
        wholeSlideBboxPx = try? c.decode([Double].self, forKey: .wholeSlideBboxPx)
        bigwarpLandmarksPath = try? c.decode(String.self, forKey: .bigwarpLandmarksPath)
        zAlignment = try? c.decode(SpatialZAlignment.self, forKey: .zAlignment)
        manualNudge = try? c.decode(SpatialManualNudge.self, forKey: .manualNudge)
        let flatLandmarks = (try? c.decode([SpatialRegistrationLandmark].self, forKey: .landmarks)) ?? []
        let heldout = (try? c.decode([SpatialRegistrationLandmark].self, forKey: .heldoutLandmarks)) ?? []
        landmarks = !flatLandmarks.isEmpty ? flatLandmarks : heldout
        znccBefore = (try? c.decode(Double.self, forKey: .znccBefore))
            ?? (try? c.decode(Double.self, forKey: .globalZnccBefore))
        znccAfter = (try? c.decode(Double.self, forKey: .znccAfter))
            ?? (try? c.decode(Double.self, forKey: .globalZnccAfter))
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(method, forKey: .method)
        try c.encodeIfPresent(registrationMethod, forKey: .registrationMethod)
        try c.encodeIfPresent(transformModel, forKey: .transformModel)
        try c.encodeIfPresent(errorMapPath, forKey: .errorMapPath)
        try c.encodeIfPresent(errorMapWidth, forKey: .errorMapWidth)
        try c.encodeIfPresent(errorMapHeight, forKey: .errorMapHeight)
        try c.encodeIfPresent(medianErrorUm, forKey: .medianErrorUm)
        try c.encodeIfPresent(p95ErrorUm, forKey: .p95ErrorUm)
        try c.encodeIfPresent(maxErrorUm, forKey: .maxErrorUm)
        try c.encodeIfPresent(matchedNuclei, forKey: .matchedNuclei)
        try c.encodeIfPresent(unmatchedNuclei, forKey: .unmatchedNuclei)
        try c.encodeIfPresent(ambiguousNuclei, forKey: .ambiguousNuclei)
        try c.encodeIfPresent(unresolvedFraction, forKey: .unresolvedFraction)
        try c.encodeIfPresent(affineMatrix, forKey: .affineMatrix)
        try c.encodeIfPresent(detectedRotationDeg, forKey: .detectedRotationDeg)
        try c.encodeIfPresent(detectedFlipX, forKey: .detectedFlipX)
        try c.encodeIfPresent(detectedFlipY, forKey: .detectedFlipY)
        try c.encodeIfPresent(detectedScaleRatio, forKey: .detectedScaleRatio)
        try c.encodeIfPresent(wholeSlideBboxPx, forKey: .wholeSlideBboxPx)
        try c.encodeIfPresent(bigwarpLandmarksPath, forKey: .bigwarpLandmarksPath)
        try c.encodeIfPresent(zAlignment, forKey: .zAlignment)
        try c.encodeIfPresent(manualNudge, forKey: .manualNudge)
        try c.encode(landmarks, forKey: .landmarks)
        try c.encodeIfPresent(znccBefore, forKey: .znccBefore)
        try c.encodeIfPresent(znccAfter, forKey: .znccAfter)
    }
}

/// Dense 2D spatially resolved registration error grid (`registration_error_um.f32bin`, float32 µm).
public struct SpatialErrorMap: Sendable, Equatable {
    public let url: URL
    public let width: Int
    public let height: Int
    public let valuesUm: [Float]
    public let maxErrorUm: Float
    public let p95ErrorUm: Float

    public init(url: URL, width: Int, height: Int, valuesUm: [Float]) {
        self.url = url
        self.width = width
        self.height = height
        self.valuesUm = valuesUm
        let finite = valuesUm.filter { $0.isFinite && $0 >= 0 }.sorted()
        self.maxErrorUm = finite.last ?? 0
        if finite.isEmpty {
            self.p95ErrorUm = 0
        } else {
            let idx = min(finite.count - 1, Int(Double(finite.count - 1) * 0.95))
            self.p95ErrorUm = finite[idx]
        }
    }

    public func errorUm(atImageX x: Double, y: Double, imageWidth: Int, imageHeight: Int) -> Float? {
        guard width > 0, height > 0, imageWidth > 0, imageHeight > 0 else { return nil }
        let gx = min(max(Int((x / Double(imageWidth)) * Double(width)), 0), width - 1)
        let gy = min(max(Int((y / Double(imageHeight)) * Double(height)), 0), height - 1)
        let v = valuesUm[gy * width + gx]
        return (v.isFinite && v >= 0) ? v : nil
    }
}

public struct SpatialFragileCell: Identifiable, Codable, Sendable, Equatable {
    public var id: UInt32 { cellId }
    public let cellId: UInt32
    public let xPx: Double
    public let yPx: Double
    public let matchClass: String
    public let reassignedFraction: Double
    public let meanStability: Double
    public let transcriptCount: Int

    enum CodingKeys: String, CodingKey {
        case cellId = "cell_id"
        case xPx = "x_px"
        case yPx = "y_px"
        case matchClass = "match_class"
        case reassignedFraction = "reassigned_fraction"
        case meanStability = "mean_stability"
        case transcriptCount = "transcript_count"
    }

    public init(
        cellId: UInt32,
        xPx: Double,
        yPx: Double,
        matchClass: String,
        reassignedFraction: Double,
        meanStability: Double,
        transcriptCount: Int
    ) {
        self.cellId = cellId
        self.xPx = xPx
        self.yPx = yPx
        self.matchClass = matchClass
        self.reassignedFraction = reassignedFraction
        self.meanStability = meanStability
        self.transcriptCount = transcriptCount
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        cellId = (try? c.decode(UInt32.self, forKey: .cellId)) ?? 0
        xPx = (try? c.decode(Double.self, forKey: .xPx)) ?? 0
        yPx = (try? c.decode(Double.self, forKey: .yPx)) ?? 0
        matchClass = (try? c.decode(String.self, forKey: .matchClass)) ?? "1:1"
        reassignedFraction = (try? c.decode(Double.self, forKey: .reassignedFraction)) ?? 0
        meanStability = (try? c.decode(Double.self, forKey: .meanStability)) ?? 1
        transcriptCount = (try? c.decode(Int.self, forKey: .transcriptCount)) ?? 0
    }
}

public struct SpatialGeneDelta: Identifiable, Codable, Sendable, Equatable {
    public var id: String { gene }
    public let gene: String
    public let totalCount: Int
    public let reassignedCount: Int
    public let reassignedFraction: Double
    public let meanStability: Double

    enum CodingKeys: String, CodingKey {
        case gene
        case totalCount = "total_count"
        case reassignedCount = "reassigned_count"
        case reassignedFraction = "reassigned_fraction"
        case meanStability = "mean_stability"
    }

    public init(gene: String, totalCount: Int, reassignedCount: Int, reassignedFraction: Double, meanStability: Double) {
        self.gene = gene
        self.totalCount = totalCount
        self.reassignedCount = reassignedCount
        self.reassignedFraction = reassignedFraction
        self.meanStability = meanStability
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        gene = (try? c.decode(String.self, forKey: .gene)) ?? ""
        totalCount = (try? c.decode(Int.self, forKey: .totalCount)) ?? 0
        reassignedCount = (try? c.decode(Int.self, forKey: .reassignedCount)) ?? 0
        reassignedFraction = (try? c.decode(Double.self, forKey: .reassignedFraction)) ?? 0
        meanStability = (try? c.decode(Double.self, forKey: .meanStability)) ?? 1
    }
}

public struct SpatialMaskDiffSummary: Codable, Sendable, Equatable {
    public let maskAId: String?
    public let maskBId: String?
    public let totalTranscripts: Int
    public let reassignedTranscripts: Int
    public let reassignedFraction: Double
    public let matched1to1: Int
    public let splitCount: Int
    public let mergeCount: Int
    public let missingCount: Int
    public let novelCount: Int
    public let meanStability: Double?
    public let medianStability: Double?
    public let topFragileCells: [SpatialFragileCell]
    public let perGeneDeltas: [SpatialGeneDelta]

    private struct RawSplitEntry: Decodable {
        let cellA: UInt32?
        let cellsB: [UInt32]?
        let overlapsPx: [Int]?
        let xPx: Double?
        let yPx: Double?
        let reassignedFraction: Double?
        let meanStability: Double?
        let transcriptCount: Int?

        enum CodingKeys: String, CodingKey {
            case cellA = "cell_a"
            case cellsB = "cells_b"
            case overlapsPx = "overlaps_px"
            case xPx = "x_px"
            case yPx = "y_px"
            case reassignedFraction = "reassigned_fraction"
            case meanStability = "mean_stability"
            case transcriptCount = "transcript_count"
        }
    }

    private struct RawMergeEntry: Decodable {
        let cellB: UInt32?
        let cellsA: [UInt32]?
        let overlapsPx: [Int]?
        let xPx: Double?
        let yPx: Double?
        let reassignedFraction: Double?
        let meanStability: Double?
        let transcriptCount: Int?

        enum CodingKeys: String, CodingKey {
            case cellB = "cell_b"
            case cellsA = "cells_a"
            case overlapsPx = "overlaps_px"
            case xPx = "x_px"
            case yPx = "y_px"
            case reassignedFraction = "reassigned_fraction"
            case meanStability = "mean_stability"
            case transcriptCount = "transcript_count"
        }
    }

    enum CodingKeys: String, CodingKey {
        case maskAId = "mask_a_id"
        case maskAAlt = "mask_a"
        case maskBId = "mask_b_id"
        case maskBAlt = "mask_b"
        case totalTranscripts = "total_transcripts"
        case totalTranscriptCount = "total_transcript_count"
        case reassignedTranscripts = "reassigned_transcripts"
        case reassignedTranscriptCount = "reassigned_transcript_count"
        case reassignedFraction = "reassigned_fraction"
        case matched1to1 = "matched_1to1"
        case oneToOne = "one_to_one"
        case nOneToOne = "n_one_to_one"
        case splitCount = "split_count"
        case nSplitA = "n_split_a"
        case splits
        case mergeCount = "merge_count"
        case nMergeA = "n_merge_a"
        case merges
        case missingCount = "missing_count"
        case nMissingA = "n_missing_a"
        case missing
        case novelCount = "novel_count"
        case nNovelB = "n_novel_b"
        case novel
        case meanStability = "mean_stability"
        case medianStability = "median_stability"
        case topFragileCells = "top_fragile_cells"
        case perGeneDeltas = "per_gene_deltas"
    }

    public init(
        maskAId: String? = nil,
        maskBId: String? = nil,
        totalTranscripts: Int = 0,
        reassignedTranscripts: Int = 0,
        reassignedFraction: Double = 0,
        matched1to1: Int = 0,
        splitCount: Int = 0,
        mergeCount: Int = 0,
        missingCount: Int = 0,
        novelCount: Int = 0,
        meanStability: Double? = nil,
        medianStability: Double? = nil,
        topFragileCells: [SpatialFragileCell] = [],
        perGeneDeltas: [SpatialGeneDelta] = []
    ) {
        self.maskAId = maskAId
        self.maskBId = maskBId
        self.totalTranscripts = totalTranscripts
        self.reassignedTranscripts = reassignedTranscripts
        self.reassignedFraction = reassignedFraction
        self.matched1to1 = matched1to1
        self.splitCount = splitCount
        self.mergeCount = mergeCount
        self.missingCount = missingCount
        self.novelCount = novelCount
        self.meanStability = meanStability
        self.medianStability = medianStability
        self.topFragileCells = topFragileCells
        self.perGeneDeltas = perGeneDeltas
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        maskAId = (try? c.decode(String.self, forKey: .maskAId)) ?? (try? c.decode(String.self, forKey: .maskAAlt))
        maskBId = (try? c.decode(String.self, forKey: .maskBId)) ?? (try? c.decode(String.self, forKey: .maskBAlt))
        totalTranscripts = (try? c.decode(Int.self, forKey: .totalTranscripts))
            ?? (try? c.decode(Int.self, forKey: .totalTranscriptCount))
            ?? 0
        reassignedTranscripts = (try? c.decode(Int.self, forKey: .reassignedTranscripts))
            ?? (try? c.decode(Int.self, forKey: .reassignedTranscriptCount))
            ?? 0
        reassignedFraction = (try? c.decode(Double.self, forKey: .reassignedFraction))
            ?? (totalTranscripts > 0 ? Double(reassignedTranscripts) / Double(totalTranscripts) : 0)
        matched1to1 = (try? c.decode(Int.self, forKey: .matched1to1))
            ?? (try? c.decode(Int.self, forKey: .oneToOne))
            ?? (try? c.decode(Int.self, forKey: .nOneToOne))
            ?? 0

        let rawSplitEntries = try? c.decode([RawSplitEntry].self, forKey: .splits)
        let rawMergeEntries = try? c.decode([RawMergeEntry].self, forKey: .merges)

        splitCount = (try? c.decode(Int.self, forKey: .splitCount))
            ?? (try? c.decode(Int.self, forKey: .nSplitA))
            ?? (try? c.decode(Int.self, forKey: .splits))
            ?? rawSplitEntries?.count
            ?? 0
        mergeCount = (try? c.decode(Int.self, forKey: .mergeCount))
            ?? (try? c.decode(Int.self, forKey: .nMergeA))
            ?? (try? c.decode(Int.self, forKey: .merges))
            ?? rawMergeEntries?.count
            ?? 0
        missingCount = (try? c.decode(Int.self, forKey: .missingCount))
            ?? (try? c.decode(Int.self, forKey: .nMissingA))
            ?? (try? c.decode(Int.self, forKey: .missing))
            ?? 0
        novelCount = (try? c.decode(Int.self, forKey: .novelCount))
            ?? (try? c.decode(Int.self, forKey: .nNovelB))
            ?? (try? c.decode(Int.self, forKey: .novel))
            ?? 0
        meanStability = try? c.decode(Double.self, forKey: .meanStability)
        medianStability = try? c.decode(Double.self, forKey: .medianStability)

        if c.contains(.topFragileCells),
           let explicitFragile = try? c.decode([SpatialFragileCell].self, forKey: .topFragileCells) {
            topFragileCells = explicitFragile
        } else {
            var synthesized: [SpatialFragileCell] = []
            var seenIDs = Set<UInt32>()
            let fallbackStab = meanStability ?? 0.5
            func overlapReassignedFrac(_ overlaps: [Int]?) -> Double {
                guard let overlaps, overlaps.count >= 2 else { return 0 }
                let total = overlaps.reduce(0, +)
                let primary = overlaps.max() ?? 0
                return total > 0 ? Double(total - primary) / Double(total) : 0
            }
            if let splits = rawSplitEntries {
                for entry in splits {
                    guard let cid = entry.cellA, cid > 0, seenIDs.insert(cid).inserted else { continue }
                    synthesized.append(SpatialFragileCell(
                        cellId: cid,
                        xPx: entry.xPx ?? 0,
                        yPx: entry.yPx ?? 0,
                        matchClass: "split",
                        reassignedFraction: entry.reassignedFraction ?? overlapReassignedFrac(entry.overlapsPx),
                        meanStability: entry.meanStability ?? fallbackStab,
                        transcriptCount: entry.transcriptCount ?? 0
                    ))
                }
            }
            if let merges = rawMergeEntries {
                for entry in merges {
                    guard let cid = entry.cellsA?.first ?? entry.cellB, cid > 0, seenIDs.insert(cid).inserted else { continue }
                    synthesized.append(SpatialFragileCell(
                        cellId: cid,
                        xPx: entry.xPx ?? 0,
                        yPx: entry.yPx ?? 0,
                        matchClass: "merge",
                        reassignedFraction: entry.reassignedFraction ?? overlapReassignedFrac(entry.overlapsPx),
                        meanStability: entry.meanStability ?? fallbackStab,
                        transcriptCount: entry.transcriptCount ?? 0
                    ))
                }
            }
            topFragileCells = synthesized
        }

        perGeneDeltas = (try? c.decode([SpatialGeneDelta].self, forKey: .perGeneDeltas)) ?? []
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(maskAId, forKey: .maskAId)
        try c.encodeIfPresent(maskBId, forKey: .maskBId)
        try c.encode(totalTranscripts, forKey: .totalTranscripts)
        try c.encode(reassignedTranscripts, forKey: .reassignedTranscripts)
        try c.encode(reassignedFraction, forKey: .reassignedFraction)
        try c.encode(matched1to1, forKey: .matched1to1)
        try c.encode(splitCount, forKey: .splitCount)
        try c.encode(mergeCount, forKey: .mergeCount)
        try c.encode(missingCount, forKey: .missingCount)
        try c.encode(novelCount, forKey: .novelCount)
        try c.encodeIfPresent(meanStability, forKey: .meanStability)
        try c.encodeIfPresent(medianStability, forKey: .medianStability)
        try c.encode(topFragileCells, forKey: .topFragileCells)
        try c.encode(perGeneDeltas, forKey: .perGeneDeltas)
    }
}

public struct SpatialPriorityROI: Identifiable, Codable, Sendable, Equatable {
    public let id: String
    public let rank: Int
    /// Bounding box in image pixels: `[x, y, width, height]` per frozen `fieldglass-spatial/v1` schema.
    public let bboxPx: [Double]
    public let bboxUm: [Double]?
    public let uScore: Double
    public let expectedGain: Double?
    public let ambiguity: Double?
    public let reason: String
    public let status: String
    public let cellCount: Int?
    public let reassignedCount: Int?
    public let meanErrorUm: Double?
    public let zConflictCount: Int?

    enum CodingKeys: String, CodingKey {
        case id, rank
        case priorityRank = "priority_rank"
        case bboxPx = "bbox_px"
        case bboxUm = "bbox_um"
        case uScore = "u_score"
        case expectedGain = "expected_gain"
        case expectedGainU = "expected_gain_u"
        case uncertaintyScore = "uncertainty_score"
        case ambiguity
        case ambiguityScore = "ambiguity_score"
        case reason, status
        case cellCount = "cell_count"
        case reassignedCount = "reassigned_count"
        case meanErrorUm = "mean_error_um"
        case zConflictCount = "z_conflict_count"
    }

    public var rectPx: (x: Double, y: Double, width: Double, height: Double) {
        guard bboxPx.count >= 4 else { return (0, 0, 0, 0) }
        return (bboxPx[0], bboxPx[1], max(0, bboxPx[2]), max(0, bboxPx[3]))
    }

    public var centerPx: (x: Double, y: Double) {
        let r = rectPx
        return (r.x + r.width * 0.5, r.y + r.height * 0.5)
    }

    public init(
        id: String,
        rank: Int,
        bboxPx: [Double],
        bboxUm: [Double]? = nil,
        uScore: Double,
        ambiguity: Double? = nil,
        reason: String,
        status: String = "pending",
        cellCount: Int? = nil,
        reassignedCount: Int? = nil,
        meanErrorUm: Double? = nil,
        zConflictCount: Int? = nil,
        expectedGain: Double? = nil
    ) {
        self.id = id
        self.rank = rank
        self.bboxPx = bboxPx
        self.bboxUm = bboxUm
        self.uScore = uScore
        self.expectedGain = expectedGain
        self.ambiguity = ambiguity
        self.reason = reason
        self.status = status
        self.cellCount = cellCount
        self.reassignedCount = reassignedCount
        self.meanErrorUm = meanErrorUm
        self.zConflictCount = zConflictCount
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        rank = (try? c.decode(Int.self, forKey: .rank))
            ?? (try? c.decode(Int.self, forKey: .priorityRank))
            ?? 0
        bboxPx = (try? c.decode([Double].self, forKey: .bboxPx)) ?? []
        bboxUm = try? c.decode([Double].self, forKey: .bboxUm)
        let decodedExpectedGain = try? c.decode(Double.self, forKey: .expectedGain)
        expectedGain = decodedExpectedGain
        uScore = (try? c.decode(Double.self, forKey: .uScore))
            ?? (try? c.decode(Double.self, forKey: .expectedGainU))
            ?? (try? c.decode(Double.self, forKey: .uncertaintyScore))
            ?? decodedExpectedGain
            ?? 0
        ambiguity = (try? c.decode(Double.self, forKey: .ambiguity))
            ?? (try? c.decode(Double.self, forKey: .ambiguityScore))
        reason = (try? c.decode(String.self, forKey: .reason)) ?? ""
        status = (try? c.decode(String.self, forKey: .status)) ?? "pending"
        cellCount = try? c.decode(Int.self, forKey: .cellCount)
        reassignedCount = try? c.decode(Int.self, forKey: .reassignedCount)
        meanErrorUm = try? c.decode(Double.self, forKey: .meanErrorUm)
        zConflictCount = try? c.decode(Int.self, forKey: .zConflictCount)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(rank, forKey: .rank)
        try c.encode(rank, forKey: .priorityRank)
        try c.encode(bboxPx, forKey: .bboxPx)
        try c.encodeIfPresent(bboxUm, forKey: .bboxUm)
        try c.encode(uScore, forKey: .uScore)
        try c.encodeIfPresent(expectedGain, forKey: .expectedGain)
        try c.encodeIfPresent(ambiguity, forKey: .ambiguity)
        try c.encodeIfPresent(ambiguity, forKey: .ambiguityScore)
        try c.encode(reason, forKey: .reason)
        try c.encode(status, forKey: .status)
        try c.encodeIfPresent(cellCount, forKey: .cellCount)
        try c.encodeIfPresent(reassignedCount, forKey: .reassignedCount)
        try c.encodeIfPresent(meanErrorUm, forKey: .meanErrorUm)
        try c.encodeIfPresent(zConflictCount, forKey: .zConflictCount)
    }
}

public enum SpatialAdjudicationVerdict: String, CaseIterable, Codable, Sendable, Equatable, Hashable {
    case genuineCoexpression = "genuine_coexpression"
    case verticalOverlap = "vertical_overlap"
    case segMerge = "seg_merge"
    case segExpansion = "seg_expansion"
    case regError = "reg_error"
    case unresolved = "unresolved"

    public var label: String {
        switch self {
        case .genuineCoexpression: return "Genuine Coexpr."
        case .verticalOverlap: return "Vertical Overlap"
        case .segMerge: return "Seg Merge"
        case .segExpansion: return "Seg Expansion"
        case .regError: return "Reg Error"
        case .unresolved: return "Unresolved"
        }
    }
}

public struct SpatialAdjudicationRecord: Identifiable, Codable, Sendable, Equatable {
    public let id: String
    public let timestamp: String
    public let roiId: String?
    public let cellIdA: UInt32?
    public let cellIdB: UInt32?
    public let xPx: Double?
    public let yPx: Double?
    public let verdict: SpatialAdjudicationVerdict
    public let note: String?
    public let reviewer: String?

    enum CodingKeys: String, CodingKey {
        case id, timestamp
        case roiId = "roi_id"
        case cellA = "cell_a"
        case cellB = "cell_b"
        case cellIdA = "cell_id_a"
        case cellIdB = "cell_id_b"
        case xPx = "x_px"
        case yPx = "y_px"
        case verdict, note, reviewer, source
    }

    public init(
        id: String = UUID().uuidString,
        timestamp: String = ISO8601DateFormatter().string(from: Date()),
        roiId: String? = nil,
        cellIdA: UInt32? = nil,
        cellIdB: UInt32? = nil,
        xPx: Double? = nil,
        yPx: Double? = nil,
        verdict: SpatialAdjudicationVerdict,
        note: String? = nil,
        reviewer: String? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.roiId = roiId
        self.cellIdA = cellIdA
        self.cellIdB = cellIdB
        self.xPx = xPx
        self.yPx = yPx
        self.verdict = verdict
        self.note = note
        self.reviewer = reviewer
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(String.self, forKey: .id)) ?? UUID().uuidString
        timestamp = (try? c.decode(String.self, forKey: .timestamp)) ?? ""
        roiId = try? c.decodeIfPresent(String.self, forKey: .roiId)
        cellIdA = (try? c.decodeIfPresent(UInt32.self, forKey: .cellA))
            ?? (try? c.decodeIfPresent(UInt32.self, forKey: .cellIdA))
        cellIdB = (try? c.decodeIfPresent(UInt32.self, forKey: .cellB))
            ?? (try? c.decodeIfPresent(UInt32.self, forKey: .cellIdB))
        xPx = try? c.decodeIfPresent(Double.self, forKey: .xPx)
        yPx = try? c.decodeIfPresent(Double.self, forKey: .yPx)
        verdict = try c.decode(SpatialAdjudicationVerdict.self, forKey: .verdict)
        note = try? c.decodeIfPresent(String.self, forKey: .note)
        let decodedReviewer = try? c.decodeIfPresent(String.self, forKey: .reviewer)
        reviewer = (decodedReviewer?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? decodedReviewer
            : "scientist"
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(timestamp, forKey: .timestamp)
        try c.encodeIfPresent(roiId, forKey: .roiId)
        try c.encodeIfPresent(cellIdA, forKey: .cellA)
        try c.encodeIfPresent(cellIdB, forKey: .cellB)
        try c.encodeIfPresent(xPx, forKey: .xPx)
        try c.encodeIfPresent(yPx, forKey: .yPx)
        try c.encode(verdict, forKey: .verdict)
        try c.encode(note ?? "", forKey: .note)
        let effectiveReviewer = (reviewer?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? reviewer!
            : "scientist"
        try c.encode(effectiveReviewer, forKey: .reviewer)
        try c.encode("fieldglass", forKey: .source)
    }
}

public struct SpatialBundle: Sendable {
    public let bundleURL: URL
    public let manifest: SpatialManifest
    public let primaryImageURL: URL?
    public let partnerImageURL: URL?
    public let registrationURL: URL
    public var registration: SpatialRegistrationReport?
    public let bigWarpLandmarksURL: URL
    public var bigWarpLandmarks: [BigWarpLandmark]
    public let errorMap: SpatialErrorMap?
    public let maskDescriptors: [SpatialMaskDescriptor]
    public let maskA: MaskPlane?
    public let maskB: MaskPlane?
    public let maskAId: String?
    public let maskBId: String?
    public let maskDiff: SpatialMaskDiffSummary?
    public let genes: [SpatialGeneDescriptor]
    public let points: SpatialMappedPoints?
    public let priorityROIs: [SpatialPriorityROI]
    public let adjudicationsURL: URL
    public var adjudications: [SpatialAdjudicationRecord]
    public let stitchingMetadataURL: URL?

    public var geneByID: [UInt16: SpatialGeneDescriptor] {
        Dictionary(uniqueKeysWithValues: genes.map { ($0.id, $0) })
    }

    public init(
        bundleURL: URL,
        manifest: SpatialManifest,
        primaryImageURL: URL?,
        partnerImageURL: URL?,
        registration: SpatialRegistrationReport?,
        errorMap: SpatialErrorMap?,
        maskDescriptors: [SpatialMaskDescriptor],
        maskA: MaskPlane?,
        maskB: MaskPlane?,
        maskAId: String?,
        maskBId: String?,
        maskDiff: SpatialMaskDiffSummary?,
        genes: [SpatialGeneDescriptor],
        points: SpatialMappedPoints?,
        priorityROIs: [SpatialPriorityROI],
        adjudicationsURL: URL,
        adjudications: [SpatialAdjudicationRecord],
        registrationURL: URL? = nil,
        bigWarpLandmarksURL: URL? = nil,
        bigWarpLandmarks: [BigWarpLandmark] = [],
        stitchingMetadataURL: URL? = nil
    ) {
        self.bundleURL = bundleURL
        self.manifest = manifest
        self.primaryImageURL = primaryImageURL
        self.partnerImageURL = partnerImageURL
        self.registrationURL = registrationURL ?? bundleURL.appendingPathComponent("registration.json")
        self.registration = registration
        self.bigWarpLandmarksURL = bigWarpLandmarksURL ?? bundleURL.appendingPathComponent("bigwarp_landmarks.csv")
        self.bigWarpLandmarks = bigWarpLandmarks
        self.errorMap = errorMap
        self.maskDescriptors = maskDescriptors
        self.maskA = maskA
        self.maskB = maskB
        self.maskAId = maskAId
        self.maskBId = maskBId
        self.maskDiff = maskDiff
        self.genes = genes
        self.points = points
        self.priorityROIs = priorityROIs
        self.adjudicationsURL = adjudicationsURL
        self.adjudications = adjudications
        self.stitchingMetadataURL = stitchingMetadataURL
    }
}

// MARK: - SpatialCompanionLoader

public enum SpatialCompanionLoader {
    /// Returns true if `url` is a `.fgspatial` directory or a directory containing a `fieldglass-spatial/v1` `manifest.json`.
    public static func isSpatialBundle(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
            return false
        }
        let manifestURL = url.appendingPathComponent("manifest.json")
        guard FileManager.default.fileExists(atPath: manifestURL.path) else { return false }
        if url.pathExtension.lowercased() == "fgspatial" { return true }
        guard let data = try? Data(contentsOf: manifestURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let schema = json["schema"] as? String else { return false }
        return schema == SpatialManifest.expectedSchema
    }

    /// Loads an entire `fieldglass-spatial/v1` companion bundle with zero-copy `mmap` for `points.fgpts`.
    public static func loadBundle(at bundleURL: URL) throws -> SpatialBundle {
        let manifestURL = bundleURL.appendingPathComponent("manifest.json")
        let manifestData: Data
        do {
            manifestData = try Data(contentsOf: manifestURL)
        } catch {
            throw FieldglassError.fileUnreadable(manifestURL, error.localizedDescription)
        }
        let decoder = JSONDecoder()
        let manifest: SpatialManifest
        do {
            manifest = try decoder.decode(SpatialManifest.self, from: manifestData)
        } catch {
            throw FieldglassError.invalidTIFFHeader(manifestURL, "Invalid spatial manifest.json: \(error.localizedDescription)")
        }
        guard manifest.schema == SpatialManifest.expectedSchema else {
            throw FieldglassError.unsupportedTIFFFormat(
                manifestURL,
                "Unsupported spatial bundle schema '\(manifest.schema)' (expected '\(SpatialManifest.expectedSchema)')."
            )
        }

        let primaryURL = manifest.primaryImage.flatMap { resolveRelative($0, in: bundleURL) }
        let partnerURL = manifest.partnerImage.flatMap { resolveRelative($0, in: bundleURL) }

        let regURL = try resolveContainedWritablePath(
            manifest.registrationPath,
            defaultRelative: "registration.json",
            fieldName: "registration_path",
            in: bundleURL
        )
        let registration: SpatialRegistrationReport?
        if FileManager.default.fileExists(atPath: regURL.path),
           let regData = try? Data(contentsOf: regURL) {
            registration = try? decoder.decode(SpatialRegistrationReport.self, from: regData)
        } else {
            registration = nil
        }

        let rawBWPath: String? = {
            if let m = manifest.bigwarpLandmarksPath?.trimmingCharacters(in: .whitespacesAndNewlines), !m.isEmpty {
                return m
            }
            if let r = registration?.bigwarpLandmarksPath?.trimmingCharacters(in: .whitespacesAndNewlines), !r.isEmpty {
                return r
            }
            return nil
        }()
        let bwURL = try resolveContainedWritablePath(
            rawBWPath,
            defaultRelative: "bigwarp_landmarks.csv",
            fieldName: "bigwarp_landmarks_path",
            in: bundleURL
        )
        let bigWarpLandmarks: [BigWarpLandmark]
        if FileManager.default.fileExists(atPath: bwURL.path) {
            bigWarpLandmarks = (try? BigWarpCSV.load(from: bwURL)) ?? []
        } else {
            bigWarpLandmarks = []
        }

        var errorMap: SpatialErrorMap?
        let errRelPath = registration?.errorMapPath ?? "registration_error_um.f32bin"
        if let errURL = resolveRelative(errRelPath, in: bundleURL),
           FileManager.default.fileExists(atPath: errURL.path),
           let ew = registration?.errorMapWidth, let eh = registration?.errorMapHeight, ew > 0, eh > 0 {
            errorMap = try? loadErrorMap(at: errURL, width: ew, height: eh)
        }

        let maskAId = manifest.defaultMaskA ?? manifest.masks.first?.id
        let maskBId = manifest.defaultMaskB ?? (manifest.masks.count > 1 ? manifest.masks[1].id : nil)
        let maskA: MaskPlane?
        if let maskAId, let desc = manifest.masks.first(where: { $0.id == maskAId }) {
            maskA = try? loadMask(desc, bundleURL: bundleURL, fallbackWidth: manifest.widthPx, fallbackHeight: manifest.heightPx)
        } else {
            maskA = nil
        }
        let maskB: MaskPlane?
        if let maskBId, let desc = manifest.masks.first(where: { $0.id == maskBId }) {
            maskB = try? loadMask(desc, bundleURL: bundleURL, fallbackWidth: manifest.widthPx, fallbackHeight: manifest.heightPx)
        } else {
            maskB = nil
        }

        let diffURL = resolveRelative(manifest.maskDiffPath ?? "masks/mask_diff_summary.json", in: bundleURL)
        let maskDiff: SpatialMaskDiffSummary?
        if let diffURL, FileManager.default.fileExists(atPath: diffURL.path),
           let d = try? Data(contentsOf: diffURL) {
            maskDiff = try? decoder.decode(SpatialMaskDiffSummary.self, from: d)
        } else {
            maskDiff = nil
        }

        let genesURL = resolveRelative(manifest.genesPath ?? "transcripts/genes.json", in: bundleURL)
        let genes: [SpatialGeneDescriptor]
        if let genesURL, FileManager.default.fileExists(atPath: genesURL.path) {
            genes = (try? loadGenes(from: genesURL)) ?? []
        } else {
            genes = []
        }

        let pointsURL = resolveRelative(manifest.pointsPath ?? "transcripts/points.fgpts", in: bundleURL)
        let points: SpatialMappedPoints?
        if let pointsURL, FileManager.default.fileExists(atPath: pointsURL.path) {
            points = try loadMappedPoints(at: pointsURL)
        } else {
            points = nil
        }

        let roisURL = resolveRelative(manifest.priorityROIsPath ?? "priority_rois.json", in: bundleURL)
        let rois: [SpatialPriorityROI]
        if let roisURL, FileManager.default.fileExists(atPath: roisURL.path) {
            rois = (try? loadPriorityROIs(from: roisURL)) ?? []
        } else {
            rois = []
        }

        let adjURL = try resolveContainedWritablePath(
            manifest.adjudicationsPath,
            defaultRelative: "adjudications.jsonl",
            fieldName: "adjudications_path",
            in: bundleURL
        )
        let adjudications = (try? loadAdjudications(from: adjURL)) ?? []
        let stitchURL = manifest.stitchingMetadataPath.flatMap { resolveRelative($0, in: bundleURL) }

        return SpatialBundle(
            bundleURL: bundleURL,
            manifest: manifest,
            primaryImageURL: primaryURL,
            partnerImageURL: partnerURL,
            registration: registration,
            errorMap: errorMap,
            maskDescriptors: manifest.masks,
            maskA: maskA,
            maskB: maskB,
            maskAId: maskAId,
            maskBId: maskBId,
            maskDiff: maskDiff,
            genes: genes,
            points: points,
            priorityROIs: rois,
            adjudicationsURL: adjURL,
            adjudications: adjudications,
            registrationURL: regURL,
            bigWarpLandmarksURL: bwURL,
            bigWarpLandmarks: bigWarpLandmarks,
            stitchingMetadataURL: stitchURL
        )
    }

    /// Loads all channels of a multi-channel `images/partner.tif` (e.g., 4-channel registered Dragonfly
    /// 405 DAPI / 488 γH2AX / 561 PML / 637 ALT-FISH) and applies optional manifest channel labels,
    /// wavelengths, accurate fluorophore tints, and `manifest.pixelSizeUm` calibration.
    public static func loadPartnerChannels(at url: URL, manifest: SpatialManifest? = nil) throws -> ChannelBundle {
        let loaded = try ChannelLoader.load(urls: [url], includeDIPSContext: false)
        let updatedChannels = applyManifestChannelMetadata(
            loaded.channels,
            names: manifest?.partnerChannels,
            wavelengths: manifest?.partnerWavelengthsNm,
            singleChannelFallbackLabel: manifest?.partnerLabel
        )
        return applyingCalibration(loaded, channels: updatedChannels, manifest: manifest)
    }

    /// Loads all channels of `images/primary.tif` and applies optional manifest primary channel labels,
    /// wavelengths, accurate fluorophore tints, and `manifest.pixelSizeUm` calibration.
    public static func loadPrimaryChannels(at url: URL, manifest: SpatialManifest? = nil) throws -> ChannelBundle {
        let loaded = try ChannelLoader.load(urls: [url], includeDIPSContext: true)
        let updatedChannels = applyManifestChannelMetadata(
            loaded.channels,
            names: manifest?.primaryChannels,
            wavelengths: manifest?.primaryWavelengthsNm,
            singleChannelFallbackLabel: manifest?.primaryLabel
        )
        return applyingCalibration(loaded, channels: updatedChannels, manifest: manifest)
    }

    /// Accurate fluorophore tint lookup (`DAPI`/405 -> `.blue`, 488 -> `.green`, 561/568 -> `.orange`,
    /// 637/647 -> `.magenta`, far-red -> `.cyan`) so DAPI never renders green.
    public static func fluorophoreTint(label: String?, wavelengthNm: Int?, fallbackIndex: Int) -> ChannelTint {
        if let nm = wavelengthNm {
            switch nm {
            case 350...449: return .blue
            case 450...529: return .green
            case 530...609: return .orange
            case 610...679: return .magenta
            case 680...850: return .cyan
            default: break
            }
        }
        let lower = (label ?? "").lowercased()
        if lower.contains("dapi") || lower.contains("hoechst") || lower.contains("nucle") || lower.contains("405") {
            return .blue
        }
        if lower.contains("488") || lower.contains("gfp") || lower.contains("fitc") || lower.contains("h2ax") || lower.contains("atp1a1") || lower.contains("cad") {
            return .green
        }
        if lower.contains("561") || lower.contains("568") || lower.contains("594") || lower.contains("pml") || lower.contains("cy3") || lower.contains("tritc") || lower.contains("18s") {
            return .orange
        }
        if lower.contains("637") || lower.contains("647") || lower.contains("640") || lower.contains("fish") || lower.contains("alt") || lower.contains("cy5") || lower.contains("sma") || lower.contains("vim") {
            return .magenta
        }
        let ordered: [ChannelTint] = [.blue, .green, .orange, .magenta, .cyan, .yellow]
        return ordered[max(0, fallbackIndex) % ordered.count]
    }

    private static func applyingCalibration(
        _ loaded: ChannelBundle,
        channels: [LoadedChannel],
        manifest: SpatialManifest?
    ) -> ChannelBundle {
        let baseFallbackPx = (manifest?.pixelSizeUm ?? 0) > 0 ? manifest?.pixelSizeUm : nil
        let scaleX: Double = {
            if let origW = loaded.originalWidth, origW > 0, loaded.width > 0 {
                return Double(origW) / Double(loaded.width)
            }
            return Double(max(1, loaded.overviewDownsampleFactor))
        }()
        let scaleY: Double = {
            if let origH = loaded.originalHeight, origH > 0, loaded.height > 0 {
                return Double(origH) / Double(loaded.height)
            }
            return scaleX
        }()
        let fallbackPxX = baseFallbackPx.map { $0 * scaleX }
        let fallbackPxY = baseFallbackPx.map { $0 * scaleY }
        return ChannelBundle(
            title: loaded.title,
            sourceDirectory: loaded.sourceDirectory,
            width: loaded.width,
            height: loaded.height,
            channels: channels,
            isStandardRGB: loaded.isStandardRGB,
            physicalSizeXUm: loaded.physicalSizeXUm ?? fallbackPxX,
            physicalSizeYUm: loaded.physicalSizeYUm ?? fallbackPxY,
            fileFormat: loaded.fileFormat,
            isLabelMask: loaded.isLabelMask,
            maskURL: loaded.maskURL,
            maskPlane: loaded.maskPlane,
            maskPlane32: loaded.maskPlane32,
            maskCellCount: loaded.maskCellCount,
            stackDimensions: loaded.stackDimensions,
            sourceURLs: loaded.sourceURLs,
            dipsStages: loaded.dipsStages,
            dipsInfo: loaded.dipsInfo,
            dipsOverview: loaded.dipsOverview,
            stitchOverlay: loaded.stitchOverlay,
            cellTable: loaded.cellTable,
            spotiflow: loaded.spotiflow,
            spotiflowRuns: loaded.spotiflowRuns,
            overviewDownsampleFactor: loaded.overviewDownsampleFactor,
            originalWidth: loaded.originalWidth,
            originalHeight: loaded.originalHeight
        )
    }

    private static func applyManifestChannelMetadata(
        _ channels: [LoadedChannel],
        names: [String]?,
        wavelengths: [Int]?,
        singleChannelFallbackLabel: String?
    ) -> [LoadedChannel] {
        var used = Set<ChannelTint>()
        return channels.enumerated().map { idx, ch in
            let explicitName = (names != nil && idx < names!.count)
                ? names![idx].trimmingCharacters(in: .whitespacesAndNewlines)
                : nil
            let fallbackName: String? = (channels.count == 1)
                ? singleChannelFallbackLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
                : nil
            let chosenName = (explicitName?.isEmpty == false) ? explicitName : ((fallbackName?.isEmpty == false) ? fallbackName : nil)
            let nm: Int? = {
                if let list = wavelengths, idx < list.count, list[idx] > 0 { return list[idx] }
                if let chosenName, let parsed = ChannelLoader.parseWavelengthNm(from: chosenName) { return parsed }
                return ch.wavelengthNm
            }()
            let label: String
            if let chosenName {
                label = chosenName
            } else if let nm {
                label = "\(nm) nm"
            } else {
                label = ch.label
            }
            var display = ch.display
            if ch.plane.metadata.omeColorRGBA == nil {
                var tint = fluorophoreTint(label: label, wavelengthNm: nm, fallbackIndex: idx)
                if used.contains(tint) {
                    let ordered: [ChannelTint] = [.blue, .green, .orange, .magenta, .cyan, .yellow, .gray]
                    tint = ordered.first { !used.contains($0) } ?? tint
                }
                used.insert(tint)
                display.tint = tint
            }
            return LoadedChannel(
                id: ch.id,
                index: ch.index,
                label: label,
                wavelengthNm: nm,
                plane: ch.plane,
                stats: ch.stats,
                rawSiblingURL: ch.rawSiblingURL,
                rawPlane: ch.rawPlane,
                display: display
            )
        }
    }

    /// Saves Fiji BigWarp landmarks to `bigwarp_landmarks.csv` inside the bundle.
    public static func saveBigWarpLandmarks(_ landmarks: [BigWarpLandmark], to url: URL) throws {
        try BigWarpCSV.save(landmarks, to: url)
    }

    /// Persists `manual_nudge` into `registration.json` without discarding any existing registration keys.
    public static func saveManualNudge(_ nudge: SpatialManualNudge, toRegistrationURL url: URL) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var obj: [String: Any] = [:]
        if FileManager.default.fileExists(atPath: url.path),
           let existing = try? Data(contentsOf: url),
           let parsed = try? JSONSerialization.jsonObject(with: existing) as? [String: Any] {
            obj = parsed
        }
        obj["manual_nudge"] = [
            "dx_px": nudge.dxPx,
            "dy_px": nudge.dyPx,
            "dtheta_deg": nudge.dthetaDeg,
            "dscale": nudge.dscale,
            "flip_x": nudge.flipX,
            "flip_y": nudge.flipY,
        ]
        let outData = try JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys])
        try outData.write(to: url, options: .atomic)
    }

    public static func loadMask(
        _ descriptor: SpatialMaskDescriptor,
        bundleURL: URL,
        fallbackWidth: Int = 0,
        fallbackHeight: Int = 0
    ) throws -> MaskPlane {
        guard let url = resolveRelative(descriptor.path, in: bundleURL) else {
            throw FieldglassError.fileUnreadable(bundleURL, "Invalid mask path '\(descriptor.path)'.")
        }
        let w = descriptor.width > 0 ? descriptor.width : fallbackWidth
        let h = descriptor.height > 0 ? descriptor.height : fallbackHeight
        return try MaskReader.read(url: url, expectedWidth: w > 0 ? w : nil, expectedHeight: h > 0 ? h : nil)
    }

    /// Loads `registration_error_um.f32bin` (raw packed little-endian float32 grid).
    public static func loadErrorMap(at url: URL, width: Int, height: Int) throws -> SpatialErrorMap {
        guard width > 0, height > 0, width <= Int.max / 4 / height else {
            throw FieldglassError.fileUnreadable(url, "Invalid error map dimensions \(width)×\(height).")
        }
        let expectedBytes = width * height * 4
        let data: Data
        do {
            data = try Data(contentsOf: url, options: .mappedIfSafe)
        } catch {
            throw FieldglassError.fileUnreadable(url, error.localizedDescription)
        }
        guard data.count == expectedBytes else {
            throw FieldglassError.truncatedTIFFData(
                url,
                "Expected \(expectedBytes) bytes (\(width)×\(height)×4) in error map, found \(data.count)."
            )
        }
        let count = width * height
        let values = [Float](unsafeUninitializedCapacity: count) { out, initialized in
            data.withUnsafeBytes { raw in
                let base = raw.baseAddress!
                for i in 0..<count {
                    let bits = UInt32(littleEndian: base.loadUnaligned(fromByteOffset: i * 4, as: UInt32.self))
                    out[i] = Float(bitPattern: bits)
                }
            }
            initialized = count
        }
        return SpatialErrorMap(url: url, width: width, height: height, valuesUm: values)
    }

    /// Memory-maps `transcripts/points.fgpts` with zero-copy `.mappedIfSafe` and validates the 32-byte `FGPTS001` header.
    public static func loadMappedPoints(at url: URL) throws -> SpatialMappedPoints {
        let data: Data
        do {
            data = try Data(contentsOf: url, options: .mappedIfSafe)
        } catch {
            throw FieldglassError.fileUnreadable(url, error.localizedDescription)
        }
        guard data.count >= SpatialMappedPoints.headerSize else {
            throw FieldglassError.truncatedTIFFData(url, "points.fgpts shorter than 32-byte FGPTS001 header.")
        }
        let (magicOK, version, recordSize, pointCount64) = data.withUnsafeBytes { raw -> (Bool, UInt32, UInt32, UInt64) in
            let base = raw.baseAddress!
            var ok = true
            for (i, b) in SpatialMappedPoints.magicBytes.enumerated() {
                if base.load(fromByteOffset: i, as: UInt8.self) != b { ok = false; break }
            }
            let ver = UInt32(littleEndian: base.loadUnaligned(fromByteOffset: 8, as: UInt32.self))
            let rec = UInt32(littleEndian: base.loadUnaligned(fromByteOffset: 12, as: UInt32.self))
            let cnt = UInt64(littleEndian: base.loadUnaligned(fromByteOffset: 16, as: UInt64.self))
            return (ok, ver, rec, cnt)
        }
        guard magicOK else {
            throw FieldglassError.invalidTIFFHeader(url, "Invalid points.fgpts magic header (expected FGPTS001).")
        }
        guard version == SpatialMappedPoints.expectedVersion else {
            throw FieldglassError.unsupportedTIFFFormat(url, "Unsupported points.fgpts version \(version) (expected 1).")
        }
        guard recordSize == UInt32(SpatialMappedPoints.recordSize) else {
            throw FieldglassError.unsupportedTIFFFormat(url, "Unexpected points.fgpts record_size \(recordSize) (expected 32).")
        }
        guard pointCount64 <= UInt64(Int.max / SpatialMappedPoints.recordSize) else {
            throw FieldglassError.invalidTIFFHeader(url, "points.fgpts point_count overflows address space.")
        }
        let pointCount = Int(pointCount64)
        let requiredBytes = SpatialMappedPoints.headerSize + pointCount * SpatialMappedPoints.recordSize
        guard data.count >= requiredBytes else {
            throw FieldglassError.truncatedTIFFData(
                url,
                "points.fgpts truncated: expected \(requiredBytes) bytes for \(pointCount) records, got \(data.count)."
            )
        }
        return SpatialMappedPoints(url: url, pointCount: pointCount, mappedData: data)
    }

    /// Loads `genes.json` accepting either a top-level JSON array or `{"genes": [...]}`.
    public static func loadGenes(from url: URL) throws -> [SpatialGeneDescriptor] {
        let data = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        if let arr = try? decoder.decode([SpatialGeneDescriptor].self, from: data) {
            return arr
        }
        struct GenesWrapper: Decodable { let genes: [SpatialGeneDescriptor] }
        return try decoder.decode(GenesWrapper.self, from: data).genes
    }

    /// Loads `priority_rois.json` accepting either a top-level array or `{"rois": [...]}` / `{"priority_rois": [...]}`.
    public static func loadPriorityROIs(from url: URL) throws -> [SpatialPriorityROI] {
        let data = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        if let arr = try? decoder.decode([SpatialPriorityROI].self, from: data) {
            return arr.sorted { $0.rank < $1.rank }
        }
        struct Wrapper: Decodable {
            let rois: [SpatialPriorityROI]?
            let priority_rois: [SpatialPriorityROI]?
        }
        let w = try decoder.decode(Wrapper.self, from: data)
        return (w.rois ?? w.priority_rois ?? []).sorted { $0.rank < $1.rank }
    }

    /// Atomically appends a single NDJSON verdict line to `adjudications.jsonl` (`O_APPEND` + `fsync`).
    /// Never truncates or rewrites existing review records.
    public static func appendAdjudication(_ record: SpatialAdjudicationRecord, to url: URL) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var lineData = try encoder.encode(record)
        lineData.append(0x0A) // '\n'

        #if canImport(Darwin)
        let fd = Darwin.open(url.path, O_WRONLY | O_CREAT | O_APPEND, mode_t(0o644))
        #else
        let fd = Glibc.open(url.path, O_WRONLY | O_CREAT | O_APPEND, mode_t(0o644))
        #endif
        guard fd >= 0 else {
            throw FieldglassError.exportFailed("Could not open \(url.lastPathComponent) for append (errno \(errno)).")
        }
        defer {
            #if canImport(Darwin)
            _ = Darwin.close(fd)
            #else
            _ = Glibc.close(fd)
            #endif
        }
        try lineData.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < raw.count {
                #if canImport(Darwin)
                let n = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                #else
                let n = Glibc.write(fd, base.advanced(by: written), raw.count - written)
                #endif
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else {
                    throw FieldglassError.exportFailed("Failed appending adjudication to \(url.lastPathComponent) (errno \(errno)).")
                }
                written += n
            }
        }
        #if canImport(Darwin)
        _ = Darwin.fsync(fd)
        #else
        _ = Glibc.fsync(fd)
        #endif
    }

    /// Loads all review verdicts from an append-only `adjudications.jsonl` file.
    public static func loadAdjudications(from url: URL) throws -> [SpatialAdjudicationRecord] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let text = try String(contentsOf: url, encoding: .utf8)
        let decoder = JSONDecoder()
        var records: [SpatialAdjudicationRecord] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let lineData = trimmed.data(using: .utf8) else { continue }
            if let rec = try? decoder.decode(SpatialAdjudicationRecord.self, from: lineData) {
                records.append(rec)
            }
        }
        return records
    }

    /// Exports ranked priority ROIs and latest adjudication verdicts as a microscope stage-list CSV.
    public static func exportStageListCSV(
        rois: [SpatialPriorityROI],
        adjudications: [SpatialAdjudicationRecord],
        pixelSizeUm: Double
    ) -> String {
        var latestByROI: [String: SpatialAdjudicationRecord] = [:]
        for rec in adjudications {
            if let rid = rec.roiId { latestByROI[rid] = rec }
        }
        var lines = [
            "rank,roi_id,center_x_px,center_y_px,width_px,height_px,center_x_um,center_y_um,width_um,height_um,u_score,ambiguity,reason,status,verdict,note"
        ]
        for roi in rois.sorted(by: { $0.rank < $1.rank }) {
            let r = roi.rectPx
            let cx = r.x + r.width * 0.5
            let cy = r.y + r.height * 0.5
            let cxUm: Double
            let cyUm: Double
            let wUm: Double
            let hUm: Double
            if let um = roi.bboxUm, um.count >= 4 {
                wUm = max(0, um[2])
                hUm = max(0, um[3])
                cxUm = um[0] + wUm * 0.5
                cyUm = um[1] + hUm * 0.5
            } else {
                cxUm = cx * pixelSizeUm
                cyUm = cy * pixelSizeUm
                wUm = r.width * pixelSizeUm
                hUm = r.height * pixelSizeUm
            }
            let latest = latestByROI[roi.id]
            let escReason = csvEscape(roi.reason)
            let escNote = csvEscape(latest?.note ?? "")
            let verdict = latest?.verdict.rawValue ?? ""
            let ambStr = roi.ambiguity.map { String(format: "%.4f", $0) } ?? ""
            lines.append(String(
                format: "%d,%@,%.2f,%.2f,%.2f,%.2f,%.3f,%.3f,%.3f,%.3f,%.5f,%@,%@,%@,%@,%@",
                roi.rank, csvEscape(roi.id), cx, cy, r.width, r.height,
                cxUm, cyUm, wUm, hUm, roi.uScore, ambStr, escReason,
                csvEscape(latest != nil ? "adjudicated" : roi.status), verdict, escNote
            ))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Exports ranked priority ROIs and adjudication verdicts as JSON for automated stage controllers.
    public static func exportStageListJSON(
        rois: [SpatialPriorityROI],
        adjudications: [SpatialAdjudicationRecord],
        studyName: String,
        pixelSizeUm: Double
    ) throws -> Data {
        struct StageExportPayload: Encodable {
            let schema: String
            let study_name: String
            let pixel_size_um: Double
            let exported_at: String
            let rois: [SpatialPriorityROI]
            let adjudications: [SpatialAdjudicationRecord]
        }
        let payload = StageExportPayload(
            schema: SpatialManifest.expectedSchema,
            study_name: studyName,
            pixel_size_um: pixelSizeUm,
            exported_at: ISO8601DateFormatter().string(from: Date()),
            rois: rois.sorted { $0.rank < $1.rank },
            adjudications: adjudications
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(payload)
    }

    public static func resolveRelative(_ path: String, in bundleURL: URL) -> URL? {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("/") {
            return URL(fileURLWithPath: trimmed).standardizedFileURL
        }
        let candidate = bundleURL.appendingPathComponent(trimmed).standardizedFileURL
        let rawRoot = canonicalPathResolvingAncestors(bundleURL)
        let bundleRootPath = rawRoot.count > 1 && rawRoot.hasSuffix("/") ? String(rawRoot.dropLast()) : rawRoot
        let rootPrefix = bundleRootPath == "/" ? "/" : (bundleRootPath + "/")
        let canonicalTarget = canonicalPathResolvingAncestors(candidate)
        guard canonicalTarget == bundleRootPath || canonicalTarget.hasPrefix(rootPrefix) else {
            return nil
        }
        return candidate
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

    private static func resolveContainedWritablePath(
        _ rawPath: String?,
        defaultRelative: String,
        fieldName: String,
        in bundleURL: URL
    ) throws -> URL {
        let rawRoot = canonicalPathResolvingAncestors(bundleURL)
        let bundleRootPath = rawRoot.count > 1 && rawRoot.hasSuffix("/") ? String(rawRoot.dropLast()) : rawRoot
        let rootPrefix = bundleRootPath == "/" ? "/" : (bundleRootPath + "/")

        let trimmed = rawPath?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let effectiveRel = trimmed.isEmpty ? defaultRelative : trimmed
        guard let resolved = resolveRelative(effectiveRel, in: bundleURL) else {
            throw FieldglassError.fileUnreadable(
                bundleURL,
                "Invalid writable bundle path '\(effectiveRel)' for '\(fieldName)'."
            )
        }
        let canonicalTarget = canonicalPathResolvingAncestors(resolved)
        guard canonicalTarget.hasPrefix(rootPrefix) else {
            throw FieldglassError.fileUnreadable(
                bundleURL,
                "Writable bundle path '\(effectiveRel)' for '\(fieldName)' escapes spatial bundle root."
            )
        }
        return URL(fileURLWithPath: canonicalTarget).standardizedFileURL
    }

    private static func csvEscape(_ text: String) -> String {
        if text.contains(",") || text.contains("\"") || text.contains("\n") {
            return "\"" + text.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        return text
    }
}
