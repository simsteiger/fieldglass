import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers
import simd
import zlib

public enum QuickLookRenderer {
    private final class RenderThrottle: @unchecked Sendable {
        private let semaphore = DispatchSemaphore(value: 2)

        func withPermit<T>(_ body: () throws -> T) rethrows -> T {
            semaphore.wait()
            defer { semaphore.signal() }
            return try body()
        }
    }

    private static let renderThrottle = RenderThrottle()

    /// Pixel budgets protecting the Quick Look extension from massive 100+ MP flat TIFFs
    /// and keeping peak RAM safely <= 64 MB (well below macOS's ~120 MB Quick Look jetsam ceiling).
    private static func tiffPixelBudget(
        isFloat32: Bool,
        compression: UInt16,
        isSingleStrip: Bool = false,
        isRemote: Bool = false
    ) -> Int {
        if isRemote {
            return isFloat32 ? 4_500_000 : 5_000_000
        }
        if compression == 1 {
            return isFloat32 ? 5_000_000 : 18_000_000
        }
        if isSingleStrip {
            // Single-strip (or huge-strip) Deflate/LZW holds output + compressed + decompressed strip
            // simultaneously (~6 B/px for uint16, ~12 B/px for float32); cap to stay well below Quick Look jetsam.
            return isFloat32 ? 5_000_000 : 8_000_000
        }
        return isFloat32 ? 5_000_000 : 17_000_000
    }

    private static func pyramidMaxDimensionWithinBudget(
        levels: [TIFFPyramidLevel],
        isFloat32: Bool,
        targetLimit: Int
    ) -> Int? {
        func isWithinBudget(_ level: TIFFPyramidLevel) -> Bool {
            let (px, overflow) = level.width.multipliedReportingOverflow(by: level.height)
            guard !overflow, px > 0 else { return false }
            return px <= tiffPixelBudget(
                isFloat32: isFloat32,
                compression: level.compression,
                isSingleStrip: level.compression != 1
            )
        }
        let inBudget = levels.filter(isWithinBudget)
        guard !inBudget.isEmpty else { return nil }
        let candidateMaxDim: Int
        if let fit = inBudget.first(where: { max($0.width, $0.height) <= targetLimit }) {
            candidateMaxDim = max(fit.width, fit.height)
        } else if let smallest = inBudget.last {
            candidateMaxDim = min(targetLimit, max(smallest.width, smallest.height))
        } else {
            return nil
        }
        // Verify the exact level `readOptimalPyramidLevel` will pick is strictly within budget.
        guard let selected = levels.first(where: { max($0.width, $0.height) <= candidateMaxDim }) ?? levels.last,
              isWithinBudget(selected) else {
            return nil
        }
        return candidateMaxDim
    }

    public static func renderPreviewPNG(
        url: URL, maxPixelDimension: Int = 1600, includeMetadataBar: Bool = true
    ) throws -> (pngData: Data, pixelSize: CGSize) {
        try renderThrottle.withPermit {
            try autoreleasepool {
                var compressedScientific: (compressed: Data, width: Int, height: Int)?
                try autoreleasepool {
                    if let bitmap = try scientificBitmap(url, limit: maxPixelDimension, metadata: includeMetadataBar) {
                        compressedScientific = try compressPreviewScanlines(bitmap)
                    }
                }
                if let encoded = compressedScientific {
                    let png = wrapPreviewPNG(compressed: encoded.compressed, width: encoded.width, height: encoded.height)
                    return (png, CGSize(width: encoded.width, height: encoded.height))
                }
                let image = try standardImage(url, limit: maxPixelDimension)
                let size = CGSize(width: image.width, height: image.height)
                let data = NSMutableData()
                guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
                    throw FieldglassError.exportFailed("Cannot create the preview PNG.")
                }
                CGImageDestinationAddImage(destination, image, nil)
                guard CGImageDestinationFinalize(destination) else {
                    throw FieldglassError.exportFailed("Cannot encode the preview PNG.")
                }
                return (data as Data, size)
            }
        }
    }

    public static func renderThumbnailCGImage(url: URL, maxPixelDimension: Int = 512) throws -> CGImage {
        try renderThrottle.withPermit {
            try autoreleasepool {
                let remote = VolumeProbe.isRemoteVolume(url)
                let isIMS = url.pathExtension.lowercased() == "ims"
                // On remote SMB/NFS shares, prefer Imaris's built-in 256×256 `/Thumbnail/Data` (~256 KB single read)
                // instead of transferring multi-MB 3D pyramid chunks for Finder icon thumbnails.
                if remote, isIMS,
                   let embedded = IMSReader.readEmbeddedThumbnail(url: url) {
                    return embedded
                }
                do {
                    if let bitmap = try scientificBitmap(url, limit: maxPixelDimension, metadata: false, remote: remote),
                       let image = bitmap.makeImage() {
                        return image
                    }
                } catch {
                    // Fall back to Imaris's embedded `/Thumbnail/Data` when a local `.ims` exceeds Quick Look budget.
                    if isIMS, let embedded = IMSReader.readEmbeddedThumbnail(url: url) {
                        return embedded
                    }
                    throw error
                }
                return try standardImage(url, limit: maxPixelDimension)
            }
        }
    }

    private static func scientificBitmap(_ url: URL, limit: Int, metadata: Bool, remote: Bool? = nil) throws -> CGContext? {
        let isRemote = remote ?? VolumeProbe.isRemoteVolume(url)
        let maximum = max(1, limit)
        if url.pathExtension.lowercased() == "ims" {
            return try imarisBitmap(url, limit: maximum, metadata: metadata, remote: isRemote)
        }
        do {
            if isRemote {
                // Network-share guard: never walk 500 IFDs over SMB and cap byte/pixel reads tightly
                // so browsing huge `/Volumes/...` microscopy folders never stalls Finder.
                let byteBudget: Int64 = metadata ? 128_000_000 : 48_000_000
                if let fileBytes = VolumeProbe.fileSize(url), fileBytes > byteBudget {
                    throw FieldglassError.fileUnreadable(url, "Remote file exceeds Quick Look byte budget.")
                }
                let remotePixelBudget = tiffPixelBudget(isFloat32: false, compression: 1, isRemote: true)
                let remoteFloat32Budget = tiffPixelBudget(isFloat32: true, compression: 1, isRemote: true)
                if let plane = try TIFFReader.readFirstPageIfWithinBudget(
                    url: url,
                    pixelLimit: remotePixelBudget,
                    float32PixelLimit: remoteFloat32Budget
                ) {
                    return try rasterize(plane, limit: maximum, metadata: metadata)
                }
                throw FieldglassError.fileUnreadable(url, "Remote scientific TIFF exceeds Quick Look pixel budget.")
            }
            // Local volume: bypass persistent stack cache so Quick Look extensions never retain stale/heavy entries.
            let index = try TIFFReader.inspectStack(url: url, bypassCache: true)
            let info = index.metadata
            let stripLayout = TIFFReader.readFirstPageStripLayout(url: url)
            let isSingleStrip: Bool = {
                guard let layout = stripLayout, !layout.isTiled else { return false }
                return layout.stripCount <= 2 || layout.rowsPerStrip * 2 >= info.height
            }()
            let pixelLimit = tiffPixelBudget(
                isFloat32: info.isFloat32Source,
                compression: info.compression,
                isSingleStrip: isSingleStrip
            )
            let (pixelCount, pixelOverflow) = info.width.multipliedReportingOverflow(by: info.height)
            let page = index.pageIndex(c: 0, z: index.sizeZ / 2, t: 0)
            if !pixelOverflow, pixelCount > 0, pixelCount <= pixelLimit {
                let plane = try TIFFReader.readPlane(index: index, pageIndex: page)
                return try rasterize(plane, limit: maximum, metadata: metadata)
            }
            // Over-budget scientific TIFF: attempt an in-budget SubIFD/pyramid level instead of falling through
            // to ImageIO full Level-0 decode (which would trigger a ~120 MB Quick Look jetsam kill).
            let pyramidLevels = (try? TIFFReader.inspectPyramidLevels(url: url)) ?? []
            if let pyramidMaxDim = pyramidMaxDimensionWithinBudget(
                levels: pyramidLevels, isFloat32: info.isFloat32Source, targetLimit: maximum
            ) {
                let (plane, _, _) = try TIFFReader.readOptimalPyramidLevel(
                    url: url, maxDimension: pyramidMaxDim, bypassCache: true
                )
                return try rasterize(
                    plane,
                    limit: maximum,
                    metadata: metadata,
                    displayDimensions: (info.width, info.height)
                )
            }
            // Very large (>16,384 px / over-budget) uncompressed striped flat TIFF without pyramid:
            // read every n-th row via positional pread (row-strided subsampling) so Quick Look renders fast without OOM.
            if info.compression == 1,
               let subsampled = try TIFFReader.readSubsampledUncompressedStripedPlane(
                   index: index, pageIndex: page, maxDimension: maximum
               ) {
                return try rasterize(
                    subsampled,
                    limit: maximum,
                    metadata: metadata,
                    displayDimensions: (info.width, info.height)
                )
            }
            throw FieldglassError.fileUnreadable(
                url,
                "Scientific TIFF (\(info.width)×\(info.height)) exceeds Quick Look memory budget (\(pixelLimit) px) with no pyramid level within budget."
            )
        } catch FieldglassError.invalidTIFFHeader {
            // Non-TIFF formats (PNG, JPEG, WebP, HEIC, etc.) fall back to ImageIO.
            return nil
        } catch FieldglassError.unsupportedTIFFFormat {
            // Decode & colorize 32-bit unsigned integer label mask TIFFs directly instead of failing in ImageIO.
            if let colorInfo = TIFFReader.readFirstPageColorInfo(url: url),
               colorInfo.samplesPerPixel == 1,
               (colorInfo.photometric == 0 || colorInfo.photometric == 1),
               let dims = try? TIFFReader.readFirstPageDimensions(url: url) {
                let stripLayout = TIFFReader.readFirstPageStripLayout(url: url)
                let compression = stripLayout?.compression ?? 1
                let isSingleStrip: Bool = {
                    guard let layout = stripLayout, !layout.isTiled else { return false }
                    return layout.stripCount <= 2 || layout.rowsPerStrip * 2 >= dims.height
                }()
                let fallbackLimit = tiffPixelBudget(
                    isFloat32: colorInfo.bitsPerSample >= 32,
                    compression: compression,
                    isSingleStrip: isSingleStrip,
                    isRemote: isRemote
                )
                let (px, ov) = dims.width.multipliedReportingOverflow(by: dims.height)

                if colorInfo.bitsPerSample == 32 && colorInfo.sampleFormat == 1 {
                    if !ov && px > 0 && px <= fallbackLimit {
                        let mask32 = try TIFFReader.readMaskUInt32(url: url)
                        return try rasterizeMask32(mask32, limit: maximum, metadata: metadata)
                    }
                    if !isRemote, compression == 1, stripLayout?.isTiled == false,
                       let sub = try TIFFReader.readSubsampledUncompressedStripedMaskUInt32(
                           url: url, maxDimension: maximum
                       ) {
                        return try rasterizeMask32(
                            sub.mask,
                            limit: maximum,
                            metadata: metadata,
                            displayDimensions: (sub.fullWidth, sub.fullHeight)
                        )
                    }
                    throw FieldglassError.fileUnreadable(
                        url,
                        "32-bit label mask TIFF (\(dims.width)×\(dims.height)) exceeds Quick Look memory budget (\(fallbackLimit) px)."
                    )
                }

                if ov || px > fallbackLimit {
                    throw FieldglassError.fileUnreadable(
                        url,
                        "Scientific TIFF (\(dims.width)×\(dims.height)) exceeds Quick Look memory budget."
                    )
                }
            }
            return nil
        }
    }

    /// Streams up to 4 channels in a **single HDF5 open** from the smallest matching Imaris pyramid level
    /// into a false-color composite, with strict network-share budgets so remote mounts stay fast.
    private static func imarisBitmap(_ url: URL, limit: Int, metadata: Bool, remote: Bool) throws -> CGContext? {
        let maxPixelsPerChannel = 2_500_000
        let imsOutputEdge = min(limit, 1580) // 1580×1580 = 2.496 MP <= 2.5 MP/ch ceiling
        let (index, planes) = try IMSReader.readQuickLookCompositePlanes(
            url: url, targetMaxEdge: limit, maxChannels: 4, remoteShare: remote, maxOutputEdge: imsOutputEdge
        )
        guard !planes.isEmpty else {
            throw FieldglassError.fileUnreadable(url, "Imaris file contains no renderable channels.")
        }
        for plane in planes {
            let (px, ov) = plane.width.multipliedReportingOverflow(by: plane.height)
            guard !ov, px > 0, px <= maxPixelsPerChannel else {
                throw FieldglassError.fileUnreadable(
                    url,
                    "IMS channel plane (\(plane.width)×\(plane.height)) exceeds Quick Look per-channel budget (\(maxPixelsPerChannel) px)."
                )
            }
        }
        guard index.width > 0, index.height > 0 else {
            throw FieldglassError.fileUnreadable(url, "Imaris file has invalid image dimensions.")
        }
        let ratio = min(1, Double(limit) / Double(max(index.width, index.height)))
        let width = max(1, Int((Double(index.width) * ratio).rounded()))
        let height = max(1, Int((Double(index.height) * ratio).rounded()))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
              ), let data = context.data else {
            throw FieldglassError.exportFailed("Cannot allocate the Imaris Quick Look bitmap.")
        }

        let channelCount = planes.count
        let midZ = index.sizeZ / 2
        var accum = [SIMD3<Float>](repeating: .zero, count: width * height)

        let nms = (0..<channelCount).map { index.channelNames[$0].flatMap(ChannelLoader.parseWavelengthNm) }
        let nmSet = Set(nms.compactMap { $0 })
        let farRedMagenta = nmSet.contains(405) && nmSet.contains(488) && !nmSet.contains(561) && !nmSet.contains(594)

        var used = Set<ChannelTint>()
        var anyClip = false
        for (c, plane) in planes.enumerated() {
            let stats = HistogramMath.computeStats(pixels: plane.pixels)
            if stats.hasClipWarning && !plane.metadata.isFloat32Source { anyClip = true }
            let window = HistogramMath.defaultWindow(for: stats)
            let nm = plane.metadata.channelName.flatMap(ChannelLoader.parseWavelengthNm) ?? nms[c]
            var tint: ChannelTint
            if nm == nil, let rgba = plane.metadata.omeColorRGBA {
                tint = ChannelLoader.metadataTint(rgba)
            } else if farRedMagenta, let nm, [637, 640, 647].contains(nm), !used.contains(.magenta) {
                tint = .magenta
            } else {
                tint = ChannelLoader.defaultTint(forWavelengthNm: nm, fallbackIndex: c)
                if used.contains(tint) { tint = ChannelTint.presets.first { !used.contains($0) } ?? tint }
            }
            used.insert(tint)
            let invRange = 1 / Float(max(1, Int(window.white) - Int(window.black)))
            let rgbTint = SIMD3<Float>(tint.r, tint.g, tint.b)
            let pw = plane.width, ph = plane.height
            let cols = (0..<width).map { min(pw - 1, (2 * $0 + 1) * pw / (2 * width)) }
            for y in 0..<height {
                let srcRow = min(ph - 1, (2 * y + 1) * ph / (2 * height)) * pw
                let dstRow = y * width
                for x in 0..<width {
                    let v = plane.pixels[srcRow + cols[x]]
                    let t = min(1, max(0, Float(Int(v) - Int(window.black)) * invRange))
                    accum[dstRow + x] += rgbTint * t
                }
            }
        }

        let output = data.bindMemory(to: SIMD4<UInt8>.self, capacity: width * height)
        for i in 0..<(width * height) {
            let clamped = simd_clamp(accum[i], .zero, SIMD3(repeating: 1))
            output[i] = SIMD4(SIMD3<UInt8>(clamped * 255 + 0.5), 255)
        }

        if metadata && width >= 320 && height >= 100 {
            let cal = index.physicalSizeXUm.map { String(format: "  %.3f µm/px", $0) } ?? ""
            let details = "\(index.width)×\(index.height)  \(index.sizeC) ch  Z \(midZ + 1)/\(index.sizeZ)\(cal)"
            drawBar(context, label: "Imaris IMS", details: details, tint: .magenta, clip: anyClip)
        }
        return context
    }

    private static func standardImage(_ url: URL, limit: Int) throws -> CGImage {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, limit)
        ]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw FieldglassError.fileUnreadable(url, "ImageIO could not render a thumbnail.")
        }
        return image
    }

    private static func rasterizeMask32(
        _ mask: MaskPlane,
        limit: Int,
        metadata: Bool,
        displayDimensions: (width: Int, height: Int)? = nil
    ) throws -> CGContext {
        let ratio = min(1, Double(limit) / Double(max(mask.width, mask.height)))
        let width = max(1, Int((Double(mask.width) * ratio).rounded()))
        let height = max(1, Int((Double(mask.height) * ratio).rounded()))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
              ), let data = context.data else {
            throw FieldglassError.exportFailed("Cannot allocate the Quick Look 32-bit mask bitmap.")
        }
        let output = data.bindMemory(to: SIMD4<UInt8>.self, capacity: width * height)
        let columns = (0..<width).map { min(mask.width - 1, (2 * $0 + 1) * mask.width / (2 * width)) }
        for y in 0..<height {
            let row = min(mask.height - 1, (2 * y + 1) * mask.height / (2 * height)) * mask.width
            for x in 0..<width {
                output[y * width + x] = HeadlessExporter.labelPixel32(mask.labels, at: row + columns[x], width: mask.width)
            }
        }
        if metadata && width >= 320 && height >= 100 {
            let dims = displayDimensions ?? (mask.width, mask.height)
            let countNote = displayDimensions == nil ? "    \(mask.uniqueCellCount) cells" : "    sampled"
            drawBar(
                context,
                label: "Cell labels",
                details: "\(dims.width)×\(dims.height) uint32\(countNote)",
                tint: .cyan,
                clip: false
            )
        }
        return context
    }

    private static func rasterize(
        _ plane: TIFFPlane,
        limit: Int,
        metadata: Bool,
        displayDimensions: (width: Int, height: Int)? = nil
    ) throws -> CGContext {
        let ratio = min(1, Double(limit) / Double(max(plane.width, plane.height)))
        let width = max(1, Int((Double(plane.width) * ratio).rounded()))
        let height = max(1, Int((Double(plane.height) * ratio).rounded()))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
              ), let data = context.data else {
            throw FieldglassError.exportFailed("Cannot allocate the Quick Look bitmap.")
        }
        let output = data.bindMemory(to: SIMD4<UInt8>.self, capacity: width * height)
        let columns = (0..<width).map { min(plane.width - 1, (2 * $0 + 1) * plane.width / (2 * width)) }
        let dims = displayDimensions ?? (plane.width, plane.height)
        if DIPSInspector.isLabelMaskFilename(plane.url.path) {
            for y in 0..<height {
                let row = min(plane.height - 1, (2 * y + 1) * plane.height / (2 * height)) * plane.width
                for x in 0..<width {
                    output[y * width + x] = HeadlessExporter.labelPixel(plane.pixels, at: row + columns[x], width: plane.width)
                }
            }
            if metadata && width >= 320 && height >= 100 {
                let count = DIPSInspector.countUniqueLabels(in: plane.pixels)
                drawBar(context, label: "Cell labels", details: "\(dims.width)×\(dims.height)    \(count) cells",
                        tint: .cyan, clip: false)
            }
            return context
        }
        let stats = HistogramMath.computeStats(pixels: plane.pixels)
        let window = HistogramMath.defaultWindow(for: stats)
        let wavelength = plane.metadata.channelName.flatMap { ChannelLoader.parseWavelengthNm(from: $0) }
            ?? ChannelLoader.parseWavelengthNm(from: plane.url.lastPathComponent)
            ?? ChannelLoader.folderWavelength(plane.url.deletingLastPathComponent())
        let tint = wavelength.map { ChannelLoader.defaultTint(forWavelengthNm: $0, fallbackIndex: 0) }
            ?? plane.metadata.omeColorRGBA.map(ChannelLoader.metadataTint) ?? .gray
        let scale = 255 / Float(max(1, Int(window.white) - Int(window.black)))
        let lut = (0...65535).map { level -> SIMD4<UInt8> in
            let value = min(255, max(0, Float(level - Int(window.black)) * scale))
            return SIMD4(UInt8(value * tint.r + 0.5), UInt8(value * tint.g + 0.5), UInt8(value * tint.b + 0.5), 255)
        }
        for y in 0..<height {
            let row = min(plane.height - 1, (2 * y + 1) * plane.height / (2 * height)) * plane.width
            for x in 0..<width {
                output[y * width + x] = lut[Int(plane.pixels[row + columns[x]])]
            }
        }
        if metadata && width >= 320 && height >= 100 {
            let label = wavelength.map { "\($0) nm" } ?? plane.metadata.channelName ?? plane.url.lastPathComponent
            let bits = plane.metadata.bitsPerSample
            let divisor: UInt16 = bits == 8 ? 257 : 1
            let format = plane.metadata.isFloat32Source ? "float32→u16" : "uint\(bits)"
            let details = "\(dims.width)×\(dims.height) \(format)    "
                + "1–99%: \(window.black / divisor)–\(window.white / divisor)    "
                + "med \(stats.median / divisor)    max \(stats.maxValue / divisor)"
            drawBar(context, label: label, details: details, tint: tint, clip: stats.hasClipWarning && !plane.metadata.isFloat32Source)
        }
        return context
    }

    // Quick Look consumes the preview in memory. Stored DEFLATE blocks avoid spending
    // most of the preview time compressing noisy fluorescence data for a transient reply.
    // Splitting scanline compression from PNG wrapping allows `rows` AND `bitmap` to be released
    // inside `autoreleasepool` before allocating the final PNG container, keeping peak RAM well below jetsam.
    private static func compressPreviewScanlines(_ bitmap: CGContext) throws -> (compressed: Data, width: Int, height: Int) {
        let width = bitmap.width
        let height = bitmap.height
        let compressed: Data = try autoreleasepool {
            guard let pixels = bitmap.data else { throw FieldglassError.exportFailed("Missing preview pixels.") }
            let rowBytes = width * 4
            var rows = Data(count: (rowBytes + 1) * height)
            rows.withUnsafeMutableBytes { bytes in
                for y in 0..<height {
                    // Filter zero is followed by opaque, unpremultiplied-equivalent RGBA.
                    let start = bytes.baseAddress! + y * (rowBytes + 1)
                    memcpy(start + 1, pixels + y * bitmap.bytesPerRow, rowBytes)
                }
            }
            var length = compressBound(UInt(rows.count))
            var encoded = Data(count: Int(length))
            let status = encoded.withUnsafeMutableBytes { destination in
                rows.withUnsafeBytes { source in
                    compress2(destination.bindMemory(to: UInt8.self).baseAddress, &length,
                              source.bindMemory(to: UInt8.self).baseAddress, UInt(source.count), Z_NO_COMPRESSION)
                }
            }
            rows = Data()
            guard status == Z_OK else { throw FieldglassError.exportFailed("Cannot encode the preview rows.") }
            encoded.count = Int(length)
            return encoded
        }
        return (compressed, width, height)
    }

    private static func wrapPreviewPNG(compressed: Data, width: Int, height: Int) -> Data {
        var png = Data([137, 80, 78, 71, 13, 10, 26, 10])
        png.reserveCapacity(compressed.count + 80)
        func bigEndian(_ number: Int) -> Data {
            withUnsafeBytes(of: UInt32(number).bigEndian) { Data($0) }
        }
        func chunk(_ name: String, _ payload: Data) {
            png.append(bigEndian(payload.count))
            let start = png.count
            png.append(contentsOf: name.utf8)
            png.append(payload)
            let checksum = png.withUnsafeBytes { bytes in
                crc32(0, bytes.bindMemory(to: UInt8.self).baseAddress! + start, UInt32(payload.count + 4))
            }
            png.append(bigEndian(Int(checksum)))
        }
        let header = bigEndian(width) + bigEndian(height) + Data([8, 6, 0, 0, 0])
        chunk("IHDR", header)
        chunk("sRGB", Data([0]))
        chunk("IDAT", compressed)
        chunk("IEND", Data())
        return png
    }

    private static func drawBar(
        _ context: CGContext, label: String, details: String, tint: ChannelTint, clip: Bool
    ) {
        let width = CGFloat(context.width)
        let size = min(24, width / 55)
        let height = size * 3.2
        let inset = size * 1.2
        let baseline = (height - size) / 2 + size * 0.15
        context.setFillColor(red: 0.025, green: 0.045, blue: 0.075, alpha: 0.88)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        func line(_ text: String, _ color: CGColor, bold: Bool = false) -> CTLine {
            let font = CTFontCreateWithName((bold ? "Menlo-Bold" : "Menlo-Regular") as CFString, size, nil)
            let string = NSAttributedString(string: text, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): color
            ])
            return CTLineCreateWithAttributedString(string)
        }
        var right = width - inset
        if clip {
            let rect = CGRect(x: right - 3.6 * size, y: 0.72 * size, width: 3.6 * size, height: 1.76 * size)
            context.setFillColor(red: 1, green: 0.68, blue: 0.22, alpha: 1)
            context.addPath(CGPath(roundedRect: rect, cornerWidth: size * 0.32, cornerHeight: size * 0.32, transform: nil))
            context.fillPath()
            context.textPosition = CGPoint(x: rect.minX + 0.59 * size, y: baseline)
            CTLineDraw(line("CLIP", CGColor(gray: 0.07, alpha: 1), bold: true), context)
            right = rect.minX - inset
        }
        let values = line(details, CGColor(gray: 0.93, alpha: 1))
        let x = right - CGFloat(CTLineGetTypographicBounds(values, nil, nil, nil))
        context.textPosition = CGPoint(x: x, y: baseline)
        CTLineDraw(values, context)
        let color = CGColor(red: CGFloat(tint.r), green: CGFloat(tint.g), blue: CGFloat(tint.b), alpha: 1)
        let title = line(label, color, bold: true)
        let available = max(0, x - 2 * inset)
        context.textPosition = CGPoint(x: inset, y: baseline)
        if let truncated = CTLineCreateTruncatedLine(title, available, .end, line("…", color, bold: true)) {
            CTLineDraw(truncated, context)
        }
    }
}
