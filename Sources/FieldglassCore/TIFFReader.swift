import Foundation
import ImageIO
import zlib
import simd

/// Lightweight volume-locality and file-size check so Quick Look, QuickView, and caches avoid
/// heavy network traffic or persistent caching on mounted SMB/NFS/WebDAV shares (e.g. `/Volumes/...`).
public enum VolumeProbe {
    public static func isRemoteVolume(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        if let vals = try? url.resourceValues(forKeys: [.volumeIsLocalKey]),
           let local = vals.volumeIsLocal {
            return !local
        }
        return false
    }

    public static func fileSize(_ url: URL) -> Int64? {
        guard let vals = try? url.resourceValues(forKeys: [.fileSizeKey]),
              let size = vals.fileSize else { return nil }
        return Int64(size)
    }

    public static func volumeName(_ url: URL) -> String? {
        guard url.isFileURL else { return nil }
        return try? url.resourceValues(forKeys: [.volumeNameKey]).volumeName
    }
}

/// Cache only index values. Reads and directory parsing happen outside the lock.
/// A concurrent reload prevents stale in-flight parses from repopulating the cache.
/// Remote mounted shares (`URLVolumeIsLocalKey == false`) bypass caching to prevent stale metadata
/// and unnecessary retention across network mounts.
final class StackIndexCache<Value: Sendable>: @unchecked Sendable {
    private struct Key: Hashable {
        let path: String
        let size: Int
        let modified: Date
    }
    private let lock = NSLock()
    private var values = [Key: Value]()
    private var generation: UInt = 0

    func clear() {
        lock.withLock {
            values.removeAll()
            generation &+= 1
        }
    }

    func index(_ url: URL, parse: () throws -> Value) throws -> Value {
        if VolumeProbe.isRemoteVolume(url) { return try parse() }
        let canonical = url.standardizedFileURL.resolvingSymlinksInPath()
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: canonical.path),
              let size = attrs[.size] as? Int, let modified = attrs[.modificationDate] as? Date else { return try parse() }
        let key = Key(path: canonical.path, size: size, modified: modified)
        let (hit, version) = lock.withLock { (values[key], generation) }
        if let hit { return hit }
        let value = try parse()
        lock.withLock {
            guard generation == version else { return }
            if values.count >= 64 { values.removeAll(keepingCapacity: true) }
            values[key] = value
        }
        return value
    }
}

enum PixelReduction {
    static func accumulate(_ samples: [UInt16], planeSize: Int, into output: inout [UInt16]) {
        if output.isEmpty { output = [UInt16](repeating: 0, count: planeSize) }
        output.withUnsafeMutableBytes { dest in
            samples.withUnsafeBytes { src in
                for start in stride(from: 0, to: src.count, by: dest.count) {
                    var i = 0
                    while i + 16 <= dest.count {
                        let lhs = dest.loadUnaligned(fromByteOffset: i, as: SIMD8<UInt16>.self)
                        let rhs = src.loadUnaligned(fromByteOffset: start + i, as: SIMD8<UInt16>.self)
                        dest.storeBytes(of: simd_max(lhs, rhs), toByteOffset: i, as: SIMD8<UInt16>.self)
                        i += 16
                    }
                    while i < dest.count {
                        let lhs = dest.loadUnaligned(fromByteOffset: i, as: UInt16.self)
                        let rhs = src.loadUnaligned(fromByteOffset: start + i, as: UInt16.self)
                        dest.storeBytes(of: max(lhs, rhs), toByteOffset: i, as: UInt16.self)
                        i += 2
                    }
                }
            }
        }
    }

    static func accumulate(_ samples: [Float], planeSize: Int, into output: inout [Float]) {
        if output.isEmpty { output = [Float](repeating: -.infinity, count: planeSize) }
        for start in stride(from: 0, to: samples.count, by: planeSize) {
            for i in output.indices {
                let value = samples[start + i]
                if value.isFinite && value > output[i] { output[i] = value }
            }
        }
    }

    static func normalize(_ samples: [Float], invert: Bool = false) -> ([UInt16], ClosedRange<Float>?) {
        var low = Float.infinity, high = -Float.infinity
        for sample in samples where sample.isFinite { low = min(low, sample); high = max(high, sample) }
        let scale = high > low ? 65535 / (Double(high) - Double(low)) : 0
        let pixels = samples.map { sample -> UInt16 in
            guard sample.isFinite else { return 0 }
            let value = UInt16(((Double(sample) - Double(low)) * scale).rounded())
            return invert ? ~value : value
        }
        return (pixels, low.isFinite ? low...high : nil)
    }
}

/// Immutable, seekable index. Only actual directories consume space in ifdOffsets.
/// Contiguous ImageJ stacks share one directory across all logical planes.
public struct TIFFStackIndex: Sendable {
    public let url: URL
    public let ifdOffsets: [UInt64]
    public let metadata: TIFFMetadata
    public var width: Int { metadata.width }
    public var height: Int { metadata.height }
    public var totalPages: Int { metadata.totalPages }
    public var sizeC: Int { info.c }
    public var sizeZ: Int { info.z }
    public var sizeT: Int { info.t }
    public var spacingZUm: Double? { info.spacing }
    public var physicalSizeXUm: Double? { info.physicalSize }
    public var physicalSizeYUm: Double? { info.physicalSizeY ?? info.physicalSize }
    public var dimensionOrder: String { info.order }
    public var channelNames: [String?] { info.channels.prefix(sizeC).map(\.name) }
    fileprivate let info: StackInfo

    /// Returns -1 for an invalid coordinate, rejected by readPlane.
    public func pageIndex(c: Int, z: Int, t: Int) -> Int {
        guard (0..<sizeC).contains(c), (0..<sizeZ).contains(z), (0..<sizeT).contains(t) else { return -1 }
        var index = 0
        for axis in dimensionOrder.dropFirst(2).reversed() {
            switch axis {
            case "C": index = index * sizeC + c
            case "Z": index = index * sizeZ + z
            default: index = index * sizeT + t
            }
        }
        return info.ifdByCoordinate[index] ?? index
    }
}

private struct StackInfo: Sendable {
    var descriptionText: String?
    var physicalSize: Double?
    var physicalSizeY: Double?
    var format = "TIFF"
    var spacing: Double?
    var c = 1, z = 1, t = 1, images = 1
    var order = "XYCZT"
    var planarSamples = 1
    var channels: [(name: String?, color: UInt32?)] = []
    var channelByIFD = [Int: Int]()
    var ifdByCoordinate = [Int: Int]()

    mutating func normalize(total: Int) {
        if c < 1 || z < 1 || t < 1 || total % c != 0 || total / c % z != 0 || total / c / z != t {
            if c > 1, total % c == 0, z == 1, t == 1 {
                z = total / c
            } else {
                (c, z, t) = total <= 6 ? (total, 1, 1) : (1, total, 1)
            }
        }
        if !order.hasPrefix("XY") || order.count != 5 || Set(order) != Set("XYCZT") { order = "XYCZT" }
    }

    func channel(_ page: Int) -> (name: String?, color: UInt32?) {
        var index = page
        for axis in order.dropFirst(2).prefix(while: { $0 != "C" }) { index /= axis == "Z" ? z : t }
        index = channelByIFD[page] ?? (index % max(1, c))
        return channels.indices.contains(index) ? channels[index] : (nil, nil)
    }
}

public enum TIFFReader {
    private static let cache = StackIndexCache<TIFFStackIndex>()
    static func invalidateCache() { cache.clear() }

    public static func read(url: URL) throws -> TIFFPlane {
        try readPlane(index: inspectStack(url: url), pageIndex: 0)
    }

    public static func readPages(url: URL, maxPages: Int = 6) throws -> [TIFFPlane] {
        guard maxPages > 0 else { return [] }
        let index = try inspectStack(url: url)
        let file = try File(url: url)
        return try (0..<min(maxPages, index.totalPages)).map { try readPlane(index: index, pageIndex: $0, file: file) }
    }

    public static func readMetadata(url: URL) throws -> TIFFMetadata {
        try inspectStack(url: url).metadata
    }

    /// Ultra-fast 1-IFD dimension probe (never walks multi-page IFD chains over SMB/NFS shares).
    public static func readFirstPageDimensions(url: URL) throws -> (width: Int, height: Int) {
        let file = try File(url: url)
        let offsets = try file.offsets(maxCount: 1)
        let first = try file.directory(at: Int(offsets[0]))
        let width = try first.value(256)
        let height = try first.value(257)
        return (width, height)
    }

    /// Lightweight 1-IFD probe returning color/sample tags without running grayscale-only validation.
    public static func readFirstPageColorInfo(url: URL) -> (
        photometric: UInt16, samplesPerPixel: Int, planarConfiguration: Int, bitsPerSample: Int, sampleFormat: Int
    )? {
        guard let file = try? File(url: url),
              let offsets = try? file.offsets(maxCount: 1),
              let firstOffset = offsets.first,
              let first = try? file.directory(at: Int(firstOffset)) else {
            return nil
        }
        let photo = (try? first.value(262, default: 1)) ?? 1
        let samples = (try? first.value(277, default: 1)) ?? 1
        let planar = (try? first.value(284, default: 1)) ?? 1
        let bits = (try? first.value(258, default: 8)) ?? 8
        let format = (try? first.value(339, default: 1)) ?? 1
        return (UInt16(clamping: photo), samples, planar, bits, format)
    }

    public static func inspectStack(url: URL) throws -> TIFFStackIndex {
        try cache.index(url) { try parseStack(url: url) }
    }

    /// Fast, network-safe first-page reader for Quick Look on remote mounted shares:
    /// inspects ONLY IFD #0 (1 positional seek instead of walking hundreds of Z-stack IFDs over SMB)
    /// and returns `nil` without decoding pixels if the plane exceeds `pixelLimit`.
    public static func readFirstPageIfWithinBudget(url: URL, pixelLimit: Int) throws -> TIFFPlane? {
        let file = try File(url: url)
        let offsets = try file.offsets(maxCount: 1)
        let first = try file.directory(at: Int(offsets[0]))
        let parser = try MicroscopeInfo(first: first)
        let info = parser.info
        let metadata = try first.metadata(0, max(1, info.images), info)
        guard metadata.width > 0, metadata.height > 0,
              metadata.width <= pixelLimit / max(1, metadata.height) else {
            return nil
        }
        if metadata.isFloat32Source {
            let (pixels, range) = PixelReduction.normalize(try first.decodeFloats(metadata),
                                                           invert: metadata.photometricInterpretation == 0)
            let updated = try first.metadata(0, max(1, info.images), info, range: range)
            return TIFFPlane(url: url, metadata: updated, pixels: pixels)
        }
        return TIFFPlane(url: url, metadata: metadata, pixels: try first.decode(metadata))
    }

    private static func parseStack(url: URL) throws -> TIFFStackIndex {
        let file = try File(url: url)
        let offsets = try file.offsets()
        let first = try file.directory(at: Int(offsets[0]))
        let parser = try MicroscopeInfo(first: first)
        var info = parser.info
        guard offsets.count <= Int.max / info.planarSamples else {
            throw FieldglassError.invalidTIFFHeader(url, "Invalid planar stack size.")
        }
        var total = offsets.count * info.planarSamples
        if total == 1, info.images > 1, try first.value(259, default: 1) == 1, first.entries[273] != nil {
            let base = try first.metadata(0, 1, info)
            let stride = base.width * base.height * (base.bitsPerSample / 8)
            guard info.images <= (file.size - (try first.value(273))) / stride else {
                throw FieldglassError.truncatedTIFFData(url, "Incomplete contiguous ImageJ stack.")
            }
            total = info.images
        }
        info.normalize(total: total)
        let metadata = try first.metadata(0, total, info)
        var result = TIFFStackIndex(url: url, ifdOffsets: offsets, metadata: metadata, info: info)
        for (page, c, z, t) in parser.mappings where (0..<total).contains(page) {
            let coordinate = result.pageIndex(c: c, z: z, t: t)
            if coordinate >= 0 { info.ifdByCoordinate[coordinate] = page }
        }
        if !info.ifdByCoordinate.isEmpty {
            result = TIFFStackIndex(url: url, ifdOffsets: offsets, metadata: metadata, info: info)
        }
        return result
    }

    public static func readPlane(index: TIFFStackIndex, pageIndex: Int) throws -> TIFFPlane {
        try readPlane(index: index, pageIndex: pageIndex, file: File(url: index.url))
    }

    private static func directory(index: TIFFStackIndex, pageIndex: Int, file: File) throws -> Directory {
        guard (0..<index.totalPages).contains(pageIndex) else {
            throw FieldglassError.invalidTIFFHeader(index.url, "Plane index out of bounds.")
        }
        let contiguous = index.ifdOffsets.count == 1 && index.info.planarSamples == 1 && index.totalPages > 1
        var page = try file.directory(at: Int(index.ifdOffsets[contiguous ? 0 : pageIndex / index.info.planarSamples]))
        page.sampleIndex = pageIndex % index.info.planarSamples
        if contiguous { page.pixelDelta = pageIndex * index.width * index.height * (index.metadata.bitsPerSample / 8) }
        return page
    }

    private static func readPlane(index: TIFFStackIndex, pageIndex: Int, file: File) throws -> TIFFPlane {
        let page = try directory(index: index, pageIndex: pageIndex, file: file)
        var info = try page.metadata(pageIndex, index.totalPages, index.info)
        let pixels: [UInt16]
        if info.isFloat32Source {
            let result = PixelReduction.normalize(try page.decodeFloats(info), invert: info.photometricInterpretation == 0)
            info = try page.metadata(pageIndex, index.totalPages, index.info, range: result.1)
            pixels = result.0
        } else {
            pixels = try page.decode(info)
        }
        return TIFFPlane(url: index.url, metadata: info, pixels: pixels)
    }

    public static func computeMIP(index: TIFFStackIndex, channel: Int, tIndex: Int = 0) throws -> TIFFPlane {
        try computeMIP(index: index, channel: channel, tIndex: tIndex, file: File(url: index.url))
    }

    /// The closure owns one positional file handle for the duration of a worker's batch.
    static func withReader<T>(index: TIFFStackIndex, dims: StackDimensions,
                              _ body: ((Int) throws -> TIFFPlane) throws -> T) throws -> T {
        let file = try File(url: index.url)
        return try body { c in
            if dims.isMIP { return try computeMIP(index: index, channel: c, tIndex: dims.currentT, file: file) }
            let page = index.pageIndex(c: c, z: dims.currentZ, t: dims.currentT)
            return try readPlane(index: index, pageIndex: page, file: file)
        }
    }

    private static func computeMIP(index: TIFFStackIndex, channel: Int, tIndex: Int, file: File) throws -> TIFFPlane {
        let first = index.pageIndex(c: channel, z: 0, t: tIndex)
        let base = try directory(index: index, pageIndex: first, file: file)
        var metadata = try base.metadata(first, index.totalPages, index.info)
        var maximum = [UInt16](), floats = [Float]()
        let size = index.width * index.height
        for z in 0..<index.sizeZ {
            let pageIndex = index.pageIndex(c: channel, z: z, t: tIndex)
            let page = z == 0 ? base : try directory(index: index, pageIndex: pageIndex, file: file)
            let info = z == 0 ? metadata : try page.metadata(pageIndex, index.totalPages, index.info)
            guard info.width == index.width, info.height == index.height,
                  info.isFloat32Source == metadata.isFloat32Source else {
                throw FieldglassError.invalidTIFFHeader(index.url, "Stack dimensions or type changed between planes.")
            }
            if info.isFloat32Source {
                PixelReduction.accumulate(try page.decodeFloats(info), planeSize: size, into: &floats)
            } else {
                PixelReduction.accumulate(try page.decode(info), planeSize: size, into: &maximum)
            }
        }
        if metadata.isFloat32Source {
            let result = PixelReduction.normalize(floats, invert: metadata.photometricInterpretation == 0)
            metadata = try base.metadata(first, index.totalPages, index.info, range: result.1)
            maximum = result.0
        }
        return TIFFPlane(url: index.url, metadata: metadata, pixels: maximum)
    }

    /// JPEG 2000 TIFF compression codes (used by 10x Xenium `morphology.ome.tif` pyramids).
    public static let jpeg2000Compressions: Set<UInt16> = [33003, 33005, 34712]

    /// Inspects multi-resolution pyramid levels inside a TIFF / OME-TIFF (supports both tag 330 SubIFDs
    /// and sequential reduced-resolution IFDs, sorted from highest resolution to lowest).
    public static func inspectPyramidLevels(url: URL) throws -> [TIFFPyramidLevel] {
        let file = try File(url: url)
        let topOffsets = try file.offsets()
        guard let firstOffset = topOffsets.first else {
            throw FieldglassError.invalidTIFFHeader(url, "TIFF contains no image directories.")
        }
        let first = try file.directory(at: Int(firstOffset))
        let w0 = try first.value(256)
        let h0 = try first.value(257)
        let b0 = try first.value(258, default: 16)
        let c0 = UInt16(clamping: try first.value(259, default: 1))

        var levels: [TIFFPyramidLevel] = [
            TIFFPyramidLevel(
                levelIndex: 0, pageIndex: 0, width: w0, height: h0,
                bitsPerSample: b0, compression: c0, isSubIFD: false, ifdOffset: firstOffset
            )
        ]

        // 1. Check OME-TIFF / Bio-Formats SubIFDs (tag 330) attached to IFD 0.
        if let subOffsets = try? first.subIFDOffsets(), !subOffsets.isEmpty {
            var seen = Set<UInt64>([firstOffset])
            for subOffset in subOffsets where seen.insert(subOffset).inserted {
                guard let dir = try? file.directory(at: Int(subOffset)),
                      let w = try? dir.value(256), let h = try? dir.value(257),
                      w > 0, h > 0, (w < w0 || h < h0) else { continue }
                let b = (try? dir.value(258, default: b0)) ?? b0
                let c = UInt16(clamping: (try? dir.value(259, default: Int(c0))) ?? Int(c0))
                levels.append(TIFFPyramidLevel(
                    levelIndex: levels.count, pageIndex: 0, width: w, height: h,
                    bitsPerSample: b, compression: c, isSubIFD: true, ifdOffset: subOffset
                ))
            }
        }

        // 2. If no SubIFDs were found, check sequential top-level IFDs with strictly decreasing dimensions
        // (classic pyramidal TIFF / legacy OME-TIFF layout).
        if levels.count == 1, topOffsets.count > 1 {
            var prevW = w0
            var prevH = h0
            for idx in 1..<topOffsets.count {
                let off = topOffsets[idx]
                guard let dir = try? file.directory(at: Int(off)),
                      let w = try? dir.value(256), let h = try? dir.value(257),
                      w > 0, h > 0 else { continue }
                let subfileType = (try? dir.value(254, default: 0)) ?? 0
                let isReduced = (subfileType & 1) != 0
                if (w < prevW && h <= prevH) || (h < prevH && w <= prevW) || (isReduced && (w < w0 || h < h0)) {
                    let b = (try? dir.value(258, default: b0)) ?? b0
                    let c = UInt16(clamping: (try? dir.value(259, default: Int(c0))) ?? Int(c0))
                    levels.append(TIFFPyramidLevel(
                        levelIndex: levels.count, pageIndex: idx, width: w, height: h,
                        bitsPerSample: b, compression: c, isSubIFD: false, ifdOffset: off
                    ))
                    prevW = w
                    prevH = h
                }
            }
        }

        // Normalize levelIndex sorted descending by pixel area.
        levels.sort { $0.pixelCount > $1.pixelCount }
        return levels.enumerated().map { idx, lv in
            TIFFPyramidLevel(
                levelIndex: idx, pageIndex: lv.pageIndex, width: lv.width, height: lv.height,
                bitsPerSample: lv.bitsPerSample, compression: lv.compression,
                isSubIFD: lv.isSubIFD, ifdOffset: lv.ifdOffset
            )
        }
    }

    /// Reads a specific pyramid level (`0` = full resolution, `1+` = downsampled overview).
    public static func readPyramidLevel(url: URL, levelIndex: Int) throws -> TIFFPlane {
        let levels = try inspectPyramidLevels(url: url)
        guard levels.indices.contains(levelIndex) else {
            throw FieldglassError.invalidTIFFHeader(url, "Pyramid level \(levelIndex) out of bounds (\(levels.count) levels).")
        }
        let target = levels[levelIndex]
        let file = try File(url: url)
        let first = try file.directory(at: Int(levels[0].ifdOffset))
        let baseInfo = try MicroscopeInfo(first: first).info
        let dir = try file.directory(at: Int(target.ifdOffset))
        var info = try dir.metadata(target.pageIndex, max(1, levels.count), baseInfo)
        // Scale physical pixel size proportionally for downsampled pyramid levels.
        if levelIndex > 0, levels[0].width > 0, target.width > 0 {
            let scaleX = Double(levels[0].width) / Double(target.width)
            let scaleY = levels[0].height > 0 && target.height > 0
                ? Double(levels[0].height) / Double(target.height) : scaleX
            info = TIFFMetadata(
                width: info.width, height: info.height, bitsPerSample: info.bitsPerSample,
                samplesPerPixel: info.samplesPerPixel, compression: info.compression,
                photometricInterpretation: info.photometricInterpretation,
                isBigEndian: info.isBigEndian, ifdOffset: info.ifdOffset,
                imageDescription: info.imageDescription, pageIndex: target.pageIndex,
                totalPages: levels.count, channelName: info.channelName,
                omeColorRGBA: info.omeColorRGBA,
                physicalSizeXUm: baseInfo.physicalSize.map { $0 * scaleX },
                physicalSizeYUm: (baseInfo.physicalSizeY ?? baseInfo.physicalSize).map { $0 * scaleY },
                fileFormat: info.fileFormat, isFloat32Source: info.isFloat32Source,
                floatMin: info.floatMin, floatMax: info.floatMax
            )
        }
        let pixels: [UInt16]
        if info.isFloat32Source {
            let result = PixelReduction.normalize(try dir.decodeFloats(info), invert: info.photometricInterpretation == 0)
            info = try dir.metadata(target.pageIndex, max(1, levels.count), baseInfo, range: result.1)
            pixels = result.0
        } else if target.isSubIFD && Self.jpeg2000Compressions.contains(info.compression) {
            pixels = try decodeGrayscaleWithImageIO(
                url: url, pageIndex: 0, targetWidth: info.width, targetHeight: info.height,
                invert: info.photometricInterpretation == 0, useThumbnailResize: true
            )
        } else {
            pixels = try dir.decode(info)
        }
        return TIFFPlane(url: url, metadata: info, pixels: pixels)
    }

    /// Selects the highest-resolution pyramid level whose max dimension fits within `maxDimension`
    /// (falling back to the smallest available level if every level exceeds `maxDimension`).
    public static func readOptimalPyramidLevel(
        url: URL,
        maxDimension: Int = 8192
    ) throws -> (plane: TIFFPlane, level: TIFFPyramidLevel, allLevels: [TIFFPyramidLevel]) {
        let levels = try inspectPyramidLevels(url: url)
        guard !levels.isEmpty else {
            throw FieldglassError.invalidTIFFHeader(url, "No pyramid levels found.")
        }
        let chosen = levels.first { max($0.width, $0.height) <= maxDimension } ?? levels.last!
        let plane = try readPyramidLevel(url: url, levelIndex: chosen.levelIndex)
        return (plane, chosen, levels)
    }

    /// Reads an 8-, 16-, or 32-bit unsigned integer grayscale TIFF directly into a 32-bit `MaskPlane`
    /// supporting >65,535 cell IDs without truncating 32-bit labels.
    public static func readMaskUInt32(url: URL) throws -> MaskPlane {
        let file = try File(url: url)
        let offsets = try file.offsets(maxCount: 1)
        let page = try file.directory(at: Int(offsets[0]))
        let bits = try page.value(258, default: 16)
        let format = try page.value(339, default: 1)
        let samples = try page.value(277, default: 1)
        let width = try page.value(256)
        let height = try page.value(257)
        let compression = UInt16(clamping: try page.value(259, default: 1))
        guard samples == 1, format == 1, [8, 16, 32].contains(bits) else {
            throw FieldglassError.unsupportedTIFFFormat(url, "Expected 8-, 16-, or 32-bit unsigned integer grayscale label mask.")
        }
        if bits == 32 {
            let meta = TIFFMetadata(
                width: width, height: height, bitsPerSample: 32, samplesPerPixel: 1,
                compression: compression, photometricInterpretation: 1,
                isBigEndian: file.bigEndian, ifdOffset: offsets[0], imageDescription: nil
            )
            let labels = try page.decodeUInt32(meta)
            return MaskPlane(url: url, width: width, height: height, labels: labels, sourceFormat: "tiff32")
        }
        // 8-bit or 16-bit integer label mask: decode exact raw integer labels without 8->16 *257 scaling!
        if bits == 8 && !Self.jpeg2000Compressions.contains(compression) {
            let meta = TIFFMetadata(
                width: width, height: height, bitsPerSample: 8, samplesPerPixel: 1,
                compression: compression, photometricInterpretation: 1,
                isBigEndian: file.bigEndian, ifdOffset: offsets[0], imageDescription: nil
            )
            let labels = try page.decodeUInt8Labels(meta)
            return MaskPlane(url: url, width: width, height: height, labels: labels, sourceFormat: "tiff8")
        }
        let plane = try read(url: url)
        let labels = bits == 8 ? plane.pixels.map { UInt32($0 / 257) } : plane.pixels.map { UInt32($0) }
        return MaskPlane(url: url, width: plane.width, height: plane.height, labels: labels, sourceFormat: "tiff\(bits)")
    }

    /// ImageIO grayscale decoder fallback for JPEG 2000 compressed / tiled TIFFs (33003 / 33005 / 34712).
    static func decodeGrayscaleWithImageIO(
        url: URL,
        pageIndex: Int,
        targetWidth: Int,
        targetHeight: Int,
        invert: Bool,
        useThumbnailResize: Bool = false
    ) throws -> [UInt16] {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            throw FieldglassError.fileUnreadable(url, "ImageIO could not open JPEG 2000 TIFF.")
        }
        let count = CGImageSourceGetCount(source)
        let safeIndex = min(max(0, pageIndex), max(0, count - 1))
        let cgImage: CGImage?
        if useThumbnailResize {
            let maxPx = max(targetWidth, targetHeight)
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: false,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPx
            ]
            cgImage = CGImageSourceCreateThumbnailAtIndex(source, safeIndex, opts as CFDictionary)
        } else {
            let opts: [CFString: Any] = [kCGImageSourceShouldCacheImmediately: true]
            cgImage = CGImageSourceCreateImageAtIndex(source, safeIndex, opts as CFDictionary)
        }
        guard let image = cgImage else {
            throw FieldglassError.fileUnreadable(url, "ImageIO could not decode JPEG 2000 page \(safeIndex).")
        }
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else {
            throw FieldglassError.invalidTIFFHeader(url, "Decoded JPEG 2000 image has zero dimensions.")
        }

        // Fast lossless direct copy for native 16-bit monochrome images (preserves exact uint16 counts!).
        if image.bitsPerComponent == 16, image.bitsPerPixel == 16, image.alphaInfo == .none,
           let provider = image.dataProvider, let cfData = provider.data {
            let raw = cfData as Data
            let bpr = image.bytesPerRow
            let isBig = image.bitmapInfo.contains(.byteOrder16Big)
            let isLittle = image.bitmapInfo.contains(.byteOrder16Little)
            let needSwap: Bool
            if isBig {
                needSwap = (UInt16(bigEndian: 1) != 1)
            } else if isLittle {
                needSwap = (UInt16(littleEndian: 1) != 1)
            } else {
                needSwap = (UInt16(bigEndian: 1) != 1)
            }
            if raw.count >= height * bpr {
                return raw.withUnsafeBytes { buf in
                    let base = buf.baseAddress!
                    return [UInt16](unsafeUninitializedCapacity: width * height) { out, initialized in
                        for y in 0..<height {
                            let rowPtr = base + y * bpr
                            for x in 0..<width {
                                let v = rowPtr.loadUnaligned(fromByteOffset: x * 2, as: UInt16.self)
                                let native = needSwap ? v.byteSwapped : v
                                out[y * width + x] = invert ? ~native : native
                            }
                        }
                        initialized = width * height
                    }
                }
            }
        }

        // General CoreGraphics 16-bit grayscale render fallback (handles 8-bit, planar, or multi-component JP2).
        let graySpace = CGColorSpaceCreateDeviceGray()
        let bitmapInfo = CGBitmapInfo.byteOrder16Little.rawValue | CGImageAlphaInfo.none.rawValue
        guard let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 16, bytesPerRow: width * 2,
            space: graySpace, bitmapInfo: bitmapInfo
        ), let data = ctx.data else {
            throw FieldglassError.fileUnreadable(url, "Could not allocate 16-bit grayscale bitmap for JPEG 2000 decode.")
        }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return withExtendedLifetime(ctx) {
            let ptr = data.assumingMemoryBound(to: UInt16.self)
            return [UInt16](unsafeUninitializedCapacity: width * height) { out, initialized in
                for i in 0..<(width * height) {
                    let s = UInt16(littleEndian: ptr[i])
                    out[i] = invert ? ~s : s
                }
                initialized = width * height
            }
        }
    }

    public static func readStandardRGB(url: URL) throws -> [TIFFPlane] {
        let file = try File(url: url)
        let offsets = try file.offsets()
        let page = try file.directory(at: Int(offsets[0]))
        try page.validateColorBlocks()
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              let space = CGColorSpace(name: CGColorSpace.sRGB) else {
            throw FieldglassError.fileUnreadable(url, "ImageIO could not decode a complete TIFF image.")
        }
        let width = image.width, height = image.height
        let bits = image.bitsPerComponent > 8 ? 16 : 8
        let byteOrder: CGBitmapInfo = bits == 16 ? .byteOrder16Little : .byteOrder32Big
        guard width > 0, height > 0, width <= Int.max / 8 / height,
              let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: bits, bytesPerRow: width * bits / 2,
                space: space, bitmapInfo: byteOrder.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
              ), let data = context.data else {
            throw FieldglassError.fileUnreadable(url, "Could not allocate an sRGB bitmap.")
        }
        // The viewer has an opaque black canvas. Premultiplied RGB gives that same result for transparency.
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let microscope = try MicroscopeInfo(first: page).info
        return try withExtendedLifetime(context) {
            try ["Red", "Green", "Blue"].enumerated().map { channel, name in
                let pixels = [UInt16](unsafeUninitializedCapacity: width * height) { output, initialized in
                    if bits == 16 {
                        let samples = data.assumingMemoryBound(to: UInt16.self)
                        for i in output.indices { output[i] = samples[4 * i + channel] }
                    } else {
                        let samples = data.assumingMemoryBound(to: UInt8.self)
                        for i in output.indices { output[i] = UInt16(samples[4 * i + channel]) * 257 }
                    }
                    initialized = output.count
                }
                let info = TIFFMetadata(
                    width: width, height: height, bitsPerSample: bits, samplesPerPixel: try page.value(277, default: 1),
                    compression: UInt16(clamping: try page.value(259, default: 1)),
                    photometricInterpretation: UInt16(clamping: try page.value(262, default: 2)),
                    isBigEndian: file.bigEndian, ifdOffset: UInt64(page.offset), imageDescription: microscope.descriptionText,
                    totalPages: offsets.count, channelName: name, physicalSizeXUm: microscope.physicalSize,
                    physicalSizeYUm: microscope.physicalSizeY ?? microscope.physicalSize, fileFormat: "RGB TIFF"
                )
                return TIFFPlane(url: url, metadata: info, pixels: pixels)
            }
        }
    }

    /// Positional reads do not share a mutable seek cursor. No stack-sized Data or mapping is created.
    private final class File {
        let url: URL
        let handle: FileHandle
        let size: Int
        let bigEndian: Bool
        let wide: Bool
        var slot: Int { wide ? 8 : 4 }

        init(url: URL) throws {
            self.url = url
            let header: Data
            do {
                handle = try FileHandle(forReadingFrom: url)
                size = Int(clamping: try handle.seekToEnd())
                try handle.seek(toOffset: 0)
                header = try handle.read(upToCount: 16) ?? Data()
            } catch { throw FieldglassError.fileUnreadable(url, error.localizedDescription) }
            guard header.count >= 8, header[0] == header[1], header[0] == 73 || header[0] == 77 else {
                throw FieldglassError.invalidTIFFHeader(url, "Expected II or MM byte order and an 8-byte header.")
            }
            bigEndian = header[0] == 77
            let magic = header.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 2, as: UInt16.self) }
            switch bigEndian ? UInt16(bigEndian: magic) : UInt16(littleEndian: magic) {
            case 42: wide = false
            case 43: wide = true
            default: throw FieldglassError.invalidTIFFHeader(url, "Expected TIFF magic 42 or 43.")
            }
            if wide {
                guard size >= 16, try number(4, 2) == 8, try number(6, 2) == 0 else {
                    throw FieldglassError.invalidTIFFHeader(url, "Invalid BigTIFF offset size or reserved word.")
                }
            }
        }

        func read(_ start: Int, _ length: Int, into output: UnsafeMutableRawPointer) throws {
            var n = 0
            while n < length {
                let read = pread(handle.fileDescriptor, output + n, length - n, off_t(start + n))
                if read < 0 && errno == EINTR { continue }
                guard read > 0 else { throw FieldglassError.truncatedTIFFData(url, "Incomplete read at \(start + n).") }
                n += read
            }
        }

        func data(_ position: Int, _ count: Int) throws -> Data {
            var result = Data(count: count)
            try result.withUnsafeMutableBytes { try read(position, count, into: $0.baseAddress!) }
            return result
        }

        func number(_ position: Int, _ width: Int) throws -> Int {
            var n: UInt64 = 0
            try read(position, width, into: &n)
            let value = bigEndian ? UInt64(bigEndian: n) >> ((8 - width) * 8) : UInt64(littleEndian: n)
            return Int(clamping: value)
        }

        private func bounds(_ offset: Int) throws -> (start: Int, end: Int) {
            let countSize = wide ? 8 : 2, entrySize = wide ? 20 : 12
            guard offset >= slot * 2, offset <= size - countSize - slot else {
                throw FieldglassError.invalidTIFFHeader(url, "Invalid IFD offset.")
            }
            let count = try number(offset, countSize)
            let start = offset + countSize
            guard count <= (size - start - slot) / entrySize else {
                throw FieldglassError.invalidTIFFHeader(url, "Incomplete image directory.")
            }
            return (start, start + count * entrySize)
        }

        func offsets(maxCount: Int = .max) throws -> [UInt64] {
            var offset = try number(slot, slot)
            var seen = Set<Int>(), result = [UInt64]()
            repeat {
                guard seen.insert(offset).inserted else { throw FieldglassError.invalidTIFFHeader(url, "Cyclic IFD.") }
                result.append(UInt64(offset))
                if result.count >= maxCount { break }
                offset = try number(bounds(offset).end, slot)
            } while offset != 0
            return result
        }

        func directory(at offset: Int) throws -> Directory {
            let range = try bounds(offset)
            var entries = [Int: Int]()
            for entry in stride(from: range.start, to: range.end, by: wide ? 20 : 12) {
                let tag = try number(entry, 2)
                if entries[tag] == nil { entries[tag] = entry }
            }
            return Directory(file: self, offset: offset, entries: entries)
        }
    }

    private final class MicroscopeInfo: NSObject, XMLParserDelegate {
        var info = StackInfo()
        var mappings = [(Int, Int, Int, Int)]()
        private var inPixels = false
        private var parsedPixels = false

        init(first: Directory) throws {
            super.init()
            info.descriptionText = try first.descriptionText()
            guard let text = info.descriptionText else { return }
            if text.contains("Pixels"), text.contains("OME") {
                info.format = "OME-TIFF"
                let parser = XMLParser(data: Data(text.utf8))
                parser.shouldProcessNamespaces = true
                parser.shouldResolveExternalEntities = false
                parser.delegate = self
                _ = parser.parse()
            } else if text.hasPrefix("ImageJ=") {
                info.format = "ImageJ"
                var values = [String: String]()
                for line in text.split(whereSeparator: \.isNewline) {
                    let pair = line.split(separator: "=", maxSplits: 1)
                    if pair.count == 2 { values[String(pair[0])] = String(pair[1]) }
                }
                info.images = Int(values["images"] ?? "") ?? 1
                info.c = Int(values["channels"] ?? "") ?? 1
                info.z = Int(values["slices"] ?? "") ?? 1
                info.t = Int(values["frames"] ?? "") ?? 1
                info.physicalSize = try first.imageJPixelSize(unit: values["unit"], tag: 282)
                info.physicalSizeY = try first.imageJPixelSize(unit: values["unit"], tag: 283)
                info.physicalSize = info.physicalSize ?? info.physicalSizeY
                if let dz = values["spacing"].flatMap(Double.init), dz.isFinite, dz > 0,
                   let factor = Self.microns(values["unit"] ?? "um") { info.spacing = dz * factor }
                info.channels = (try? first.imageJLabels().map { ($0, nil) }) ?? []
            } else if let json = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] {
                if let channels = json["Channel"] as? [[String: Any]] {
                    info.channels = channels.map { channel in
                        (channel["Name"] as? String, (channel["Color"] as? Int).map { UInt32(truncatingIfNeeded: $0) })
                    }
                }
                func calibration(_ key: String) -> Double? {
                    guard let size = json[key] as? Double, size.isFinite, size > 0,
                          let factor = Self.microns(json[key + "Unit"] as? String ?? "um") else { return nil }
                    return size * factor
                }
                info.physicalSize = calibration("PhysicalSizeX")
                info.physicalSizeY = calibration("PhysicalSizeY")
                info.spacing = calibration("PhysicalSizeZ")
                if info.physicalSize == nil, let size = json["spacing"] as? Double, size.isFinite, size > 0,
                   let unit = json["unit"] as? String, let factor = Self.microns(unit) {
                    info.physicalSize = size * factor
                }
                guard let axes = json["axes"] as? String, let shape = json["shape"] as? [Int],
                      axes.count == shape.count else { return }
                let order = axes.uppercased()
                // tifffile can tag a 3/4-wide trailing CYX, ZYX or TYX axis as planar RGB(A).
                // Require the scientific shape and separate sample layout before overriding ImageIO.
                let samples = try first.value(277, default: 1)
                if samples > 1, order.hasSuffix("YX"), shape.count >= 3, shape[shape.count - 3] == samples,
                   "CZT".contains(order.dropLast(2).last!), try first.value(284, default: 1) == 2 {
                    info.planarSamples = samples
                }
                for (axis, size) in zip(order, shape) {
                    switch axis {
                    case "C": info.c = size
                    case "Z": info.z = size
                    case "T": info.t = size
                    default: break
                    }
                }
                info.order = "XY" + String(order.reversed().filter { "CZT".contains($0) })
                    + String("CZT".filter { !order.contains($0) })
            }
        }

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?, attributes a: [String: String]) {
            if elementName == "Pixels", !parsedPixels {
                inPixels = true
                parsedPixels = true
                func calibration(_ key: String) -> Double? {
                    guard let size = a[key].flatMap(Double.init), size.isFinite, size > 0,
                          let factor = Self.microns(a[key + "Unit"] ?? "um") else { return nil }
                    return size * factor
                }
                info.physicalSize = calibration("PhysicalSizeX")
                info.physicalSizeY = calibration("PhysicalSizeY")
                info.spacing = calibration("PhysicalSizeZ")
                info.order = a["DimensionOrder"] ?? "XYCZT"
                info.c = a["SizeC"].flatMap(Int.init) ?? 1
                info.z = a["SizeZ"].flatMap(Int.init) ?? 1
                info.t = a["SizeT"].flatMap(Int.init) ?? 1
            } else if inPixels && elementName == "Channel" {
                let color = a["Color"].flatMap(Int64.init).map { UInt32(truncatingIfNeeded: $0) }
                info.channels.append((a["Name"], color))
            } else if inPixels && elementName == "TiffData", let c = a["FirstC"].flatMap(Int.init) {
                let page = a["IFD"].flatMap(Int.init) ?? 0
                info.channelByIFD[page] = c
                mappings.append((page, c, a["FirstZ"].flatMap(Int.init) ?? 0, a["FirstT"].flatMap(Int.init) ?? 0))
            }
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?) {
            if elementName == "Pixels" { inPixels = false }
        }

        static func microns(_ unit: String) -> Double? {
            switch unit.lowercased() {
            case "µm", "μm", "um", "micron", "microns": return 1
            case "nm": return 0.001
            case "mm": return 1000
            case "cm": return 10000
            case "m": return 1000000
            case "inch", "in": return 25400
            default: return nil
            }
        }
    }

    private struct Directory {
        let file: File
        let offset: Int
        let entries: [Int: Int]
        var url: URL { file.url }
        var pixelDelta = 0
        var sampleIndex = 0
        var bigEndian: Bool { file.bigEndian }

        private struct Field {
            let start: Int
            let count: Int
            let size: Int
        }

        private func field(_ tag: Int) throws -> Field {
            guard let entry = entries[tag] else {
                throw FieldglassError.invalidTIFFHeader(url, "Missing tag \(tag).")
            }
            let size: Int
            switch try file.number(entry + 2, 2) {
            case 1, 2, 7: size = 1
            case 3: size = 2
            case 4, 13: size = 4
            case 5, 16, 18: size = 8
            default: throw FieldglassError.unsupportedTIFFFormat(url, "Unexpected field type for tag \(tag).")
            }
            let count = try file.number(entry + 4, file.slot)
            guard count > 0, count <= file.size / size else {
                throw FieldglassError.invalidTIFFHeader(url, "Invalid count for tag \(tag).")
            }
            let slot = entry + 4 + file.slot
            let start = count * size <= file.slot ? slot : try file.number(slot, file.slot)
            guard start <= file.size - count * size else {
                throw FieldglassError.invalidTIFFHeader(url, "Invalid data range for tag \(tag).")
            }
            return Field(start: start, count: count, size: size)
        }

        private func integer(_ field: Field, _ index: Int) throws -> Int {
            try file.number(field.start + field.size * index, field.size)
        }

        func value(_ tag: Int, default fallback: Int? = nil) throws -> Int {
            if entries[tag] == nil, let fallback { return fallback }
            return try integer(field(tag), 0)
        }

        func subIFDOffsets() throws -> [UInt64] {
            guard entries[330] != nil else { return [] }
            let f = try field(330)
            var out: [UInt64] = []
            out.reserveCapacity(f.count)
            for i in 0..<f.count {
                let off = try integer(f, i)
                if off > 0 { out.append(UInt64(off)) }
            }
            return out
        }

        func descriptionText() throws -> String? {
            guard let entry = entries[270], [1, 2, 7].contains(try file.number(entry + 2, 2)),
                  try file.number(entry + 4, file.slot) > 0 else { return nil }
            let text = try field(270)
            let data = try file.data(text.start, text.count).prefix { $0 != 0 }
            return String(decoding: data, as: UTF8.self)
        }

        func imageJLabels() throws -> [String?] {
            guard entries[50838] != nil, entries[50839] != nil else { return [] }
            let counts = try field(50838), payload = try field(50839)
            let headerSize = try integer(counts, 0)
            guard headerSize >= 12, headerSize <= payload.count, (headerSize - 4) % 8 == 0 else { return [] }
            let header = try file.data(payload.start, headerSize)
            let magic = String(decoding: header.prefix(4), as: UTF8.self)
            guard magic == "JIJI" || magic == "IJIJ" else { return [] }
            let little = magic == "JIJI"
            var dataOffset = headerSize, item = 1, labels = [String?]()
            for start in stride(from: 4, to: headerSize, by: 8) {
                let tag = String(decoding: header[start..<(start + 4)], as: UTF8.self)
                let n = header.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: start + 4, as: UInt32.self) }
                let length = Int(little ? UInt32(littleEndian: n) : UInt32(bigEndian: n))
                guard length <= counts.count - item else { return [] }
                for _ in 0..<length {
                    let size = try integer(counts, item)
                    guard size <= payload.count - dataOffset else { return [] }
                    if tag == "lbal" || tag == "labl" {
                        let bytes = size > 0 ? try file.data(payload.start + dataOffset, size) : Data()
                        labels.append(String(data: bytes, encoding: little ? .utf16LittleEndian : .utf16BigEndian)?
                            .trimmingCharacters(in: .controlCharacters))
                    }
                    item += 1
                    dataOffset += size
                }
            }
            return labels
        }

        func imageJPixelSize(unit: String?, tag: Int) throws -> Double? {
            guard let entry = entries[tag],
                  try file.number(entry + 2, 2) == 5 else { return nil }
            let start = try field(tag).start
            let numerator = try file.number(start, 4), denominator = try file.number(start + 4, 4)
            let factor: Double?
            switch try value(296, default: 1) {
            case 2: factor = 25400
            case 3: factor = 10000
            default: factor = unit.flatMap(MicroscopeInfo.microns)
            }
            guard let factor, numerator > 0, denominator > 0 else { return nil }
            return factor * Double(denominator) / Double(numerator)
        }

        func metadata(_ index: Int, _ total: Int, _ microscope: StackInfo,
                      range: ClosedRange<Float>? = nil) throws -> TIFFMetadata {
            let samples = try value(277, default: 1)
            let compression = try value(259, default: 1)
            let bits = try value(258, default: 1)
            let photo = try value(262, default: 1)
            let format = try value(339, default: 1)
            let isFloat = bits == 32 && format == 3
            let isSignedInt16 = bits == 16 && format == 2
            let planar = microscope.planarSamples > 1 && samples == microscope.planarSamples
            guard planar || (samples == 1 && (photo == 0 || photo == 1)) else {
                throw FieldglassError.unsupportedTIFFFormat(url, "Expected a single grayscale sample per pixel.")
            }
            guard [1, 5, 8, 32946, 32773, 33003, 33005, 34712].contains(compression) else {
                throw FieldglassError.unsupportedTIFFFormat(url, "Compression \(compression) is not supported.")
            }
            guard isFloat || isSignedInt16 || ((bits == 8 || bits == 16) && format == 1) else {
                throw FieldglassError.unsupportedTIFFFormat(url, "Expected uint8, uint16, int16 or float32 grayscale.")
            }
            let predictor = try value(317, default: 1)
            guard predictor == 1 || predictor == (isFloat ? 3 : 2) else {
                throw FieldglassError.unsupportedTIFFFormat(url, "Unsupported predictor.")
            }
            let width = try value(256), height = try value(257)
            guard width > 0, height > 0, width <= Int.max / max(2, bits / 8) / height else {
                throw FieldglassError.invalidTIFFHeader(url, "Invalid image dimensions.")
            }
            let channel = microscope.channel(index)
            return TIFFMetadata(
                width: width, height: height, bitsPerSample: bits, samplesPerPixel: planar ? 1 : samples,
                compression: UInt16(compression), photometricInterpretation: planar ? 1 : UInt16(photo),
                isBigEndian: bigEndian, ifdOffset: UInt64(offset),
                imageDescription: index == 0 ? microscope.descriptionText : try descriptionText(),
                pageIndex: index, totalPages: total, channelName: channel.name, omeColorRGBA: channel.color,
                physicalSizeXUm: microscope.physicalSize, physicalSizeYUm: microscope.physicalSizeY ?? microscope.physicalSize,
                fileFormat: microscope.format, isFloat32Source: isFloat,
                floatMin: range?.lowerBound, floatMax: range?.upperBound
            )
        }

        // ImageIO can report a complete image after silently zero-filling a truncated
        // final strip. Validate the declared pixel ranges before handing it the file.
        func validateColorBlocks() throws {
            for (offsetTag, countTag) in [(273, 279), (324, 325), (513, 514)] {
                guard entries[offsetTag] != nil, entries[countTag] != nil else { continue }
                let offsets = try field(offsetTag), counts = try field(countTag)
                guard offsets.count == counts.count else {
                    throw FieldglassError.truncatedTIFFData(url, "Mismatched pixel offset and length counts.")
                }
                for i in 0..<offsets.count {
                    let start = try integer(offsets, i), length = try integer(counts, i)
                    guard start >= file.slot * 2, length > 0, start <= file.size - length else {
                        throw FieldglassError.truncatedTIFFData(url, "Incomplete color block \(i).")
                    }
                }
            }
        }

        private struct Block {
            let start: Int
            let rows: Int
            let columns: Int
            let pitch: Int
        }

        // Decode one strip or padded tile at a time. Native uncompressed images can
        // read directly into the final UInt16 buffer without a second full-plane allocation.
        private func blocks(_ info: TIFFMetadata, direct: UnsafeMutablePointer<UInt16>? = nil, consume: (UnsafeRawPointer, Block) -> Void) throws {
            let tiled = entries[324] != nil || entries[325] != nil
            let width = info.width, height = info.height, stride = info.bitsPerSample / 8
            let pitch = tiled ? try value(322) : width
            let blockHeight = tiled ? try value(323) : min(height, try value(278, default: height))
            guard pitch > 0, blockHeight > 0, pitch <= Int.max / stride / blockHeight else {
                throw FieldglassError.invalidTIFFHeader(url, "Invalid strip or tile dimensions.")
            }
            let offsets = try field(tiled ? 324 : 273)
            let counts = try field(tiled ? 325 : 279)
            let across = (width - 1) / pitch + 1
            let count = across * ((height - 1) / blockHeight + 1)
            guard offsets.count / count > sampleIndex, counts.count / count > sampleIndex else {
                throw FieldglassError.truncatedTIFFData(url, "Incomplete strips or tiles.")
            }
            var scratch = [UInt8](), encoded = [UInt8]()
            for i in 0..<count {
                let x = i % across * pitch, y = i / across * blockHeight
                let block = Block(start: y * width + x, rows: min(blockHeight, height - y),
                                  columns: min(pitch, width - x), pitch: pitch)
                let required = pitch * stride * (tiled ? blockHeight : block.rows)
                let blockIndex = sampleIndex * count + i
                let offset = try integer(offsets, blockIndex), length = try integer(counts, blockIndex)
                guard offset <= file.size - pixelDelta else { throw FieldglassError.truncatedTIFFData(url, "Invalid offset.") }
                let start = offset + pixelDelta
                guard start >= file.slot * 2, length > 0, start <= file.size - length,
                      (required - 1) / expansion(info.compression) < length else {
                    throw FieldglassError.truncatedTIFFData(url, "Incomplete pixel block \(i).")
                }
                if info.compression == 1, let direct, block.pitch == width {
                    try file.read(start, block.rows * width * stride, into: direct + block.start)
                    continue
                }
                let byteCount = info.compression == 1 ? required : length
                if encoded.count < byteCount { encoded = [UInt8](repeating: 0, count: byteCount) }
                try encoded.withUnsafeMutableBufferPointer { source in
                    let input = source.baseAddress!
                    try file.read(start, byteCount, into: input)
                    if info.compression == 1 {
                        consume(UnsafeRawPointer(input), block)
                        return
                    }
                    if scratch.count < required { scratch = [UInt8](repeating: 0, count: required) }
                    try scratch.withUnsafeMutableBufferPointer { buffer in
                        let decoded = buffer.baseAddress!
                        switch info.compression {
                        case 32773:
                            try unpackBits(input, length: length, into: decoded, count: required)
                        case 5:
                            try unpackLZW(input, length: length, into: decoded, count: required)
                        default:
                            var size = UInt(required)
                            guard uncompress(decoded, &size, input, UInt(length)) == Z_OK, size == required else {
                                throw FieldglassError.truncatedTIFFData(url, "Invalid Deflate block \(i).")
                            }
                        }
                        consume(UnsafeRawPointer(decoded), block)
                    }
                }
            }
        }

        private func expansion(_ compression: UInt16) -> Int {
            switch compression {
            case 1: return 1
            case 32773: return 64
            case 5: return 4096
            default: return 1032
            }
        }

        private func pixelCount(_ info: TIFFMetadata) throws -> Int {
            let count = info.width * info.height
            guard (count * (info.bitsPerSample / 8) - 1) / expansion(info.compression) < file.size else {
                throw FieldglassError.truncatedTIFFData(url, "Insufficient pixel data for the image dimensions.")
            }
            return count
        }

        func decode(_ info: TIFFMetadata) throws -> [UInt16] {
            if TIFFReader.jpeg2000Compressions.contains(info.compression) {
                return try TIFFReader.decodeGrayscaleWithImageIO(
                    url: url, pageIndex: info.pageIndex,
                    targetWidth: info.width, targetHeight: info.height,
                    invert: info.photometricInterpretation == 0
                )
            }
            let horizontal = try value(317, default: 1) == 2
            let signedInt16 = try info.bitsPerSample == 16 && value(339, default: 1) == 2
            let stride = info.bitsPerSample / 8
            return try [UInt16](unsafeUninitializedCapacity: pixelCount(info)) { output, initialized in
                let native = !horizontal && !signedInt16 && stride == 2 && !bigEndian && info.photometricInterpretation == 1
                try blocks(info, direct: native ? output.baseAddress : nil) { source, block in
                    let destination = output.baseAddress! + block.start
                    if block.pitch == info.width && !horizontal {
                        copy(source, to: destination, count: block.rows * info.width, info: info, signedInt16: signedInt16)
                    } else {
                        for row in 0..<block.rows {
                            copy(source + row * block.pitch * stride, to: destination + row * info.width,
                                 count: block.columns, info: info, horizontal: horizontal, signedInt16: signedInt16)
                        }
                    }
                }
                initialized = output.count
            }
        }

        func decodeUInt8Labels(_ info: TIFFMetadata) throws -> [UInt32] {
            let horizontal = try value(317, default: 1) == 2
            return try [UInt32](unsafeUninitializedCapacity: pixelCount(info)) { output, initialized in
                try blocks(info) { source, block in
                    for row in 0..<block.rows {
                        let rowPtr = source + row * block.pitch
                        var prev: UInt8 = 0
                        for col in 0..<block.columns {
                            let b = rowPtr.load(fromByteOffset: col, as: UInt8.self)
                            prev = horizontal ? (prev &+ b) : b
                            output[block.start + row * info.width + col] = UInt32(prev)
                        }
                    }
                }
                initialized = output.count
            }
        }

        func decodeUInt32(_ info: TIFFMetadata) throws -> [UInt32] {
            let horizontal = try value(317, default: 1) == 2
            return try [UInt32](unsafeUninitializedCapacity: pixelCount(info)) { output, initialized in
                try blocks(info) { source, block in
                    for row in 0..<block.rows {
                        let rowPtr = source + row * block.pitch * 4
                        var prev: UInt32 = 0
                        for col in 0..<block.columns {
                            let word = rowPtr.loadUnaligned(fromByteOffset: col * 4, as: UInt32.self)
                            let native = bigEndian ? UInt32(bigEndian: word) : UInt32(littleEndian: word)
                            prev = horizontal ? (prev &+ native) : native
                            output[block.start + row * info.width + col] = prev
                        }
                    }
                }
                initialized = output.count
            }
        }

        func decodeFloats(_ info: TIFFMetadata) throws -> [Float] {
            let predicted = try value(317, default: 1) == 3
            return try [Float](unsafeUninitializedCapacity: pixelCount(info)) { output, initialized in
                try blocks(info) { source, block in
                    var planes = predicted ? [UInt8](repeating: 0, count: block.pitch * 4) : []
                    for row in 0..<block.rows {
                        let data = source + row * block.pitch * 4
                        if predicted {
                            // Predictor 3 differences byte planes in most-significant-byte-first order.
                            var previous: UInt8 = 0
                            for i in planes.indices {
                                previous &+= data.load(fromByteOffset: i, as: UInt8.self)
                                planes[i] = previous
                            }
                        }
                        for column in 0..<block.columns {
                            let bits: UInt32
                            if predicted {
                                var word: UInt32 = 0
                                for i in 0..<4 { word = (word << 8) | UInt32(planes[i * block.pitch + column]) }
                                bits = word
                            } else {
                                let word = data.loadUnaligned(fromByteOffset: column * 4, as: UInt32.self)
                                bits = bigEndian ? UInt32(bigEndian: word) : UInt32(littleEndian: word)
                            }
                            let sample = Float(bitPattern: bits)
                            output[block.start + row * info.width + column] = sample
                        }
                    }
                }
                initialized = output.count
            }
        }

        // TIFF uses MSB-first LZW with early code-width changes. Each dictionary
        // phrase is a contiguous range in this block's already decoded output.
        private func unpackLZW(_ input: UnsafePointer<UInt8>, length: Int,
                               into output: UnsafeMutablePointer<UInt8>, count: Int) throws {
            var phrases = [(start: Int, length: Int)](repeating: (0, 0), count: 4096)
            var cursor = 0, reservoir = 0, remaining = 0, target = 0
            var bits = 9, next = 258, previous = -1
            let invalid = FieldglassError.truncatedTIFFData(url, "Invalid LZW stream.")
            while target < count {
                while remaining < bits {
                    guard cursor < length else { throw invalid }
                    reservoir = (reservoir << 8) | Int(input[cursor])
                    cursor += 1
                    remaining += 8
                }
                remaining -= bits
                let code = (reservoir >> remaining) & ((1 << bits) - 1)
                if code == 256 {
                    bits = 9
                    next = 258
                    previous = -1
                    continue
                }
                guard code != 257 else { throw invalid }
                if previous >= 0 && next < 4096 {
                    phrases[next] = (previous, target - previous + 1)
                    next += 1
                    if bits < 12 && next == (1 << bits) - 1 { bits += 1 }
                }
                previous = target
                if code < 256 {
                    output[target] = UInt8(code)
                    target += 1
                } else {
                    guard code < next else { throw invalid }
                    let phrase = phrases[code]
                    guard phrase.length <= count - target else { throw invalid }
                    // A phrase may reference its own first byte as its last byte.
                    for i in 0..<phrase.length { output[target + i] = output[phrase.start + i] }
                    target += phrase.length
                }
            }
        }

        private func unpackBits(_ input: UnsafePointer<UInt8>, length: Int,
                                into output: UnsafeMutablePointer<UInt8>, count: Int) throws {
            var source = 0
            var target = 0
            while source < length && target < count {
                let code = Int(input[source])
                source += 1
                if code == 128 { continue }
                let run = code < 128 ? code + 1 : 257 - code
                guard run <= count - target else { break }
                if code < 128 {
                    guard run <= length - source else { break }
                    memcpy(output + target, input + source, run)
                    source += run
                } else {
                    guard source < length else { break }
                    memset(output + target, Int32(input[source]), run)
                    source += 1
                }
                target += run
            }
            guard target == count else {
                throw FieldglassError.truncatedTIFFData(url, "Invalid PackBits run.")
            }
        }

        private func copy(_ source: UnsafeRawPointer, to output: UnsafeMutablePointer<UInt16>,
                          count: Int, info: TIFFMetadata, horizontal: Bool = false, signedInt16: Bool = false) {
            let invert = info.photometricInterpretation == 0
            let swap = bigEndian != (UInt16(bigEndian: 1) == 1)
            if info.bitsPerSample == 16 && !swap && !invert && !horizontal && !signedInt16 {
                memcpy(output, source, count * 2)
                return
            }
            // Predictor 2 resets at each scanline, wraps at the source bit depth, and
            // precedes signed-to-unsigned offset, WhiteIsZero inversion, and promotion of 8-bit values.
            var previous: UInt16 = 0
            for i in 0..<count {
                let sample: UInt16
                if info.bitsPerSample == 8 {
                    let byte = source.load(fromByteOffset: i, as: UInt8.self)
                    previous = horizontal ? (previous + UInt16(byte)) & 255 : UInt16(byte)
                    sample = previous * 257
                } else {
                    let value = source.loadUnaligned(fromByteOffset: i * 2, as: UInt16.self)
                    let native = swap ? value.byteSwapped : value
                    previous = horizontal ? previous &+ native : native
                    // Monotonic offset mapping Int16 [-32768, 32767] -> UInt16 [0, 65535] (Int(s) - Int(Int16.min)).
                    sample = signedInt16 ? (previous ^ 0x8000) : previous
                }
                output[i] = invert ? ~sample : sample
            }
        }
    }
}

extension TIFFPlane {
    /// Anti-aliased integer block-mean downsampler (parallel across CPU cores) for huge >16,384 px stitches,
    /// preserving physical pixel calibration (`physicalSizeXUm * factor`, `physicalSizeYUm * factor`).
    public func downsampledBlockMean(factor: Int) -> TIFFPlane {
        guard factor > 1, width >= factor, height >= factor else { return self }
        let dstW = max(1, (width + factor - 1) / factor)
        let dstH = max(1, (height + factor - 1) / factor)
        let srcW = width
        let srcH = height
        var out = [UInt16](repeating: 0, count: dstW * dstH)
        pixels.withUnsafeBufferPointer { src in
            out.withUnsafeMutableBufferPointer { dst in
                guard let sBase = src.baseAddress, let dBase = dst.baseAddress else { return }
                let sAddr = UInt(bitPattern: sBase)
                let dAddr = UInt(bitPattern: dBase)
                DispatchQueue.concurrentPerform(iterations: dstH) { dy in
                    let sp = UnsafePointer<UInt16>(bitPattern: sAddr)!
                    let dp = UnsafeMutablePointer<UInt16>(bitPattern: dAddr)!
                    let sy0 = dy * factor
                    let sy1 = min(srcH, sy0 + factor)
                    let rowOff = dy * dstW
                    for dx in 0..<dstW {
                        let sx0 = dx * factor
                        let sx1 = min(srcW, sx0 + factor)
                        var sum = 0
                        var cnt = 0
                        for sy in sy0..<sy1 {
                            let sRow = sy * srcW
                            for sx in sx0..<sx1 {
                                sum &+= Int(sp[sRow + sx])
                                cnt &+= 1
                            }
                        }
                        dp[rowOff + dx] = UInt16(clamping: (sum + (cnt >> 1)) / max(1, cnt))
                    }
                }
            }
        }
        let m = metadata
        let scaledMeta = TIFFMetadata(
            width: dstW, height: dstH,
            bitsPerSample: m.bitsPerSample, samplesPerPixel: m.samplesPerPixel,
            compression: m.compression, photometricInterpretation: m.photometricInterpretation,
            isBigEndian: m.isBigEndian, ifdOffset: m.ifdOffset,
            imageDescription: m.imageDescription, pageIndex: m.pageIndex, totalPages: m.totalPages,
            channelName: m.channelName, omeColorRGBA: m.omeColorRGBA,
            physicalSizeXUm: m.physicalSizeXUm.map { $0 * Double(factor) },
            physicalSizeYUm: m.physicalSizeYUm.map { $0 * Double(factor) },
            fileFormat: m.fileFormat, isFloat32Source: m.isFloat32Source,
            floatMin: m.floatMin, floatMax: m.floatMax
        )
        return TIFFPlane(url: url, metadata: scaledMeta, pixels: out)
    }
}
