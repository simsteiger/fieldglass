import CoreGraphics
import Foundation

/// Only immutable metadata crosses the HDF5 queue. Time and channel numbers
/// need not start at zero or be contiguous.
public struct IMSIndex: Sendable {
    public let url: URL
    public let width, height, sizeZ: Int
    public let summary: DIPSMetadataSummary
    public var sizeC: Int { channels.count }
    public var sizeT: Int { times.count }
    public var spacingZUm: Double? { summary.resolutionZUm }
    public var physicalSizeXUm: Double? { summary.resolutionXUm }
    public var physicalSizeYUm: Double? { summary.resolutionYUm }
    public var channelNames: [String?] { channels.map(\.name) }

    struct Channel: Sendable {
        let number: Int
        let name: String?
        let excitation, emission: Int?
        let color: UInt32?
        let colorRange: [Double]
    }
    let times: [Int]
    let channels: [Channel]
    let resolutionLevel: Int
    var rootPath: String { "/DataSet/ResolutionLevel \(resolutionLevel)" }
}

/// Raw 3D subvolume data returned by `IMSReader.readSubvolumeRaw` without per-subvolume Float32 rescaling.
public enum IMSSubvolumeData: Sendable {
    case uint16([UInt16], calibration: IntensityCalibration)
    case float32([Float])
}

public enum IMSReader {
    private static let cache = StackIndexCache<IMSIndex>()
    static func invalidateCache() { cache.clear() }

    private static func intensityCalibration(bits: Int, range: ClosedRange<Float>?) -> IntensityCalibration {
        if bits == 32 {
            if let range {
                let lo = Double(range.lowerBound)
                let hi = Double(range.upperBound)
                let span = hi - lo
                return IntensityCalibration(
                    scale: span > 0 ? span / 65535.0 : 0.0,
                    offset: lo,
                    sourceType: "float32"
                )
            }
            return IntensityCalibration(scale: 0.0, offset: 0.0, sourceType: "float32")
        } else if bits == 8 {
            return IntensityCalibration(scale: 1.0 / 257.0, offset: 0.0, sourceType: "uint8")
        }
        return .identity
    }

    private static func lowestResolutionLevel(_ h: HDF5Bindings, file: HDF5Bindings.ID) -> Int? {
        h.indices(file, path: "/DataSet", prefix: "ResolutionLevel ").first
    }

    private static func logicalExtent(_ h: HDF5Bindings, group: HDF5Bindings.ID, axis: String, stored: Int) -> Int {
        guard stored > 0 else { return 1 }
        if group >= 0,
           let text = h.attribute(group, "ImageSize" + axis),
           let n = Int(text), n > 0, n <= stored {
            return n
        }
        return stored
    }

    private static func downsamplePlaneUInt16(
        _ pixels: [UInt16],
        srcW: Int,
        srcH: Int,
        dstW: Int,
        dstH: Int
    ) -> [UInt16] {
        guard srcW > 0, srcH > 0, dstW > 0, dstH > 0, pixels.count >= srcW * srcH else { return pixels }
        return [UInt16](unsafeUninitializedCapacity: dstW * dstH) { dst, initialized in
            pixels.withUnsafeBufferPointer { src in
                guard let sBase = src.baseAddress, let dBase = dst.baseAddress else { return }
                for dy in 0..<dstH {
                    let sy0 = dy * srcH / dstH
                    let sy1 = min(srcH, max(sy0 + 1, (dy + 1) * srcH / dstH))
                    let dRow = dy * dstW
                    for dx in 0..<dstW {
                        let sx0 = dx * srcW / dstW
                        let sx1 = min(srcW, max(sx0 + 1, (dx + 1) * srcW / dstW))
                        var sum = 0
                        var cnt = 0
                        for sy in sy0..<sy1 {
                            let sRow = sy * srcW
                            for sx in sx0..<sx1 {
                                sum &+= Int(sBase[sRow + sx])
                                cnt &+= 1
                            }
                        }
                        dBase[dRow + dx] = UInt16(clamping: (sum + (cnt >> 1)) / max(1, cnt))
                    }
                }
                initialized = dstW * dstH
            }
        }
    }

    private struct Storage {
        let dims: [Int]
        let bits, chunkZ: Int
    }

    private static func storage(_ h: HDF5Bindings, _ dataset: Int64, url: URL) throws -> Storage {
        let space = h.datasetSpace(dataset)
        guard space >= 0 else { throw FieldglassError.fileUnreadable(url, "Missing IMS dataspace.") }
        defer { _ = h.spaceClose(space) }
        var dims = [UInt64](repeating: 0, count: 3)
        guard h.rank(space) == 3, h.dimensions(space, &dims, nil) == 3,
              dims.allSatisfy({ $0 > 0 && $0 <= Int.max }) else {
            throw FieldglassError.fileUnreadable(url, "Expected a three-dimensional IMS dataset (ZYX).")
        }
        let type = h.datasetType(dataset)
        guard type >= 0 else { throw FieldglassError.fileUnreadable(url, "Missing IMS data type.") }
        defer { _ = h.typeClose(type) }
        let byteCount = h.typeSize(type)
        guard (h.typeClass(type) == 0 && h.typeSign(type) == 0 && (byteCount == 1 || byteCount == 2))
                || (h.typeClass(type) == 1 && byteCount == 4) else {
            throw FieldglassError.fileUnreadable(url, "Expected uint8, uint16 or float32 IMS data.")
        }
        var chunkZ = 1
        let properties = h.propertyList(dataset)
        if properties >= 0 {
            defer { _ = h.propertyClose(properties) }
            var chunk = [UInt64](repeating: 0, count: 3)
            if h.layout(properties) == 2, h.chunks(properties, 3, &chunk) == 3 {
                chunkZ = max(1, Int(clamping: chunk[0]))
            }
        }
        return Storage(dims: dims.map { Int($0) }, bits: byteCount * 8, chunkZ: chunkZ)
    }

    public static func inspectStack(url: URL) throws -> IMSIndex {
        try cache.index(url) {
            let sidecar = DIPSInspector.readMetadataSummary(for: [url])
            return try HDF5Bindings.withLibrary(url) { h in
                let file = h.fileOpen(url.path, 0, 0)
                guard file >= 0 else { throw FieldglassError.fileUnreadable(url, "Cannot open Imaris HDF5 file.") }
                defer { _ = h.fileClose(file) }
                guard let baseLevel = Self.lowestResolutionLevel(h, file: file) else {
                    throw FieldglassError.fileUnreadable(url, "Missing IMS resolution levels.")
                }
                let baseRoot = "/DataSet/ResolutionLevel \(baseLevel)"
                let times = h.indices(file, path: baseRoot, prefix: "TimePoint ")
                guard let first = times.first else { throw FieldglassError.fileUnreadable(url, "Missing IMS time points.") }
                let timePath = "\(baseRoot)/TimePoint \(first)"
                let ids = h.indices(file, path: timePath, prefix: "Channel ")
                guard let c = ids.first else { throw FieldglassError.fileUnreadable(url, "Missing IMS channels.") }
                let channel = h.groupOpen(file, "\(timePath)/Channel \(c)", 0)
                guard channel >= 0 else { throw FieldglassError.fileUnreadable(url, "Missing IMS channel.") }
                defer { _ = h.groupClose(channel) }
                let dataset = h.datasetOpen(channel, "Data", 0)
                guard dataset >= 0 else { throw FieldglassError.fileUnreadable(url, "Missing IMS image data.") }
                defer { _ = h.datasetClose(dataset) }
                let stored = try storage(h, dataset, url: url)
                let image = h.linkExists(file, "/DataSetInfo/Image", 0) > 0 ? h.groupOpen(file, "/DataSetInfo/Image", 0) : -1
                defer { if image >= 0 { _ = h.groupClose(image) } }
                func logical(_ axis: String, _ extent: Int) -> Int {
                    if let text = h.attribute(channel, "ImageSize" + axis),
                       let n = Int(text), n > 0, n <= extent {
                        return n
                    }
                    if baseLevel == 0,
                       let text = h.attribute(image, axis),
                       let n = Int(text), n > 0, n <= extent {
                        return n
                    }
                    return extent
                }
                let x = logical("X", stored.dims[2]), y = logical("Y", stored.dims[1])
                let z = logical("Z", stored.dims[0])
                guard x > 0, y > 0, z > 0, x <= Int.max / 4 / y, times.count <= Int.max / ids.count / z else {
                    throw FieldglassError.fileUnreadable(url, "IMS dimensions overflow.")
                }
                let unit = h.attribute(image, "Unit")?.lowercased() ?? "um"
                let scale: Double? = switch unit {
                case "nm": 0.001
                case "mm": 1000
                case "m": 1_000_000
                case "um", "µm", "μm", "micron", "microns": 1
                default: nil
                }
                func step(_ axis: Int, _ count: Int) -> Double? {
                    guard let scale, let a = h.attribute(image, "ExtMin\(axis)").flatMap(Double.init),
                          let b = h.attribute(image, "ExtMax\(axis)").flatMap(Double.init) else { return nil }
                    let value = (b - a) * scale / Double(count)
                    return value.isFinite && value > 0 ? value : nil
                }
                // Dragonfly F7 records a 12 µm extent over 32 slots (31 images).
                // F0 has six padding planes and uses the logical depth instead.
                // With no sidecar, only infer an extra slot for a one-plane pad
                // yielding an integral nm step when the logical step does not.
                var dz = step(2, z)
                if z == stored.dims[0] - 1, let padded = step(2, stored.dims[0]), let logical = dz,
                   abs(padded * 1000 - (padded * 1000).rounded()) < 1e-6,
                   abs(logical * 1000 - (logical * 1000).rounded()) > 1e-6 { dz = padded }
                let lens = h.attribute(image, "LensPower").flatMap(Double.init).flatMap {
                    $0.isFinite && $0 > 0 ? String(format: "%g×", $0) : nil
                }
                let summary = DIPSMetadataSummary(
                    objective: lens ?? sidecar?.objective, camera: sidecar?.camera, binning: sidecar?.binning,
                    resolutionXUm: step(0, x) ?? sidecar?.resolutionXUm,
                    resolutionYUm: step(1, y) ?? sidecar?.resolutionYUm,
                    resolutionZUm: sidecar?.resolutionZUm ?? dz, tiffFormat: "IMS"
                )
                let channels = ids.map { id -> IMSIndex.Channel in
                    let path = "/DataSetInfo/Channel \(id)"
                    let group = h.linkExists(file, path, 0) > 0 ? h.groupOpen(file, path, 0) : -1
                    defer { if group >= 0 { _ = h.groupClose(group) } }
                    func numbers(_ key: String) -> [Double] {
                        h.attribute(group, key)?.split(whereSeparator: \.isWhitespace)
                            .compactMap { Double($0) }.filter(\.isFinite) ?? []
                    }
                    let color = numbers("Color")
                    let rgba = color.count == 3 ? color.reduce(UInt32(0)) {
                        ($0 << 8) | UInt32((min(1, max(0, $1)) * 255).rounded())
                    } << 8 | 255 : nil
                    let name = h.attribute(group, "Name")
                    let excitation = (h.attribute(group, "LSMExcitationWavelength").flatMap(ChannelLoader.parseWavelengthNm)
                                      ?? name.flatMap(ChannelLoader.parseWavelengthNm))
                    return IMSIndex.Channel(number: id, name: name, excitation: excitation,
                        emission: h.attribute(group, "LSMEmissionWavelength").flatMap(ChannelLoader.parseWavelengthNm),
                        color: rgba, colorRange: numbers("ColorRange"))
                }
                return IMSIndex(url: url, width: x, height: y, sizeZ: z, summary: summary, times: times, channels: channels, resolutionLevel: baseLevel)
            }
        }
    }

    public static func readPlane(index: IMSIndex, channel: Int, zIndex: Int, tIndex: Int = 0, mip: Bool = false, zRange: ClosedRange<Int>? = nil) throws -> TIFFPlane {
        let url = index.url
        guard index.times.indices.contains(tIndex), index.channels.indices.contains(channel),
              (0..<index.sizeZ).contains(zIndex) else {
            throw FieldglassError.fileUnreadable(url, "IMS coordinate out of bounds.")
        }
        let c = index.channels[channel]
        let path = "\(index.rootPath)/TimePoint \(index.times[tIndex])/Channel \(c.number)/Data"
        let (file, dataset, storage) = try HDF5Bindings.withLibrary(url) { h -> (Int64, Int64, Storage) in
            let file = h.fileOpen(url.path, 0, 0)
            guard file >= 0 else { throw FieldglassError.fileUnreadable(url, "Cannot open IMS file.") }
            let dataset = h.datasetOpen(file, path, 0)
            do {
                guard dataset >= 0 else { throw FieldglassError.fileUnreadable(url, "Missing \(path).") }
                return (file, dataset, try Self.storage(h, dataset, url: url))
            } catch {
                if dataset >= 0 { _ = h.datasetClose(dataset) }
                _ = h.fileClose(file)
                throw error
            }
        }
        defer {
            try? HDF5Bindings.withLibrary(url) { h in
                _ = h.datasetClose(dataset)
                _ = h.fileClose(file)
            }
        }
        let width = index.width, height = index.height, count = width * height
        guard storage.dims[0] >= index.sizeZ, storage.dims[1] >= height, storage.dims[2] >= width else {
            throw FieldglassError.fileUnreadable(url, "Channel storage is smaller than the logical image.")
        }
        let activeRange = mip ? ZProjectionEngine.clampedRange(zRange, sliceCount: index.sizeZ) : (zIndex...zIndex)
        let depth = mip ? activeRange.count : 1
        // Bound scratch even for unusually large chunks. Each read is clipped to logical XYZ.
        let strideZ = min(storage.chunkZ, depth, max(1, 67_108_864 / count / (storage.bits / 8)))
        func slab<T>(_ z: Int, _ depth: Int, _ type: T.Type) throws -> [T] {
            try [T](unsafeUninitializedCapacity: count * depth) { output, initialized in
                try HDF5Bindings.withLibrary(url) { h in
                    let space = h.datasetSpace(dataset)
                    guard space >= 0 else { throw FieldglassError.fileUnreadable(url, "Missing IMS space.") }
                    defer { _ = h.spaceClose(space) }
                    let extent = [UInt64(depth), UInt64(height), UInt64(width)]
                    let memory = h.createSpace(3, extent, nil)
                    guard memory >= 0 else { throw FieldglassError.fileUnreadable(url, "Invalid IMS slab.") }
                    defer { _ = h.spaceClose(memory) }
                    let native = type == Float.self ? h.float32 : type == UInt8.self ? h.uint8 : h.uint16
                    guard h.select(space, 0, [UInt64(z), 0, 0], nil, extent, nil) >= 0,
                          h.read(dataset, native, memory, space, 0, output.baseAddress!) >= 0 else {
                        throw FieldglassError.fileUnreadable(url, "Cannot read \(path) at Z=\(z).")
                    }
                    initialized = output.count
                }
            }
        }
        var pixels = [UInt16](), floats = [Float]()
        var range: ClosedRange<Float>?
        for offset in stride(from: 0, to: depth, by: strideZ) {
            let n = min(strideZ, depth - offset), z = mip ? (activeRange.lowerBound + offset) : zIndex
            if storage.bits == 32 {
                let samples = try slab(z, n, Float.self)
                if depth == 1 { floats = samples }
                else { PixelReduction.accumulate(samples, planeSize: count, into: &floats) }
            } else {
                let samples = storage.bits == 8 ? try slab(z, n, UInt8.self).map { UInt16($0) * 257 }
                                               : try slab(z, n, UInt16.self)
                if depth == 1 { pixels = samples }
                else { PixelReduction.accumulate(samples, planeSize: count, into: &pixels) }
            }
        }
        if storage.bits == 32 { (pixels, range) = PixelReduction.normalize(floats) }
        let calibration = Self.intensityCalibration(bits: storage.bits, range: range)
        let metadata = TIFFMetadata(width: width, height: height, bitsPerSample: storage.bits,
            samplesPerPixel: 1, compression: 1, photometricInterpretation: 1, isBigEndian: false,
            ifdOffset: UInt64(0), imageDescription: nil,
            pageIndex: (tIndex * index.sizeZ + (mip ? 0 : zIndex)) * index.sizeC + channel,
            totalPages: index.sizeC * index.sizeZ * index.sizeT,
            channelName: c.excitation.map { "\($0) nm" } ?? c.name, omeColorRGBA: c.color,
            physicalSizeXUm: index.physicalSizeXUm, physicalSizeYUm: index.physicalSizeYUm,
            fileFormat: "IMS", isFloat32Source: storage.bits == 32, floatMin: range?.lowerBound, floatMax: range?.upperBound,
            intensityCalibration: calibration)
        return TIFFPlane(url: url, metadata: metadata, pixels: pixels)
    }

    /// Reads a cropped 3D subvolume `[0..<sizeZ, y..<y+height, x..<x+width]` preserving raw Float32
    /// samples without per-subvolume normalization (and exact `uint8`/`uint16` `IntensityCalibration`).
    /// Layout: `z * (width * height) + row * width + col`.
    public static func readSubvolumeRaw(
        index: IMSIndex,
        channel: Int,
        x: Int,
        y: Int,
        width: Int,
        height: Int,
        tIndex: Int = 0
    ) throws -> IMSSubvolumeData {
        let url = index.url
        guard index.times.indices.contains(tIndex), index.channels.indices.contains(channel),
              x >= 0, y >= 0, width > 0, height > 0,
              x <= index.width, width <= index.width - x,
              y <= index.height, height <= index.height - y else {
            throw FieldglassError.fileUnreadable(url, "IMS subvolume out of bounds.")
        }
        let c = index.channels[channel]
        let path = "\(index.rootPath)/TimePoint \(index.times[tIndex])/Channel \(c.number)/Data"
        return try HDF5Bindings.withLibrary(url) { h -> IMSSubvolumeData in
            let file = h.fileOpen(url.path, 0, 0)
            guard file >= 0 else { throw FieldglassError.fileUnreadable(url, "Cannot open IMS file.") }
            defer { _ = h.fileClose(file) }
            let dataset = h.datasetOpen(file, path, 0)
            guard dataset >= 0 else { throw FieldglassError.fileUnreadable(url, "Missing \(path).") }
            defer { _ = h.datasetClose(dataset) }
            let stored = try Self.storage(h, dataset, url: url)
            guard stored.dims[0] >= index.sizeZ, stored.dims[1] >= y + height, stored.dims[2] >= x + width else {
                throw FieldglassError.fileUnreadable(url, "IMS channel storage smaller than subvolume.")
            }
            let depth = index.sizeZ
            guard depth > 0,
                  width <= Int.max / max(1, height),
                  depth <= Int.max / max(4, stored.bits / 8) / (width * height) else {
                throw FieldglassError.fileUnreadable(url, "IMS subvolume size overflows.")
            }
            let total = depth * width * height
            let space = h.datasetSpace(dataset)
            guard space >= 0 else { throw FieldglassError.fileUnreadable(url, "Missing IMS dataspace.") }
            defer { _ = h.spaceClose(space) }
            let start: [UInt64] = [0, UInt64(y), UInt64(x)]
            let extent: [UInt64] = [UInt64(depth), UInt64(height), UInt64(width)]
            let memory = h.createSpace(3, extent, nil)
            guard memory >= 0 else { throw FieldglassError.fileUnreadable(url, "Invalid IMS subvolume space.") }
            defer { _ = h.spaceClose(memory) }
            guard h.select(space, 0, start, nil, extent, nil) >= 0 else {
                throw FieldglassError.fileUnreadable(url, "Failed to select IMS subvolume hyperslab.")
            }
            if stored.bits == 32 {
                let floats = try [Float](unsafeUninitializedCapacity: total) { buf, initCount in
                    guard h.read(dataset, h.float32, memory, space, 0, buf.baseAddress!) >= 0 else {
                        throw FieldglassError.fileUnreadable(url, "Cannot read float32 IMS subvolume.")
                    }
                    initCount = total
                }
                return .float32(floats)
            } else if stored.bits == 8 {
                let bytes = try [UInt8](unsafeUninitializedCapacity: total) { buf, initCount in
                    guard h.read(dataset, h.uint8, memory, space, 0, buf.baseAddress!) >= 0 else {
                        throw FieldglassError.fileUnreadable(url, "Cannot read uint8 IMS subvolume.")
                    }
                    initCount = total
                }
                let promoted = bytes.map { UInt16($0) * 257 }
                return .uint16(promoted, calibration: IntensityCalibration(scale: 1.0 / 257.0, offset: 0.0, sourceType: "uint8"))
            } else {
                let voxels = try [UInt16](unsafeUninitializedCapacity: total) { buf, initCount in
                    guard h.read(dataset, h.uint16, memory, space, 0, buf.baseAddress!) >= 0 else {
                        throw FieldglassError.fileUnreadable(url, "Cannot read uint16 IMS subvolume.")
                    }
                    initCount = total
                }
                return .uint16(voxels, calibration: .identity)
            }
        }
    }

    /// Reads a cropped 3D subvolume normalized to `UInt16` together with its exact `IntensityCalibration`.
    /// Layout: `z * (width * height) + row * width + col`.
    public static func readSubvolumeCalibrated(
        index: IMSIndex,
        channel: Int,
        x: Int,
        y: Int,
        width: Int,
        height: Int,
        tIndex: Int = 0
    ) throws -> (voxels: [UInt16], calibration: IntensityCalibration) {
        switch try readSubvolumeRaw(index: index, channel: channel, x: x, y: y, width: width, height: height, tIndex: tIndex) {
        case let .uint16(voxels, calibration):
            return (voxels, calibration)
        case let .float32(floats):
            let (voxels, range) = PixelReduction.normalize(floats)
            return (voxels, Self.intensityCalibration(bits: 32, range: range))
        }
    }

    /// Reads a cropped 3D subvolume `[0..<sizeZ, y..<y+height, x..<x+width]` directly via HDF5 hyperslab
    /// selection — reads only ~1–4 MB for a cell crop instead of decoding a 266 MB full volume!
    /// Layout: `z * (width * height) + row * width + col`.
    public static func readSubvolume(
        index: IMSIndex,
        channel: Int,
        x: Int,
        y: Int,
        width: Int,
        height: Int,
        tIndex: Int = 0
    ) throws -> [UInt16] {
        try readSubvolumeCalibrated(
            index: index,
            channel: channel,
            x: x,
            y: y,
            width: width,
            height: height,
            tIndex: tIndex
        ).voxels
    }

    /// Reads the embedded `/Thumbnail/Data` RGBA image stored inside Imaris `.ims` files in a single
    /// ~256 KB HDF5 read — ideal for Finder thumbnails on remote SMB/NFS shares without reading 3D chunks.
    public static func readEmbeddedThumbnail(url: URL) -> CGImage? {
        try? HDF5Bindings.withLibrary(url) { h -> CGImage? in
            let file = h.fileOpen(url.path, 0, 0)
            guard file >= 0 else { return nil }
            defer { _ = h.fileClose(file) }
            guard h.linkExists(file, "/Thumbnail/Data", 0) > 0 else { return nil }
            let dataset = h.datasetOpen(file, "/Thumbnail/Data", 0)
            guard dataset >= 0 else { return nil }
            defer { _ = h.datasetClose(dataset) }
            let space = h.datasetSpace(dataset)
            guard space >= 0 else { return nil }
            defer { _ = h.spaceClose(space) }
            guard h.rank(space) == 2 else { return nil }
            var dims = [UInt64](repeating: 0, count: 2)
            guard h.dimensions(space, &dims, nil) == 2,
                  dims.allSatisfy({ $0 > 0 && $0 <= UInt64(Int.max) }) else { return nil }
            let height = Int(dims[0])
            let rowBytes = Int(dims[1])
            guard height > 0, height <= 2048, rowBytes > 0, rowBytes % 4 == 0 else { return nil }
            let width = rowBytes / 4
            guard width > 0, width <= 2048 else { return nil }
            let type = h.datasetType(dataset)
            guard type >= 0 else { return nil }
            defer { _ = h.typeClose(type) }
            guard h.typeClass(type) == 0, h.typeSize(type) == 1 else { return nil }

            var rgba = Data(count: height * rowBytes)
            let ok = rgba.withUnsafeMutableBytes { buf in
                h.read(dataset, h.uint8, 0, 0, 0, buf.baseAddress!) >= 0
            }
            guard ok else { return nil }
            // Imaris thumbnails are stored bottom-up in RGBA uint8; flip rows to top-down sRGB.
            var flipped = Data(count: height * rowBytes)
            rgba.withUnsafeBytes { src in
                flipped.withUnsafeMutableBytes { dst in
                    guard let s = src.baseAddress, let d = dst.baseAddress else { return }
                    for y in 0..<height {
                        memcpy(d + y * rowBytes, s + (height - 1 - y) * rowBytes, rowBytes)
                    }
                }
            }
            // Force opaque alpha so Finder thumbnails never turn transparent on dark fluorescence backgrounds.
            flipped.withUnsafeMutableBytes { dst in
                let bytes = dst.bindMemory(to: UInt8.self)
                for i in stride(from: 3, to: bytes.count, by: 4) { bytes[i] = 255 }
            }
            guard let provider = CGDataProvider(data: flipped as CFData),
                  let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
            return CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: rowBytes, space: colorSpace,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
                provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
            )
        }
    }

    /// Opens an `.ims` file **once** (no repeated HDF5 opens, no parent-directory DIPS sidecar crawls)
    /// and reads the smallest pyramid level whose edge covers `targetMaxEdge` for up to `maxChannels`
    /// channels — keeping both local and remote SMB Quick Look fast and lightweight.
    public static func readQuickLookCompositePlanes(
        url: URL,
        targetMaxEdge: Int,
        maxChannels: Int = 4,
        remoteShare: Bool = false,
        maxOutputEdge: Int? = nil
    ) throws -> (index: IMSIndex, planes: [TIFFPlane]) {
        try HDF5Bindings.withLibrary(url) { h in
            let file = h.fileOpen(url.path, 0, 0)
            guard file >= 0 else { throw FieldglassError.fileUnreadable(url, "Cannot open Imaris HDF5 file.") }
            defer { _ = h.fileClose(file) }

            let availableLevelsAsc = h.indices(file, path: "/DataSet", prefix: "ResolutionLevel ")
            guard let baseLevel = availableLevelsAsc.first else {
                throw FieldglassError.fileUnreadable(url, "Missing IMS resolution levels.")
            }
            let baseRoot = "/DataSet/ResolutionLevel \(baseLevel)"
            let times = h.indices(file, path: baseRoot, prefix: "TimePoint ")
            guard let firstTime = times.first else { throw FieldglassError.fileUnreadable(url, "Missing IMS time points.") }
            let timePath = "\(baseRoot)/TimePoint \(firstTime)"
            let ids = h.indices(file, path: timePath, prefix: "Channel ")
            guard let firstCh = ids.first else { throw FieldglassError.fileUnreadable(url, "Missing IMS channels.") }

            // Inspect logical dimensions and calibration without touching sibling folders over network.
            let ch0Group = h.groupOpen(file, "\(timePath)/Channel \(firstCh)", 0)
            guard ch0Group >= 0 else { throw FieldglassError.fileUnreadable(url, "Missing IMS channel.") }
            defer { _ = h.groupClose(ch0Group) }
            let ds0 = h.datasetOpen(ch0Group, "Data", 0)
            guard ds0 >= 0 else { throw FieldglassError.fileUnreadable(url, "Missing IMS image data.") }
            defer { _ = h.datasetClose(ds0) }
            let stored0 = try Self.storage(h, ds0, url: url)
            let imageGroup = h.linkExists(file, "/DataSetInfo/Image", 0) > 0 ? h.groupOpen(file, "/DataSetInfo/Image", 0) : -1
            defer { if imageGroup >= 0 { _ = h.groupClose(imageGroup) } }
            func logical(_ axis: String, _ extent: Int) -> Int {
                if let text = h.attribute(ch0Group, "ImageSize" + axis),
                   let n = Int(text), n > 0, n <= extent { return n }
                if baseLevel == 0,
                   let text = h.attribute(imageGroup, axis),
                   let n = Int(text), n > 0, n <= extent { return n }
                return extent
            }
            let x = logical("X", stored0.dims[2]), y = logical("Y", stored0.dims[1]), z = logical("Z", stored0.dims[0])
            guard x > 0, y > 0, z > 0, x <= Int.max / 4 / max(1, y) else {
                throw FieldglassError.fileUnreadable(url, "IMS dimensions overflow.")
            }
            let unit = h.attribute(imageGroup, "Unit")?.lowercased() ?? "um"
            let unitScale: Double? = switch unit {
            case "nm": 0.001
            case "mm": 1000
            case "m": 1_000_000
            case "um", "µm", "μm", "micron", "microns": 1
            default: nil
            }
            func step(_ axis: Int, _ count: Int) -> Double? {
                guard let unitScale,
                      let a = h.attribute(imageGroup, "ExtMin\(axis)").flatMap(Double.init),
                      let b = h.attribute(imageGroup, "ExtMax\(axis)").flatMap(Double.init) else { return nil }
                let value = (b - a) * unitScale / Double(count)
                return value.isFinite && value > 0 ? value : nil
            }
            let summary = DIPSMetadataSummary(
                resolutionXUm: step(0, x), resolutionYUm: step(1, y), resolutionZUm: step(2, z), tiffFormat: "IMS"
            )
            let channels = ids.map { id -> IMSIndex.Channel in
                let path = "/DataSetInfo/Channel \(id)"
                let group = h.linkExists(file, path, 0) > 0 ? h.groupOpen(file, path, 0) : -1
                defer { if group >= 0 { _ = h.groupClose(group) } }
                func numbers(_ key: String) -> [Double] {
                    h.attribute(group, key)?.split(whereSeparator: \.isWhitespace)
                        .compactMap { Double($0) }.filter(\.isFinite) ?? []
                }
                let color = numbers("Color")
                let rgba = color.count == 3 ? color.reduce(UInt32(0)) {
                    ($0 << 8) | UInt32((min(1, max(0, $1)) * 255).rounded())
                } << 8 | 255 : nil
                let name = h.attribute(group, "Name")
                let excitation = (h.attribute(group, "LSMExcitationWavelength").flatMap(ChannelLoader.parseWavelengthNm)
                                  ?? name.flatMap(ChannelLoader.parseWavelengthNm))
                return IMSIndex.Channel(number: id, name: name, excitation: excitation,
                    emission: h.attribute(group, "LSMEmissionWavelength").flatMap(ChannelLoader.parseWavelengthNm),
                    color: rgba, colorRange: numbers("ColorRange"))
            }
            let index = IMSIndex(url: url, width: x, height: y, sizeZ: z, summary: summary, times: times, channels: channels, resolutionLevel: baseLevel)

            // Discover available pyramid levels and pick the smallest level whose logical edge >= targetMaxEdge
            // (on remote shares, cap desired edge at 512 px and avoid huge base-level pulls).
            let effectiveTarget = remoteShare ? min(targetMaxEdge, 512) : targetMaxEdge
            let availableLevels = availableLevelsAsc.sorted(by: >)
            let fileBytes = VolumeProbe.fileSize(url) ?? 0
            let allowBaseLevel = !remoteShare || (x <= 2_200_000 / max(1, y) && fileBytes <= 120_000_000)

            var chosenLevel: Int?
            for lvl in availableLevels {
                if lvl == baseLevel && !allowBaseLevel { continue }
                let chPath = "/DataSet/ResolutionLevel \(lvl)/TimePoint \(firstTime)/Channel \(firstCh)"
                let probe = "\(chPath)/Data"
                guard h.linkExists(file, probe, 0) > 0 else { continue }
                let chGrp = h.groupOpen(file, chPath, 0)
                guard chGrp >= 0 else { continue }
                let ds = h.datasetOpen(chGrp, "Data", 0)
                guard ds >= 0 else {
                    _ = h.groupClose(chGrp)
                    continue
                }
                let st = try? Self.storage(h, ds, url: url)
                let probeH = st.map { Self.logicalExtent(h, group: chGrp, axis: "Y", stored: $0.dims[1]) }
                let probeW = st.map { Self.logicalExtent(h, group: chGrp, axis: "X", stored: $0.dims[2]) }
                _ = h.datasetClose(ds)
                _ = h.groupClose(chGrp)
                guard let lw = probeW, let lh = probeH else { continue }
                chosenLevel = lvl
                if max(lh, lw) >= effectiveTarget { break }
            }
            guard let level = chosenLevel else {
                throw FieldglassError.fileUnreadable(url, "IMS file too large for remote Quick Look without a pyramid level.")
            }

            let countToRead = min(channels.count, maxChannels)
            let pixelBudget = remoteShare ? 2_500_000 : 9_500_000
            var planes: [TIFFPlane] = []
            planes.reserveCapacity(countToRead)
            for idx in 0..<countToRead {
                let c = channels[idx]
                let chPath = "/DataSet/ResolutionLevel \(level)/TimePoint \(firstTime)/Channel \(c.number)"
                let chGroup = h.groupOpen(file, chPath, 0)
                guard chGroup >= 0 else { throw FieldglassError.fileUnreadable(url, "Cannot open \(chPath).") }
                defer { _ = h.groupClose(chGroup) }
                let dataset = h.datasetOpen(chGroup, "Data", 0)
                guard dataset >= 0 else { throw FieldglassError.fileUnreadable(url, "Cannot open \(chPath)/Data.") }
                defer { _ = h.datasetClose(dataset) }
                let stored = try Self.storage(h, dataset, url: url)
                var pZ = Self.logicalExtent(h, group: chGroup, axis: "Z", stored: stored.dims[0])
                var pH = Self.logicalExtent(h, group: chGroup, axis: "Y", stored: stored.dims[1])
                var pW = Self.logicalExtent(h, group: chGroup, axis: "X", stored: stored.dims[2])
                if level == baseLevel {
                    pZ = min(pZ, z)
                    pH = min(pH, y)
                    pW = min(pW, x)
                }
                guard pW > 0, pH > 0, pW <= pixelBudget / max(1, pH) else {
                    throw FieldglassError.fileUnreadable(url, "IMS pyramid level exceeds Quick Look budget.")
                }
                let midZ = min(pZ - 1, max(0, min(pZ, z) / 2))
                let count = pW * pH
                let space = h.datasetSpace(dataset)
                guard space >= 0 else { throw FieldglassError.fileUnreadable(url, "Missing dataspace.") }
                defer { _ = h.spaceClose(space) }
                let extent = [UInt64(1), UInt64(pH), UInt64(pW)]
                let mem = h.createSpace(3, extent, nil)
                guard mem >= 0 else { throw FieldglassError.fileUnreadable(url, "Invalid memory space.") }
                defer { _ = h.spaceClose(mem) }
                guard h.select(space, 0, [UInt64(midZ), 0, 0], nil, extent, nil) >= 0 else {
                    throw FieldglassError.fileUnreadable(url, "Hyperslab select failed.")
                }
                var pixels: [UInt16]
                var range: ClosedRange<Float>?
                if stored.bits == 32 {
                    var buf = [Float](repeating: 0, count: count)
                    guard buf.withUnsafeMutableBytes({ h.read(dataset, h.float32, mem, space, 0, $0.baseAddress!) }) >= 0 else {
                        throw FieldglassError.fileUnreadable(url, "Cannot read float pyramid plane.")
                    }
                    (pixels, range) = PixelReduction.normalize(buf)
                } else if stored.bits == 8 {
                    var buf = [UInt8](repeating: 0, count: count)
                    guard buf.withUnsafeMutableBytes({ h.read(dataset, h.uint8, mem, space, 0, $0.baseAddress!) }) >= 0 else {
                        throw FieldglassError.fileUnreadable(url, "Cannot read uint8 pyramid plane.")
                    }
                    pixels = buf.map { UInt16($0) * 257 }
                } else {
                    var buf = [UInt16](repeating: 0, count: count)
                    guard buf.withUnsafeMutableBytes({ h.read(dataset, h.uint16, mem, space, 0, $0.baseAddress!) }) >= 0 else {
                        throw FieldglassError.fileUnreadable(url, "Cannot read uint16 pyramid plane.")
                    }
                    pixels = buf
                }
                var outW = pW
                var outH = pH
                if let maxOut = maxOutputEdge, maxOut > 0, max(pW, pH) > maxOut {
                    let ratio = Double(maxOut) / Double(max(pW, pH))
                    outW = max(1, min(maxOut, Int((Double(pW) * ratio).rounded())))
                    outH = max(1, min(maxOut, Int((Double(pH) * ratio).rounded())))
                    pixels = Self.downsamplePlaneUInt16(pixels, srcW: pW, srcH: pH, dstW: outW, dstH: outH)
                }
                let scaleX = (outW > 0 && x > 0) ? (Double(x) / Double(outW)) : 1.0
                let scaleY = (outH > 0 && y > 0) ? (Double(y) / Double(outH)) : 1.0
                let calibration = Self.intensityCalibration(bits: stored.bits, range: range)
                let metadata = TIFFMetadata(
                    width: outW, height: outH, bitsPerSample: stored.bits, samplesPerPixel: 1,
                    compression: 1, photometricInterpretation: 1, isBigEndian: false, ifdOffset: 0,
                    imageDescription: nil, pageIndex: idx, totalPages: channels.count,
                    channelName: c.excitation.map { "\($0) nm" } ?? c.name, omeColorRGBA: c.color,
                    physicalSizeXUm: index.physicalSizeXUm.map { $0 * scaleX },
                    physicalSizeYUm: index.physicalSizeYUm.map { $0 * scaleY },
                    fileFormat: "IMS", isFloat32Source: stored.bits == 32,
                    floatMin: range?.lowerBound, floatMax: range?.upperBound,
                    intensityCalibration: calibration
                )
                planes.append(TIFFPlane(url: url, metadata: metadata, pixels: pixels))
            }
            return (index, planes)
        }
    }

    /// Reads the smallest Imaris pyramid level whose edge is at least `targetMaxEdge` (or falls back to
    /// the base resolution level) at mid-Z so Quick Look thumbnails & previews stay < 8 MB RAM and < 30 ms.
    public static func readPyramidPreviewPlane(index: IMSIndex, channel: Int, targetMaxEdge: Int) throws -> TIFFPlane {
        let url = index.url
        guard let timeID = index.times.first, index.channels.indices.contains(channel) else {
            throw FieldglassError.fileUnreadable(url, "IMS coordinate out of bounds.")
        }
        let c = index.channels[channel]
        return try HDF5Bindings.withLibrary(url) { h in
            let file = h.fileOpen(url.path, 0, 0)
            guard file >= 0 else { throw FieldglassError.fileUnreadable(url, "Cannot open IMS file.") }
            defer { _ = h.fileClose(file) }

            var preferredLevels = targetMaxEdge <= 320 ? [2, 1, 0] : [1, 2, 0]
            if !preferredLevels.contains(index.resolutionLevel) {
                preferredLevels.append(index.resolutionLevel)
            }
            var chosenChannelPath: String?
            var chosenLevel = index.resolutionLevel
            for lvl in preferredLevels {
                let candidateGroup = "/DataSet/ResolutionLevel \(lvl)/TimePoint \(timeID)/Channel \(c.number)"
                if h.linkExists(file, "\(candidateGroup)/Data", 0) > 0 {
                    chosenChannelPath = candidateGroup
                    chosenLevel = lvl
                    break
                }
            }
            guard let chPath = chosenChannelPath else {
                throw FieldglassError.fileUnreadable(url, "Missing IMS pyramid dataset.")
            }
            let chGroup = h.groupOpen(file, chPath, 0)
            guard chGroup >= 0 else { throw FieldglassError.fileUnreadable(url, "Cannot open \(chPath).") }
            defer { _ = h.groupClose(chGroup) }
            let dataset = h.datasetOpen(chGroup, "Data", 0)
            guard dataset >= 0 else { throw FieldglassError.fileUnreadable(url, "Cannot open \(chPath)/Data.") }
            defer { _ = h.datasetClose(dataset) }
            let stored = try Self.storage(h, dataset, url: url)
            var pZ = Self.logicalExtent(h, group: chGroup, axis: "Z", stored: stored.dims[0])
            var pH = Self.logicalExtent(h, group: chGroup, axis: "Y", stored: stored.dims[1])
            var pW = Self.logicalExtent(h, group: chGroup, axis: "X", stored: stored.dims[2])
            if chosenLevel == index.resolutionLevel {
                pZ = min(pZ, index.sizeZ)
                pH = min(pH, index.height)
                pW = min(pW, index.width)
            }
            guard pW > 0, pH > 0, pW <= Int.max / 4 / max(1, pH) else {
                throw FieldglassError.fileUnreadable(url, "IMS pyramid dimensions overflow.")
            }
            let midZ = min(pZ - 1, max(0, min(pZ, index.sizeZ) / 2))
            let count = pW * pH
            let space = h.datasetSpace(dataset)
            guard space >= 0 else { throw FieldglassError.fileUnreadable(url, "Missing dataspace.") }
            defer { _ = h.spaceClose(space) }
            let extent = [UInt64(1), UInt64(pH), UInt64(pW)]
            let mem = h.createSpace(3, extent, nil)
            guard mem >= 0 else { throw FieldglassError.fileUnreadable(url, "Invalid memory space.") }
            defer { _ = h.spaceClose(mem) }
            guard h.select(space, 0, [UInt64(midZ), 0, 0], nil, extent, nil) >= 0 else {
                throw FieldglassError.fileUnreadable(url, "Hyperslab select failed.")
            }
            var pixels: [UInt16]
            var range: ClosedRange<Float>?
            if stored.bits == 32 {
                var buf = [Float](repeating: 0, count: count)
                guard buf.withUnsafeMutableBytes({ h.read(dataset, h.float32, mem, space, 0, $0.baseAddress!) }) >= 0 else {
                    throw FieldglassError.fileUnreadable(url, "Cannot read float pyramid plane.")
                }
                (pixels, range) = PixelReduction.normalize(buf)
            } else if stored.bits == 8 {
                var buf = [UInt8](repeating: 0, count: count)
                guard buf.withUnsafeMutableBytes({ h.read(dataset, h.uint8, mem, space, 0, $0.baseAddress!) }) >= 0 else {
                    throw FieldglassError.fileUnreadable(url, "Cannot read uint8 pyramid plane.")
                }
                pixels = buf.map { UInt16($0) * 257 }
            } else {
                var buf = [UInt16](repeating: 0, count: count)
                guard buf.withUnsafeMutableBytes({ h.read(dataset, h.uint16, mem, space, 0, $0.baseAddress!) }) >= 0 else {
                    throw FieldglassError.fileUnreadable(url, "Cannot read uint16 pyramid plane.")
                }
                pixels = buf
            }
            let scaleX = (pW > 0 && index.width > 0) ? (Double(index.width) / Double(pW)) : 1.0
            let scaleY = (pH > 0 && index.height > 0) ? (Double(index.height) / Double(pH)) : 1.0
            let calibration = Self.intensityCalibration(bits: stored.bits, range: range)
            let metadata = TIFFMetadata(
                width: pW, height: pH, bitsPerSample: stored.bits, samplesPerPixel: 1,
                compression: 1, photometricInterpretation: 1, isBigEndian: false, ifdOffset: 0,
                imageDescription: nil, pageIndex: channel, totalPages: index.sizeC,
                channelName: c.excitation.map { "\($0) nm" } ?? c.name, omeColorRGBA: c.color,
                physicalSizeXUm: index.physicalSizeXUm.map { $0 * scaleX },
                physicalSizeYUm: index.physicalSizeYUm.map { $0 * scaleY },
                fileFormat: "IMS", isFloat32Source: stored.bits == 32,
                floatMin: range?.lowerBound, floatMax: range?.upperBound,
                intensityCalibration: calibration
            )
            return TIFFPlane(url: url, metadata: metadata, pixels: pixels)
        }
    }
}
