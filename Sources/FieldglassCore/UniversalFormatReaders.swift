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

// MARK: - 1. Standard ImageIO Reader (Lossless 16-bit Grayscale PNG + Linear 8-bit sRGB PNG/JPEG/WebP/HEIC)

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

        let fmt = url.pathExtension.uppercased()
        let isGray16 = (cg.bitsPerComponent == 16 && (cg.colorSpace?.numberOfComponents ?? 3) == 1)

        if isGray16 {
            // Preserve true 16-bit scientific grayscale PNGs losslessly!
            var pixels = [UInt16](repeating: 0, count: width * height)
            let cs = CGColorSpaceCreateDeviceGray()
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
            guard ok else { throw FieldglassError.fileUnreadable(url, "Failed to render 16-bit grayscale plane.") }
            let meta = TIFFMetadata(
                width: width, height: height, bitsPerSample: 16, samplesPerPixel: 1,
                compression: 1, photometricInterpretation: 1, isBigEndian: false,
                ifdOffset: 0, imageDescription: nil, fileFormat: "\(fmt) (16-bit)"
            )
            let plane = TIFFPlane(url: url, metadata: meta, pixels: pixels)
            let stats = HistogramMath.computeStats(pixels: pixels)
            let win = HistogramMath.defaultWindow(for: stats)
            let ch = LoadedChannel(
                index: 0, label: url.deletingPathExtension().lastPathComponent, wavelengthNm: nil,
                plane: plane, stats: stats, rawSiblingURL: nil, rawPlane: nil,
                display: ChannelDisplaySettings(blackPoint: win.black, whitePoint: win.white, tint: .gray, lut: .grayscale)
            )
            return ChannelBundle(
                title: url.lastPathComponent, sourceDirectory: url.deletingLastPathComponent(),
                width: width, height: height, channels: [ch], isStandardRGB: false,
                physicalSizeXUm: nil, fileFormat: "\(fmt) 16-bit", isLabelMask: false,
                maskURL: nil, maskPlane: nil, maskCellCount: 0, stackDimensions: nil,
                sourceURLs: [url]
            )
        }

        // Standard RGB/RGBA image (PNG/JPEG/WebP/HEIC/BMP/JP2)
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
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

        let count = width * height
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
        let meta = TIFFMetadata(
            width: width, height: height, bitsPerSample: 8, samplesPerPixel: 3,
            compression: 1, photometricInterpretation: 2, isBigEndian: false,
            ifdOffset: 0, imageDescription: nil, fileFormat: fmt
        )
        let labels = ["Red", "Green", "Blue"]
        let tints = [
            ChannelTint(name: "Red", r: 1, g: 0, b: 0),
            ChannelTint(name: "Green", r: 0, g: 1, b: 0),
            ChannelTint(name: "Blue", r: 0, g: 0, b: 1),
        ]
        let arrays = [rPx, gPx, bPx]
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
            width: width, height: height, channels: channels, isStandardRGB: true,
            physicalSizeXUm: nil, fileFormat: fmt, isLabelMask: false,
            maskURL: nil, maskPlane: nil, maskCellCount: 0, stackDimensions: nil,
            sourceURLs: [url]
        )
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
        let bytes = [UInt8](data)
        guard bytes.count >= 12,
              bytes[0] == 0x93, bytes[1] == 0x4E, bytes[2] == 0x55,
              bytes[3] == 0x4D, bytes[4] == 0x50, bytes[5] == 0x59 else {
            throw FieldglassError.fileUnreadable(url, "Not a valid NumPy .npy binary file.")
        }
        let major = bytes[6]
        let headerLen: Int
        let headerStart: Int
        if major == 1 {
            headerLen = Int(bytes[8]) | (Int(bytes[9]) << 8)
            headerStart = 10
        } else if major == 2 || major == 3 {
            guard bytes.count >= 14 else { throw FieldglassError.fileUnreadable(url, "Truncated .npy v2/v3 header.") }
            headerLen = Int(bytes[8]) | (Int(bytes[9]) << 8) | (Int(bytes[10]) << 16) | (Int(bytes[11]) << 24)
            headerStart = 12
        } else {
            throw FieldglassError.fileUnreadable(url, "Unsupported .npy format version \(major).")
        }
        let dataOffset = headerStart + headerLen
        guard dataOffset <= bytes.count,
              let headerStr = String(bytes: bytes[headerStart..<dataOffset], encoding: .utf8)
                ?? String(bytes: bytes[headerStart..<dataOffset], encoding: .ascii) else {
            throw FieldglassError.fileUnreadable(url, "Corrupt .npy header dictionary.")
        }

        // Parse Python literal dict: {'descr': '<u2', 'fortran_order': False, 'shape': (3, 512, 512), }
        guard let descrMatch = headerStr.firstMatch(of: /'descr'\s*:\s*'([^']+)'/),
              let shapeMatch = headerStr.firstMatch(of: /'shape'\s*:\s*\(([^)]*)\)/) else {
            throw FieldglassError.fileUnreadable(url, "Could not parse descr/shape in .npy header.")
        }
        let descr = String(descrMatch.1)
        let fortran = headerStr.contains("'fortran_order': True") || headerStr.contains("'fortran_order':True")
        let shape = shapeMatch.1
            .split(separator: ",")
            .compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        guard !shape.isEmpty else {
            throw FieldglassError.fileUnreadable(url, "Empty shape in .npy array.")
        }
        return Header(descr: descr, fortranOrder: fortran, shape: shape, dataOffset: dataOffset)
    }

    public static func load(
        url: URL,
        zIndex: Int? = nil,
        mip: Bool = false,
        projectionKind: ZProjectionKind = .max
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

        let planePixels = width * height
        let totalElems = planePixels * (isZStack ? zCount : cCount)
        let payload = data.subdata(in: header.dataOffset..<data.count)
        let flatU16 = try decodeNumericElementsToUInt16(payload: payload, descr: header.descr, count: totalElems, url: url)

        var planes: [[UInt16]] = []
        let stackDims: StackDimensions?
        if isZStack {
            let targetZ = min(max(0, zIndex ?? (zCount / 2)), zCount - 1)
            let useMIP = mip && zCount > 1
            if useMIP {
                var slices: [[UInt16]] = []
                slices.reserveCapacity(zCount)
                for z in 0..<zCount {
                    let start = z * planePixels
                    slices.append(Array(flatU16[start..<(start + planePixels)]))
                }
                let projected = ZProjectionEngine.project(slices: slices, width: width, height: height, kind: projectionKind)
                planes.append(projected)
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
                isMIP: useMIP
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

        let isFloat = header.descr.contains("f")
        let isRGB = isChannelsLast && cCount == 3 && header.descr.hasSuffix("1")
        let meta = TIFFMetadata(
            width: width, height: height, bitsPerSample: 16, samplesPerPixel: 1,
            compression: 1, photometricInterpretation: 1, isBigEndian: false,
            ifdOffset: 0, imageDescription: nil, fileFormat: "NumPy (\(header.descr))",
            isFloat32Source: isFloat
        )
        let presets = ChannelTint.presets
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

    static func decodeNumericElementsToUInt16(payload: Data, descr: String, count: Int, url: URL) throws -> [UInt16] {
        let bigEndian = descr.hasPrefix(">")
        let typeCode = descr.trimmingCharacters(in: CharacterSet(charactersIn: "<>=|"))
        var out = [UInt16](repeating: 0, count: count)

        switch typeCode {
        case "u1":
            guard payload.count >= count else { throw FieldglassError.fileUnreadable(url, "Truncated uint8 array data.") }
            payload.withUnsafeBytes { raw in
                let p = raw.bindMemory(to: UInt8.self).baseAddress!
                for i in 0..<count { out[i] = UInt16(p[i]) &* 257 }
            }
            return out

        case "u2":
            guard payload.count >= count * 2 else { throw FieldglassError.fileUnreadable(url, "Truncated uint16 array data.") }
            payload.withUnsafeBytes { raw in
                let p = raw.baseAddress!
                for i in 0..<count {
                    let v = p.loadUnaligned(fromByteOffset: i * 2, as: UInt16.self)
                    out[i] = bigEndian ? UInt16(bigEndian: v) : UInt16(littleEndian: v)
                }
            }
            return out

        case "i2":
            guard payload.count >= count * 2 else { throw FieldglassError.fileUnreadable(url, "Truncated int16 array data.") }
            payload.withUnsafeBytes { raw in
                let p = raw.baseAddress!
                for i in 0..<count {
                    let rawV = p.loadUnaligned(fromByteOffset: i * 2, as: Int16.self)
                    let v = bigEndian ? Int16(bigEndian: rawV) : Int16(littleEndian: rawV)
                    out[i] = UInt16(clamping: Int(v))
                }
            }
            return out

        case "u4", "i4":
            guard payload.count >= count * 4 else { throw FieldglassError.fileUnreadable(url, "Truncated 32-bit int array data.") }
            payload.withUnsafeBytes { raw in
                let p = raw.baseAddress!
                for i in 0..<count {
                    let rawV = p.loadUnaligned(fromByteOffset: i * 4, as: UInt32.self)
                    let v = bigEndian ? UInt32(bigEndian: rawV) : UInt32(littleEndian: rawV)
                    out[i] = UInt16(clamping: v)
                }
            }
            return out

        case "f4":
            guard payload.count >= count * 4 else { throw FieldglassError.fileUnreadable(url, "Truncated float32 array data.") }
            var lo: Float = .greatestFiniteMagnitude
            var hi: Float = -.greatestFiniteMagnitude
            var vals = [Float](repeating: 0, count: count)
            payload.withUnsafeBytes { raw in
                let p = raw.baseAddress!
                for i in 0..<count {
                    let bits = p.loadUnaligned(fromByteOffset: i * 4, as: UInt32.self)
                    let f = Float(bitPattern: bigEndian ? UInt32(bigEndian: bits) : UInt32(littleEndian: bits))
                    if f.isFinite {
                        vals[i] = f
                        if f < lo { lo = f }
                        if f > hi { hi = f }
                    }
                }
            }
            let span = max(1e-12, hi - lo)
            for i in 0..<count {
                let norm = min(1, max(0, (vals[i] - lo) / span))
                out[i] = UInt16(clamping: Int((norm * 65535.0).rounded()))
            }
            return out

        case "f8":
            guard payload.count >= count * 8 else { throw FieldglassError.fileUnreadable(url, "Truncated float64 array data.") }
            var lo = Double.greatestFiniteMagnitude
            var hi = -Double.greatestFiniteMagnitude
            var vals = [Double](repeating: 0, count: count)
            payload.withUnsafeBytes { raw in
                let p = raw.baseAddress!
                for i in 0..<count {
                    let bits = p.loadUnaligned(fromByteOffset: i * 8, as: UInt64.self)
                    let f = Double(bitPattern: bigEndian ? UInt64(bigEndian: bits) : UInt64(littleEndian: bits))
                    if f.isFinite {
                        vals[i] = f
                        if f < lo { lo = f }
                        if f > hi { hi = f }
                    }
                }
            }
            let span = max(1e-12, hi - lo)
            for i in 0..<count {
                let norm = min(1, max(0, (vals[i] - lo) / span))
                out[i] = UInt16(clamping: Int((norm * 65535.0).rounded()))
            }
            return out

        default:
            throw FieldglassError.fileUnreadable(url, "Unsupported NumPy dtype '\(descr)'.")
        }
    }
}

// MARK: - 3. Pure-Swift NRRD (.nrrd) Scientific Volume Reader (Raw + Gzip)

public enum NRRDReader {
    public static func load(url: URL) throws -> ChannelBundle {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        // Find blank line separator (\n\n or \r\n\r\n)
        let bytes = [UInt8](data)
        var bodyStart: Int? = nil
        for i in 0..<max(0, bytes.count - 3) {
            if bytes[i] == 0x0A && bytes[i + 1] == 0x0A {
                bodyStart = i + 2; break
            }
            if bytes[i] == 0x0D && bytes[i + 1] == 0x0A && bytes[i + 2] == 0x0D && bytes[i + 3] == 0x0A {
                bodyStart = i + 4; break
            }
        }
        guard let bodyStart,
              let headerText = String(bytes: bytes[0..<bodyStart], encoding: .utf8) else {
            throw FieldglassError.fileUnreadable(url, "Not a valid NRRD file (missing header separator).")
        }
        guard headerText.hasPrefix("NRRD") else {
            throw FieldglassError.fileUnreadable(url, "File does not begin with NRRD magic.")
        }

        var fields: [String: String] = [:]
        for line in headerText.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") || trimmed.hasPrefix("NRRD") { continue }
            if let colon = trimmed.firstIndex(of: ":") {
                let k = trimmed[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let v = trimmed[trimmed.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                fields[k] = v
            }
        }

        let sizes = (fields["sizes"] ?? "").split(whereSeparator: \.isWhitespace).compactMap { Int($0) }
        guard sizes.count >= 2 else {
            throw FieldglassError.fileUnreadable(url, "NRRD missing valid 'sizes' field.")
        }
        // NRRD stores fastest-varying axis first: X, Y, [Z or C]
        let width = sizes[0]
        let height = sizes[1]
        let depth = sizes.count >= 3 ? sizes[2] : 1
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

        var rawBody = data.subdata(in: bodyStart..<data.count)
        if encoding == "gzip" || encoding == "gz" {
            rawBody = try inflateZlibOrGzip(rawBody, url: url)
        } else if encoding != "raw" {
            throw FieldglassError.fileUnreadable(url, "Unsupported NRRD encoding '\(encoding)' (supported: raw, gzip).")
        }

        let planeCount = max(1, depth)
        let planePx = width * height
        let flat = try NumPyReader.decodeNumericElementsToUInt16(payload: rawBody, descr: descr, count: planePx * planeCount, url: url)

        let spacings = (fields["spacings"] ?? "").split(whereSeparator: \.isWhitespace).compactMap { Double($0) }
        let pxX: Double? = spacings.first.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        let pxY: Double? = spacings.count > 1 ? (spacings[1].isFinite && spacings[1] > 0 ? spacings[1] : pxX) : pxX

        // If 3rd axis is small (<= 6), show as multichannel; if > 6, show middle Z slice of 3D volume!
        let treatAsChannels = planeCount > 1 && planeCount <= 6
        let sliceCountToShow = treatAsChannels ? planeCount : 1
        let startPlane = treatAsChannels ? 0 : (planeCount / 2)

        let meta = TIFFMetadata(
            width: width, height: height, bitsPerSample: 16, samplesPerPixel: 1,
            compression: 1, photometricInterpretation: 1, isBigEndian: false,
            ifdOffset: 0, imageDescription: nil, physicalSizeXUm: pxX, physicalSizeYUm: pxY,
            fileFormat: "NRRD (\(nrrdType))"
        )
        let channels: [LoadedChannel] = (0..<sliceCountToShow).map { i in
            let pIdx = startPlane + i
            let px = Array(flat[(pIdx * planePx)..<((pIdx + 1) * planePx)])
            let pl = TIFFPlane(url: url, metadata: meta, pixels: px)
            let st = HistogramMath.computeStats(pixels: px)
            let win = HistogramMath.defaultWindow(for: st)
            let tint = sliceCountToShow == 1 ? ChannelTint.gray : ChannelTint.presets[i % ChannelTint.presets.count]
            return LoadedChannel(
                index: i, label: sliceCountToShow == 1 ? url.deletingPathExtension().lastPathComponent : "Ch \(i + 1)",
                wavelengthNm: nil, plane: pl, stats: st, rawSiblingURL: nil, rawPlane: nil,
                display: ChannelDisplaySettings(blackPoint: win.black, whitePoint: win.white, tint: tint, lut: sliceCountToShow == 1 ? .grayscale : .tint)
            )
        }
        return ChannelBundle(
            title: url.lastPathComponent, sourceDirectory: url.deletingLastPathComponent(),
            width: width, height: height, channels: channels, isStandardRGB: false,
            physicalSizeXUm: pxX, physicalSizeYUm: pxY, fileFormat: "NRRD",
            isLabelMask: false, maskURL: nil, maskPlane: nil, maskCellCount: 0,
            stackDimensions: nil, sourceURLs: [url]
        )
    }

    static func inflateZlibOrGzip(_ compressed: Data, url: URL) throws -> Data {
        var stream = z_stream()
        // 15 + 32 enables automatic zlib & gzip header detection!
        guard inflateInit2_(&stream, 47, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw FieldglassError.fileUnreadable(url, "Could not initialize zlib/gzip inflater.")
        }
        defer { inflateEnd(&stream) }

        var output = Data()
        let chunkSize = 131_072
        var chunk = [UInt8](repeating: 0, count: chunkSize)
        var status: Int32 = Z_OK

        compressed.withUnsafeBytes { rawIn in
            guard let base = rawIn.bindMemory(to: Bytef.self).baseAddress else { return }
            stream.next_in = UnsafeMutablePointer(mutating: base)
            stream.avail_in = uInt(compressed.count)

            while status == Z_OK {
                chunk.withUnsafeMutableBytes { rawOut in
                    stream.next_out = rawOut.bindMemory(to: Bytef.self).baseAddress
                    stream.avail_out = uInt(chunkSize)
                    status = inflate(&stream, Z_NO_FLUSH)
                    let produced = chunkSize - Int(stream.avail_out)
                    if produced > 0 {
                        output.append(rawOut.bindMemory(to: UInt8.self).baseAddress!, count: produced)
                    }
                }
            }
        }
        guard status == Z_STREAM_END || !output.isEmpty else {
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
