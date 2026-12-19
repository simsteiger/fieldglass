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
}

public enum IMSReader {
    private static let cache = StackIndexCache<IMSIndex>()
    private static let root = "/DataSet/ResolutionLevel 0"
    static func invalidateCache() { cache.clear() }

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
                let times = h.indices(file, path: root, prefix: "TimePoint ")
                guard let first = times.first else { throw FieldglassError.fileUnreadable(url, "Missing IMS time points.") }
                let timePath = "\(root)/TimePoint \(first)"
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
                func logical(_ axis: String, _ extent: Int) throws -> Int {
                    guard let text = h.attribute(channel, "ImageSize" + axis) ?? h.attribute(image, axis),
                          let n = Int(text), n > 0, n <= extent else {
                        throw FieldglassError.fileUnreadable(url, "Missing or invalid logical ImageSize\(axis).")
                    }
                    return n
                }
                let x = try logical("X", stored.dims[2]), y = try logical("Y", stored.dims[1])
                let z = try logical("Z", stored.dims[0])
                guard x <= Int.max / 4 / y, times.count <= Int.max / ids.count / z else {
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
                return IMSIndex(url: url, width: x, height: y, sizeZ: z, summary: summary, times: times, channels: channels)
            }
        }
    }

    public static func readPlane(index: IMSIndex, channel: Int, zIndex: Int, tIndex: Int = 0, mip: Bool = false) throws -> TIFFPlane {
        let url = index.url
        guard index.times.indices.contains(tIndex), index.channels.indices.contains(channel),
              (0..<index.sizeZ).contains(zIndex) else {
            throw FieldglassError.fileUnreadable(url, "IMS coordinate out of bounds.")
        }
        let c = index.channels[channel]
        let path = "\(root)/TimePoint \(index.times[tIndex])/Channel \(c.number)/Data"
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
        let depth = mip ? index.sizeZ : 1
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
            let n = min(strideZ, depth - offset), z = mip ? offset : zIndex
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
        let metadata = TIFFMetadata(width: width, height: height, bitsPerSample: storage.bits,
            samplesPerPixel: 1, compression: 1, photometricInterpretation: 1, isBigEndian: false,
            ifdOffset: UInt64(0), imageDescription: nil,
            pageIndex: (tIndex * index.sizeZ + (mip ? 0 : zIndex)) * index.sizeC + channel,
            totalPages: index.sizeC * index.sizeZ * index.sizeT,
            channelName: c.excitation.map { "\($0) nm" } ?? c.name, omeColorRGBA: c.color,
            physicalSizeXUm: index.physicalSizeXUm, physicalSizeYUm: index.physicalSizeYUm,
            fileFormat: "IMS", isFloat32Source: storage.bits == 32, floatMin: range?.lowerBound, floatMax: range?.upperBound)
        return TIFFPlane(url: url, metadata: metadata, pixels: pixels)
    }

    /// Reads the smallest Imaris pyramid level whose edge is at least `targetMaxEdge` (or falls back to
    /// `ResolutionLevel 0`) at mid-Z so Quick Look thumbnails & previews stay < 8 MB RAM and < 30 ms.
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

            let preferredLevels = targetMaxEdge <= 320 ? [2, 1, 0] : [1, 2, 0]
            var chosenPath: String?
            for lvl in preferredLevels {
                let candidate = "/DataSet/ResolutionLevel \(lvl)/TimePoint \(timeID)/Channel \(c.number)/Data"
                if h.linkExists(file, candidate, 0) > 0 {
                    chosenPath = candidate
                    break
                }
            }
            guard let dsPath = chosenPath else {
                throw FieldglassError.fileUnreadable(url, "Missing IMS pyramid dataset.")
            }
            let dataset = h.datasetOpen(file, dsPath, 0)
            guard dataset >= 0 else { throw FieldglassError.fileUnreadable(url, "Cannot open \(dsPath).") }
            defer { _ = h.datasetClose(dataset) }
            let stored = try Self.storage(h, dataset, url: url)
            let pZ = max(1, stored.dims[0])
            let pH = max(1, stored.dims[1])
            let pW = max(1, stored.dims[2])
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
            let metadata = TIFFMetadata(
                width: pW, height: pH, bitsPerSample: stored.bits, samplesPerPixel: 1,
                compression: 1, photometricInterpretation: 1, isBigEndian: false, ifdOffset: 0,
                imageDescription: nil, pageIndex: channel, totalPages: index.sizeC,
                channelName: c.excitation.map { "\($0) nm" } ?? c.name, omeColorRGBA: c.color,
                physicalSizeXUm: index.physicalSizeXUm, physicalSizeYUm: index.physicalSizeYUm,
                fileFormat: "IMS", isFloat32Source: stored.bits == 32,
                floatMin: range?.lowerBound, floatMax: range?.upperBound
            )
            return TIFFPlane(url: url, metadata: metadata, pixels: pixels)
        }
    }
}
