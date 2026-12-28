import CoreGraphics
import Foundation
import ImageIO
import zlib

// MARK: - Universal Mainstream & Scientific Image Format Readers (PNG/JPG/WebP/HEIC, NumPy .npy, NRRD .nrrd, Bio-Formats)

public enum UniversalFormatKind: String, Sendable, Equatable {
    case tiffOrIMS
    case standardImage   // .png, .jpg, .jpeg, .webp, .heic, .bmp, .jp2
    case numpy           // .npy
    case nrrd            // .nrrd
    case omeZarr         // .zarr directory (NGFF v0.4)
    case bioFormats      // .czi, .nd2, .lif, .lsm, .oib, .oif, .vsi

    public static let standardImageExtensions: Set<String> = ["png", "jpg", "jpeg", "webp", "heic", "heif", "bmp", "jp2"]
    public static let tiffExtensions: Set<String> = ["tif", "tiff", "btf", "tf8", "qptiff", "svs", "ims"]
    public static let bioFormatsExtensions: Set<String> = ["czi", "nd2", "lif", "lsm", "oib", "oif", "vsi"]

    public static func detect(_ url: URL) -> UniversalFormatKind {
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
            if OMEZarrReader.isOMEZarrDirectory(url) { return .omeZarr }
            return .tiffOrIMS
        }
        let ext = url.pathExtension.lowercased()
        if ext == "npy" { return .numpy }
        if ext == "nrrd" { return .nrrd }
        if standardImageExtensions.contains(ext) { return .standardImage }
        if bioFormatsExtensions.contains(ext) { return .bioFormats }
        return .tiffOrIMS
    }
}

// MARK: - 1. Standard ImageIO Reader (Lossless 16-bit Grayscale/RGB PNG, 8-bit Monochrome & sRGB PNG/JPEG/WebP/HEIC)

public enum StandardImageReader {
    public static func load(url: URL) throws -> ChannelBundle {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            throw FieldglassError.fileUnreadable(url, "ImageIO could not decode \(url.lastPathComponent).")
        }
        let width = cg.width
        let height = cg.height
        guard width > 0, height > 0 else {
            throw FieldglassError.fileUnreadable(url, "Image has zero dimensions.")
        }
        // Overflow guard covering both 8-bit RGBA (4 bytes/px) and 16-bit RGBA (8 bytes/px).
        guard width <= Int.max / 8 / height else {
            throw FieldglassError.fileUnreadable(url, "Image dimensions \(width)×\(height) overflow buffer limits.")
        }

        let orientation = readOrientation(from: src)
        let fmt = url.pathExtension.uppercased()
        let numComponents = cg.colorSpace?.numberOfComponents ?? 3
        let isGray = (numComponents == 1)
        let is16Bit = (cg.bitsPerComponent == 16)

        if isGray && is16Bit {
            // Preserve true 16-bit scientific grayscale PNGs losslessly without CoreGraphics gamma transfer!
            let rawPixels = try decodeRawGray16(cg: cg, width: width, height: height, url: url)
            let oriented = applyOrientation(rawPixels, width: width, height: height, orientation: orientation)
            let meta = TIFFMetadata(
                width: oriented.width, height: oriented.height, bitsPerSample: 16, samplesPerPixel: 1,
                compression: 1, photometricInterpretation: 1, isBigEndian: false,
                ifdOffset: 0, imageDescription: nil, fileFormat: "\(fmt) (16-bit)"
            )
            let plane = TIFFPlane(url: url, metadata: meta, pixels: oriented.pixels)
            let stats = HistogramMath.computeStats(pixels: oriented.pixels)
            let win = HistogramMath.defaultWindow(for: stats)
            let ch = LoadedChannel(
                index: 0, label: url.deletingPathExtension().lastPathComponent, wavelengthNm: nil,
                plane: plane, stats: stats, rawSiblingURL: nil, rawPlane: nil,
                display: ChannelDisplaySettings(blackPoint: win.black, whitePoint: win.white, tint: .gray, lut: .grayscale)
            )
            return ChannelBundle(
                title: url.lastPathComponent, sourceDirectory: url.deletingLastPathComponent(),
                width: oriented.width, height: oriented.height, channels: [ch], isStandardRGB: false,
                physicalSizeXUm: nil, fileFormat: "\(fmt) 16-bit", isLabelMask: false,
                maskURL: nil, maskPlane: nil, maskCellCount: 0, stackDimensions: nil,
                sourceURLs: [url]
            )
        }

        if isGray {
            // 8-bit (or sub-8-bit) monochrome grayscale image stays single-channel grayscale.
            let rawPixels = try decodeGray8ToUInt16(cg: cg, width: width, height: height, url: url)
            let oriented = applyOrientation(rawPixels, width: width, height: height, orientation: orientation)
            let meta = TIFFMetadata(
                width: oriented.width, height: oriented.height, bitsPerSample: 8, samplesPerPixel: 1,
                compression: 1, photometricInterpretation: 1, isBigEndian: false,
                ifdOffset: 0, imageDescription: nil, fileFormat: "\(fmt) (8-bit)",
                intensityCalibration: IntensityCalibration(scale: 1.0 / 257.0, offset: 0.0, sourceType: "uint8")
            )
            let plane = TIFFPlane(url: url, metadata: meta, pixels: oriented.pixels)
            let stats = HistogramMath.computeStats(pixels: oriented.pixels)
            let win = HistogramMath.defaultWindow(for: stats)
            let ch = LoadedChannel(
                index: 0, label: url.deletingPathExtension().lastPathComponent, wavelengthNm: nil,
                plane: plane, stats: stats, rawSiblingURL: nil, rawPlane: nil,
                display: ChannelDisplaySettings(blackPoint: win.black, whitePoint: win.white, tint: .gray, lut: .grayscale)
            )
            return ChannelBundle(
                title: url.lastPathComponent, sourceDirectory: url.deletingLastPathComponent(),
                width: oriented.width, height: oriented.height, channels: [ch], isStandardRGB: false,
                physicalSizeXUm: nil, fileFormat: "\(fmt) 8-bit", isLabelMask: false,
                maskURL: nil, maskPlane: nil, maskCellCount: 0, stackDimensions: nil,
                sourceURLs: [url]
            )
        }

        let labels = ["Red", "Green", "Blue"]
        let tints = [
            ChannelTint(name: "Red", r: 1, g: 0, b: 0),
            ChannelTint(name: "Green", r: 0, g: 1, b: 0),
            ChannelTint(name: "Blue", r: 0, g: 0, b: 1),
        ]

        if is16Bit {
            // Preserve full 16-bit precision for 16-bit RGB/RGBA PNGs instead of downsampling to 8-bit.
            let (rawR, rawG, rawB) = try decodeRGB16(cg: cg, width: width, height: height, url: url)
            let rO = applyOrientation(rawR, width: width, height: height, orientation: orientation)
            let gO = applyOrientation(rawG, width: width, height: height, orientation: orientation)
            let bO = applyOrientation(rawB, width: width, height: height, orientation: orientation)
            let meta = TIFFMetadata(
                width: rO.width, height: rO.height, bitsPerSample: 16, samplesPerPixel: 3,
                compression: 1, photometricInterpretation: 2, isBigEndian: false,
                ifdOffset: 0, imageDescription: nil, fileFormat: "\(fmt) (16-bit)"
            )
            let arrays = [rO.pixels, gO.pixels, bO.pixels]
            let channels = (0..<3).map { i in
                let pl = TIFFPlane(url: url, metadata: meta, pixels: arrays[i])
                let st = HistogramMath.computeStats(pixels: arrays[i])
                return LoadedChannel(
                    index: i, label: labels[i], wavelengthNm: nil, plane: pl, stats: st,
                    rawSiblingURL: nil, rawPlane: nil,
                    display: ChannelDisplaySettings(blackPoint: 0, whitePoint: 65535, tint: tints[i])
                )
            }
            return ChannelBundle(
                title: url.lastPathComponent, sourceDirectory: url.deletingLastPathComponent(),
                width: rO.width, height: rO.height, channels: channels, isStandardRGB: true,
                physicalSizeXUm: nil, fileFormat: "\(fmt) 16-bit", isLabelMask: false,
                maskURL: nil, maskPlane: nil, maskCellCount: 0, stackDimensions: nil,
                sourceURLs: [url]
            )
        }

        // Standard 8-bit RGB/RGBA image (PNG/JPEG/WebP/HEIC/BMP/JP2)
        let count = width * height
        var rgba = [UInt8](repeating: 0, count: count * 4)
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        let ok = rgba.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(
                data: buf.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width * 4,
                space: cs, bitmapInfo: bitmapInfo.rawValue
            ) else { return false }
            ctx.interpolationQuality = .none
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard ok else { throw FieldglassError.fileUnreadable(url, "Failed to render RGB image.") }

        var rPx = [UInt16](repeating: 0, count: count)
        var gPx = [UInt16](repeating: 0, count: count)
        var bPx = [UInt16](repeating: 0, count: count)
        rgba.withUnsafeBufferPointer { src in
            let s = src.baseAddress!
            for i in 0..<count {
                let o = i * 4
                rPx[i] = UInt16(s[o]) &* 257
                gPx[i] = UInt16(s[o + 1]) &* 257
                bPx[i] = UInt16(s[o + 2]) &* 257
            }
        }
        let rO = applyOrientation(rPx, width: width, height: height, orientation: orientation)
        let gO = applyOrientation(gPx, width: width, height: height, orientation: orientation)
        let bO = applyOrientation(bPx, width: width, height: height, orientation: orientation)
        let meta = TIFFMetadata(
            width: rO.width, height: rO.height, bitsPerSample: 8, samplesPerPixel: 3,
            compression: 1, photometricInterpretation: 2, isBigEndian: false,
            ifdOffset: 0, imageDescription: nil, fileFormat: fmt,
            intensityCalibration: IntensityCalibration(scale: 1.0 / 257.0, offset: 0.0, sourceType: "uint8")
        )
        let arrays = [rO.pixels, gO.pixels, bO.pixels]
        let channels = (0..<3).map { i in
            let pl = TIFFPlane(url: url, metadata: meta, pixels: arrays[i])
            let st = HistogramMath.computeStats(pixels: arrays[i])
            return LoadedChannel(
                index: i, label: labels[i], wavelengthNm: nil, plane: pl, stats: st,
                rawSiblingURL: nil, rawPlane: nil,
                display: ChannelDisplaySettings(blackPoint: 0, whitePoint: 65535, tint: tints[i])
            )
        }
        return ChannelBundle(
            title: url.lastPathComponent, sourceDirectory: url.deletingLastPathComponent(),
            width: rO.width, height: rO.height, channels: channels, isStandardRGB: true,
            physicalSizeXUm: nil, fileFormat: fmt, isLabelMask: false,
            maskURL: nil, maskPlane: nil, maskCellCount: 0, stackDimensions: nil,
            sourceURLs: [url]
        )
    }

    private static func readOrientation(from source: CGImageSource) -> CGImagePropertyOrientation {
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
            return .up
        }
        if let raw = (props[kCGImagePropertyOrientation] as? NSNumber)?.uint32Value,
           let orientation = CGImagePropertyOrientation(rawValue: raw) {
            return orientation
        }
        if let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any],
           let raw = (tiff[kCGImagePropertyTIFFOrientation] as? NSNumber)?.uint32Value,
           let orientation = CGImagePropertyOrientation(rawValue: raw) {
            return orientation
        }
        return .up
    }

    private static func applyOrientation(
        _ pixels: [UInt16],
        width srcW: Int,
        height srcH: Int,
        orientation: CGImagePropertyOrientation
    ) -> (pixels: [UInt16], width: Int, height: Int) {
        if orientation == .up {
            return (pixels, srcW, srcH)
        }
        let swapsAxes = orientation == .leftMirrored || orientation == .right
            || orientation == .rightMirrored || orientation == .left
        let dstW = swapsAxes ? srcH : srcW
        let dstH = swapsAxes ? srcW : srcH
        var out = [UInt16](repeating: 0, count: dstW * dstH)
        for dstY in 0..<dstH {
            let dstRow = dstY * dstW
            for dstX in 0..<dstW {
                let srcX: Int
                let srcY: Int
                switch orientation {
                case .up:
                    srcX = dstX; srcY = dstY
                case .upMirrored:
                    srcX = srcW - 1 - dstX; srcY = dstY
                case .down:
                    srcX = srcW - 1 - dstX; srcY = srcH - 1 - dstY
                case .downMirrored:
                    srcX = dstX; srcY = srcH - 1 - dstY
                case .leftMirrored:
                    srcX = dstY; srcY = dstX
                case .right:
                    srcX = dstY; srcY = srcH - 1 - dstX
                case .rightMirrored:
                    srcX = srcW - 1 - dstY; srcY = srcH - 1 - dstX
                case .left:
                    srcX = srcW - 1 - dstY; srcY = dstX
                }
                out[dstRow + dstX] = pixels[srcY * srcW + srcX]
            }
        }
        return (out, dstW, dstH)
    }

    private static func decodeRawGray16(cg: CGImage, width: Int, height: Int, url: URL) throws -> [UInt16] {
        let isFloat = cg.bitmapInfo.contains(.floatComponents)
        let bytesPerPixel = cg.bitsPerPixel / 8
        let alphaFirst = cg.alphaInfo == .first || cg.alphaInfo == .premultipliedFirst || cg.alphaInfo == .noneSkipFirst
        let sampleByteOffset = alphaFirst ? 2 : 0
        let rowStride = cg.bytesPerRow
        let (minRowBytes, rowOv) = width.multipliedReportingOverflow(by: bytesPerPixel)
        let (prevRowsBytes, strideOv) = (height - 1).multipliedReportingOverflow(by: rowStride)
        let (requiredBytes, addOv) = prevRowsBytes.addingReportingOverflow(minRowBytes)

        if !isFloat,
           !rowOv, !strideOv, !addOv,
           cg.bitsPerPixel % 8 == 0,
           bytesPerPixel >= sampleByteOffset + 2,
           rowStride >= minRowBytes,
           let providerData = cg.dataProvider?.data as Data?,
           providerData.count >= requiredBytes {
            let isLittleEndian = (cg.byteOrderInfo == .order16Little)
            var pixels = [UInt16](repeating: 0, count: width * height)
            providerData.withUnsafeBytes { raw in
                let base = raw.baseAddress!
                for y in 0..<height {
                    let srcRow = y * rowStride + sampleByteOffset
                    let dstRow = y * width
                    for x in 0..<width {
                        let sample = base.loadUnaligned(fromByteOffset: srcRow + x * bytesPerPixel, as: UInt16.self)
                        pixels[dstRow + x] = isLittleEndian ? UInt16(littleEndian: sample) : UInt16(bigEndian: sample)
                    }
                }
            }
            return pixels
        }

        // Fallback for float16 or exotic packed provider layouts: match source colorspace to avoid gamma shifts.
        var pixels = [UInt16](repeating: 0, count: width * height)
        let cs = cg.colorSpace ?? CGColorSpaceCreateDeviceGray()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue | CGBitmapInfo.byteOrder16Little.rawValue)
        let ok = pixels.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(
                data: buf.baseAddress, width: width, height: height,
                bitsPerComponent: 16, bytesPerRow: width * 2,
                space: cs, bitmapInfo: bitmapInfo.rawValue
            ) else { return false }
            ctx.interpolationQuality = .none
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard ok else { throw FieldglassError.fileUnreadable(url, "Failed to decode 16-bit grayscale plane.") }
        return pixels
    }

    private static func decodeGray8ToUInt16(cg: CGImage, width: Int, height: Int, url: URL) throws -> [UInt16] {
        let isFloat = cg.bitmapInfo.contains(.floatComponents)
        let bytesPerPixel = cg.bitsPerPixel / 8
        let alphaFirst = cg.alphaInfo == .first || cg.alphaInfo == .premultipliedFirst || cg.alphaInfo == .noneSkipFirst
        let sampleByteOffset = alphaFirst ? 1 : 0
        let rowStride = cg.bytesPerRow
        let (minRowBytes, rowOv) = width.multipliedReportingOverflow(by: bytesPerPixel)
        let (prevRowsBytes, strideOv) = (height - 1).multipliedReportingOverflow(by: rowStride)
        let (requiredBytes, addOv) = prevRowsBytes.addingReportingOverflow(minRowBytes)

        if !isFloat,
           !rowOv, !strideOv, !addOv,
           cg.bitsPerComponent == 8,
           cg.bitsPerPixel % 8 == 0,
           bytesPerPixel >= sampleByteOffset + 1,
           rowStride >= minRowBytes,
           let providerData = cg.dataProvider?.data as Data?,
           providerData.count >= requiredBytes {
            var pixels = [UInt16](repeating: 0, count: width * height)
            providerData.withUnsafeBytes { raw in
                let base = raw.bindMemory(to: UInt8.self).baseAddress!
                for y in 0..<height {
                    let srcRow = y * rowStride + sampleByteOffset
                    let dstRow = y * width
                    for x in 0..<width {
                        pixels[dstRow + x] = UInt16(base[srcRow + x * bytesPerPixel]) &* 257
                    }
                }
            }
            return pixels
        }

        var gray8 = [UInt8](repeating: 0, count: width * height)
        let cs = cg.colorSpace ?? CGColorSpaceCreateDeviceGray()
        let ok = gray8.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(
                data: buf.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width,
                space: cs, bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) else { return false }
            ctx.interpolationQuality = .none
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard ok else { throw FieldglassError.fileUnreadable(url, "Failed to decode 8-bit grayscale plane.") }
        return gray8.map { UInt16($0) &* 257 }
    }

    private static func decodeRGB16(cg: CGImage, width: Int, height: Int, url: URL) throws -> ([UInt16], [UInt16], [UInt16]) {
        let count = width * height
        let isFloat = cg.bitmapInfo.contains(.floatComponents)
        let isPremultiplied = cg.alphaInfo == .premultipliedFirst || cg.alphaInfo == .premultipliedLast
        let alphaFirst = cg.alphaInfo == .first || cg.alphaInfo == .noneSkipFirst
        let baseOffset = alphaFirst ? 2 : 0
        let bytesPerPixel = cg.bitsPerPixel / 8
        let rowStride = cg.bytesPerRow
        let (minRowBytes, rowOv) = width.multipliedReportingOverflow(by: bytesPerPixel)
        let (prevRowsBytes, strideOv) = (height - 1).multipliedReportingOverflow(by: rowStride)
        let (requiredBytes, addOv) = prevRowsBytes.addingReportingOverflow(minRowBytes)

        if !isFloat,
           !isPremultiplied,
           !rowOv, !strideOv, !addOv,
           cg.colorSpace?.model == .rgb,
           (cg.colorSpace?.numberOfComponents ?? 0) == 3,
           cg.bitsPerPixel % 8 == 0,
           bytesPerPixel >= baseOffset + 6,
           rowStride >= minRowBytes,
           let providerData = cg.dataProvider?.data as Data?,
           providerData.count >= requiredBytes {
            let isLittleEndian = (cg.byteOrderInfo == .order16Little)
            var rPx = [UInt16](repeating: 0, count: count)
            var gPx = [UInt16](repeating: 0, count: count)
            var bPx = [UInt16](repeating: 0, count: count)
            providerData.withUnsafeBytes { raw in
                let base = raw.baseAddress!
                for y in 0..<height {
                    let srcRow = y * rowStride + baseOffset
                    let dstRow = y * width
                    for x in 0..<width {
                        let off = srcRow + x * bytesPerPixel
                        let r = base.loadUnaligned(fromByteOffset: off, as: UInt16.self)
                        let g = base.loadUnaligned(fromByteOffset: off + 2, as: UInt16.self)
                        let b = base.loadUnaligned(fromByteOffset: off + 4, as: UInt16.self)
                        rPx[dstRow + x] = isLittleEndian ? UInt16(littleEndian: r) : UInt16(bigEndian: r)
                        gPx[dstRow + x] = isLittleEndian ? UInt16(littleEndian: g) : UInt16(bigEndian: g)
                        bPx[dstRow + x] = isLittleEndian ? UInt16(littleEndian: b) : UInt16(bigEndian: b)
                    }
                }
            }
            return (rPx, gPx, bPx)
        }

        var rgba16 = [UInt16](repeating: 0, count: count * 4)
        let cs = (cg.colorSpace?.model == .rgb ? cg.colorSpace : nil)
            ?? CGColorSpace(name: CGColorSpace.sRGB)
            ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue)
        let ok = rgba16.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(
                data: buf.baseAddress, width: width, height: height,
                bitsPerComponent: 16, bytesPerRow: width * 8,
                space: cs, bitmapInfo: bitmapInfo.rawValue
            ) else { return false }
            ctx.interpolationQuality = .none
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard ok else { throw FieldglassError.fileUnreadable(url, "Failed to render 16-bit RGB image.") }
        var rPx = [UInt16](repeating: 0, count: count)
        var gPx = [UInt16](repeating: 0, count: count)
        var bPx = [UInt16](repeating: 0, count: count)
        for i in 0..<count {
            let o = i * 4
            rPx[i] = rgba16[o]
            gPx[i] = rgba16[o + 1]
            bPx[i] = rgba16[o + 2]
        }
        return (rPx, gPx, bPx)
    }
}

// MARK: - 2. Pure-Swift NumPy .npy Reader (v1/v2/v3, u1/u2/u4/i4/f4/f8, 2D & 3D CYX/YXC)

public enum NumPyReader {
    public struct Header: Sendable, Equatable {
        public let descr: String
        public let fortranOrder: Bool
        public let shape: [Int]
        public let dataOffset: Int
    }

    public static func parseHeader(_ data: Data, url: URL) throws -> Header {
        let maxHeaderBytes = 1_048_576 // 1 MiB bounded header prefix (never copies full memory-mapped payload)
        let (headerStr, dataOffset): (String, Int) = try data.withUnsafeBytes { raw in
            guard raw.count >= 12,
                  raw[0] == 0x93, raw[1] == 0x4E, raw[2] == 0x55,
                  raw[3] == 0x4D, raw[4] == 0x50, raw[5] == 0x59 else {
                throw FieldglassError.fileUnreadable(url, "Not a valid NumPy .npy binary file.")
            }
            let major = raw[6]
            let headerLen: Int
            let headerStart: Int
            if major == 1 {
                headerLen = Int(raw[8]) | (Int(raw[9]) << 8)
                headerStart = 10
            } else if major == 2 || major == 3 {
                guard raw.count >= 14 else {
                    throw FieldglassError.fileUnreadable(url, "Truncated .npy v2/v3 header.")
                }
                let rawLen = UInt32(raw[8]) | (UInt32(raw[9]) << 8) | (UInt32(raw[10]) << 16) | (UInt32(raw[11]) << 24)
                guard rawLen <= UInt32(maxHeaderBytes) else {
                    throw FieldglassError.fileUnreadable(url, "NumPy .npy header length (\(rawLen) bytes) exceeds safe limit.")
                }
                headerLen = Int(rawLen)
                headerStart = 12
            } else {
                throw FieldglassError.fileUnreadable(url, "Unsupported .npy format version \(major).")
            }
            let (offset, overflow) = headerStart.addingReportingOverflow(headerLen)
            guard !overflow, offset <= raw.count else {
                throw FieldglassError.fileUnreadable(url, "Corrupt .npy header length.")
            }
            let slice = UnsafeRawBufferPointer(rebasing: raw[headerStart..<offset])
            guard let str = String(bytes: slice, encoding: .utf8)
                    ?? String(bytes: slice, encoding: .ascii) else {
                throw FieldglassError.fileUnreadable(url, "Corrupt .npy header dictionary.")
            }
            return (str, offset)
        }

        // Parse Python literal dict: {'descr': '<u2', 'fortran_order': False, 'shape': (3, 512, 512), }
        guard let descrMatch = headerStr.firstMatch(of: /['"]descr['"]\s*:\s*['"]([^'"]+)['"]/),
              let shapeMatch = headerStr.firstMatch(of: /['"]shape['"]\s*:\s*\(([^)]*)\)/) else {
            throw FieldglassError.fileUnreadable(url, "Could not parse descr/shape in .npy header.")
        }
        let descr = String(descrMatch.1)
        let fortran = headerStr.firstMatch(of: /['"]fortran_order['"]\s*:\s*True\b/) != nil

        let rawParts = shapeMatch.1.split(separator: ",", omittingEmptySubsequences: false)
        var shape: [Int] = []
        shape.reserveCapacity(rawParts.count)
        for (idx, part) in rawParts.enumerated() {
            let token = part.trimmingCharacters(in: .whitespacesAndNewlines)
            if token.isEmpty {
                if idx == rawParts.count - 1 && !shape.isEmpty {
                    continue
                }
                throw FieldglassError.fileUnreadable(url, "Malformed shape tuple in .npy header.")
            }
            guard let dim = Int(token), dim > 0 else {
                throw FieldglassError.fileUnreadable(url, "Invalid dimension '\(token)' in .npy shape tuple.")
            }
            shape.append(dim)
        }
        guard !shape.isEmpty else {
            throw FieldglassError.fileUnreadable(url, "Empty shape in .npy array.")
        }
        return Header(descr: descr, fortranOrder: fortran, shape: shape, dataOffset: dataOffset)
    }

    static func elementByteSize(for descr: String, url: URL) throws -> Int {
        let typeCode = descr.trimmingCharacters(in: CharacterSet(charactersIn: "<>=|"))
        switch typeCode {
        case "u1": return 1
        case "u2", "i2": return 2
        case "u4", "i4", "f4": return 4
        case "f8": return 8
        default:
            throw FieldglassError.fileUnreadable(url, "Unsupported NumPy dtype '\(descr)'.")
        }
    }

    public static func load(
        url: URL,
        zIndex: Int? = nil,
        mip: Bool = false,
        projectionKind: ZProjectionKind = .max,
        zRange: ClosedRange<Int>? = nil
    ) throws -> ChannelBundle {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        let header = try parseHeader(data, url: url)
        guard !header.fortranOrder else {
            throw FieldglassError.fileUnreadable(url, "Fortran-ordered .npy arrays are not yet supported (save with np.ascontiguousarray).")
        }

        // Interpret 2D (H, W) or 3D:
        // - (H, W, C) when last dim <= 4 and H, W > 16 (channels-last RGB/RGBA)
        // - (Z, H, W) when dim0 > 12 and W > 4 (single-channel 3D Z-stack, avoiding GPU >12ch overflow)
        // - (C, H, W) otherwise (multichannel CYX)
        let cCount: Int
        let zCount: Int
        let height: Int
        let width: Int
        let isChannelsLast: Bool
        let isZStack: Bool
        if header.shape.count == 2 {
            cCount = 1; zCount = 1; height = header.shape[0]; width = header.shape[1]; isChannelsLast = false; isZStack = false
        } else if header.shape.count == 3 {
            if header.shape[2] <= 4 && header.shape[0] > 16 && header.shape[1] > 16 {
                height = header.shape[0]; width = header.shape[1]; cCount = header.shape[2]; zCount = 1; isChannelsLast = true; isZStack = false
            } else if header.shape[0] > 12 && header.shape[2] > 4 {
                cCount = 1; zCount = header.shape[0]; height = header.shape[1]; width = header.shape[2]; isChannelsLast = false; isZStack = true
            } else {
                cCount = header.shape[0]; zCount = 1; height = header.shape[1]; width = header.shape[2]; isChannelsLast = false; isZStack = false
            }
        } else {
            throw FieldglassError.fileUnreadable(url, "Unsupported .npy rank \(header.shape.count) (expected 2D YX or 3D ZYX/CYX/YXC).")
        }
        guard width > 0, height > 0, cCount > 0, zCount > 0 else {
            throw FieldglassError.fileUnreadable(url, "Invalid .npy dimensions.")
        }

        let (planePixels, planeOverflow) = width.multipliedReportingOverflow(by: height)
        guard !planeOverflow, planePixels > 0 else {
            throw FieldglassError.fileUnreadable(url, "NumPy plane dimensions (\(width)×\(height)) overflow.")
        }
        let sliceCount = isZStack ? zCount : cCount
        let (totalElems, elemsOverflow) = planePixels.multipliedReportingOverflow(by: sliceCount)
        guard !elemsOverflow, totalElems > 0 else {
            throw FieldglassError.fileUnreadable(url, "NumPy array element count overflow.")
        }
        let elemSize = try elementByteSize(for: header.descr, url: url)
        let (totalBytes, bytesOverflow) = totalElems.multipliedReportingOverflow(by: elemSize)
        let payload = data[header.dataOffset...]
        guard !bytesOverflow, totalBytes <= payload.count else {
            throw FieldglassError.fileUnreadable(url, "Truncated .npy pixel data (expected \(totalBytes) bytes, got \(payload.count)).")
        }

        let typeCode = header.descr.trimmingCharacters(in: CharacterSet(charactersIn: "<>=|"))
        let presets = ChannelTint.presets

        // Multichannel CYX float/32-bit integer stacks normalize each channel independently so
        // disparate fluorescence intensity scales across channels preserve full 16-bit dynamic range.
        if !isZStack && !isChannelsLast && cCount > 1 && (typeCode == "f4" || typeCode == "f8" || typeCode == "i4" || typeCode == "u4") {
            let planeBytes = planePixels * elemSize
            var channels: [LoadedChannel] = []
            channels.reserveCapacity(cCount)
            for idx in 0..<cCount {
                let start = payload.startIndex + idx * planeBytes
                let chPayload = payload[start..<(start + planeBytes)]
                let chDecoded = try decodeNumericElements(payload: chPayload, descr: header.descr, count: planePixels, url: url)
                let meta = TIFFMetadata(
                    width: width, height: height, bitsPerSample: chDecoded.bitsPerSample, samplesPerPixel: 1,
                    compression: 1, photometricInterpretation: 1, isBigEndian: false,
                    ifdOffset: 0, imageDescription: nil, pageIndex: idx, totalPages: cCount,
                    fileFormat: "NumPy (\(header.descr))",
                    isFloat32Source: chDecoded.isFloatSource,
                    floatMin: chDecoded.floatMin,
                    floatMax: chDecoded.floatMax,
                    isSignedInt16Source: chDecoded.isSignedInt16Source,
                    intensityCalibration: chDecoded.intensityCalibration
                )
                let pl = TIFFPlane(url: url, metadata: meta, pixels: chDecoded.pixels)
                let st = HistogramMath.computeStats(pixels: chDecoded.pixels)
                let win = HistogramMath.defaultWindow(for: st)
                let tint = presets[idx % presets.count]
                channels.append(LoadedChannel(
                    index: idx, label: "Ch \(idx + 1)",
                    wavelengthNm: nil, plane: pl, stats: st, rawSiblingURL: nil, rawPlane: nil,
                    display: ChannelDisplaySettings(blackPoint: win.black, whitePoint: win.white, tint: tint, lut: .tint)
                ))
            }
            return ChannelBundle(
                title: url.lastPathComponent, sourceDirectory: url.deletingLastPathComponent(),
                width: width, height: height, channels: channels, isStandardRGB: false,
                physicalSizeXUm: nil, fileFormat: "NumPy .npy", isLabelMask: false,
                maskURL: nil, maskPlane: nil, maskCellCount: 0, stackDimensions: nil,
                sourceURLs: [url]
            )
        }

        let decoded = try decodeNumericElements(payload: payload, descr: header.descr, count: totalElems, url: url)
        let flatU16 = decoded.pixels

        var planes: [[UInt16]] = []
        var finalCalibration = decoded.intensityCalibration
        var finalFloatMin = decoded.floatMin
        var finalFloatMax = decoded.floatMax
        var finalSignedInt16 = decoded.isSignedInt16Source
        let stackDims: StackDimensions?
        if isZStack {
            let targetZ = min(max(0, zIndex ?? (zCount / 2)), zCount - 1)
            let useMIP = mip && zCount > 1
            let activeRange = ZProjectionEngine.clampedRange(zRange, sliceCount: zCount)
            if useMIP {
                var slices: [[UInt16]] = []
                slices.reserveCapacity(activeRange.count)
                for z in activeRange {
                    let start = z * planePixels
                    slices.append(Array(flatU16[start..<(start + planePixels)]))
                }
                let cals = [IntensityCalibration](repeating: decoded.intensityCalibration, count: slices.count)
                let projected = ZProjectionEngine.projectCalibrated(
                    slices: slices,
                    calibrations: cals,
                    width: width,
                    height: height,
                    kind: projectionKind
                )
                planes.append(projected.pixels)
                finalCalibration = projected.calibration
                if decoded.isFloatSource {
                    let fLo = Float(projected.calibration.offset)
                    let fHi = Float(projected.calibration.offset + 65535.0 * projected.calibration.scale)
                    finalFloatMin = fLo.isFinite ? fLo : nil
                    finalFloatMax = fHi.isFinite ? fHi : nil
                }
                if slices.count > 1 || projectionKind == .stdDev {
                    finalSignedInt16 = false
                }
            } else {
                let start = targetZ * planePixels
                planes.append(Array(flatU16[start..<(start + planePixels)]))
            }
            stackDims = StackDimensions(
                sizeC: 1,
                sizeZ: zCount,
                sizeT: 1,
                currentZ: targetZ,
                currentT: 0,
                spacingZUm: nil,
                isMIP: useMIP,
                zProjectionRange: useMIP ? activeRange : nil
            )
        } else {
            planes.reserveCapacity(cCount)
            if isChannelsLast {
                for c in 0..<cCount {
                    var p = [UInt16](repeating: 0, count: planePixels)
                    for i in 0..<planePixels { p[i] = flatU16[i * cCount + c] }
                    planes.append(p)
                }
            } else {
                for c in 0..<cCount {
                    let start = c * planePixels
                    planes.append(Array(flatU16[start..<(start + planePixels)]))
                }
            }
            stackDims = nil
        }

        let isRGB = isChannelsLast && cCount == 3 && header.descr.hasSuffix("1")
        let meta = TIFFMetadata(
            width: width, height: height, bitsPerSample: decoded.bitsPerSample, samplesPerPixel: 1,
            compression: 1, photometricInterpretation: 1, isBigEndian: false,
            ifdOffset: 0, imageDescription: nil, fileFormat: "NumPy (\(header.descr))",
            isFloat32Source: decoded.isFloatSource,
            floatMin: finalFloatMin,
            floatMax: finalFloatMax,
            isSignedInt16Source: finalSignedInt16,
            intensityCalibration: finalCalibration
        )
        let channels: [LoadedChannel] = planes.enumerated().map { idx, px in
            let pl = TIFFPlane(url: url, metadata: meta, pixels: px)
            let st = HistogramMath.computeStats(pixels: px)
            let win = isRGB ? (black: UInt16(0), white: UInt16(65535)) : HistogramMath.defaultWindow(for: st)
            let tint: ChannelTint = isRGB
                ? [ChannelTint(name: "Red", r: 1, g: 0, b: 0), ChannelTint(name: "Green", r: 0, g: 1, b: 0), ChannelTint(name: "Blue", r: 0, g: 0, b: 1)][idx]
                : (cCount == 1 ? .gray : presets[idx % presets.count])
            return LoadedChannel(
                index: idx, label: cCount == 1 ? url.deletingPathExtension().lastPathComponent : "Ch \(idx + 1)",
                wavelengthNm: nil, plane: pl, stats: st, rawSiblingURL: nil, rawPlane: nil,
                display: ChannelDisplaySettings(blackPoint: win.black, whitePoint: win.white, tint: tint, lut: cCount == 1 ? .grayscale : .tint)
            )
        }
        return ChannelBundle(
            title: url.lastPathComponent, sourceDirectory: url.deletingLastPathComponent(),
            width: width, height: height, channels: channels, isStandardRGB: isRGB,
            physicalSizeXUm: nil, fileFormat: "NumPy .npy", isLabelMask: false,
            maskURL: nil, maskPlane: nil, maskCellCount: 0, stackDimensions: stackDims,
            sourceURLs: [url]
        )
    }

    struct DecodedNumericArray {
        let pixels: [UInt16]
        let bitsPerSample: Int
        let isFloatSource: Bool
        let floatMin: Float?
        let floatMax: Float?
        let isSignedInt16Source: Bool
        let intensityCalibration: IntensityCalibration
    }

    static func decodeFloatElementsToDouble(payload: Data, descr: String, count: Int, url: URL) throws -> [Double] {
        guard count >= 0 else { throw FieldglassError.fileUnreadable(url, "Invalid float element count.") }
        let bigEndian = descr.hasPrefix(">")
        let typeCode = descr.trimmingCharacters(in: CharacterSet(charactersIn: "<>=|"))
        switch typeCode {
        case "f4":
            let (requiredBytes, overflow) = count.multipliedReportingOverflow(by: 4)
            guard !overflow, payload.count >= requiredBytes else {
                throw FieldglassError.fileUnreadable(url, "Truncated float32 array data.")
            }
            guard count > 0 else { return [] }
            var out = [Double](repeating: .nan, count: count)
            payload.withUnsafeBytes { raw in
                let p = raw.baseAddress!
                for i in 0..<count {
                    let bits = p.loadUnaligned(fromByteOffset: i * 4, as: UInt32.self)
                    let f = Float(bitPattern: bigEndian ? UInt32(bigEndian: bits) : UInt32(littleEndian: bits))
                    out[i] = Double(f)
                }
            }
            return out
        case "f8":
            let (requiredBytes, overflow) = count.multipliedReportingOverflow(by: 8)
            guard !overflow, payload.count >= requiredBytes else {
                throw FieldglassError.fileUnreadable(url, "Truncated float64 array data.")
            }
            guard count > 0 else { return [] }
            var out = [Double](repeating: .nan, count: count)
            payload.withUnsafeBytes { raw in
                let p = raw.baseAddress!
                for i in 0..<count {
                    let bits = p.loadUnaligned(fromByteOffset: i * 8, as: UInt64.self)
                    out[i] = Double(bitPattern: bigEndian ? UInt64(bigEndian: bits) : UInt64(littleEndian: bits))
                }
            }
            return out
        default:
            throw FieldglassError.fileUnreadable(url, "Expected float32/float64 dtype, got '\(descr)'.")
        }
    }

    static func decodeInt32Elements(payload: Data, descr: String, count: Int, url: URL) throws -> [Int32] {
        guard count >= 0 else { throw FieldglassError.fileUnreadable(url, "Invalid int32 element count.") }
        let (requiredBytes, overflow) = count.multipliedReportingOverflow(by: 4)
        guard !overflow, payload.count >= requiredBytes else {
            throw FieldglassError.fileUnreadable(url, "Truncated int32 array data.")
        }
        guard count > 0 else { return [] }
        let bigEndian = descr.hasPrefix(">")
        var out = [Int32](repeating: 0, count: count)
        payload.withUnsafeBytes { raw in
            let p = raw.baseAddress!
            for i in 0..<count {
                let rawBits = p.loadUnaligned(fromByteOffset: i * 4, as: UInt32.self)
                let swapped = bigEndian ? UInt32(bigEndian: rawBits) : UInt32(littleEndian: rawBits)
                out[i] = Int32(bitPattern: swapped)
            }
        }
        return out
    }

    static func decodeUInt32Elements(payload: Data, descr: String, count: Int, url: URL) throws -> [UInt32] {
        guard count >= 0 else { throw FieldglassError.fileUnreadable(url, "Invalid uint32 element count.") }
        let (requiredBytes, overflow) = count.multipliedReportingOverflow(by: 4)
        guard !overflow, payload.count >= requiredBytes else {
            throw FieldglassError.fileUnreadable(url, "Truncated uint32 array data.")
        }
        guard count > 0 else { return [] }
        let bigEndian = descr.hasPrefix(">")
        var out = [UInt32](repeating: 0, count: count)
        payload.withUnsafeBytes { raw in
            let p = raw.baseAddress!
            for i in 0..<count {
                let rawBits = p.loadUnaligned(fromByteOffset: i * 4, as: UInt32.self)
                out[i] = bigEndian ? UInt32(bigEndian: rawBits) : UInt32(littleEndian: rawBits)
            }
        }
        return out
    }

    static func decodeNumericElementsToUInt16(payload: Data, descr: String, count: Int, url: URL) throws -> [UInt16] {
        try decodeNumericElements(payload: payload, descr: descr, count: count, url: url).pixels
    }

    static func decodeNumericElements(payload: Data, descr: String, count: Int, url: URL) throws -> DecodedNumericArray {
        guard count >= 0 else { throw FieldglassError.fileUnreadable(url, "Invalid numeric element count.") }
        let elemSize = try elementByteSize(for: descr, url: url)
        let (requiredBytes, bytesOverflow) = count.multipliedReportingOverflow(by: elemSize)
        guard !bytesOverflow, payload.count >= requiredBytes else {
            throw FieldglassError.fileUnreadable(url, "Truncated \(descr) array data (expected \(requiredBytes) bytes, got \(payload.count)).")
        }

        let bigEndian = descr.hasPrefix(">")
        let typeCode = descr.trimmingCharacters(in: CharacterSet(charactersIn: "<>=|"))

        switch typeCode {
        case "u1":
            var out = [UInt16](repeating: 0, count: count)
            if count > 0 {
                payload.withUnsafeBytes { raw in
                    let p = raw.bindMemory(to: UInt8.self).baseAddress!
                    for i in 0..<count { out[i] = UInt16(p[i]) &* 257 }
                }
            }
            return DecodedNumericArray(
                pixels: out, bitsPerSample: 8, isFloatSource: false,
                floatMin: nil, floatMax: nil, isSignedInt16Source: false,
                intensityCalibration: IntensityCalibration(scale: 1.0 / 257.0, offset: 0.0, sourceType: "uint8")
            )

        case "u2":
            var out = [UInt16](repeating: 0, count: count)
            if count > 0 {
                payload.withUnsafeBytes { raw in
                    let p = raw.baseAddress!
                    for i in 0..<count {
                        let v = p.loadUnaligned(fromByteOffset: i * 2, as: UInt16.self)
                        out[i] = bigEndian ? UInt16(bigEndian: v) : UInt16(littleEndian: v)
                    }
                }
            }
            return DecodedNumericArray(
                pixels: out, bitsPerSample: 16, isFloatSource: false,
                floatMin: nil, floatMax: nil, isSignedInt16Source: false,
                intensityCalibration: .identity
            )

        case "i2":
            var out = [UInt16](repeating: 0, count: count)
            if count > 0 {
                payload.withUnsafeBytes { raw in
                    let p = raw.baseAddress!
                    for i in 0..<count {
                        let rawV = p.loadUnaligned(fromByteOffset: i * 2, as: UInt16.self)
                        let native = bigEndian ? UInt16(bigEndian: rawV) : UInt16(littleEndian: rawV)
                        // Harmonized with TIFFReader: monotonic offset mapping Int16 [-32768, 32767] -> UInt16 [0, 65535].
                        out[i] = native ^ 0x8000
                    }
                }
            }
            return DecodedNumericArray(
                pixels: out, bitsPerSample: 16, isFloatSource: false,
                floatMin: nil, floatMax: nil, isSignedInt16Source: true,
                intensityCalibration: IntensityCalibration(scale: 1.0, offset: -32768.0, sourceType: "int16")
            )

        case "u4":
            let unsignedVals = try decodeUInt32Elements(payload: payload, descr: descr, count: count, url: url)
            var out = [UInt16](repeating: 0, count: count)
            guard count > 0 else {
                return DecodedNumericArray(
                    pixels: out, bitsPerSample: 32, isFloatSource: false,
                    floatMin: nil, floatMax: nil, isSignedInt16Source: false,
                    intensityCalibration: IntensityCalibration(scale: 1.0, offset: 0.0, sourceType: "uint32")
                )
            }
            var lo = unsignedVals[0]
            var hi = unsignedVals[0]
            for v in unsignedVals {
                if v < lo { lo = v }
                if v > hi { hi = v }
            }
            if hi <= 65535 {
                for i in 0..<count { out[i] = UInt16(unsignedVals[i]) }
                return DecodedNumericArray(
                    pixels: out, bitsPerSample: 32, isFloatSource: false,
                    floatMin: nil, floatMax: nil, isSignedInt16Source: false,
                    intensityCalibration: IntensityCalibration(scale: 1.0, offset: 0.0, sourceType: "uint32")
                )
            }
            let dLo = Double(lo)
            let dHi = Double(hi)
            let span = dHi - dLo
            if span > 0 {
                let invSpan = 65535.0 / span
                for i in 0..<count {
                    let scaled = ((Double(unsignedVals[i]) - dLo) * invSpan).rounded()
                    out[i] = UInt16(clamping: Int(min(65535.0, max(0.0, scaled))))
                }
            }
            let cal = IntensityCalibration(
                scale: span > 0 ? span / 65535.0 : 0.0,
                offset: dLo,
                sourceType: "uint32"
            )
            return DecodedNumericArray(
                pixels: out, bitsPerSample: 32, isFloatSource: false,
                floatMin: nil, floatMax: nil, isSignedInt16Source: false,
                intensityCalibration: cal
            )

        case "i4":
            let signedVals = try decodeInt32Elements(payload: payload, descr: descr, count: count, url: url)
            var out = [UInt16](repeating: 0, count: count)
            guard count > 0 else {
                return DecodedNumericArray(
                    pixels: out, bitsPerSample: 32, isFloatSource: false,
                    floatMin: nil, floatMax: nil, isSignedInt16Source: false,
                    intensityCalibration: IntensityCalibration(scale: 1.0, offset: 0.0, sourceType: "int32")
                )
            }
            var lo = signedVals[0]
            var hi = signedVals[0]
            for v in signedVals {
                if v < lo { lo = v }
                if v > hi { hi = v }
            }
            if lo >= 0 && hi <= 65535 {
                for i in 0..<count { out[i] = UInt16(signedVals[i]) }
                return DecodedNumericArray(
                    pixels: out, bitsPerSample: 32, isFloatSource: false,
                    floatMin: nil, floatMax: nil, isSignedInt16Source: false,
                    intensityCalibration: IntensityCalibration(scale: 1.0, offset: 0.0, sourceType: "int32")
                )
            }
            let dLo = Double(lo)
            let dHi = Double(hi)
            let span = dHi - dLo
            if span > 0 {
                let invSpan = 65535.0 / span
                for i in 0..<count {
                    let scaled = ((Double(signedVals[i]) - dLo) * invSpan).rounded()
                    out[i] = UInt16(clamping: Int(min(65535.0, max(0.0, scaled))))
                }
            }
            let cal = IntensityCalibration(
                scale: span > 0 ? span / 65535.0 : 0.0,
                offset: dLo,
                sourceType: "int32"
            )
            return DecodedNumericArray(
                pixels: out, bitsPerSample: 32, isFloatSource: false,
                floatMin: nil, floatMax: nil, isSignedInt16Source: false,
                intensityCalibration: cal
            )

        case "f4", "f8":
            let vals = try decodeFloatElementsToDouble(payload: payload, descr: descr, count: count, url: url)
            var out = [UInt16](repeating: 0, count: count)
            let isF8 = typeCode == "f8"
            let srcName = isF8 ? "float64" : "float32"
            let bits = isF8 ? 64 : 32
            var lo = Double.infinity
            var hi = -Double.infinity
            for v in vals where v.isFinite {
                if v < lo { lo = v }
                if v > hi { hi = v }
            }
            guard lo.isFinite && hi.isFinite else {
                return DecodedNumericArray(
                    pixels: out, bitsPerSample: bits, isFloatSource: true,
                    floatMin: nil, floatMax: nil, isSignedInt16Source: false,
                    intensityCalibration: IntensityCalibration(scale: 0.0, offset: 0.0, sourceType: srcName)
                )
            }
            let span = hi - lo
            if span > 0 {
                let invSpan = 65535.0 / span
                for i in 0..<count {
                    let v = vals[i]
                    guard v.isFinite else {
                        out[i] = 0
                        continue
                    }
                    let scaled = ((v - lo) * invSpan).rounded()
                    out[i] = UInt16(clamping: Int(min(65535.0, max(0.0, scaled))))
                }
            }
            let cal = IntensityCalibration(
                scale: span > 0 ? span / 65535.0 : 0.0,
                offset: lo,
                sourceType: srcName
            )
            let fLo = Float(lo), fHi = Float(hi)
            return DecodedNumericArray(
                pixels: out, bitsPerSample: bits, isFloatSource: true,
                floatMin: fLo.isFinite ? fLo : nil,
                floatMax: fHi.isFinite ? fHi : nil,
                isSignedInt16Source: false,
                intensityCalibration: cal
            )

        default:
            throw FieldglassError.fileUnreadable(url, "Unsupported NumPy dtype '\(descr)'.")
        }
    }
}

// MARK: - 3. Pure-Swift NRRD (.nrrd) Scientific Volume Reader (Raw + Gzip)

public enum NRRDReader {
    public static func load(
        url: URL,
        zIndex: Int? = nil,
        mip: Bool = false,
        projectionKind: ZProjectionKind = .max,
        zRange: ClosedRange<Int>? = nil
    ) throws -> ChannelBundle {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        // Scan a bounded header prefix via `withUnsafeBytes` (never copying the full memory-mapped file).
        let maxHeaderBytes = 65_536
        let (headerText, bodyStart): (String, Int) = try data.withUnsafeBytes { raw in
            let scanLimit = min(raw.count, maxHeaderBytes)
            var sepEnd: Int? = nil
            var i = 0
            while i + 1 < scanLimit {
                if raw[i] == 0x0A && raw[i + 1] == 0x0A {
                    sepEnd = i + 2
                    break
                }
                if i + 3 < scanLimit
                    && raw[i] == 0x0D && raw[i + 1] == 0x0A
                    && raw[i + 2] == 0x0D && raw[i + 3] == 0x0A {
                    sepEnd = i + 4
                    break
                }
                i += 1
            }
            guard let sepEnd else {
                // Detached `.nhdr`/`.nrrd` headers often omit the trailing blank line.
                let prefixSlice = UnsafeRawBufferPointer(rebasing: raw[0..<scanLimit])
                if let prefixText = String(bytes: prefixSlice, encoding: .utf8) ?? String(bytes: prefixSlice, encoding: .ascii),
                   prefixText.hasPrefix("NRRD") {
                    for line in prefixText.split(whereSeparator: \.isNewline) {
                        let trimmed = line.trimmingCharacters(in: .whitespaces).lowercased()
                        if trimmed.hasPrefix("data file:") || trimmed.hasPrefix("datafile:") {
                            throw FieldglassError.fileUnreadable(
                                url,
                                "Detached NRRD 'data file' headers are not supported (expected an inline NRRD file)."
                            )
                        }
                    }
                }
                throw FieldglassError.fileUnreadable(url, "Not a valid NRRD file (missing header separator).")
            }
            let headerSlice = UnsafeRawBufferPointer(rebasing: raw[0..<sepEnd])
            guard let text = String(bytes: headerSlice, encoding: .utf8)
                    ?? String(bytes: headerSlice, encoding: .ascii) else {
                throw FieldglassError.fileUnreadable(url, "Not a valid NRRD file (unreadable header text).")
            }
            return (text, sepEnd)
        }
        guard headerText.hasPrefix("NRRD") else {
            throw FieldglassError.fileUnreadable(url, "File does not begin with NRRD magic.")
        }

        var fields: [String: String] = [:]
        for line in headerText.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") || trimmed.hasPrefix("NRRD") { continue }
            if let colon = trimmed.firstIndex(of: ":") {
                let afterColon = trimmed.index(after: colon)
                // Skip NRRD `key:=value` user metadata entries (standard fields use `:`).
                if afterColon < trimmed.endIndex && trimmed[afterColon] == "=" { continue }
                let k = trimmed[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let v = trimmed[afterColon...].trimmingCharacters(in: .whitespaces)
                fields[k] = v
            }
        }

        if fields["data file"] != nil || fields["datafile"] != nil {
            throw FieldglassError.fileUnreadable(
                url,
                "Detached NRRD 'data file' headers are not supported (expected an inline NRRD file)."
            )
        }

        let sizeTokens = (fields["sizes"] ?? "").split(whereSeparator: \.isWhitespace)
        var sizes: [Int] = []
        sizes.reserveCapacity(sizeTokens.count)
        for token in sizeTokens {
            guard let dim = Int(token), dim > 0 else {
                throw FieldglassError.fileUnreadable(url, "NRRD contains invalid dimension '\(token)' in 'sizes' field.")
            }
            sizes.append(dim)
        }
        guard sizes.count == 2 || sizes.count == 3 else {
            throw FieldglassError.fileUnreadable(
                url,
                "Unsupported NRRD rank \(sizes.count) (expected 2D or 3D 'sizes' field)."
            )
        }
        // NRRD stores fastest-varying axis first: X, Y, [Z or C]
        let width = sizes[0]
        let height = sizes[1]
        let depth = sizes.count == 3 ? sizes[2] : 1
        let encoding = (fields["encoding"] ?? "raw").lowercased()
        let endian = (fields["endian"] ?? "little").lowercased()
        let nrrdType = (fields["type"] ?? "uint16").lowercased()
        let descrPrefix = endian == "big" ? ">" : "<"
        let descr: String = switch nrrdType {
        case "uchar", "unsigned char", "uint8", "uint8_t": "|u1"
        case "ushort", "unsigned short", "uint16", "uint16_t": "\(descrPrefix)u2"
        case "short", "int16", "int16_t": "\(descrPrefix)i2"
        case "uint", "unsigned int", "uint32", "uint32_t": "\(descrPrefix)u4"
        case "int", "int32", "int32_t": "\(descrPrefix)i4"
        case "float": "\(descrPrefix)f4"
        case "double": "\(descrPrefix)f8"
        default: throw FieldglassError.fileUnreadable(url, "Unsupported NRRD type '\(nrrdType)'.")
        }

        let (planePx, planeOverflow) = width.multipliedReportingOverflow(by: height)
        guard !planeOverflow, planePx > 0 else {
            throw FieldglassError.fileUnreadable(url, "NRRD plane dimensions (\(width)×\(height)) overflow.")
        }
        let planeCount = depth
        let (totalElems, elemsOverflow) = planePx.multipliedReportingOverflow(by: planeCount)
        guard !elemsOverflow, totalElems > 0 else {
            throw FieldglassError.fileUnreadable(url, "NRRD volume element count overflow.")
        }
        let elemSize = try NumPyReader.elementByteSize(for: descr, url: url)
        let (expectedBytes, bytesOverflow) = totalElems.multipliedReportingOverflow(by: elemSize)
        guard !bytesOverflow, expectedBytes > 0 else {
            throw FieldglassError.fileUnreadable(url, "NRRD payload byte size overflow.")
        }

        let rawSlice = data[bodyStart...]
        let rawBody: Data
        if encoding == "gzip" || encoding == "gz" {
            rawBody = try inflateZlibOrGzip(rawSlice, url: url, maxOutputBytes: expectedBytes)
        } else if encoding == "raw" {
            guard expectedBytes <= rawSlice.count else {
                throw FieldglassError.fileUnreadable(url, "Truncated NRRD pixel data (expected \(expectedBytes) bytes, got \(rawSlice.count)).")
            }
            rawBody = rawSlice
        } else {
            throw FieldglassError.fileUnreadable(url, "Unsupported NRRD encoding '\(encoding)' (supported: raw, gzip).")
        }
        guard expectedBytes <= rawBody.count else {
            throw FieldglassError.fileUnreadable(url, "Truncated NRRD pixel data (expected \(expectedBytes) bytes, got \(rawBody.count)).")
        }

        let decoded = try NumPyReader.decodeNumericElements(payload: rawBody, descr: descr, count: totalElems, url: url)
        let flat = decoded.pixels

        let rawSpacings: [Double?] = (fields["spacings"] ?? "")
            .split(whereSeparator: \.isWhitespace)
            .map { Double($0) }
        let spaceUnits = fields["space units"].map(parseSpaceUnits)
        func calibratedSpacing(axis: Int) -> Double? {
            guard axis < rawSpacings.count, let s = rawSpacings[axis], s.isFinite, s > 0 else { return nil }
            guard let spaceUnits, axis < spaceUnits.count,
                  let factor = unitScaleToMicrons(spaceUnits[axis]) else {
                return nil
            }
            return s * factor
        }
        let pxX: Double? = calibratedSpacing(axis: 0)
        let pxY: Double? = rawSpacings.count > 1 ? calibratedSpacing(axis: 1) : pxX
        let pxZ: Double? = rawSpacings.count > 2 ? calibratedSpacing(axis: 2) : nil

        // If 3rd axis is small (<= 6), show as multichannel; if > 6, treat as a 3D Z-stack supporting zIndex & MIP.
        let treatAsChannels = planeCount > 1 && planeCount <= 6
        let isZStack = planeCount > 6

        var planes: [[UInt16]] = []
        var finalCalibration = decoded.intensityCalibration
        var finalFloatMin = decoded.floatMin
        var finalFloatMax = decoded.floatMax
        var finalSignedInt16 = decoded.isSignedInt16Source
        let stackDims: StackDimensions?

        if isZStack {
            let targetZ = min(max(0, zIndex ?? (planeCount / 2)), planeCount - 1)
            let useMIP = mip && planeCount > 1
            let activeRange = ZProjectionEngine.clampedRange(zRange, sliceCount: planeCount)
            if useMIP {
                var slices: [[UInt16]] = []
                slices.reserveCapacity(activeRange.count)
                for z in activeRange {
                    let start = z * planePx
                    slices.append(Array(flat[start..<(start + planePx)]))
                }
                let cals = [IntensityCalibration](repeating: decoded.intensityCalibration, count: slices.count)
                let projected = ZProjectionEngine.projectCalibrated(
                    slices: slices,
                    calibrations: cals,
                    width: width,
                    height: height,
                    kind: projectionKind
                )
                planes.append(projected.pixels)
                finalCalibration = projected.calibration
                if decoded.isFloatSource {
                    let fLo = Float(projected.calibration.offset)
                    let fHi = Float(projected.calibration.offset + 65535.0 * projected.calibration.scale)
                    finalFloatMin = fLo.isFinite ? fLo : nil
                    finalFloatMax = fHi.isFinite ? fHi : nil
                }
                if slices.count > 1 || projectionKind == .stdDev {
                    finalSignedInt16 = false
                }
            } else {
                let start = targetZ * planePx
                planes.append(Array(flat[start..<(start + planePx)]))
            }
            stackDims = StackDimensions(
                sizeC: 1,
                sizeZ: planeCount,
                sizeT: 1,
                currentZ: targetZ,
                currentT: 0,
                spacingZUm: pxZ,
                isMIP: useMIP,
                zProjectionRange: useMIP ? activeRange : nil
            )
        } else {
            let sliceCountToShow = treatAsChannels ? planeCount : 1
            planes.reserveCapacity(sliceCountToShow)
            for i in 0..<sliceCountToShow {
                let start = i * planePx
                planes.append(Array(flat[start..<(start + planePx)]))
            }
            stackDims = nil
        }

        let meta = TIFFMetadata(
            width: width, height: height, bitsPerSample: decoded.bitsPerSample, samplesPerPixel: 1,
            compression: 1, photometricInterpretation: 1, isBigEndian: false,
            ifdOffset: 0, imageDescription: nil, physicalSizeXUm: pxX, physicalSizeYUm: pxY,
            fileFormat: "NRRD (\(nrrdType))",
            isFloat32Source: decoded.isFloatSource,
            floatMin: finalFloatMin,
            floatMax: finalFloatMax,
            isSignedInt16Source: finalSignedInt16,
            intensityCalibration: finalCalibration
        )
        let channels: [LoadedChannel] = planes.enumerated().map { i, px in
            let pl = TIFFPlane(url: url, metadata: meta, pixels: px)
            let st = HistogramMath.computeStats(pixels: px)
            let win = HistogramMath.defaultWindow(for: st)
            let tint = planes.count == 1 ? ChannelTint.gray : ChannelTint.presets[i % ChannelTint.presets.count]
            return LoadedChannel(
                index: i, label: planes.count == 1 ? url.deletingPathExtension().lastPathComponent : "Ch \(i + 1)",
                wavelengthNm: nil, plane: pl, stats: st, rawSiblingURL: nil, rawPlane: nil,
                display: ChannelDisplaySettings(blackPoint: win.black, whitePoint: win.white, tint: tint, lut: planes.count == 1 ? .grayscale : .tint)
            )
        }
        return ChannelBundle(
            title: url.lastPathComponent, sourceDirectory: url.deletingLastPathComponent(),
            width: width, height: height, channels: channels, isStandardRGB: false,
            physicalSizeXUm: pxX, physicalSizeYUm: pxY, fileFormat: "NRRD",
            isLabelMask: false, maskURL: nil, maskPlane: nil, maskCellCount: 0,
            stackDimensions: stackDims, sourceURLs: [url]
        )
    }

    private static func parseSpaceUnits(_ raw: String) -> [String] {
        if raw.contains("\"") {
            var tokens: [String] = []
            var inside = false
            var current = ""
            for ch in raw {
                if ch == "\"" {
                    if inside {
                        tokens.append(current)
                        current = ""
                        inside = false
                    } else {
                        inside = true
                    }
                } else if inside {
                    current.append(ch)
                }
            }
            return tokens
        }
        return raw.split(whereSeparator: \.isWhitespace).map(String.init)
    }

    private static func unitScaleToMicrons(_ unit: String) -> Double? {
        switch unit.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "nm", "nanometer", "nanometers", "nanometre", "nanometres":
            return 0.001
        case "um", "µm", "μm", "micron", "microns", "micrometer", "micrometers", "micrometre", "micrometres":
            return 1.0
        case "mm", "millimeter", "millimeters", "millimetre", "millimetres":
            return 1000.0
        case "cm", "centimeter", "centimeters", "centimetre", "centimetres":
            return 10000.0
        case "m", "meter", "meters", "metre", "metres":
            return 1_000_000.0
        case "angstrom", "angstroms", "å", "\u{212b}":
            return 0.0001
        default:
            return nil
        }
    }

    static func inflateZlibOrGzip(_ compressed: Data, url: URL, maxOutputBytes: Int? = nil) throws -> Data {
        let defaultMaxOutputBytes = 256 * 1024 * 1024 // 256 MiB safe default cap against gzip bombs
        let byteLimit = maxOutputBytes ?? defaultMaxOutputBytes
        guard byteLimit >= 0 else {
            throw FieldglassError.fileUnreadable(url, "Invalid decompression byte limit.")
        }
        guard !compressed.isEmpty else {
            throw FieldglassError.fileUnreadable(url, "Empty gzip/zlib compressed payload.")
        }

        var stream = z_stream()
        // 15 + 32 enables automatic zlib & gzip header detection!
        guard inflateInit2_(&stream, 47, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw FieldglassError.fileUnreadable(url, "Could not initialize zlib/gzip inflater.")
        }
        defer { inflateEnd(&stream) }

        var output = Data()
        output.reserveCapacity(min(byteLimit, 4 * 1024 * 1024))
        let chunkSize = 131_072
        let maxInputChunk = 1_073_741_824 // 1 GiB (strictly <= UInt32.max)
        var chunk = [UInt8](repeating: 0, count: chunkSize)
        var status: Int32 = Z_OK
        var exceededLimit = false

        compressed.withUnsafeBytes { rawIn in
            guard let base = rawIn.bindMemory(to: Bytef.self).baseAddress else { return }
            let totalInput = compressed.count
            var inputOffset = 0

            while status == Z_OK {
                if stream.avail_in == 0 && inputOffset < totalInput {
                    let feed = min(totalInput - inputOffset, maxInputChunk)
                    stream.next_in = UnsafeMutablePointer(mutating: base.advanced(by: inputOffset))
                    stream.avail_in = uInt(feed)
                    inputOffset += feed
                }
                var produced = 0
                chunk.withUnsafeMutableBytes { rawOut in
                    stream.next_out = rawOut.bindMemory(to: Bytef.self).baseAddress
                    stream.avail_out = uInt(chunkSize)
                    status = inflate(&stream, Z_NO_FLUSH)
                    produced = chunkSize - Int(stream.avail_out)
                    if produced > 0 {
                        let (nextCount, addOverflow) = output.count.addingReportingOverflow(produced)
                        if addOverflow || nextCount > byteLimit {
                            exceededLimit = true
                        } else {
                            output.append(rawOut.bindMemory(to: UInt8.self).baseAddress!, count: produced)
                        }
                    }
                }
                if exceededLimit { break }
                if status == Z_OK && stream.avail_in == 0 && inputOffset >= totalInput && produced == 0 {
                    status = Z_BUF_ERROR
                    break
                }
            }
        }
        if exceededLimit {
            throw FieldglassError.fileUnreadable(
                url,
                "Decompressed gzip/zlib payload exceeds maximum allowed size (\(byteLimit) bytes)."
            )
        }
        guard status == Z_STREAM_END else {
            throw FieldglassError.fileUnreadable(url, "Failed to decompress gzip/zlib data (zlib status \(status)).")
        }
        return output
    }
}

// MARK: - 4. Bio-Formats Transparent Import Cache (.czi, .nd2, .lif, .lsm, .oib -> Cached Lossless OME-TIFF)

public enum BioFormatsImportCache {
    public static func cacheDirectory() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/Fieldglass/ImportCache", isDirectory: true)
    }

    /// Standard macOS installation locations for `Fiji.app` (consistent across FieldglassCore & FieldglassApp).
    public static func fijiAppCandidateURLs(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> [URL] {
        [
            URL(fileURLWithPath: "/Applications/Fiji.app", isDirectory: true),
            URL(fileURLWithPath: "/Applications/Fiji/Fiji.app", isDirectory: true),
            homeDirectory.appendingPathComponent("Applications/Fiji.app", isDirectory: true),
        ]
    }

    /// Headless Fiji executable candidate paths across all 3 standard macOS installation locations.
    public static func fijiExecutableCandidatePaths(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> [String] {
        let binaries = [
            "Contents/MacOS/ImageJ-macosx",
            "Contents/MacOS/fiji-macos-arm64",
            "Contents/MacOS/fiji-macos",
            "Contents/MacOS/fiji-macos-x64",
        ]
        return fijiAppCandidateURLs(homeDirectory: homeDirectory).flatMap { app in
            binaries.map { app.appendingPathComponent($0).path }
        }
    }

    /// Locates an installed `bfconvert` CLI or `Fiji.app` Bio-Formats executable to convert
    /// proprietary vendor formats (`.czi`, `.nd2`, `.lif`, `.lsm`) into lossless cached OME-TIFFs.
    public static func resolveConvertedOMETIFF(for url: URL) throws -> URL {
        let fm = FileManager.default
        let attrs = try? fm.attributesOfItem(atPath: url.path)
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        let mtime = Int((attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)
        let stem = FilenameSlugifier.slug(from: url.deletingPathExtension().lastPathComponent, fallback: "image")
        let key = "\(stem)_\(size)_\(mtime)"
        let dir = cacheDirectory()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let cached = dir.appendingPathComponent("\(key).ome.tif")
        if fm.fileExists(atPath: cached.path) { return cached }

        // Prefer standalone `bfconvert` if installed via Homebrew / conda
        let bfCandidates = ["/opt/homebrew/bin/bfconvert", "/usr/local/bin/bfconvert"]
        if let bf = bfCandidates.first(where: { fm.isExecutableFile(atPath: $0) }) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: bf)
            proc.arguments = ["-series", "0", "-nogroup", url.path, cached.path]
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            try proc.run()
            proc.waitUntilExit()
            if proc.terminationStatus == 0 && fm.fileExists(atPath: cached.path) {
                return cached
            }
        }

        // Fallback: headless Fiji Bio-Formats macro across all standard macOS Fiji.app locations
        let fijiCandidates = fijiExecutableCandidatePaths()
        if let fijiExe = fijiCandidates.first(where: { fm.isExecutableFile(atPath: $0) }) {
            let escSrc = url.path.replacingOccurrences(of: "]", with: "\\]")
            let escDst = cached.path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            let macro = """
            run("Bio-Formats Importer", "open=[\(escSrc)] color_mode=Composite view=Hyperstack stack_order=XYCZT series_1");
            saveAs("Tiff", "\(escDst)");
            eval("script", "System.exit(0);");
            """
            let macroURL = fm.temporaryDirectory.appendingPathComponent("fg-bf-\(UUID().uuidString.prefix(8)).ijm")
            try macro.write(to: macroURL, atomically: true, encoding: .utf8)
            defer { try? fm.removeItem(at: macroURL) }
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: fijiExe)
            proc.arguments = ["--headless", "--console", "-macro", macroURL.path]
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            try proc.run()
            proc.waitUntilExit()
            if fm.fileExists(atPath: cached.path) { return cached }
        }

        throw FieldglassError.fileUnreadable(
            url,
            "Proprietary \(url.pathExtension.uppercased()) files require Fiji (/Applications/Fiji.app, /Applications/Fiji/Fiji.app, or ~/Applications/Fiji.app with Bio-Formats) or `bfconvert` (brew install bftools) for automatic lossless OME-TIFF import."
        )
    }
}
