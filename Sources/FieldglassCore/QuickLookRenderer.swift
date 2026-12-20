import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers
import simd
import zlib

public enum QuickLookRenderer {
    public static func renderPreviewPNG(
        url: URL, maxPixelDimension: Int = 1600, includeMetadataBar: Bool = true
    ) throws -> (pngData: Data, pixelSize: CGSize) {
        if let bitmap = try scientificBitmap(url, limit: maxPixelDimension, metadata: includeMetadataBar) {
            let size = CGSize(width: bitmap.width, height: bitmap.height)
            return (try previewPNG(bitmap), size)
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

    public static func renderThumbnailCGImage(url: URL, maxPixelDimension: Int = 512) throws -> CGImage {
        let remote = VolumeProbe.isRemoteVolume(url)
        // On remote SMB/NFS shares, prefer Imaris's built-in 256×256 `/Thumbnail/Data` (~256 KB single read)
        // instead of transferring multi-MB 3D pyramid chunks for Finder icon thumbnails.
        if remote, url.pathExtension.lowercased() == "ims",
           let embedded = IMSReader.readEmbeddedThumbnail(url: url) {
            return embedded
        }
        if let bitmap = try scientificBitmap(url, limit: maxPixelDimension, metadata: false, remote: remote),
           let image = bitmap.makeImage() { return image }
        return try standardImage(url, limit: maxPixelDimension)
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
                let byteBudget: Int64 = metadata ? 250_000_000 : 64_000_000
                if let fileBytes = VolumeProbe.fileSize(url), fileBytes > byteBudget {
                    return nil
                }
                let remotePixelBudget = metadata ? 12_000_000 : 4_500_000
                if let plane = try TIFFReader.readFirstPageIfWithinBudget(url: url, pixelLimit: remotePixelBudget) {
                    return try rasterize(plane, limit: maximum, metadata: metadata)
                }
                return nil
            }
            // Local volume: full IFD index with Quick Look memory budget.
            let index = try TIFFReader.inspectStack(url: url)
            let info = index.metadata
            let pixelLimit = info.isFloat32Source ? 9_500_000 : (info.compression == 1 ? 28_000_000 : 18_000_000)
            if info.width * info.height <= pixelLimit {
                let page = index.pageIndex(c: 0, z: index.sizeZ / 2, t: 0)
                let plane = try TIFFReader.readPlane(index: index, pageIndex: page)
                return try rasterize(plane, limit: maximum, metadata: metadata)
            }
        } catch FieldglassError.unsupportedTIFFFormat, FieldglassError.invalidTIFFHeader {
            // RGB, unsupported encodings, and other ImageIO formats keep their own colors and orientation.
        }
        return nil
    }

    /// Streams up to 4 channels in a **single HDF5 open** from the smallest matching Imaris pyramid level
    /// into a false-color composite, with strict network-share budgets so remote mounts stay fast.
    private static func imarisBitmap(_ url: URL, limit: Int, metadata: Bool, remote: Bool) throws -> CGContext? {
        let (index, planes) = try IMSReader.readQuickLookCompositePlanes(
            url: url, targetMaxEdge: limit, maxChannels: 4, remoteShare: remote
        )
        guard !planes.isEmpty else { return nil }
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

    private static func rasterize(_ plane: TIFFPlane, limit: Int, metadata: Bool) throws -> CGContext {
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
        let columns = (0..<width).map { (2 * $0 + 1) * plane.width / (2 * width) }
        if DIPSInspector.isLabelMaskFilename(plane.url.path) {
            for y in 0..<height {
                let row = ((2 * y + 1) * plane.height / (2 * height)) * plane.width
                for x in 0..<width {
                    output[y * width + x] = HeadlessExporter.labelPixel(plane.pixels, at: row + columns[x], width: plane.width)
                }
            }
            if metadata && width >= 320 && height >= 100 {
                let count = DIPSInspector.countUniqueLabels(in: plane.pixels)
                drawBar(context, label: "Cell labels", details: "\(plane.width)×\(plane.height)    \(count) cells",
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
        let scale = 255 / Float(window.white - window.black)
        let lut = (0...65535).map { level -> SIMD4<UInt8> in
            let value = min(255, max(0, Float(level - Int(window.black)) * scale))
            return SIMD4(UInt8(value * tint.r + 0.5), UInt8(value * tint.g + 0.5), UInt8(value * tint.b + 0.5), 255)
        }
        for y in 0..<height {
            let row = ((2 * y + 1) * plane.height / (2 * height)) * plane.width
            for x in 0..<width {
                output[y * width + x] = lut[Int(plane.pixels[row + columns[x]])]
            }
        }
        if metadata && width >= 320 && height >= 100 {
            let label = wavelength.map { "\($0) nm" } ?? plane.metadata.channelName ?? plane.url.lastPathComponent
            let bits = plane.metadata.bitsPerSample
            let divisor: UInt16 = bits == 8 ? 257 : 1
            let format = plane.metadata.isFloat32Source ? "float32→u16" : "uint\(bits)"
            let details = "\(plane.width)×\(plane.height) \(format)    "
                + "1–99%: \(window.black / divisor)–\(window.white / divisor)    "
                + "med \(stats.median / divisor)    max \(stats.maxValue / divisor)"
            drawBar(context, label: label, details: details, tint: tint, clip: stats.hasClipWarning && !plane.metadata.isFloat32Source)
        }
        return context
    }

    // Quick Look consumes the preview in memory. Stored DEFLATE blocks avoid spending
    // most of the preview time compressing noisy fluorescence data for a transient reply.
    private static func previewPNG(_ bitmap: CGContext) throws -> Data {
        guard let pixels = bitmap.data else { throw FieldglassError.exportFailed("Missing preview pixels.") }
        let rowBytes = bitmap.width * 4
        var rows = Data(count: (rowBytes + 1) * bitmap.height)
        rows.withUnsafeMutableBytes { bytes in
            for y in 0..<bitmap.height {
                // Filter zero is followed by opaque, unpremultiplied-equivalent RGBA.
                let start = bytes.baseAddress! + y * (rowBytes + 1)
                memcpy(start + 1, pixels + y * bitmap.bytesPerRow, rowBytes)
            }
        }
        var length = compressBound(UInt(rows.count))
        var compressed = Data(count: Int(length))
        let status = compressed.withUnsafeMutableBytes { destination in
            rows.withUnsafeBytes { source in
                compress2(destination.bindMemory(to: UInt8.self).baseAddress, &length,
                          source.bindMemory(to: UInt8.self).baseAddress, UInt(source.count), Z_NO_COMPRESSION)
            }
        }
        guard status == Z_OK else { throw FieldglassError.exportFailed("Cannot encode the preview rows.") }
        compressed.count = Int(length)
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
        let header = bigEndian(bitmap.width) + bigEndian(bitmap.height) + Data([8, 6, 0, 0, 0])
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
