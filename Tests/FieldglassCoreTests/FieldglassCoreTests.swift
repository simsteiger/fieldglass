import CoreGraphics
import Foundation
import ImageIO
import Testing
import zlib
@testable import FieldglassCore

// Synthetic classic TIFFs. No fixtures on disk: every byte is written here.
// Inline field values are left-justified in the 4-byte slot, matching TIFF 6.0.

struct BuiltTIFF {
    var data: Data
    var ifdOffset: Int
    var ifdSize: Int
}

enum TIFFBytes {
    static let xmpPacket = Data(
        """
        <?xpacket begin="" id="W5M0MpCehiHzreSzNTczkc9d"?>\
        <x:xmpmeta xmlns:x="adobe:ns:meta/">\
        <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"/>\
        </x:xmpmeta><?xpacket end="w"?>
        """.utf8
    )

    static func malformedBigTIFF() -> Data {
        // BigTIFF with an offset-size word of zero instead of eight.
        var bytes = [UInt8](repeating: 0, count: 16)
        bytes[0] = 0x49
        bytes[1] = 0x49
        bytes[2] = 43
        bytes[4] = 8
        return Data(bytes)
    }

    static func grayscale(
        width: Int,
        height: Int,
        samples: [UInt16],
        bitsPerSample: Int = 16,
        samplesPerPixel: Int = 1,
        compression: UInt16 = 1,
        rowsPerStrip: Int? = nil,
        bigEndian: Bool = false,
        ifdAtEOF: Bool = false,
        xmp: Data? = nil,
        includePixels: Bool = true,
        predictor: UInt16? = nil,
        encodedBlocks: [[UInt8]]? = nil,
        tileWidth: Int? = nil,
        description: String? = nil,
        imageJLabels: [String] = []
    ) -> BuiltTIFF {
        precondition(samples.count == width * height)
        precondition(bitsPerSample == 8 || bitsPerSample == 16 || (bitsPerSample == 32 && encodedBlocks != nil))
        let bytesPerSample = bitsPerSample / 8
        let rps = rowsPerStrip ?? height
        precondition(rps > 0)

        var strips: [[UInt8]] = []
        var row = 0
        while row < height {
            let rows = min(rps, height - row)
            var strip: [UInt8] = []
            strip.reserveCapacity(rows * width * bytesPerSample)
            for y in row..<(row + rows) {
                for x in 0..<width {
                    let sample = samples[y * width + x]
                    if bitsPerSample == 8 {
                        strip.append(UInt8(truncatingIfNeeded: sample))
                    } else if bigEndian {
                        strip.append(UInt8(sample >> 8))
                        strip.append(UInt8(sample & 0xff))
                    } else {
                        strip.append(UInt8(sample & 0xff))
                        strip.append(UInt8(sample >> 8))
                    }
                }
            }
            strips.append(strip)
            row += rows
        }

        if let encodedBlocks { strips = encodedBlocks }
        let pixelBytes = strips.reduce(0) { $0 + $1.count }
        let trailer = ifdAtEOF ? (xmp ?? Data()) : Data()

        struct Field {
            var tag: UInt16
            var type: UInt16
            var values: [UInt32]
        }

        var fields: [Field] = [
            Field(tag: 256, type: 4, values: [UInt32(width)]),
            Field(tag: 257, type: 4, values: [UInt32(height)]),
            Field(tag: 258, type: 3, values: [UInt32(bitsPerSample)]),
            Field(tag: 259, type: 3, values: [UInt32(compression)]),
            Field(tag: 262, type: 3, values: [1]),
            Field(tag: 277, type: 3, values: [UInt32(samplesPerPixel)]),
            Field(tag: tileWidth == nil ? 278 : 323, type: 4, values: [UInt32(rps)]),
        ]
        if bitsPerSample == 32 { fields.append(Field(tag: 339, type: 3, values: [3])) }
        if let tileWidth { fields.append(Field(tag: 322, type: 4, values: [UInt32(tileWidth)])) }
        if let predictor { fields.append(Field(tag: 317, type: 3, values: [UInt32(predictor)])) }

        if let description { fields.append(Field(tag: 270, type: 2, values: description.utf8.map(UInt32.init) + [0])) }
        if !imageJLabels.isEmpty {
            let strings = imageJLabels.map { Array($0.data(using: bigEndian ? .utf16BigEndian : .utf16LittleEndian)!) }
            let counts = [UInt32(12)] + strings.map { UInt32($0.count) }
            let prefix = Array((bigEndian ? "IJIJlabl" : "JIJIlbal").utf8) + u32(UInt32(strings.count))
            fields.append(Field(tag: 50838, type: 4, values: counts))
            fields.append(Field(tag: 50839, type: 7, values: (prefix + strings.flatMap { $0 }).map(UInt32.init)))
        }

        func storedSize(_ field: Field) -> Int {
            field.values.count * (field.type == 3 ? 2 : (field.type == 4 ? 4 : 1))
        }

        // StripOffsets (273) and StripByteCounts (279) join the directory after we know where pixels sit.
        let directoryCount = fields.count + 2
        let ifdSize = 2 + directoryCount * 12 + 4
        var externalSize = 0
        for field in fields where storedSize(field) > 4 {
            externalSize += storedSize(field)
        }
        let stripCount = strips.count
        if stripCount > 1 {
            externalSize += stripCount * 4 * 2
        }

        let ifdOffset: Int
        let externalBase: Int
        let pixelBase: Int
        if ifdAtEOF {
            pixelBase = 8
            ifdOffset = 8 + pixelBytes + trailer.count
            externalBase = ifdOffset + ifdSize
        } else {
            ifdOffset = 8
            externalBase = 8 + ifdSize
            pixelBase = externalBase + externalSize
        }
        // EOF layout is header, pixels, XMP, IFD, then any out-of-line tables.
        // Classic layout ends at the pixels, so dropping them leaves a short strip.
        let fileSize: Int
        if ifdAtEOF {
            fileSize = externalBase + externalSize
        } else if includePixels {
            fileSize = pixelBase + pixelBytes
        } else {
            fileSize = pixelBase
        }

        var stripOffsets: [UInt32] = []
        var stripCounts: [UInt32] = []
        var cursor = pixelBase
        for strip in strips {
            stripOffsets.append(UInt32(cursor))
            stripCounts.append(UInt32(strip.count))
            cursor += strip.count
        }

        var buffer = [UInt8](repeating: 0, count: fileSize)
        func poke(_ bytes: [UInt8], at offset: Int) {
            precondition(offset >= 0 && offset + bytes.count <= buffer.count)
            for (i, byte) in bytes.enumerated() { buffer[offset + i] = byte }
        }
        func u16(_ value: UInt16) -> [UInt8] {
            bigEndian
                ? [UInt8(value >> 8), UInt8(value & 0xff)]
                : [UInt8(value & 0xff), UInt8(value >> 8)]
        }
        func u32(_ value: UInt32) -> [UInt8] {
            bigEndian
                ? [UInt8((value >> 24) & 0xff), UInt8((value >> 16) & 0xff),
                   UInt8((value >> 8) & 0xff), UInt8(value & 0xff)]
                : [UInt8(value & 0xff), UInt8((value >> 8) & 0xff),
                   UInt8((value >> 16) & 0xff), UInt8((value >> 24) & 0xff)]
        }
        func payload(_ field: Field) -> [UInt8] {
            var bytes: [UInt8] = []
            for value in field.values {
                if field.type == 3 { bytes.append(contentsOf: u16(UInt16(value))) }
                else if field.type == 4 { bytes.append(contentsOf: u32(value)) }
                else { bytes.append(UInt8(value)) }
            }
            return bytes
        }

        poke(bigEndian ? [0x4D, 0x4D] : [0x49, 0x49], at: 0)
        poke(u16(42), at: 2)
        poke(u32(UInt32(ifdOffset)), at: 4)

        var externalAt: [UInt16: Int] = [:]
        var externalCursor = externalBase
        if externalBase + externalSize <= buffer.count {
            for field in fields where storedSize(field) > 4 {
                let bytes = payload(field)
                poke(bytes, at: externalCursor)
                externalAt[field.tag] = externalCursor
                externalCursor += bytes.count
            }
        }

        var directory: [(tag: UInt16, type: UInt16, count: UInt32, inline: [UInt8], external: Int?)] = []
        for field in fields {
            let bytes = payload(field)
            if bytes.count <= 4 {
                var inline = [UInt8](repeating: 0, count: 4)
                for (i, byte) in bytes.enumerated() { inline[i] = byte }
                directory.append((field.tag, field.type, UInt32(field.values.count), inline, nil))
            } else {
                directory.append((field.tag, field.type, UInt32(field.values.count), u32(0), externalAt[field.tag]))
            }
        }

        func longField(tag: UInt16, values: [UInt32]) {
            let bytes = values.flatMap { u32($0) }
            if bytes.count <= 4 {
                var inline = [UInt8](repeating: 0, count: 4)
                for (i, byte) in bytes.enumerated() { inline[i] = byte }
                directory.append((tag, 4, UInt32(values.count), inline, nil))
            } else {
                let at = externalCursor
                poke(bytes, at: at)
                externalCursor += bytes.count
                directory.append((tag, 4, UInt32(values.count), u32(UInt32(at)), nil))
            }
        }
        longField(tag: tileWidth == nil ? 273 : 324, values: stripOffsets)
        longField(tag: tileWidth == nil ? 279 : 325, values: stripCounts)
        directory.sort { $0.tag < $1.tag }

        precondition(directory.count == directoryCount)
        poke(u16(UInt16(directory.count)), at: ifdOffset)
        for (index, entry) in directory.enumerated() {
            let at = ifdOffset + 2 + index * 12
            poke(u16(entry.tag), at: at)
            poke(u16(entry.type), at: at + 2)
            poke(u32(entry.count), at: at + 4)
            if let external = entry.external {
                poke(u32(UInt32(external)), at: at + 8)
            } else {
                poke(entry.inline, at: at + 8)
            }
        }
        poke(u32(0), at: ifdOffset + 2 + directory.count * 12)

        if !trailer.isEmpty {
            poke(Array(trailer), at: pixelBase + pixelBytes)
        }
        if includePixels {
            var at = pixelBase
            for strip in strips {
                poke(strip, at: at)
                at += strip.count
            }
        }

        return BuiltTIFF(data: Data(buffer), ifdOffset: ifdOffset, ifdSize: ifdSize)
    }
}

final class TempDir {
    let url: URL
    init() throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("fieldglass-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }
    func close() { try? FileManager.default.removeItem(at: url) }
    func write(_ data: Data, _ name: String) throws -> URL {
        let file = url.appendingPathComponent(name)
        try data.write(to: file)
        return file
    }
}

struct TIFFReaderTests {
    @Test func littleEndianIFDAtByte8Roundtrips() throws {
        let samples: [UInt16] = [0x0000, 0x0001, 0x00FF, 0x0100, 0x1234, 0xFFFF]
        let built = TIFFBytes.grayscale(width: 3, height: 2, samples: samples)
        let tmp = try TempDir()
        defer { tmp.close() }
        let url = try tmp.write(built.data, "le.tif")

        let plane = try TIFFReader.read(url: url)
        #expect(built.ifdOffset == 8)
        #expect(plane.metadata.ifdOffset == 8)
        #expect(plane.metadata.isBigEndian == false)
        #expect(plane.metadata.bitsPerSample == 16)
        #expect(plane.metadata.compression == 1)
        #expect(plane.width == 3)
        #expect(plane.height == 2)
        #expect(plane.pixels == samples)
    }

    @Test func bigEndianRoundtrips() throws {
        let samples: [UInt16] = [0x0000, 0x0001, 0x00FF, 0x0100, 0x1234, 0xFFFF]
        let built = TIFFBytes.grayscale(width: 3, height: 2, samples: samples, bigEndian: true)
        let tmp = try TempDir()
        defer { tmp.close() }
        let url = try tmp.write(built.data, "be.tif")

        let plane = try TIFFReader.read(url: url)
        #expect(plane.metadata.isBigEndian == true)
        #expect(plane.metadata.ifdOffset == 8)
        #expect(plane.pixels == samples)
        #expect(plane.sample(x: 1, y: 1) == 0x1234)
    }

    @Test func eofIFDAfterPixelsAndXMPRoundtrips() throws {
        let samples: [UInt16] = [4, 5, 6, 7, 8, 9]
        let built = TIFFBytes.grayscale(
            width: 3, height: 2, samples: samples,
            ifdAtEOF: true, xmp: TIFFBytes.xmpPacket
        )
        let tmp = try TempDir()
        defer { tmp.close() }
        let url = try tmp.write(built.data, "eof.tif")

        #expect(built.data.range(of: Data("<?xpacket".utf8)) != nil)
        #expect(built.ifdOffset > 8 + samples.count * 2)
        #expect(built.ifdOffset + built.ifdSize == built.data.count)

        let metadata = try TIFFReader.readMetadata(url: url)
        let plane = try TIFFReader.read(url: url)
        #expect(metadata.ifdOffset == UInt64(built.ifdOffset))
        #expect(plane.metadata.ifdOffset == metadata.ifdOffset)
        #expect(plane.pixels == samples)
    }

    @Test func multiStripAndEightBitPromotion() throws {
        let strips: [UInt16] = [10, 20, 30, 40, 50, 60, 70, 80, 90, 100]
        let eight: [UInt16] = [0, 1, 128, 255]
        let multi = TIFFBytes.grayscale(width: 2, height: 5, samples: strips, rowsPerStrip: 2)
        let promoted = TIFFBytes.grayscale(width: 2, height: 2, samples: eight, bitsPerSample: 8)
        let tmp = try TempDir()
        defer { tmp.close() }

        let multiPlane = try TIFFReader.read(url: try tmp.write(multi.data, "strips.tif"))
        #expect(multiPlane.pixels == strips)
        #expect(multiPlane.width == 2)
        #expect(multiPlane.height == 5)

        let eightPlane = try TIFFReader.read(url: try tmp.write(promoted.data, "gray8.tif"))
        #expect(eightPlane.metadata.bitsPerSample == 8)
        #expect(eightPlane.pixels == [0, 257, 32_896, 65_535])
    }

    @Test func rejectsMalformedHeadersUnsupportedCompressionRGBAndTruncation() throws {
        let pixels: [UInt16] = [1, 2, 3, 4]
        let jpeg = TIFFBytes.grayscale(width: 2, height: 2, samples: pixels, compression: 7)
        let rgb = TIFFBytes.grayscale(width: 2, height: 2, samples: pixels, samplesPerPixel: 3)
        let truncated = TIFFBytes.grayscale(width: 4, height: 4, samples: Array(repeating: 9, count: 16), includePixels: false)
        let tmp = try TempDir()
        defer { tmp.close() }

        let bigURL = try tmp.write(TIFFBytes.malformedBigTIFF(), "bigtiff.tif")
        let jpegURL = try tmp.write(jpeg.data, "jpeg.tif")
        let rgbURL = try tmp.write(rgb.data, "rgb.tif")
        let unknown = TIFFBytes.grayscale(width: 2, height: 2, samples: pixels, compression: 999)
        let unknownURL = try tmp.write(unknown.data, "unknown.tif")
        let shortURL = try tmp.write(truncated.data, "truncated.tif")

        for url in [jpegURL, rgbURL, unknownURL] {
            let error = #expect(throws: FieldglassError.self) { try TIFFReader.read(url: url) }
            guard case .unsupportedTIFFFormat? = error else {
                Issue.record("Expected unsupported format for \(url.lastPathComponent)")
                continue
            }
        }
        #expect(throws: FieldglassError.self) { try TIFFReader.read(url: bigURL) }
        #expect(throws: FieldglassError.self) { try TIFFReader.read(url: shortURL) }
    }
}

struct HistogramMathTests {
    /// Plateaus are wider than one rank, so nearest-rank (`ceil(p/100 * N)`) lands on these values.
    private func dipsShapedPixels() -> [UInt16] {
        var pixels: [UInt16] = []
        pixels.reserveCapacity(100_000)
        pixels.append(contentsOf: repeatElement(0, count: 500))
        pixels.append(contentsOf: repeatElement(69, count: 19_500))
        pixels.append(contentsOf: repeatElement(1543, count: 60_000))
        pixels.append(contentsOf: repeatElement(60411, count: 19_500))
        pixels.append(contentsOf: repeatElement(65534, count: 450))
        pixels.append(contentsOf: repeatElement(65535, count: 50))
        return pixels
    }

    @Test func defaultWindowUsesFirstAndNinetyNinth() {
        let stats = HistogramMath.computeStats(pixels: dipsShapedPixels())
        #expect(stats.p001 == 0)
        #expect(stats.p01 == 69)
        #expect(stats.median == 1543)
        #expect(stats.p99 == 60411)
        #expect(stats.p999 == 65534)
        #expect(stats.clippedHighCount == 50)
        #expect(stats.hasClipWarning == true)

        let window = HistogramMath.defaultWindow(for: stats)
        #expect(window.black == 69)
        #expect(window.white == 60411)
        #expect(window.black == stats.p01)
        #expect(window.white == stats.p99)
    }

    @Test func constantPlanesKeepWhiteAboveBlack() {
        for sample in [UInt16(0), 1000] {
            let stats = HistogramMath.computeStats(pixels: [UInt16](repeating: sample, count: 4096))
            let window = HistogramMath.defaultWindow(for: stats)
            #expect(window.white > window.black)
        }
    }
}

struct ChannelLoaderTests {
    private func save(_ tmp: TempDir, _ name: String, width: Int, height: Int, samples: [UInt16]) throws -> URL {
        let built = TIFFBytes.grayscale(width: width, height: height, samples: samples)
        return try tmp.write(built.data, name)
    }

    @Test func wavelengthsAndDistinctTints() {
        #expect(ChannelLoader.parseWavelengthNm(from: "488nm_stitched_corrected.tif") == 488)
        #expect(ChannelLoader.parseWavelengthNm(from: "561nm_stitched_corrected.tif") == 561)
        #expect(ChannelLoader.parseWavelengthNm(from: "637nm_stitched_corrected.tif") == 637)
        #expect(ChannelLoader.parseWavelengthNm(from: "DAPI.tif") == 405)

        let green = ChannelLoader.defaultTint(forWavelengthNm: 488, fallbackIndex: 0)
        let magenta = ChannelLoader.defaultTint(forWavelengthNm: 561, fallbackIndex: 1)
        let cyan = ChannelLoader.defaultTint(forWavelengthNm: 637, fallbackIndex: 2)
        let blue = ChannelLoader.defaultTint(forWavelengthNm: 405, fallbackIndex: 3)
        #expect(green == .green)
        #expect(magenta == .magenta)
        #expect(cyan == .cyan)
        #expect(blue == .blue)
        #expect(Set([green, magenta, cyan, blue]).count == 4)
    }

    @Test func dimensionMismatchIsRejected() throws {
        let tmp = try TempDir()
        defer { tmp.close() }
        let narrow = try save(tmp, "488nm.tif", width: 2, height: 2, samples: [1, 2, 3, 4])
        let wide = try save(tmp, "561nm.tif", width: 3, height: 2, samples: [1, 2, 3, 4, 5, 6])
        let error = #expect(throws: FieldglassError.self) {
            try ChannelLoader.load(urls: [narrow, wide])
        }
        guard case .dimensionMismatch(let ew, let eh, let aw, let ah, _)? = error else {
            Issue.record("Expected dimensionMismatch, got \(String(describing: error))")
            return
        }
        #expect(ew == 2 && eh == 2)
        #expect(aw == 3 && ah == 2)
    }

    @Test func missingRawSiblingStaysNil() throws {
        let samples: [UInt16] = [10, 20, 30, 40]
        let tmp = try TempDir()
        defer { tmp.close() }
        let corrected = try save(tmp, "488nm_stitched_corrected.tif", width: 2, height: 2, samples: samples)
        #expect(ChannelLoader.findRawSiblingURL(for: corrected) == nil)

        let bundle = try ChannelLoader.load(urls: [corrected])
        let channel = try #require(bundle.channels.first)
        #expect(channel.rawPlane == nil)
        #expect(channel.plane.pixels == samples)
        #expect(bundle.hasAnyRawSibling == false)
    }

    @Test func sameShapeRawSiblingPairs() throws {
        let correctedPixels: [UInt16] = [1, 2, 3, 4]
        let rawPixels: [UInt16] = [100, 200, 300, 400]
        let tmp = try TempDir()
        defer { tmp.close() }
        let corrected = try save(tmp, "488nm_stitched_corrected.tif", width: 2, height: 2, samples: correctedPixels)
        let raw = try save(tmp, "488nm_stitched_raw.tif", width: 2, height: 2, samples: rawPixels)

        let bundle = try ChannelLoader.load(urls: [corrected])
        let channel = try #require(bundle.channels.first)
        #expect(channel.plane.pixels == correctedPixels)
        #expect(channel.rawPlane?.pixels == rawPixels)
        #expect(channel.rawPlane?.width == 2)
        #expect(channel.rawPlane?.height == 2)
        #expect(channel.rawSiblingURL?.lastPathComponent == raw.lastPathComponent)
        #expect(bundle.hasAnyRawSibling == true)
    }

    @Test func differentShapeRawSiblingIsNotPaired() throws {
        let correctedPixels = [UInt16](repeating: 5, count: 8)
        let tmp = try TempDir()
        defer { tmp.close() }
        let corrected = try save(tmp, "637nm_stitched_corrected.tif", width: 4, height: 2, samples: correctedPixels)
        _ = try save(tmp, "637nm_stitched_raw.tif", width: 2, height: 2, samples: [1, 2, 3, 4])

        let bundle = try ChannelLoader.load(urls: [corrected])
        let channel = try #require(bundle.channels.first)
        #expect(channel.rawPlane == nil)
        #expect(channel.plane.pixels == correctedPixels)
        #expect(bundle.hasAnyRawSibling == false)
    }
}

struct HeadlessExporterTests {
    @Test func exportPNGWritesFluorescence() throws {
        var samples = [UInt16](repeating: 100, count: 64)
        for index in 32..<63 { samples[index] = 40_000 }
        samples[63] = 65_535
        let tmp = try TempDir()
        defer { tmp.close() }
        let tiff = TIFFBytes.grayscale(width: 8, height: 8, samples: samples)
        let source = try tmp.write(tiff.data, "488nm.tif")
        let bundle = try ChannelLoader.load(urls: [source])
        let output = tmp.url.appendingPathComponent("composite.png")
        try HeadlessExporter.exportPNG(bundle: bundle, to: output)

        let data = try Data(contentsOf: output)
        let signature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        #expect(Array(data.prefix(8)) == signature)
        #expect(Array(data[12..<16]) == Array("IHDR".utf8))
        #expect(be32(data, 16) == 8)
        #expect(be32(data, 20) == 8)

        let sourceImage = CGImageSourceCreateWithURL(output as CFURL, nil)
        let image = sourceImage.flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
        let cg = try #require(image)
        #expect(cg.width == 8)
        #expect(cg.height == 8)

        let bytesPerRow = 8 * 4
        var buffer = [UInt8](repeating: 0, count: 8 * bytesPerRow)
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let drew = buffer.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(
                data: raw.baseAddress,
                width: 8,
                height: 8,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: space,
                bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.draw(cg, in: CGRect(x: 0, y: 0, width: 8, height: 8))
            return true
        }
        #expect(drew)
        var maxChannel = 0
        for index in stride(from: 0, to: buffer.count, by: 4) {
            maxChannel = max(maxChannel, Int(buffer[index]), Int(buffer[index + 1]), Int(buffer[index + 2]))
        }
        #expect(maxChannel > 0)
    }

    private func be32(_ data: Data, _ offset: Int) -> Int {
        (Int(data[offset]) << 24) | (Int(data[offset + 1]) << 16)
            | (Int(data[offset + 2]) << 8) | Int(data[offset + 3])
    }
}

struct LiveDIPSTests {
    @Test func desktopStitchedChannels() throws {
        let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop", isDirectory: true)
        let names = [
            "488nm_stitched_corrected.tif",
            "561nm_stitched_corrected.tif",
            "637nm_stitched_corrected.tif",
        ]
        let urls = names.map { root.appendingPathComponent($0) }
        guard urls.allSatisfy({ FileManager.default.fileExists(atPath: $0.path) }) else { return }

        let siblings = ChannelLoader.findSiblingChannelURLs(for: urls[0])
        #expect(siblings.map(\.lastPathComponent) == names)
        var planes: [TIFFPlane] = []
        for url in urls {
            let plane = try TIFFReader.read(url: url)
            #expect(plane.width == 3072)
            #expect(plane.height == 3072)
            #expect(plane.pixels.count == 3072 * 3072)
            planes.append(plane)
        }
        #expect(planes[2].metadata.ifdOffset > 18_000_000)

        let stats = HistogramMath.computeStats(pixels: planes[0].pixels)
        #expect(stats.p01 == 69)
        #expect(stats.median == 1543)
        #expect(stats.p99 == 60411)
        #expect(stats.p999 == 65534)

        let bundle = try ChannelLoader.load(urls: urls)
        #expect(bundle.width == 3072)
        #expect(bundle.height == 3072)
        #expect(bundle.channels.count == 3)
        #expect(bundle.hasAnyRawSibling == false)
    }
}

struct QuickLookRendererTests {
    private func rgba(_ image: CGImage) throws -> [UInt8] {
        let color = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(
            data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
            bytesPerRow: image.width * 4, space: color,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let data = try #require(context.data)
        return Array(UnsafeRawBufferPointer(start: data, count: image.width * image.height * 4))
    }

    private func decode(_ png: Data) throws -> CGImage {
        let source = try #require(CGImageSourceCreateWithData(png as CFData, nil))
        #expect(CGImageSourceGetType(source) as String? == "public.png")
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(CGImageSourceGetStatus(source) == .statusComplete)
        return image
    }

    @Test func dipsWindowTintDownsamplingAndTelemetry() throws {
        let tmp = try TempDir()
        defer { tmp.close() }
        var pixels = [UInt16](repeating: 1000, count: 400 * 200)
        for y in 0..<200 {
            for x in 200..<400 { pixels[y * 400 + x] = 2000 }
        }
        pixels[0] = 0
        pixels[399] = 65535
        let fixture = TIFFBytes.grayscale(width: 400, height: 200, samples: pixels, ifdAtEOF: true, xmp: TIFFBytes.xmpPacket)
        let url = try tmp.write(fixture.data, "488nm_stitched_corrected.tif")
        let thumbnail = try QuickLookRenderer.renderThumbnailCGImage(url: url, maxPixelDimension: 128)
        #expect(thumbnail.width == 128 && thumbnail.height == 64)
        let bytes = try rgba(thumbnail)
        #expect(Array(bytes[0..<4]) == [0, 0, 0, 255])
        #expect(Array(bytes[400..<404]) == [31, 245, 107, 255])

        let preview = try QuickLookRenderer.renderPreviewPNG(url: url)
        #expect(preview.pixelSize == CGSize(width: 400, height: 200))
        let rendered = try rgba(decode(preview.pngData))
        let plain = try QuickLookRenderer.renderPreviewPNG(url: url, includeMetadataBar: false)
        let plainBytes = try rgba(decode(plain.pngData))
        #expect(rendered.prefix(400 * 150 * 4) == plainBytes.prefix(400 * 150 * 4))
        let hasAmberBadge = stride(from: 400 * 170 * 4, to: rendered.count, by: 4).contains { i in
            rendered[i] > 245 && rendered[i + 1] > 150 && rendered[i + 1] < 200 && rendered[i + 2] < 80
        }
        #expect(hasAmberBadge)

        let neutralURL = try tmp.write(fixture.data, "sample.tiff")
        let gray = try rgba(QuickLookRenderer.renderThumbnailCGImage(url: neutralURL, maxPixelDimension: 128))
        #expect(Array(gray[400..<404]) == [255, 255, 255, 255])
    }

    @Test(arguments: ["public.tiff", "public.png"])
    func imageIOFallbackRetainsRGB(_ type: String) throws {
        let tmp = try TempDir()
        defer { tmp.close() }
        let url = tmp.url.appendingPathComponent(type == "public.tiff" ? "488nm.tif" : "488nm.png")
        let color = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let bitmap = try #require(CGContext(
            data: nil, width: 48, height: 24, bitsPerComponent: 8, bytesPerRow: 48 * 4, space: color,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        bitmap.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        bitmap.fill(CGRect(x: 0, y: 0, width: 48, height: 24))
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, type as CFString, 1, nil))
        let input = try #require(bitmap.makeImage())
        CGImageDestinationAddImage(destination, input, nil)
        #expect(CGImageDestinationFinalize(destination))
        let thumbnail = try QuickLookRenderer.renderThumbnailCGImage(url: url, maxPixelDimension: 24)
        #expect(thumbnail.width == 24 && thumbnail.height == 12)
        let preview = try QuickLookRenderer.renderPreviewPNG(url: url, maxPixelDimension: 32)
        #expect(preview.pixelSize == CGSize(width: 32, height: 16))
        for image in [thumbnail, try decode(preview.pngData)] {
            let bytes = try rgba(image)
            #expect(bytes[0] > 245 && bytes[1] < 10 && bytes[2] < 10)
        }
    }
}

struct CompressedTIFFTests {
    private func deflated(_ bytes: [UInt8]) -> [UInt8] {
        var size = compressBound(UInt(bytes.count))
        var encoded = [UInt8](repeating: 0, count: Int(size))
        let status = compress(&encoded, &size, bytes, UInt(bytes.count))
        precondition(status == Z_OK)
        return Array(encoded.prefix(Int(size)))
    }

    @Test(arguments: [false, true])
    func deflatePredictor16MultipleStrips(bigEndian: Bool) throws {
        let tmp = try TempDir()
        defer { tmp.close() }
        let samples: [UInt16] = [65530, 4, 0, 65535, 0, 300, 42, 42, 42]
        let differences: [[UInt16]] = [[65530, 10, 65532, 65535, 1, 300], [42, 0, 0]]
        let blocks = differences.map { strip in
            deflated(strip.flatMap { value in
                let low = UInt8(truncatingIfNeeded: value)
                let high = UInt8(value >> 8)
                return bigEndian ? [high, low] : [low, high]
            })
        }
        let tiff = TIFFBytes.grayscale(
            width: 3, height: 3, samples: samples, compression: 8, rowsPerStrip: 2,
            bigEndian: bigEndian, ifdAtEOF: true, predictor: 2, encodedBlocks: blocks
        )
        let url = try tmp.write(tiff.data, "561nm.tif")
        let plane = try TIFFReader.read(url: url)
        #expect(plane.metadata.compression == 8)
        #expect(plane.pixels == samples)
        let thumb = try QuickLookRenderer.renderThumbnailCGImage(url: url)
        let data = try #require(thumb.dataProvider?.data) as Data
        #expect(data[0] > data[1] && data[2] > data[1])
    }

    @Test func deflateWithoutPredictor() throws {
        let tmp = try TempDir()
        defer { tmp.close() }
        let samples = [UInt16](repeating: 0x1234, count: 512)
        let block = deflated(Array(repeating: [UInt8(0x34), 0x12], count: samples.count).flatMap { $0 })
        let tiff = TIFFBytes.grayscale(
            width: 32, height: 16, samples: samples, compression: 8, encodedBlocks: [block]
        )
        let plane = try TIFFReader.read(url: tmp.write(tiff.data, "plain.tif"))
        #expect(plane.pixels == samples)
    }

    @Test func legacyDeflatePredictor8PaddedTiles() throws {
        let tmp = try TempDir()
        defer { tmp.close() }
        let samples: [UInt16] = [250, 1, 52, 48, 47, 43, 14, 29, 100]
        let blocks: [[UInt8]] = [[250, 7, 48, 255], [52, 0, 43, 0], [14, 15, 0, 0], [100, 0, 0, 0]]
        let tiff = TIFFBytes.grayscale(
            width: 3, height: 3, samples: samples, bitsPerSample: 8, compression: 32946,
            rowsPerStrip: 2, predictor: 2, encodedBlocks: blocks.map(deflated), tileWidth: 2
        )
        let plane = try TIFFReader.read(url: tmp.write(tiff.data, "tiles.tif"))
        #expect(plane.pixels == samples.map { $0 * 257 })
    }

    @Test func packBitsLiteralRepeatAndNoOp() throws {
        let tmp = try TempDir()
        defer { tmp.close() }
        let samples: [UInt16] = [0x1234, 0x5678, 65535, 65535]
        let fixture = TIFFBytes.grayscale(
            width: 4, height: 1, samples: samples, compression: 32773,
            encodedBlocks: [[128, 3, 0x34, 0x12, 0x78, 0x56, 253, 255]]
        )
        let plane = try TIFFReader.read(url: tmp.write(fixture.data, "packbits.tif"))
        #expect(plane.pixels == samples)
    }

    @Test func malformedCompressedBlocksFail() throws {
        let tmp = try TempDir()
        defer { tmp.close() }
        for (code, block) in [(UInt16(8), [UInt8(0)]), (32773, [127, 0]), (32773, [129, 1]), (32773, [255])] {
            let fixture = TIFFBytes.grayscale(
                width: 2, height: 1, samples: [0, 0], compression: code, encodedBlocks: [block]
            )
            let url = try tmp.write(fixture.data, "malformed.tif")
            let error = #expect(throws: FieldglassError.self) { try TIFFReader.read(url: url) }
            guard case .truncatedTIFFData? = error else {
                Issue.record("Expected truncated compressed data")
                continue
            }
        }
    }

    @Test func lzwDecodedSamplesPreservePrecision() throws {
        let tmp = try TempDir()
        defer { tmp.close() }
        // Independent, MSB-first 9-bit LZW streams containing CLEAR, literal bytes, EOI.
        let fixtures: [(Int, [UInt16], [UInt8])] = [
            (8, [0, 1, 17, 100, 253, 255], [128, 0, 0, 33, 19, 35, 245, 255, 1]),
            (16, [0, 1, 255, 256, 12345, 65535], [128, 0, 0, 0, 0, 8, 1, 254, 1, 0, 12, 7, 47, 247, 252, 4])
        ]
        for (bits, samples, block) in fixtures {
            let fixture = TIFFBytes.grayscale(
                width: 3, height: 2, samples: samples, bitsPerSample: bits, compression: 5,
                bigEndian: true, encodedBlocks: [block]
            )
            let plane = try TIFFReader.read(url: tmp.write(fixture.data, "lzw-\(bits).tif"))
            #expect(plane.metadata.compression == 5)
            #expect(plane.pixels == samples.map { bits == 8 ? $0 * 257 : $0 })
        }
    }
}

struct QuickViewTests {
    @Test func siblingsMatchFamilyAndDimensionsWhileScrubbingIncludesRaw() throws {
        let tmp = try TempDir()
        defer { tmp.close() }
        let bytes = TIFFBytes.grayscale(width: 2, height: 1, samples: [1, 2]).data
        let first = try tmp.write(bytes, "set_488nm_corrected.tif")
        let second = try tmp.write(bytes, "set_561nm_corrected.TIFF")
        let raw = try tmp.write(bytes, "set_561nm_raw.tif")
        let other = try tmp.write(bytes, "other_637nm_corrected.tif")
        let different = try tmp.write(
            TIFFBytes.grayscale(width: 1, height: 2, samples: [1, 2]).data, "set_640nm_corrected.tif"
        )
        _ = try tmp.write(bytes, ".private.tif")
        _ = try tmp.write(bytes, "notes.txt")
        try FileManager.default.createDirectory(at: tmp.url.appendingPathComponent("nested.tif"), withIntermediateDirectories: false)
        #expect(ChannelLoader.findSiblingChannelURLs(for: second) == [first, second])
        #expect(ChannelLoader.findSiblingChannelURLs(for: raw) == [raw])
        #expect(ChannelLoader.listTIFFsInDirectory(of: second) == [other, first, second, raw, different])
    }

    @Test func scientificLUTsAndClipping() throws {
        let tmp = try TempDir()
        defer { tmp.close() }
        let fixture = TIFFBytes.grayscale(width: 4, height: 1, samples: [0, 500, 1000, 65535])
        var bundle = try ChannelLoader.load(urls: [tmp.write(fixture.data, "488nm.tif")])
        bundle.channels[0].display.blackPoint = 0
        bundle.channels[0].display.whitePoint = 1000
        bundle.channels[0].display.gamma = 2
        for lut in [ChannelLUT.grayscale, .invertedGray, .fire] {
            bundle.channels[0].display.lut = lut
            // Without clip overlay: all 3 LUT stops match exact reference formulas
            let cleanImg = try HeadlessExporter.renderCGImage(bundle: bundle, showClipOverlay: false)
            let cleanData = try #require(cleanImg.dataProvider?.data) as Data
            for (index, g) in [Float(0), 0.25, 1].enumerated() {
                let rgb = lut == .fire ? ChannelLUT.evaluateFire(g) : SIMD3(repeating: lut == .invertedGray ? 1 - g : g)
                let offset = index * 4
                let expected = [rgb.x, rgb.y, rgb.z].map { UInt8($0 * 255 + 0.5) }
                #expect(Array(cleanData[offset..<(offset + 3)]) == expected)
            }
            // With HiLo + 65535 clip overlay: >= W renders red-orange, 65535 renders hot-magenta
            let clipImg = try HeadlessExporter.renderCGImage(bundle: bundle, showClipOverlay: true)
            let clipData = try #require(clipImg.dataProvider?.data) as Data
            #expect(Array(clipData[8..<12]) == [255, 61, 26, 255])
            #expect(Array(clipData[12..<16]) == [255, 20, 184, 255])
        }
    }
}

private extension TIFFBytes {
    // Separate fixture writer for linked directories and inline LONG8 values.
    static func stack(wide: Bool, bigEndian: Bool = false, pages: Int = 4, cyclic: Bool = false, description: String? = nil) -> Data {
        let xml = description ?? """
        <?xml version="1.0"?><OME xmlns="http://www.openmicroscopy.org/Schemas/OME/2016-06">
        <Image><Pixels DimensionOrder="XYZCT" SizeZ="1" PhysicalSizeX="120.5859375" PhysicalSizeXUnit="nm">
        <Channel Name="637nm" Color="-16776961"/><Channel Name="561nm"/>
        <Channel Name="488nm"/><Channel Name="DNA &amp; RNA" Color="65535"/>
        </Pixels></Image></OME>
        """
        let slot = wide ? 8 : 4
        let headerSize = wide ? 16 : 8
        let directorySize = (wide ? 8 : 2) + 10 * (wide ? 20 : 12) + slot
        let pixelStart = headerSize + directorySize * pages
        let xmlStart = pixelStart + 8 * pages
        var data = Data(bigEndian ? [77, 77] : [73, 73])
        func append(_ value: Int, _ size: Int) {
            for i in 0..<size {
                let shift = 8 * (bigEndian ? size - i - 1 : i)
                data.append(UInt8(truncatingIfNeeded: value >> shift))
            }
        }
        append(wide ? 43 : 42, 2)
        if wide { append(8, 2); append(0, 2) }
        append(headerSize, slot)
        for i in 0..<pages {
            append(10, wide ? 8 : 2)
            func entry(_ tag: Int, _ type: Int, _ value: Int, count: Int = 1) {
                append(tag, 2)
                append(type, 2)
                append(count, slot)
                let size = type == 3 ? 2 : slot
                append(value, size)
                append(0, slot - size)
            }
            entry(256, 3, 2)
            entry(257, 3, 2)
            entry(258, 3, 16)
            entry(259, 3, 1)
            entry(262, 3, 1)
            entry(270, 2, xmlStart, count: xml.utf8.count + 1)
            entry(273, wide ? 16 : 4, pixelStart + i * 8)
            entry(277, 3, 1)
            entry(278, 3, 2)
            entry(279, wide ? 16 : 4, 8)
            append(i + 1 < pages ? headerSize + (i + 1) * directorySize : (cyclic ? headerSize : 0), slot)
        }
        for i in 0..<(pages * 4) { append(1000 + i, 2) }
        data.append(contentsOf: xml.utf8)
        data.append(0)
        return data
    }
}

struct ExtendedTIFFTests {
    @Test(arguments: [false, true])
    func omeStackAndBigTIFF(wide: Bool) throws {
        let tmp = try TempDir()
        defer { tmp.close() }
        for bigEndian in [false, true] {
            let url = try tmp.write(TIFFBytes.stack(wide: wide, bigEndian: bigEndian), "stack.tif")
            let first = try TIFFReader.read(url: url)
            #expect(first.metadata.totalPages == 4)
            #expect(first.metadata.ifdOffset == (wide ? 16 : 8))
            #expect(first.metadata.omeColorRGBA == 0xff0000ff)
            #expect(first.metadata.isBigEndian == bigEndian)
            let limited = try TIFFReader.readPages(url: url, maxPages: 2)
            #expect(limited.count == 2 && limited[1].metadata.totalPages == 4)
            let bundle = try ChannelLoader.load(urls: [url])
            #expect(bundle.channels.map(\.label) == ["637 nm", "561 nm", "488 nm", "DNA & RNA"])
            #expect(bundle.channels.map { $0.plane.metadata.pageIndex } == [0, 1, 2, 3])
            #expect(bundle.channels[3].display.tint.b == 1)
            #expect(bundle.channels[3].display.tint.r == 0)
            #expect(bundle.channels[3].plane.pixels == [1012, 1013, 1014, 1015])
            let size = try #require(bundle.physicalSizeXUm)
            #expect(abs(size - 0.1205859375) < 1e-10)
        }
    }

    @Test func limitsDecodedPagesAndRejectsDirectoryCycles() throws {
        let tmp = try TempDir()
        defer { tmp.close() }
        let url = try tmp.write(TIFFBytes.stack(wide: true, pages: 8), "many.tif")
        let pages = try TIFFReader.readPages(url: url)
        #expect(pages.count == 6)
        #expect(pages[5].metadata.totalPages == 8)
        let loop = try tmp.write(TIFFBytes.stack(wide: false, cyclic: true), "loop.tif")
        #expect(throws: FieldglassError.self) { try TIFFReader.readPages(url: loop) }
    }

    @Test(arguments: [false, true])
    func float32FiniteMappingAndCompression(bigEndian: Bool) throws {
        let tmp = try TempDir()
        defer { tmp.close() }
        let samples: [Float] = [-10, 0, 10, .nan, .infinity, -.infinity]
        let bytes = samples.flatMap { value in
            withUnsafeBytes(of: bigEndian ? value.bitPattern.bigEndian : value.bitPattern.littleEndian) { Array($0) }
        }
        var length = compressBound(UInt(bytes.count))
        var deflate = [UInt8](repeating: 0, count: Int(length))
        let status = compress(&deflate, &length, bytes, UInt(bytes.count))
        try #require(status == Z_OK)
        deflate.removeLast(deflate.count - Int(length))
        var lzw: [UInt8] = []
        var reservoir = 0, bits = 0
        for code in [256] + bytes.map(Int.init) + [257] {
            reservoir = (reservoir << 9) | code
            bits += 9
            while bits >= 8 {
                bits -= 8
                lzw.append(UInt8(truncatingIfNeeded: reservoir >> bits))
            }
        }
        if bits > 0 { lzw.append(UInt8(truncatingIfNeeded: reservoir << (8 - bits))) }
        let blocks: [(UInt16, [UInt8])] = [(1, bytes), (8, deflate), (32773, [23] + bytes), (5, lzw)]
        for (code, block) in blocks {
            let fixture = TIFFBytes.grayscale(
                width: samples.count, height: 1, samples: Array(repeating: 0, count: samples.count),
                bitsPerSample: 32, compression: code, bigEndian: bigEndian, encodedBlocks: [block]
            )
            let url = try tmp.write(fixture.data, "float-\(code).tif")
            let plane = try TIFFReader.read(url: url)
            #expect(plane.metadata.isFloat32Source)
            #expect(plane.metadata.floatMin == -10 && plane.metadata.floatMax == 10)
            #expect(plane.pixels == [0, 32768, 65535, 0, 0, 0])
        }
    }

    @Test func rgbTIFFKeepsSRGBChannelsAndLinearWindows() throws {
        let tmp = try TempDir()
        defer { tmp.close() }
        let url = tmp.url.appendingPathComponent("488nm-figure.tif")
        let bytes: [UInt8] = [12, 72, 131, 255, 203, 5, 17, 255, 63, 241, 1, 255, 55, 33, 99, 255]
        let provider = try #require(CGDataProvider(data: Data(bytes) as CFData))
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let image = try #require(CGImage(
            width: 2, height: 2, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 8, space: space,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        ))
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, "public.tiff" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        try #require(CGImageDestinationFinalize(destination))
        let bundle = try ChannelLoader.load(urls: [url])
        #expect(bundle.isStandardRGB)
        #expect(bundle.channels.map(\.label) == ["Red", "Green", "Blue"])
        for (i, channel) in bundle.channels.enumerated() {
            #expect(channel.display.blackPoint == 0 && channel.display.whitePoint == 65535)
            let expected = (0..<4).map { UInt16(bytes[$0 * 4 + i]) * 257 }
            #expect(channel.plane.pixels == expected)
        }
        let output = try HeadlessExporter.renderCGImage(bundle: bundle)
        let rgba = try #require(output.dataProvider?.data) as Data
        #expect(Array(rgba) == bytes)
    }

    @Test func colorFallbackRejectsTruncatedPixelBlocksAndNonTIFFs() throws {
        let tmp = try TempDir()
        defer { tmp.close() }
        let fixture = TIFFBytes.grayscale(
            width: 2, height: 2, samples: [1, 2, 3, 4], samplesPerPixel: 3, includePixels: false
        )
        let truncated = try tmp.write(fixture.data, "truncated-rgb.tif")
        let error = #expect(throws: FieldglassError.self) { try ChannelLoader.load(urls: [truncated]) }
        guard case .truncatedTIFFData? = error else {
            Issue.record("Expected a truncated pixel block error before ImageIO decoding")
            return
        }
        let invalid = try tmp.write(Data("not a TIFF".utf8), "bad.tif")
        #expect(throws: FieldglassError.self) { try ChannelLoader.load(urls: [invalid]) }
    }

    @Test func adaptiveDomainResolvesDimSignalsAndOmitsExtremeTail() {
        var pixels = [UInt16](repeating: 727, count: 10000)
        pixels[0] = 513
        for i in 1...100 { pixels[i] = 593 }
        for i in 9880..<9980 { pixels[i] = 1607 }
        for i in 9980..<9999 { pixels[i] = 2710 }
        pixels[9999] = 12410
        let s = HistogramMath.computeStats(pixels: pixels)
        #expect(s.adaptiveDomainMin >= 350 && s.adaptiveDomainMin <= 513)
        #expect(s.adaptiveDomainMax >= 2600 && s.adaptiveDomainMax <= 3200)
        #expect(s.adaptiveBins.count == 256 && s.adaptiveBins[255] == 0)
        #expect(s.adaptiveLinearBins.count == 256)
        #expect(s.adaptiveBins.max() == 1)
        let flat = HistogramMath.computeStats(pixels: [65535, 65535])
        #expect(flat.adaptiveDomainMin == 0 && flat.adaptiveDomainMax == 65535)
        #expect(flat.adaptiveBins == flat.displayBins)
    }

    @Test func liveDIPSOMEAndFolderChannelsAgree() throws {
        let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Projekte lokal/dips/verify_single/_TIF_MaxProj/_uncorrected")
        let stem = "MAX_NIH3T3_HybRISS_satRepeats_2023-07-13_13.58.32_F0.tif"
        let multi = root.appendingPathComponent("_multichannel/_UNCORRECTED_" + stem)
        let anchor = root.appendingPathComponent("_405/405nm_" + stem)
        guard FileManager.default.fileExists(atPath: multi.path), FileManager.default.fileExists(atPath: anchor.path) else { return }
        let bundle = try ChannelLoader.load(urls: [multi])
        #expect(bundle.channels.map(\.label) == ["637 nm", "561 nm", "488 nm", "405 nm"])
        let size = try #require(bundle.physicalSizeXUm)
        #expect(abs(size - 0.1205859375) < 1e-10)
        let stats = bundle.channels[1].stats
        #expect(stats.adaptiveDomainMin >= 350 && stats.adaptiveDomainMin <= 513)
        #expect(stats.adaptiveDomainMax >= 2600 && stats.adaptiveDomainMax <= 3200)
        let siblings = ChannelLoader.findSiblingChannelURLs(for: anchor)
        #expect(siblings.map { $0.deletingLastPathComponent().lastPathComponent } == ["_405", "_488", "_561", "_637"])
        let separate = try ChannelLoader.load(urls: siblings)
        for (stack, file) in zip(bundle.channels, separate.channels.reversed()) {
            #expect(stack.wavelengthNm == file.wavelengthNm)
            let identical = stack.plane.pixels == file.plane.pixels
            #expect(identical)
        }
    }
}

extension ExtendedTIFFTests {
    @Test func wavelengthFoldersRequireMatchingFieldOfViewAndShape() throws {
        let tmp = try TempDir()
        defer { tmp.close() }
        func save(_ folder: String, _ name: String, _ width: Int = 2) throws -> URL {
            let directory = tmp.url.appendingPathComponent(folder, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let file = directory.appendingPathComponent(name)
            try TIFFBytes.grayscale(width: width, height: 4 / width, samples: [1, 2, 3, 4]).data.write(to: file)
            return file
        }
        let dapi = try save("DAPI", "frame_F0.tif")
        let green = try save("488", "488nm_frame_F0.tiff")
        let magenta = try save("561nm", "frame_F0.tif")
        _ = try save("_637", "637nm_frame_F0.tif", 4)
        _ = try save("_637", "637nm_frame_F1.tif")
        _ = try save("_multichannel", "frame_F0.tif")
        _ = try save("raw", "frame_F0.tif")
        let found = ChannelLoader.findSiblingChannelURLs(for: magenta)
        #expect(found.map(\.lastPathComponent) == [dapi, green, magenta].map(\.lastPathComponent))
        let bundle = try ChannelLoader.load(urls: found)
        #expect(bundle.channels.map(\.wavelengthNm) == [405, 488, 561])
    }
}

struct DIPSStackTests {
    @Test(arguments: [false, true])
    func imageJLabelsContiguousZTAndMIP(bigEndian: Bool) throws {
        let tmp = try TempDir()
        defer { tmp.close() }
        let description = "ImageJ=1.54\nimages=8\nchannels=2\nslices=2\nframes=2\nunit=um\nspacing=0.375\n"
        var data = TIFFBytes.grayscale(width: 2, height: 1, samples: [0, 100], bigEndian: bigEndian,
                                       description: description, imageJLabels: ["637nm", "488nm"]).data
        for i in 1...7 {
            for value in [i, 100 - i] { data.append(contentsOf: bigEndian ? [0, UInt8(value)] : [UInt8(value), 0]) }
        }
        let file = try tmp.write(data, "contiguous.tif")
        let index = try TIFFReader.inspectStack(url: file)
        #expect(index.ifdOffsets.count == 1 && index.totalPages == 8)
        #expect(index.channelNames == ["637nm", "488nm"])
        #expect(index.spacingZUm == 0.375)
        let page = index.pageIndex(c: 1, z: 0, t: 1)
        #expect(page == 5)
        #expect(try TIFFReader.readPlane(index: index, pageIndex: page).pixels == [5, 95])
        #expect(throws: FieldglassError.self) { try TIFFReader.readPlane(index: index, pageIndex: 8) }
        let bundle = try ChannelLoader.load(urls: [file], zIndex: 0, tIndex: 1)
        #expect(bundle.channels.map(\.label) == ["637 nm", "488 nm"])
        #expect(bundle.stackDimensions?.currentZ == 0)
        let mip = try ChannelLoader.loadSlice(of: bundle, zIndex: 1, tIndex: 1, mip: true)
        #expect(mip.stackDimensions?.isMIP == true)
        #expect(mip.channels[0].plane.pixels == [6, 96])
        #expect(mip.channels[1].plane.pixels == [7, 95])
        let short = try tmp.write(data.dropLast(), "short.tif")
        #expect(throws: FieldglassError.self) { try TIFFReader.inspectStack(url: short) }
    }

    @Test func omeAndShapedAxisOrder() throws {
        let tmp = try TempDir()
        defer { tmp.close() }
        for (order, page) in [("XYZCT", 2), ("XYCZT", 1), ("XYCTZ", 1), ("XYTZC", 4)] {
            let xml = """
            <OME><Image><Pixels DimensionOrder="\(order)" SizeC="2" SizeZ="2" SizeT="2" PhysicalSizeZ="380" PhysicalSizeZUnit="nm">
            <Channel Name="440nm"/><Channel Name="521nm"/></Pixels></Image></OME>
            """
            let url = try tmp.write(TIFFBytes.stack(wide: true, bigEndian: true, pages: 8, description: xml), order + ".ome.tif")
            let index = try TIFFReader.inspectStack(url: url)
            #expect(index.ifdOffsets.count == 8)
            #expect(index.spacingZUm == 0.38)
            #expect(index.pageIndex(c: 1, z: 0, t: 0) == page)
            #expect(index.pageIndex(c: 0, z: 0, t: 1) == (order == "XYCTZ" ? 2 : (order == "XYTZC" ? 1 : 4)))
            let plane = try TIFFReader.readPlane(index: index, pageIndex: page)
            #expect(plane.metadata.channelName == "521nm")
            #expect(plane.pixels.first == UInt16(1000 + 4 * page))
        }
        let json = #"{"shape":[2,2,2,2,2],"axes":"TCZYX","PhysicalSizeX":0.12,"Channel":[{"Name":"DAPI"},{"Name":"698nm"}]}"#
        let url = try tmp.write(TIFFBytes.stack(wide: false, pages: 8, description: json), "shaped.tif")
        let index = try TIFFReader.inspectStack(url: url)
        #expect(index.pageIndex(c: 1, z: 0, t: 1) == 6)
        #expect(index.channelNames == ["DAPI", "698nm"])
        #expect(index.physicalSizeXUm == 0.12)
        let fallback = try tmp.write(TIFFBytes.stack(wide: false, pages: 8, description: "no axes"), "plain.tif")
        #expect(try TIFFReader.inspectStack(url: fallback).sizeZ == 8)
    }

    @Test func standaloneAndOverlayLabels() throws {
        let tmp = try TempDir()
        defer { tmp.close() }
        let values: [UInt16] = [1, 1, 1, 1, 1, 1, 1, 65535, 0]
        let image = try tmp.write(TIFFBytes.grayscale(width: 3, height: 3, samples: Array(repeating: 0, count: 9)).data, "sample.ome.tif")
        let mask = try tmp.write(TIFFBytes.grayscale(width: 3, height: 3, samples: values).data, "sample_mask.ome.tiff")
        #expect(DIPSInspector.tiffStem(of: mask) == "sample_mask")
        #expect(DIPSInspector.isLabelMaskFilename("/path/_masks/a.tif"))
        #expect(!DIPSInspector.isLabelMaskFilename("._sample_mask.tif"))
        let labels = try ChannelLoader.load(urls: [mask])
        #expect(labels.isLabelMask && labels.maskCellCount == 2)
        let composite = try ChannelLoader.load(urls: [image])
        #expect(composite.hasMaskOverlay && composite.maskCellCount == 2)
        let original = try HeadlessExporter.renderCGImage(bundle: composite)
        let overlay = try HeadlessExporter.renderCGImage(bundle: composite, showMasks: true)
        let standalone = try HeadlessExporter.renderCGImage(bundle: labels)
        let thumb = try QuickLookRenderer.renderThumbnailCGImage(url: mask)
        let pixels = try #require(standalone.dataProvider?.data) as Data
        #expect(pixels[32..<35].allSatisfy { $0 == 0 })
        #expect(Array(pixels[0..<3]) != Array(pixels[28..<31]))
        let preview = try #require(thumb.dataProvider?.data) as Data
        #expect(preview == pixels)
        let base = try #require(original.dataProvider?.data) as Data
        let colored = try #require(overlay.dataProvider?.data) as Data
        #expect(base != colored && colored[32..<35].allSatisfy { $0 == 0 })
        #expect(colored[0] < colored[16])
    }

    @Test func omeSiblingNamesIgnoreMasksAndAppleDouble() throws {
        let tmp = try TempDir()
        defer { tmp.close() }
        let data = TIFFBytes.grayscale(width: 2, height: 2, samples: [1, 2, 3, 4]).data
        let wavelengths = [405, 440, 488, 521, 561, 594, 637, 647, 698]
        let files = try wavelengths.map { try tmp.write(data, "stitched_ch\($0).ome.tif") }
        _ = try tmp.write(data, "._stitched_ch405.ome.tif")
        _ = try tmp.write(data, "stitched_ch405_mask.ome.tif")
        #expect(ChannelLoader.findSiblingChannelURLs(for: files[2]).map(\.lastPathComponent) == files.map(\.lastPathComponent))
    }
}

@Suite(.serialized) struct LiveDIPSStackTests {
    private let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Projekte lokal/dips")
    private let stem = "NIH3T3_HybRISS_satRepeats_2023-07-13_13.58.32"

    @Test func liveDIPSStitchedMaskAndFolder() throws {
        let folder = root.appendingPathComponent("Test_SAS/_TIF_MaxProj")
        guard FileManager.default.fileExists(atPath: folder.path) else { return }
        let bundle = try ChannelLoader.load(urls: [folder])
        #expect(bundle.channels.map(\.label) == ["637 nm", "561 nm", "488 nm", "405 nm"])
        #expect(bundle.width == 2860 && bundle.height == 2868)
        #expect(bundle.hasMaskOverlay && bundle.maskCellCount > 0)
        #expect(bundle.dipsInfo?.stitchGrid == "3×3 (9 tiles)")
        #expect(bundle.dipsInfo?.stitchQuality == "12/12 excellent")
        let mask = try #require(bundle.maskURL)
        let standalone = try ChannelLoader.load(urls: [mask])
        #expect(standalone.isLabelMask && standalone.maskCellCount == bundle.maskCellCount)
    }

    @Test func liveDIPSDenoisedStagesAndSidecars() throws {
        let url = root.appendingPathComponent("Test_SAS/_TIF_MaxProj/_denoised/_405/405nm_corr_MAX_\(stem)_F0_denoised.tif")
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        let bundle = try ChannelLoader.load(urls: [url])
        #expect(bundle.dipsStages.map(\.token) == ["_corrected", "_denoised"])
        #expect(bundle.dipsStages.last?.isCurrent == true)
        #expect(bundle.dipsInfo?.objective == "100×")
        #expect(bundle.dipsInfo?.camera == "iXon EMCCD 1")
        #expect(bundle.dipsInfo?.denoiseQCSeverity == "warning")
        #expect(bundle.dipsInfo?.denoiseQCDetail == "signal_amplified")
        let size = try #require(bundle.physicalSizeXUm)
        #expect(abs(size - 0.1206) < 0.0001)
        let siblings = ChannelLoader.findSiblingChannelURLs(for: url)
        let stages = DIPSInspector.discoverStages(for: siblings, width: bundle.width, height: bundle.height)
        #expect(stages.count == 2 && stages.allSatisfy { $0.urls.count == 4 })
    }

    @Test func liveDIPSUncorrectedStackAndSynchronizedChannels() throws {
        let dir = root.appendingPathComponent("verify_zstack/_TIF_Stack/_uncorrected")
        let url = dir.appendingPathComponent("_multichannel/_UNCORRECTED_STACK_\(stem)_F0.tif")
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        let index = try TIFFReader.inspectStack(url: url)
        #expect(index.ifdOffsets.count == 104 && index.sizeC == 4 && index.sizeZ == 26)
        var bundle = try ChannelLoader.load(urls: [url])
        #expect(bundle.stackDimensions?.currentZ == 13)
        #expect(bundle.channels.map(\.plane.metadata.pageIndex) == [52, 53, 54, 55])
        bundle.channels[1].display = ChannelDisplaySettings(blackPoint: 37, whitePoint: 900, gamma: 0.7,
                                                           tint: .orange, lut: .fire, isVisible: false)
        let zero = try ChannelLoader.loadSlice(of: bundle, zIndex: 0, tIndex: 0)
        #expect(zero.channels.map(\.plane.metadata.pageIndex) == [0, 1, 2, 3])
        #expect(zero.channels.map(\.display) == bundle.channels.map(\.display))
        #expect(zero.dipsStages == bundle.dipsStages && zero.dipsInfo == bundle.dipsInfo)
        let siblings = ChannelLoader.findSiblingChannelURLs(for: dir.appendingPathComponent("_405/405nm_STACK_\(stem)_F0.tif"))
        let separate = try ChannelLoader.load(urls: siblings)
        #expect(separate.stackDimensions?.sizeC == 4 && separate.stackDimensions?.sizeZ == 26)
        #expect(separate.channels.map(\.plane.metadata.pageIndex) == [13, 13, 13, 13])
        for (stack, channel) in zip(bundle.channels, separate.channels.reversed()) {
            let same = stack.plane.pixels == channel.plane.pixels
            #expect(same)
        }
    }

    @Test func liveDIPSLargeDeflateStack() throws {
        let url = root.appendingPathComponent("verify_zstack/_TIF_Stack/_stitched/\(stem)/\(stem)_Fused_multichannel.tif")
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        let index = try TIFFReader.inspectStack(url: url)
        #expect(index.ifdOffsets.count == 124 && index.sizeC == 4 && index.sizeZ == 31)
        let dz = try #require(index.spacingZUm)
        #expect(abs(dz - 0.3846) < 0.0001)
        let bundle = try ChannelLoader.load(urls: [url])
        #expect(bundle.stackDimensions?.currentZ == 15)
        #expect(bundle.channels.map(\.plane.metadata.pageIndex) == [60, 61, 62, 63])
    }

    @Test func liveDIPSTileMaskAtStageLevel() throws {
        let stage = root.appendingPathComponent("verify_tiled/_TIF_MaxProj/_denoised")
        guard FileManager.default.fileExists(atPath: stage.path) else { return }
        let tile = try ChannelLoader.load(urls: [stage])
        #expect(tile.hasMaskOverlay && tile.maskCellCount > 0)
        #expect(tile.maskURL?.deletingLastPathComponent().lastPathComponent == "_masks")
        #expect(tile.dipsStages.map(\.token) == ["_uncorrected", "_denoised"])
    }

    @Test func liveDIPSTimeSeriesAndFormats() throws {
        let series = root.appendingPathComponent("verify_timeseries/_TIF_Series")
        if FileManager.default.fileExists(atPath: series.path) {
            let time = try ChannelLoader.load(urls: [series], tIndex: 2)
            #expect(time.stackDimensions?.sizeT == 3)
            #expect(time.channels.map(\.plane.metadata.pageIndex) == [2, 2, 2, 2])
        }
        var reference: [[UInt16]]?
        for format in ["ome", "imagej", "tiff"] {
            let dataset = root.appendingPathComponent("_verify_tiff_formats/\(format)")
            guard FileManager.default.fileExists(atPath: dataset.path) else { continue }
            let bundle = try ChannelLoader.load(urls: [dataset])
            #expect(bundle.channels.map(\.wavelengthNm) == [637, 561, 488, 405])
            let pixels = bundle.channels.map(\.plane.pixels)
            if let reference {
                let identical = reference == pixels
                #expect(identical)
            } else {
                reference = pixels
            }
        }
    }
}


@Suite(.serialized) struct NativeMicroscopyTests {
    private let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Projekte lokal/dips")
    private var run: URL {
        root.appendingPathComponent("Test_SAS_2/20251201_Dragonfly_test/reimage_PFAfixed_IF_m6A_C23_RNaseActrl_20251105")
    }
    private let stem = "reimage_PFAfixed_IF_m6A_C23_RNaseActrl_2025-12-01_13.39.11_F7"

    @Test func imarisF7SlicesAndProjection() throws {
        let url = run.appendingPathComponent(stem + ".ims")
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        ChannelLoader.invalidateCaches()
        let start = ContinuousClock.now
        let image = try ChannelLoader.load(urls: [url], zIndex: 30)
        let sliceTime = start.duration(to: .now)
        #expect(image.fileFormat == "IMS" && image.dipsInfo?.tiffFormat == "IMS")
        #expect(image.width == 1024 && image.height == 1024)
        #expect(image.channels.map(\.wavelengthNm) == [637, 488, 405])
        #expect(image.channels.map(\.display.tint) == [.magenta, .green, .blue])
        #expect(image.stackDimensions?.sizeZ == 31 && image.stackDimensions?.currentZ == 30)
        #expect(image.channels.allSatisfy { $0.stats.maxValue > 0 && $0.plane.metadata.fileFormat == "IMS" })
        #expect(abs((image.physicalSizeXUm ?? 0) - 0.12060546875) < 1e-8)
        #expect(abs((image.physicalSizeYUm ?? 0) - 0.1205859375) < 1e-8)
        #expect(image.stackDimensions?.spacingZUm == 0.375 && image.dipsInfo?.objective == "100×")
        let index = try IMSReader.inspectStack(url: url)
        #expect(index.channels[1].emission == 521 && index.channels[1].excitation == 488)
        #expect(index.channels[0].color == 0xff0000ff && index.channels[0].colorRange == [480, 10000])
        #expect(throws: FieldglassError.self) { try IMSReader.readPlane(index: index, channel: 0, zIndex: 31) }
        let scrub = ContinuousClock.now
        let zero = try ChannelLoader.loadSlice(of: image, zIndex: 0, tIndex: 0)
        let scrubTime = scrub.duration(to: .now)
        #expect(zero.channels.map(\.id) == image.channels.map(\.id))
        let mipStart = ContinuousClock.now
        let mip = try ChannelLoader.loadSlice(of: image, zIndex: 0, tIndex: 0, mip: true)
        let mipTime = mipStart.duration(to: .now)
        print("F7 IMS 3-channel load \(sliceTime), cached slice \(scrubTime), MIP \(mipTime)")
        #expect(mip.stackDimensions?.isMIP == true)
        // Independently calculated with h5py on Data[:31].max(axis=0).sum().
        let sums = mip.channels.map { $0.plane.pixels.reduce(0) { $0 + Int($1) } }
        #expect(sums == [2_009_572_059, 859_126_639, 1_313_972_320])
        let positions = [0, 7432, 533213, 1024 * 1024 - 1]
        var peaks = [UInt16](repeating: 0, count: positions.count)
        for z in 0..<31 {
            let plane = try IMSReader.readPlane(index: index, channel: 0, zIndex: z)
            for i in positions.indices { peaks[i] = max(peaks[i], plane.pixels[positions[i]]) }
        }
        #expect(peaks == positions.map { mip.channels[0].plane.pixels[$0] })
        #expect(ChannelLoader.listTIFFsInDirectory(of: url).contains(url))
        #expect(try QuickLookRenderer.renderThumbnailCGImage(url: url, maxPixelDimension: 128).width == 128)
    }

    @Test func imarisF0LogicalDepth() throws {
        let url = root.appendingPathComponent("Test_SAS/NIH3T3_HybRISS_satRepeats_2023-07-13_13.58.32_F0.ims")
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        let image = try ChannelLoader.load(urls: [url], zIndex: 31)
        #expect(image.channels.map(\.wavelengthNm) == [637, 561, 488, 405])
        #expect(image.stackDimensions?.sizeZ == 26 && image.stackDimensions?.currentZ == 25)
        #expect(abs((image.stackDimensions?.spacingZUm ?? 0) - 10.0 / 26) < 1e-8)
    }

    @Test(arguments: ["imagej", "ome"])
    func freshDIPSStacks(format: String) throws {
        let base = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/orca/chat-scratch/55a89ae9f6f70bc462b1a5746d924ff2")
        let folder = base.appendingPathComponent("f7-zstack-\(format)")
        guard FileManager.default.fileExists(atPath: folder.path) else { return }
        let image = try ChannelLoader.load(urls: [folder], zIndex: 0)
        #expect(image.fileFormat == (format == "ome" ? "OME-TIFF" : "ImageJ"))
        #expect(image.channels.count == 3 && image.stackDimensions?.sizeZ == 31)
        let end = try ChannelLoader.loadSlice(of: image, zIndex: 30, tIndex: 0)
        #expect(end.stackDimensions?.currentZ == 30 && end.channels[0].stats.maxValue > 0)
        let projection = try ChannelLoader.loadSlice(of: end, zIndex: 30, tIndex: 0, mip: true)
        #expect(projection.stackDimensions?.isMIP == true)
        for i in 0..<3 {
            #expect(projection.channels[i].stats.maxValue >= end.channels[i].stats.maxValue)
            #expect(projection.channels[i].stats.maxValue >= image.channels[i].stats.maxValue)
        }
    }

    @Test func wavelengthFirstDIPS() throws {
        let folder = run.appendingPathComponent("_TIF_MaxProj 2")
        guard FileManager.default.fileExists(atPath: folder.path) else { return }
        let file = folder.appendingPathComponent("_405/_corrected/405nm_MAX_corr_\(stem).tif")
        let siblings = ChannelLoader.findSiblingChannelURLs(for: file)
        let set = try ChannelLoader.load(urls: siblings)
        #expect(set.channels.map(\.wavelengthNm) == [405, 488, 637])
        #expect(set.maskCellCount == 7 && set.maskURL?.lastPathComponent.hasSuffix("_F7_mask.tif") == true)
        #expect(set.dipsStages.map(\.token) == ["_corrected", "_denoised"])
        let denoised = try #require(set.dipsStages.last?.urls.first)
        #expect(try TIFFReader.readMetadata(url: denoised).physicalSizeXUm == 0.121)
        let multi = try ChannelLoader.load(urls: [folder.appendingPathComponent("_multichannel/MAX_CORRECTED_\(stem).tif")])
        #expect(multi.channels.map(\.label) == ["637 nm", "488 nm", "405 nm"])
        #expect(multi.channels.map(\.display.tint) == [.magenta, .green, .blue])
        #expect(multi.maskCellCount == 7 && multi.maskURL == set.maskURL)
        #expect(multi.dipsStages.first(where: \.isCurrent)?.token == "_corrected")
    }

    @Test func oneFieldPerFolder() throws {
        let folder = run.appendingPathComponent("_TIF_MaxProj/_corrected/_405")
        guard FileManager.default.fileExists(atPath: folder.path) else { return }
        let image = try ChannelLoader.load(urls: [folder])
        #expect(image.channels.count == 1 && image.channels.first?.wavelengthNm == 405)
        let first = try #require(image.sourceURLs.first)
        let listing = ChannelLoader.listTIFFsInDirectory(of: first)
        #expect(listing.count == 18 && first == listing.first)
    }

    @Test func floatProjectionUsesRawFiniteValues() throws {
        let tmp = try TempDir()
        defer { tmp.close() }
        let samples: [Float] = [0, 1, .nan, -.infinity, 100, 90, 95, .nan]
        let bytes = samples.flatMap { value in withUnsafeBytes(of: value.bitPattern.littleEndian) { Array($0) } }
        var data = TIFFBytes.grayscale(width: 4, height: 1, samples: [0, 0, 0, 0], bitsPerSample: 32,
            encodedBlocks: [Array(bytes.prefix(16))], description: "ImageJ=1.54\nimages=2\nslices=2\n").data
        data.append(contentsOf: bytes.suffix(16))
        let file = try tmp.write(data, "float.tif")
        let bundle = try ChannelLoader.load(urls: [file], mip: true)
        let plane = try #require(bundle.channels.first?.plane)
        #expect(plane.pixels == [65535, 0, 32768, 0])
        #expect(plane.metadata.isFloat32Source && plane.metadata.floatMin == 90 && plane.metadata.floatMax == 100)
    }

    @Test func lookupTablesAndCalibratedScaleBar() throws {
        let tmp = try TempDir()
        defer { tmp.close() }
        let data = TIFFBytes.grayscale(width: 512, height: 128, samples: .init(repeating: 32768, count: 512 * 128),
            description: #"{"unit":"um","spacing":0.125,"shape":[1,128,512]}"#).data
        let url = try tmp.write(data, "label.tif")
        var image = try ChannelLoader.load(urls: [url])
        #expect(image.fileFormat == "TIFF" && image.physicalSizeYUm == 0.125)
        let spec = try #require(ScaleBarMath.compute(viewportWidthPx: 512, scalePxPerImagePx: 1, physicalSizeXUm: 0.125))
        #expect(spec.label == "10 µm" && spec.lengthDisplayPixels == 80)
        #expect(ScaleBarMath.compute(viewportWidthPx: 512, scalePxPerImagePx: 1, physicalSizeXUm: nil) == nil)
        for lut in [ChannelLUT.viridis, .cyanHot] {
            image.channels[0].display.lut = lut
            let rendered = try HeadlessExporter.renderCGImage(bundle: image, showScaleBar: true)
            let bytes = try #require(rendered.dataProvider?.data) as Data
            let t: Float = 32768.0 / 65535
            let expected = lut == .viridis ? ChannelLUT.evaluateViridis(t) : ChannelLUT.evaluateCyanHot(t)
            let expectedBytes = [expected.x, expected.y, expected.z].map { UInt8($0 * 255 + 0.5) }
            #expect(Array(bytes.prefix(3)) == expectedBytes)
            let offset = ((128 - 12) * 512 + 460) * 4
            #expect(Array(bytes[offset..<offset + 4]) == [255, 255, 255, 255])
        }
    }

    @Test func folderGroupingPreflightCalibrationAndReload() throws {
        let tmp = try TempDir()
        defer { tmp.close() }
        let data = TIFFBytes.grayscale(width: 2, height: 1, samples: [1, 2]).data
        let first = try tmp.write(data, "488nm_stitched_corrected.tif")
        _ = try tmp.write(data, "561nm_stitched_corrected.tif")
        _ = try tmp.write(data, "637nm_stitched_corrected.tif")
        #expect(try ChannelLoader.load(urls: [tmp.url]).channels.map(\.wavelengthNm) == [488, 561, 637])
        let multi = try tmp.write(TIFFBytes.stack(wide: false), "multi.tif")
        #expect(throws: FieldglassError.self) { try ChannelLoader.load(urls: [first, multi]) }
        let folder = tmp.url.appendingPathComponent("_metadata")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let json = folder.appendingPathComponent("multi_metadata.json")
        try Data(#"{"resolution":[0.375,0.12,0.13],"resolutionY":0.14}"#.utf8).write(to: json)
        let summary = try #require(DIPSInspector.readMetadataSummary(for: [multi]))
        #expect(summary.resolutionXUm == 0.13 && summary.resolutionYUm == 0.14 && summary.resolutionZUm == 0.375)
        let attrs = try FileManager.default.attributesOfItem(atPath: first.path)
        let replacement = TIFFBytes.grayscale(width: 1, height: 2, samples: [1, 2]).data
        try replacement.write(to: first)
        try FileManager.default.setAttributes([.modificationDate: try #require(attrs[.modificationDate])], ofItemAtPath: first.path)
        ChannelLoader.invalidateCaches()
        #expect(try TIFFReader.inspectStack(url: first).width == 1)
    }
}

@Suite(.serialized) struct DIPSIntegrationTests {
    private let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Projekte lokal/dips")
    private var sas2: URL {
        root.appendingPathComponent("Test_SAS_2/20251201_Dragonfly_test/reimage_PFAfixed_IF_m6A_C23_RNaseActrl_20251105")
    }
    private let sas2Stem = "reimage_PFAfixed_IF_m6A_C23_RNaseActrl_2025-12-01_13.39.11_F7"
    private let sasStem = "NIH3T3_HybRISS_satRepeats_2023-07-13_13.58.32"

    private func step(_ overview: DIPSDatasetOverview, _ id: DIPSStepID) -> DIPSPipelineStep? {
        overview.steps.first { $0.step == id }
    }

    @Test func plainFolderIsNotAnExperiment() {
        let desktop = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Desktop/not-a-dips-file.tif")
        #expect(DIPSPipeline.inspectOverview(for: [desktop], currentMaskURL: nil, currentMaskCellCount: 0) == nil)
    }

    @Test func experimentYAMLTargetsRenameGenericChannels() throws {
        let tmp = try TempDir()
        defer { tmp.close() }
        let yaml = """
        experiment:
          name: Toy Experiment
        channels:
        - wavelength: 488
          name: 488nm
          target: m6A
        - wavelength: 405
          name: DAPI
          target: ''
        - wavelength: 637
          name: 637nm
          target: ''
        """
        try Data(yaml.utf8).write(to: tmp.url.appendingPathComponent("experiment.yaml"))
        try Data().write(to: tmp.url.appendingPathComponent("toy_F1.ims"))
        let folder = tmp.url.appendingPathComponent("_TIF_MaxProj/_corrected/_488", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let tiff = try tmp.write(TIFFBytes.grayscale(width: 2, height: 2, samples: [1, 2, 3, 4]).data, "ignored.tif")
        let image = folder.appendingPathComponent("488nm_sample_F1.tif")
        try FileManager.default.moveItem(at: tiff, to: image)
        let overview = try #require(DIPSPipeline.inspectOverview(for: [image], currentMaskURL: nil, currentMaskCellCount: 0))
        #expect(overview.experimentName == "Toy Experiment")
        #expect(overview.experimentChannelTargets[488] == "m6A")
        #expect(overview.experimentChannelTargets[405] == "DAPI")
        #expect(overview.experimentChannelTargets[637] == nil)
        #expect(overview.steps.map(\.step) == DIPSStepID.allCases)
        #expect(step(overview, .rawIMS)?.badge == "1 .ims")
        #expect(step(overview, .process)?.isCurrent == true)
        #expect(step(overview, .process)?.badge == "MaxProj")
        let bundle = try ChannelLoader.load(urls: [image])
        #expect(bundle.channels.map(\.label) == ["488 nm · m6A"])
    }

    @Test func liveExperimentOverview() throws {
        let ims = sas2.appendingPathComponent(sas2Stem + ".ims")
        let fused = root.appendingPathComponent("Test_SAS/_TIF_MaxProj/_stitched/\(sasStem)/\(sasStem)_Fused_multichannel.tif")
        let denoised = root.appendingPathComponent(
            "verify_tiled/_TIF_MaxProj/_denoised/_405/405nm_MAX_\(sas2Stem)_denoised.tif")
        guard FileManager.default.fileExists(atPath: ims.path),
              FileManager.default.fileExists(atPath: fused.path),
              FileManager.default.fileExists(atPath: denoised.path) else { return }

        let fromIMS = try #require(DIPSPipeline.inspectOverview(for: [ims], currentMaskURL: nil, currentMaskCellCount: 0))
        #expect(fromIMS.experimentRoot == sas2)
        #expect(fromIMS.projectionRoot?.lastPathComponent == "_TIF_MaxProj")
        #expect(fromIMS.experimentName == "Experiment 2025-12-01")
        #expect(fromIMS.experimentYAMLURL?.lastPathComponent == "experiment.yaml")
        #expect(fromIMS.experimentChannelTargets.isEmpty)
        #expect(fromIMS.steps.map(\.step) == DIPSStepID.allCases)
        let raw = try #require(step(fromIMS, .rawIMS))
        #expect(raw.isPresent && raw.isCurrent && raw.badge == "9 .ims")
        #expect(raw.openURLs.count == 9)
        #expect(raw.openURLs.contains { $0.lastPathComponent == sas2Stem + ".ims" })
        let process = try #require(step(fromIMS, .process))
        #expect(process.isPresent && process.badge == "MaxProj" && process.isCurrent == false)
        #expect(process.openURLs.allSatisfy { $0.lastPathComponent.contains("_F7") })
        #expect(process.openURLs.count == 3)

        let fromMosaic = try #require(DIPSPipeline.inspectOverview(for: [fused], currentMaskURL: nil, currentMaskCellCount: 0))
        #expect(fromMosaic.experimentRoot.lastPathComponent == "Test_SAS")
        #expect(fromMosaic.projectionRoot?.lastPathComponent == "_TIF_MaxProj")
        let stitch = try #require(step(fromMosaic, .stitch))
        #expect(stitch.isPresent && stitch.isCurrent)
        #expect(stitch.badge == "3×3 · 12/12")
        #expect(stitch.openURLs.map(\.lastPathComponent) == ["\(sasStem)_Fused_multichannel.tif"])
        #expect(step(fromMosaic, .denoise)?.badge == "QC warn")
        #expect(step(fromMosaic, .rawIMS)?.badge == "9 .ims")
        #expect(step(fromMosaic, .process)?.isCurrent == false)

        let fromDenoised = try #require(DIPSPipeline.inspectOverview(for: [denoised], currentMaskURL: nil, currentMaskCellCount: 0))
        #expect(fromDenoised.experimentRoot.lastPathComponent == "verify_tiled")
        let denoise = try #require(step(fromDenoised, .denoise))
        #expect(denoise.isPresent && denoise.isCurrent && denoise.badge == "Denoised")
        #expect(denoise.openURLs.contains { $0.lastPathComponent.contains("_F7_denoised") })
        let stats = try #require(step(fromDenoised, .stats))
        #expect(stats.isPresent && stats.openURLs.isEmpty)
        #expect(stats.badge == "CSV (7 cells)")
        #expect(stats.detailPath?.lastPathComponent.contains("_F7_denoised_mask_stats.csv") == true)
        let segment = try #require(step(fromDenoised, .segment))
        #expect(segment.isPresent && segment.badge?.hasSuffix("masks") == true)
    }

    @Test func liveStitchSeamTopology() throws {
        let fused = root.appendingPathComponent("Test_SAS/_TIF_MaxProj/_stitched/\(sasStem)/\(sasStem)_Fused_multichannel.tif")
        let denoisedStitch = sas2.appendingPathComponent("_stitched_denoised/stitched_ch405.tif")
        guard FileManager.default.fileExists(atPath: fused.path),
              FileManager.default.fileExists(atPath: denoisedStitch.path) else { return }
        let overlay = try #require(DIPSPipeline.readStitchOverlay(for: [fused], imageWidth: 2860, imageHeight: 2868))
        #expect(overlay.gridRows == 3 && overlay.gridCols == 3 && overlay.tileCount == 9)
        #expect(overlay.seams.count == 12)
        #expect(overlay.strategy == "fiji")
        #expect((overlay.meanConfidence ?? 0) > 0.98)
        #expect(overlay.worstSeam != nil)
        #expect(abs(overlay.overlapPercent - 10) < 0.05)
        for seam in overlay.seams {
            #expect((0...1).contains(seam.x1) && (0...1).contains(seam.y1))
            #expect((0...1).contains(seam.x2) && (0...1).contains(seam.y2))
            #expect(seam.hasOverlapRect)
        }
        #expect(overlay.tiles.count == 9)
        #expect(overlay.hasPreStitchTiles)
        #expect(overlay.meanResidualPx < 2.0)
        // True DIPS column-snake geometry: Col 0 top-to-bottom = [F2, F1, F0], Col 1 = [F3, F4, F5], Col 2 = [F8, F7, F6]
        let t2 = try #require(overlay.tiles.first { $0.id == 2 })
        let t0 = try #require(overlay.tiles.first { $0.id == 0 })
        #expect(t2.gridCol == 0 && t2.gridRow == 0)
        #expect(t0.gridCol == 0 && t0.gridRow == 2)
        // F0 ↔ F1 share a horizontal overlap band along column 0
        let horiz = try #require(overlay.seams.first { Set([$0.tileA, $0.tileB]) == [0, 1] })
        #expect(horiz.orientation == "horizontal")
        #expect(horiz.overlapW > horiz.overlapH)
        // F1 ↔ F4 share a vertical overlap band between column 0 and column 1
        let vert = try #require(overlay.seams.first { Set([$0.tileA, $0.tileB]) == [1, 4] })
        #expect(vert.orientation == "vertical")
        #expect(vert.overlapH > vert.overlapW)

        // Interactive Pre-Stitch Seam Loader on real Test_SAS tiles
        let pair = try PreStitchSeamLoader.loadPair(overlay: overlay, seam: vert)
        let solvedMetrics = PreStitchSeamLoader.evaluateAlignment(pair: pair, stepX: vert.solvedStepX, stepY: vert.solvedStepY)
        let shiftedMetrics = PreStitchSeamLoader.evaluateAlignment(pair: pair, stepX: vert.solvedStepX + 25, stepY: vert.solvedStepY + 25)
        #expect(solvedMetrics.overlapWidth > 50 && solvedMetrics.overlapHeight > 500)
        #expect(solvedMetrics.zncc > shiftedMetrics.zncc)
        for mode in PreStitchViewMode.allCases {
            let preview = try #require(PreStitchSeamLoader.renderPreview(pair: pair, stepX: vert.solvedStepX, stepY: vert.solvedStepY, mode: mode))
            #expect(preview.width > 100 && preview.height > 100)
        }

        let second = try #require(DIPSPipeline.readStitchOverlay(for: [denoisedStitch], imageWidth: 100, imageHeight: 100))
        #expect(second.gridRows == 3 && second.gridCols == 3 && second.seams.count == 12)
        #expect(second.strategy == "phase")
        #expect(abs(second.overlapPercent - 12) < 0.001)
        #expect(second.worstSeam != nil)
        #expect(second.seams.allSatisfy { (0...1).contains($0.x1) && (0...1).contains($0.y2) })
        let outside = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Desktop/plain.tif")
        #expect(DIPSPipeline.readStitchOverlay(for: [outside], imageWidth: 8, imageHeight: 8) == nil)
    }

    @Test func liveIMSTileGridStageMosaic() throws {
        let dir = sas2
        guard FileManager.default.fileExists(atPath: dir.path),
              let entries = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
        let tiles = IMSTileGridLoader.discoverStitchableTiles(from: entries)
        #expect(tiles.count == 9)
        let grid = try IMSTileGridLoader.loadGrid(urls: tiles, useMIP: false)
        #expect(grid.tiles.count == 9)
        #expect(grid.gridCols == 3 && grid.gridRows == 3)
        #expect(grid.hasStageCoordinates)
        #expect(grid.estimatedOverlapPercent > 5 && grid.estimatedOverlapPercent < 20)
        let mosaic = try #require(IMSTileGridLoader.renderStageMosaicImage(grid, visibleChannels: [true, true, true]))
        #expect(mosaic.width > 200 && mosaic.height > 200)
        let firstThumb = try #require(IMSTileGridLoader.renderTileImage(grid.tiles[0], visibleChannels: [true, true, true]))
        #expect(firstThumb.width == grid.tiles[0].thumbWidth && firstThumb.height == grid.tiles[0].thumbHeight)
    }

    @Test func spotiflowDiscoveryEnrichmentLoupeAndExport() throws {
        let tmp = try TempDir()
        defer { tmp.close() }
        // Create 64×64 synthetic fluorescence channel + Cellpose mask (Cell #1 at [8..28, 8..28], Cell #2 at [36..56, 36..56])
        var fl = [UInt16](repeating: 400, count: 64 * 64)
        var mk = [UInt16](repeating: 0, count: 64 * 64)
        for y in 8..<28 { for x in 8..<28 { mk[y * 64 + x] = 1 } }
        for y in 36..<56 { for x in 36..<56 { mk[y * 64 + x] = 2 } }
        fl[16 * 64 + 16] = 48_000
        fl[18 * 64 + 20] = 32_000
        fl[44 * 64 + 44] = 52_000

        let imgURL = try tmp.write(TIFFBytes.grayscale(width: 64, height: 64, samples: fl).data, "488nm_F0_denoised.tif")
        let maskDir = tmp.url.appendingPathComponent("_masks", isDirectory: true)
        try FileManager.default.createDirectory(at: maskDir, withIntermediateDirectories: true)
        let maskURL = maskDir.appendingPathComponent("488nm_F0_denoised_mask.tif")
        try TIFFBytes.grayscale(width: 64, height: 64, samples: mk).data.write(to: maskURL)

        let spotsDir = tmp.url.appendingPathComponent("_spots", isDirectory: true)
        try FileManager.default.createDirectory(at: spotsDir, withIntermediateDirectories: true)
        let dipsCSV = """
        x_px,y_px,confidence,channel
        16.2,16.1,0.96,488
        20.0,18.0,0.82,488
        44.3,44.1,0.91,488
        4.0,4.0,0.35,488
        """
        try dipsCSV.write(to: spotsDir.appendingPathComponent("F0_ch488_spots.csv"), atomically: true, encoding: .utf8)

        let bundle = try ChannelLoader.load(urls: [imgURL])
        let sf = try #require(bundle.spotiflow)
        #expect(sf.totalCount == 4)
        #expect(sf.channels.count == 1 && sf.channels[0].wavelengthNm == 488)
        #expect(sf.totalSpotsPerCell[1] == 2)
        #expect(sf.totalSpotsPerCell[2] == 1)
        #expect(sf.spots.first { $0.id == 1 }?.peakIntensity == 48_000)
        #expect(sf.denseCluster != nil)

        // Render subpixel PSF loupe + export filtered CSV
        let spot0 = try #require(sf.spots.first)
        let loupe = try #require(SpotiflowReader.renderSpotLoupe(
            plane: bundle.channels[0].plane, black: 400, white: 50_000, tint: .green, spot: spot0
        ))
        #expect(loupe.width == 37 * 8 && loupe.height == 37 * 8)

        let outCSV = tmp.url.appendingPathComponent("filtered.csv")
        let passing = sf.spots.filter { $0.probability >= 0.5 }
        #expect(passing.count == 3)
        try SpotiflowReader.exportFilteredCSV(spots: passing, to: outCSV)
        let text = try String(contentsOf: outCSV, encoding: .utf8)
        #expect(text.split(whereSeparator: \.isNewline).count == 4)
    }

    @Test func liveCellTableAndChannelAttachment() throws {
        let csv = root.appendingPathComponent(
            "verify_tiled/_TIF_MaxProj/_denoised/_statistics/405nm_MAX_\(sas2Stem)_denoised_mask_stats.csv")
        let image = root.appendingPathComponent(
            "verify_tiled/_TIF_MaxProj/_denoised/_405/405nm_MAX_\(sas2Stem)_denoised.tif")
        guard FileManager.default.fileExists(atPath: csv.path),
              FileManager.default.fileExists(atPath: image.path) else { return }
        let table = try #require(DIPSStatsReader.findAndLoadCellTable(for: csv, maskURL: nil))
        #expect(table.cellCount == 7)
        #expect(table.wavelengths.contains(405))
        #expect(table.orderedCellIDs.first == 1)
        let cell = try #require(table.cellsByID[1])
        #expect((cell.areaUm2 ?? 0) > 100)
        #expect(cell.centroidX != nil && cell.centroidY != nil)
        #expect(cell.signalProfile == "405-")
        #expect(cell.nPositiveChannels == 0)
        let channel = try #require(cell.channels.first { $0.wavelengthNm == 405 })
        #expect(channel.snr != nil && channel.meanIntensity != nil && channel.signalPositive == false)
        #expect(channel.gmmState == "0")
        #expect(table.signalProfileCounts["405-"] == 7)
        let discovered = try #require(DIPSStatsReader.findAndLoadCellTable(for: image, maskURL: nil))
        #expect(discovered.csvURL.lastPathComponent == csv.lastPathComponent)
        #expect(discovered.cellCount == table.cellCount)

        let bundle = try ChannelLoader.load(urls: [image])
        #expect(bundle.cellTable?.cellCount == 7)
        #expect(bundle.cellTable?.wavelengths.contains(405) == true)
        #expect(bundle.maskURL?.lastPathComponent.contains("_F7_denoised_mask") == true)
        #expect(bundle.maskCellCount > 0)
        #expect(bundle.dipsOverview?.steps.first { $0.step == .denoise }?.isCurrent == true)
        #expect(bundle.channels.first?.label == "405 nm")
    }

    @Test func commandLineBuilderFindsDIPSAndStreamsVersion() async throws {
        let input = URL(fileURLWithPath: "/tmp/dips-input")
        let options = DIPSCommandOptions()
        #expect(DIPSRunner.buildArguments(kind: .process, inputURL: input, options: options) == [
            "process", input.path, "--projection", "maximum", "--tiff-format", "imagej", "--store-multichannel"
        ])
        #expect(DIPSRunner.buildArguments(kind: .denoise, inputURL: input, options: options) == [
            "denoise", input.path, "--epochs", "15", "--mode", "maxproj"
        ])
        #expect(DIPSRunner.buildArguments(kind: .stitch, inputURL: input, options: options) == [
            "stitch", input.path, "--registration", "fiji"
        ])
        #expect(DIPSRunner.buildArguments(kind: .segment, inputURL: input, options: options) == [
            "segment", input.path, "--mode", "auto", "--channel", "405", "--model", "nuclei", "--gpu"
        ])
        #expect(DIPSRunner.buildArguments(kind: .stats, inputURL: input, options: options) == [
            "stats", input.path, "--background-mode", "regional", "--snr-threshold", "3.0"
        ])
        #expect(DIPSRunner.buildArguments(kind: .zproject, inputURL: input, options: options) == [
            "zproject", input.path, "--method", "maximum"
        ])
        var full = options
        full.skipFFC = true
        full.skipCA = true
        full.storeRaw = true
        full.force = true
        full.denoiseEpochs = 0
        full.stitchUseGPU = true
        full.stitchDiagnostics = true
        full.segmentUseGPU = false
        full.statsVisualize = true
        full.statsSNRThreshold = 5
        full.projection = "stack"
        #expect(DIPSRunner.buildArguments(kind: .process, inputURL: input, options: full).contains("--skip-ffc"))
        #expect(DIPSRunner.buildArguments(kind: .process, inputURL: input, options: full).contains("--force"))
        #expect(DIPSRunner.buildArguments(kind: .denoise, inputURL: input, options: full).contains("1"))
        let stitch = DIPSRunner.buildArguments(kind: .stitch, inputURL: input, options: full)
        #expect(stitch.contains("--gpu") && stitch.contains("--diagnostics") && stitch.contains("--qc"))
        #expect(DIPSRunner.buildArguments(kind: .segment, inputURL: input, options: full).contains("--no-gpu"))
        #expect(DIPSRunner.buildArguments(kind: .stats, inputURL: input, options: full).contains("--visualize"))
        #expect(DIPSRunner.buildArguments(kind: .zproject, inputURL: input, options: full) == [
            "zproject", input.path, "--method", "maximum"
        ])
        let fallback = URL(fileURLWithPath: "/tmp/fallback")
        #expect(DIPSRunner.recommendedInputURL(for: .process, overview: nil, fallbackDirectory: fallback) == fallback)
        #expect(DIPSRunner.recommendedInputURL(for: .denoise, overview: nil, fallbackDirectory: fallback) == fallback)

        guard let executable = DIPSRunner.findExecutable() else { return }
        final class Capture: @unchecked Sendable { var text = "" }
        let capture = Capture()
        let running = try DIPSRunner.start(
            executable: executable, arguments: ["--version"], workingDirectory: executable.deletingLastPathComponent()
        ) { capture.text += $0 }
        let code = await running.waitForExit()
        #expect(code == 0)
        #expect(capture.text.contains("0.15.3"))
    }

    @Test func displayRecipeRoundtripAndSplitAndDiffExports() throws {
        let tmp = try TempDir()
        defer { tmp.close() }
        let c405 = try tmp.write(TIFFBytes.grayscale(width: 16, height: 16, samples: (0..<256).map { UInt16($0 * 200) }).data, "405nm_fov1.tif")
        let c488 = try tmp.write(TIFFBytes.grayscale(width: 16, height: 16, samples: (0..<256).map { UInt16((255 - $0) * 180) }).data, "488nm_fov1.tif")
        let c405b = try tmp.write(TIFFBytes.grayscale(width: 16, height: 16, samples: (0..<256).map { UInt16($0 * 120) }).data, "405nm_fov2.tif")
        let c488b = try tmp.write(TIFFBytes.grayscale(width: 16, height: 16, samples: (0..<256).map { UInt16((255 - $0) * 100) }).data, "488nm_fov2.tif")

        var b1 = try ChannelLoader.load(urls: [c405, c488])
        b1.channels[0].display.blackPoint = 500
        b1.channels[0].display.whitePoint = 25000
        b1.channels[0].display.lut = .viridis
        b1.channels[1].display.gamma = 0.55

        let recipeURL = tmp.url.appendingPathComponent("fig1.fieldglass.json")
        let saved = DisplayRecipe.capture(from: b1, showScaleBar: true, showMasks: false, showClipOverlay: true)
        try saved.save(to: recipeURL)
        let loadedRecipe = try DisplayRecipe.load(from: recipeURL)
        #expect(loadedRecipe == saved)

        let b2 = try ChannelLoader.load(urls: [c405b, c488b])
        let applied = loadedRecipe.applied(to: b2)
        #expect(applied.channels[0].display.blackPoint == 500)
        #expect(applied.channels[0].display.whitePoint == 25000)
        #expect(applied.channels[0].display.lut == .viridis)
        #expect(abs(applied.channels[1].display.gamma - 0.55) < 0.001)

        let gridPNG = tmp.url.appendingPathComponent("split_grid.png")
        try HeadlessExporter.exportSplitGridPNG(bundle: applied, to: gridPNG)
        let gridSrc = try #require(CGImageSourceCreateWithURL(gridPNG as CFURL, nil))
        let gridImg = try #require(CGImageSourceCreateImageAtIndex(gridSrc, 0, nil))
        #expect(gridImg.width > 16 * 3)
        #expect(gridImg.height == 16)

        let diffPNG = tmp.url.appendingPathComponent("stage_diff.png")
        try HeadlessExporter.exportStageDifferencePNG(current: b1, partner: b2, to: diffPNG, gain: 3.0)
        let diffSrc = try #require(CGImageSourceCreateWithURL(diffPNG as CFURL, nil))
        let diffImg = try #require(CGImageSourceCreateImageAtIndex(diffSrc, 0, nil))
        #expect(diffImg.width == 16 && diffImg.height == 16)
    }

    @Test func fijiSmartBrightnessProgressiveAndDetachedZeros() throws {
        // Synthetic stitched-like fluorescence image: 0.5% zero-padding border, background peak ~400,
        // dim signal 600–2500, and sparse bright puncta (0.3% of pixels) at 12,000–20,000.
        let total = 200 * 200
        var pixels = [UInt16](repeating: 400, count: total)
        for i in 0..<200 { pixels[i] = 0 } // 0.5% detached stitch zero-padding
        for i in 200..<35000 { pixels[i] = UInt16(360 + (i % 90)) }
        for i in 35000..<39880 { pixels[i] = UInt16(600 + ((i - 35000) * 1900) / 4880) }
        for i in 39880..<total { pixels[i] = UInt16(12000 + ((i - 39880) * 8000) / 120) }

        let stats = HistogramMath.computeStats(pixels: pixels)
        #expect(stats.hasDetachedZeroPadding == true)
        #expect(stats.adaptiveDomainMin > 0) // excluded detached 0 border from adaptive domain
        #expect(stats.adaptiveLinearBins.count == 256)
        #expect(stats.displayLinearBins.count == 256)

        let smart = HistogramMath.smartFluorescenceWindow(pixels: pixels, stats: stats)
        let smartAgain = HistogramMath.smartFluorescenceWindow(pixels: pixels, stats: stats)
        let p1to99 = HistogramMath.defaultWindow(for: stats)

        // Smart Brightness is deterministic/idempotent, suppresses background pedestal, and preserves sparse puncta!
        #expect(smart == smartAgain)
        #expect(smart.black >= p1to99.black)
        #expect(smart.white >= p1to99.white)
        #expect(smart.white > smart.black)
        #expect(smart.gamma >= 0.7 && smart.gamma <= 1.0)
    }

    @Test func spotiflowMultiRunDiscoveryComparisonAndRunnerSpec() throws {
        let tmp = try TempDir()
        defer { tmp.close() }
        let spotsRoot = tmp.url.appendingPathComponent("_spots", isDirectory: true)
        let runA = spotsRoot.appendingPathComponent("general", isDirectory: true)
        let runB = spotsRoot.appendingPathComponent("hybiss", isDirectory: true)
        try FileManager.default.createDirectory(at: runA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: runB, withIntermediateDirectories: true)

        let imgURL = try tmp.write(TIFFBytes.grayscale(width: 64, height: 64, samples: [UInt16](repeating: 500, count: 64 * 64)).data, "488nm_sample_F0.tif")
        let csvA = "y,x,prob\n10.0,20.0,0.92\n30.0,40.0,0.85\n50.0,12.0,0.78\n"
        let csvB = "y,x,prob\n10.4,20.2,0.95\n30.1,39.8,0.88\n18.0,55.0,0.70\n"
        try csvA.write(to: runA.appendingPathComponent("sample_F0_488nm_spots.csv"), atomically: true, encoding: .utf8)
        try csvB.write(to: runB.appendingPathComponent("sample_F0_488nm_spots.csv"), atomically: true, encoding: .utf8)

        let bundle = try ChannelLoader.load(urls: [imgURL])
        #expect(bundle.spotiflowRuns.count == 2)
        let cmp = SpotiflowReader.compare(
            runAName: bundle.spotiflowRuns[0].name, spotsA: bundle.spotiflowRuns[0].dataset.spots,
            runBName: bundle.spotiflowRuns[1].name, spotsB: bundle.spotiflowRuns[1].dataset.spots,
            matchRadiusPx: 2.0
        )
        #expect(cmp.sharedCount == 2)
        #expect(cmp.onlyInA.count == 1)
        #expect(cmp.onlyInB.count == 1)
        #expect(abs(cmp.f1Score - (2.0 / 3.0)) < 0.01)

        let preset = SpotiflowRunner.compareModelsPreset(for: bundle)
        #expect(preset.count == 3)
        let spec = SpotiflowRunner.buildSpec(bundle: bundle, runs: preset, outputSpotsDir: spotsRoot)
        let (scriptURL, specURL) = try SpotiflowRunner.prepareExecutionFiles(spec: spec)
        #expect(FileManager.default.fileExists(atPath: scriptURL.path))
        #expect(FileManager.default.fileExists(atPath: specURL.path))
    }

    @Test func processCorrectionAnalyzerAndRemoteSafeQuickLook() throws {
        let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Projekte lokal/dips")
        let f7IMS = root.appendingPathComponent("Test_SAS_2/20251201_Dragonfly_test/reimage_PFAfixed_IF_m6A_C23_RNaseActrl_20251105/reimage_PFAfixed_IF_m6A_C23_RNaseActrl_2025-12-01_13.39.11_F7.ims")
        if FileManager.default.fileExists(atPath: f7IMS.path) {
            // Verify embedded Imaris thumbnail & single-open remote-safe Quick Look composite
            let embedded = IMSReader.readEmbeddedThumbnail(url: f7IMS)
            #expect(embedded != nil && (embedded?.width ?? 0) >= 128)
            let qlComp = try IMSReader.readQuickLookCompositePlanes(url: f7IMS, targetMaxEdge: 256, maxChannels: 3, remoteShare: true)
            #expect(qlComp.planes.count == 3)

            // Verify Process Correction Analyzer on real F7 tile (Raw .ims MIP vs _corrected)
            let b = try ChannelLoader.load(urls: [f7IMS])
            let ctx = try #require(ProcessCorrectionAnalyzer.discoverContext(for: b))
            #expect(ctx.tiles.count >= 1)
            let tile7 = try #require(ctx.tiles.first { $0.id == 7 })
            let analysis = try ProcessCorrectionAnalyzer.analyzeTile(tile7, context: ctx)
            #expect(analysis.metrics.count >= 2)
            #expect(analysis.metrics.contains { $0.cornerToCenterRatio > 1.25 })
            // Verify physical dark-offset-subtracted 2D quadratic FFC model fits real Dragonfly optics cleanly!
            #expect(analysis.metrics.contains { $0.ffcFitR2 > 0.95 && $0.estimatedDarkOffset > 200 })
            for mode in ProcessViewMode.allCases {
                let img = ProcessCorrectionAnalyzer.renderPreview(analysis: analysis, mode: mode, slider: 0.5, selectedWavelength: nil, maxEdge: 320)
                #expect(img != nil)
            }
        }

        // Verify Process Correction Analyzer on Test_SAS Final Stitched Mosaic!
        let fused = root.appendingPathComponent("Test_SAS/_TIF_MaxProj/_stitched/NIH3T3_HybRISS_satRepeats_2023-07-13_13.58.32/NIH3T3_HybRISS_satRepeats_2023-07-13_13.58.32_Fused_multichannel.tif")
        if FileManager.default.fileExists(atPath: fused.path) {
            let firstPage = try TIFFReader.readFirstPageIfWithinBudget(url: fused, pixelLimit: 12_000_000)
            #expect(firstPage != nil && firstPage?.width == 2860)
            let b = try ChannelLoader.load(urls: [fused])
            let ctx = try #require(ProcessCorrectionAnalyzer.discoverContext(for: b))
            let stitchTile = try #require(ctx.stitchTile)
            #expect(ctx.tiles.count == 9)
            let stitchAnalysis = try ProcessCorrectionAnalyzer.analyzeTile(stitchTile, context: ctx)
            #expect(stitchAnalysis.metrics.count >= 3)
            #expect(stitchAnalysis.stitchVectors.count == 9)
            if let ref488 = stitchAnalysis.metrics.first(where: { $0.wavelengthNm == 488 }) {
                #expect(ref488.shiftMagnitudePx < 0.01)
            }
            let preview = ProcessCorrectionAnalyzer.renderPreview(analysis: stitchAnalysis, mode: .curtain, slider: 0.5, selectedWavelength: nil, maxEdge: 400)
            #expect(preview != nil)
        }
    }

    @Test func exportStudioCropFormatsAndLossless16BitTIFF() throws {
        let tmp = try TempDir()
        defer { tmp.close() }
        let w = 64, h = 64
        var p488 = [UInt16](repeating: 300, count: w * h)
        var p637 = [UInt16](repeating: 500, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                p488[y * w + x] = UInt16(300 + x * 40 + y * 10)
                p637[y * w + x] = UInt16(500 + y * 50 + x * 12)
            }
        }
        let u488 = try tmp.write(TIFFBytes.grayscale(width: w, height: h, samples: p488).data, "488nm_test.tif")
        let u637 = try tmp.write(TIFFBytes.grayscale(width: w, height: h, samples: p637).data, "637nm_test.tif")
        let rawBundle = try ChannelLoader.load(urls: [u488, u637])
        let bundle = ChannelBundle(
            title: rawBundle.title, sourceDirectory: rawBundle.sourceDirectory,
            width: w, height: h, channels: rawBundle.channels,
            physicalSizeXUm: 0.1206, physicalSizeYUm: 0.1206
        )

        let crop = ExportCropRect(x: 10, y: 12, width: 24, height: 20)
        let cropped = HeadlessExporter.cropBundle(bundle, to: crop)
        #expect(cropped.width == 24 && cropped.height == 20)
        #expect(cropped.channels[0].plane.pixels[0] == p488[12 * w + 10])
        #expect(cropped.channels[1].plane.pixels[19 * 24 + 23] == p637[(12 + 19) * w + (10 + 23)])

        // 1. Lossless Raw 16-bit Multi-Page ImageJ TIFF roundtrip with µm calibration!
        let raw16URL = tmp.url.appendingPathComponent("crop_16bit.tif")
        let written16 = try HeadlessExporter.exportConfigured(
            bundle: bundle,
            config: ExportConfiguration(layout: .composite, format: .rawTIFF16, cropRect: crop),
            to: raw16URL
        )
        #expect(written16.count == 1)
        let reloaded = try ChannelLoader.load(urls: [raw16URL])
        #expect(reloaded.width == 24 && reloaded.height == 20 && reloaded.channels.count == 2)
        #expect(reloaded.channels[0].plane.pixels == cropped.channels[0].plane.pixels)
        #expect(reloaded.channels[1].plane.pixels == cropped.channels[1].plane.pixels)
        #expect(abs((reloaded.physicalSizeXUm ?? 0) - 0.1206) < 0.002)

        // 2. Overview + Zoom Inset figure layout + Publication Color+Name Legend!
        let insetURL = tmp.url.appendingPathComponent("inset.png")
        let insetCfg = ExportConfiguration(
            layout: .figureInset, format: .png, cropRect: crop,
            showScaleBar: true, showChannelLegend: true,
            customChannelNames: [0: "m6A", 1: "C23"],
            saveRecipeSidecar: true
        )
        let writtenInset = try HeadlessExporter.exportConfigured(bundle: bundle, config: insetCfg, to: insetURL)
        #expect(writtenInset.count == 2) // PNG + .fieldglass.json sidecar
        let insetSrc = try #require(CGImageSourceCreateWithURL(insetURL as CFURL, nil))
        let insetImg = try #require(CGImageSourceCreateImageAtIndex(insetSrc, 0, nil))
        #expect(insetImg.width > insetImg.height)

        // Direct publishable cropped composite with Color + Channel Name Legend + Scale Bar
        let pubCropImg = try HeadlessExporter.renderConfiguredCGImage(
            bundle: bundle,
            config: ExportConfiguration(
                layout: .composite, format: .png, cropRect: crop,
                showScaleBar: true, showChannelLegend: true,
                customChannelNames: [0: "m6A", 1: "C23"], outputScale: 4
            )
        )
        #expect(pubCropImg.width == 96 && pubCropImg.height == 80)

        // 3. Per-channel batch export (2 channels + composite = 3 files) + LZW TIFF RGB + JPEG
        let batchBase = tmp.url.appendingPathComponent("batch/fig.tif")
        let writtenBatch = try HeadlessExporter.exportConfigured(
            bundle: bundle,
            config: ExportConfiguration(layout: .individualChannels, format: .tiffRGB, cropRect: crop, dpi: 600),
            to: batchBase
        )
        #expect(writtenBatch.count == 3)
        let jpgURL = tmp.url.appendingPathComponent("crop.jpg")
        _ = try HeadlessExporter.exportConfigured(
            bundle: bundle,
            config: ExportConfiguration(layout: .composite, format: .jpeg, cropRect: crop, outputScale: 2),
            to: jpgURL
        )
        let jpgSrc = try #require(CGImageSourceCreateWithURL(jpgURL as CFURL, nil))
        let jpgImg = try #require(CGImageSourceCreateImageAtIndex(jpgSrc, 0, nil))
        #expect(jpgImg.width == 48 && jpgImg.height == 40)
    }

    @Test func spotiflowMultiChannelCombinedCSVAndColocalization() throws {
        let tmp = try TempDir()
        defer { tmp.close() }
        var p488 = [UInt16](repeating: 300, count: 64 * 64)
        var p637 = [UInt16](repeating: 300, count: 64 * 64)
        p488[20 * 64 + 20] = 35_000
        p637[21 * 64 + 20] = 42_000
        p488[45 * 64 + 12] = 28_000
        let u488 = try tmp.write(TIFFBytes.grayscale(width: 64, height: 64, samples: p488).data, "488nm_coloc.tif")
        let u637 = try tmp.write(TIFFBytes.grayscale(width: 64, height: 64, samples: p637).data, "637nm_coloc.tif")
        let bundle = try ChannelLoader.load(urls: [u488, u637])

        // Combined single CSV containing BOTH 488 and 637 rows (verifies per-row channel parsing!)
        let combinedCSV = """
        x_px,y_px,probability,wavelength_nm
        20.1,20.2,0.95,488
        12.0,45.0,0.88,488
        20.4,21.0,0.93,637
        50.0,50.0,0.82,637
        """
        let csvURL = tmp.url.appendingPathComponent("combined_spots.csv")
        try combinedCSV.write(to: csvURL, atomically: true, encoding: .utf8)

        let ds = try #require(SpotiflowReader.load(csvURLs: [csvURL], channels: bundle.channels, maskPlane: nil, width: 64, height: 64))
        #expect(ds.channels.count == 2)
        #expect(ds.spots.filter { $0.wavelengthNm == 488 }.count == 2)
        #expect(ds.spots.filter { $0.wavelengthNm == 637 }.count == 2)
        // Peak intensity must come from each spot's OWN channel plane!
        let s488 = try #require(ds.spots.first { $0.wavelengthNm == 488 && $0.xPx > 19 })
        let s637 = try #require(ds.spots.first { $0.wavelengthNm == 637 && $0.xPx < 25 })
        #expect(s488.peakIntensity == 35_000)
        #expect(s637.peakIntensity == 42_000)

        let coloc = SpotiflowReader.colocalize(
            spots: ds.spots,
            channelALabel: "488 nm", channelANm: 488,
            channelBLabel: "637 nm", channelBNm: 637,
            scope: .fullImage, threshold: 0.5, radiusPx: 2.5, physicalSizeXUm: 0.1206
        )
        #expect(coloc.colocalizedCount == 1)
        #expect(abs(coloc.fractionOfA - 0.5) < 0.001)
        #expect(abs(coloc.fractionOfB - 0.5) < 0.001)
        let pair = try #require(coloc.topPairs.first)
        #expect(pair.distancePx < 1.2)
        let dualLoupe = SpotiflowReader.renderDualChannelSpotLoupe(
            planeA: bundle.channels[0].plane, blackA: 200, whiteA: 45_000, tintA: .green,
            planeB: bundle.channels[1].plane, blackB: 200, whiteB: 45_000, tintB: .magenta,
            pair: pair
        )
        #expect(dualLoupe != nil && dualLoupe?.width == 37 * 8)
    }

    @Test func spotiflow110kSinglePassAnalyticsAndSpatialIndex() throws {
        // Build 110,000 synthetic spots across 3 channels and 200 cells (simulating a full 3x3 stitch!)
        let count = 110_000
        var spots: [SpotiflowSpot] = []
        spots.reserveCapacity(count)
        let nms = [488, 561, 637]
        let labels = ["488 nm", "561 nm", "637 nm"]
        for i in 0..<count {
            let chIdx = i % 3
            let x = Double((i * 37) % 2860) + 0.25
            let y = Double((i * 53) % 2868) + 0.75
            let prob = Double((i * 19) % 100) / 100.0
            let cid: UInt16? = (i % 5 == 0) ? nil : UInt16((i % 200) + 1)
            spots.append(SpotiflowSpot(
                id: i + 1, xPx: x, yPx: y, zPx: nil, probability: prob,
                wavelengthNm: nms[chIdx], channelLabel: labels[chIdx],
                cellID: cid, peakIntensity: UInt16(500 + (i % 40_000))
            ))
        }
        let t0 = CFAbsoluteTimeGetCurrent()
        let fullSummary = SpotiflowReader.analyze(
            spots: spots, scope: .fullImage, threshold: 0.5,
            hiddenChannelLabels: [], cellFilterMode: 0, sortMode: .probabilityDesc, topK: 300
        )
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000
        #expect(fullSummary.totalInScope == count)
        #expect(fullSummary.probabilityBins.reduce(0, +) == count)
        #expect(fullSummary.topSpots.count == 300)
        #expect((fullSummary.topSpots.first?.probability ?? 0) >= (fullSummary.topSpots.last?.probability ?? 1))
        #expect(elapsedMs < 350, "110k single-pass analytics took \(elapsedMs) ms")

        // Scoped to a single cell & ROI box
        let cellSummary = SpotiflowReader.analyze(
            spots: spots, scope: .cell(42), threshold: 0.5,
            hiddenChannelLabels: [], cellFilterMode: 0, sortMode: .probabilityDesc, topK: 300
        )
        #expect(cellSummary.totalInScope > 0 && cellSummary.totalInScope < 1000)

        let roiSummary = SpotiflowReader.analyze(
            spots: spots, scope: .region(minX: 100, minY: 100, maxX: 400, maxY: 400),
            threshold: 0.5, hiddenChannelLabels: ["637 nm"], cellFilterMode: 0, sortMode: .peakIntensityDesc, topK: 100
        )
        #expect(roiSummary.perChannelPassing["637 nm"] == nil)
        #expect(roiSummary.topSpots.allSatisfy { $0.xPx >= 100 && $0.xPx <= 400 && $0.yPx >= 100 && $0.yPx <= 400 })

        // O(1) spatial hash index nearest-spot hit test & ROI box
        let spatial = SpotiflowSpatialIndex(spots: spots, cellSize: 32.0)
        let target = spots[54321]
        let hit = spatial.nearestSpot(toX: target.xPx + 0.3, y: target.yPx - 0.2, maxRadiusPx: 4.0)
        #expect(hit?.id == target.id)
    }

    @Test func zOrthoExtractorIMSSubvolumeLineZAndStitchedReverseMap() throws {
        let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Projekte lokal/dips")
        let f7IMS = root.appendingPathComponent("Test_SAS_2/20251201_Dragonfly_test/reimage_PFAfixed_IF_m6A_C23_RNaseActrl_20251105/reimage_PFAfixed_IF_m6A_C23_RNaseActrl_2025-12-01_13.39.11_F7.ims")
        if FileManager.default.fileExists(atPath: f7IMS.path) {
            let bundle = try ChannelLoader.load(urls: [f7IMS])
            let src = try #require(ZOrthoExtractor.resolveZSource(for: bundle, targetImagePoint: CGPoint(x: 512, y: 512)))
            #expect(src.sizeZ == 31)
            let vol = try ZOrthoExtractor.extractCellVolume(
                bundle: bundle, source: src,
                rectInBundle: CGRect(x: 400, y: 400, width: 128, height: 128),
                title: "Test Cell"
            )
            #expect(vol.width == 128 && vol.height == 128 && vol.sizeZ == 31 && vol.channels.count == 3)
            let vis = Set(vol.channels.map(\.id))
            #expect(ZOrthoExtractor.renderXY(volume: vol, zIndex: 15, mip: false, visibleChannelIDs: vis) != nil)
            #expect(ZOrthoExtractor.renderXZ(volume: vol, yIndex: 64, mip: false, visibleChannelIDs: vis) != nil)
            #expect(ZOrthoExtractor.renderYZ(volume: vol, xIndex: 64, mip: false, visibleChannelIDs: vis) != nil)

            let lineSec = try ZOrthoExtractor.extractLineZ(
                bundle: bundle, source: src,
                startInBundle: CGPoint(x: 350, y: 420),
                endInBundle: CGPoint(x: 610, y: 520),
                lineWidthPx: 5
            )
            #expect(lineSec.sizeZ == 31 && lineSec.lengthPx > 200 && lineSec.lineWidthPx == 5)
            #expect(ZOrthoExtractor.renderLineZ(section: lineSec, visibleChannelIDs: vis) != nil)
        }

        // Reverse-map a 2D stitched mosaic coordinate straight back into its original `F<k>.ims` tile!
        let fused = root.appendingPathComponent("Test_SAS/_TIF_MaxProj/_stitched/NIH3T3_HybRISS_satRepeats_2023-07-13_13.58.32/NIH3T3_HybRISS_satRepeats_2023-07-13_13.58.32_Fused_multichannel.tif")
        if FileManager.default.fileExists(atPath: fused.path) {
            let bundle = try ChannelLoader.load(urls: [fused])
            let src = try #require(ZOrthoExtractor.resolveZSource(for: bundle, targetImagePoint: CGPoint(x: 1430, y: 1434)))
            #expect(src.sizeZ > 1)
            #expect(src.sourceDescription.contains("Original Tile F"))
            let vol = try ZOrthoExtractor.extractCellVolume(
                bundle: bundle, source: src,
                rectInBundle: CGRect(x: 1360, y: 1360, width: 140, height: 140),
                title: "Stitched Cell"
            )
            #expect(vol.sizeZ > 1 && vol.channels.count >= 3)
        }
    }

    @Test func spotiflowPerChannelThresholdsAndColocalization() throws {
        let spots: [SpotiflowSpot] = [
            SpotiflowSpot(id: 1, xPx: 10, yPx: 10, zPx: nil, probability: 0.92, wavelengthNm: 488, channelLabel: "488 nm", cellID: 1, peakIntensity: 3000),
            SpotiflowSpot(id: 2, xPx: 20, yPx: 20, zPx: nil, probability: 0.65, wavelengthNm: 488, channelLabel: "488 nm", cellID: 1, peakIntensity: 2000),
            SpotiflowSpot(id: 3, xPx: 10.4, yPx: 10.2, zPx: nil, probability: 0.52, wavelengthNm: 637, channelLabel: "637 nm", cellID: 1, peakIntensity: 2500),
            SpotiflowSpot(id: 4, xPx: 20.3, yPx: 20.1, zPx: nil, probability: 0.45, wavelengthNm: 637, channelLabel: "637 nm", cellID: 1, peakIntensity: 1800)
        ]

        // Independent per-channel thresholds: 488 nm strict (>= 0.80 -> 1 spot), 637 nm lenient (>= 0.40 -> 2 spots)
        let perCh: [String: Double] = ["488 nm": 0.80, "637 nm": 0.40]
        let sum = SpotiflowReader.analyze(
            spots: spots, scope: .fullImage, threshold: 0.50,
            perChannelThresholds: perCh,
            hiddenChannelLabels: [], cellFilterMode: 0
        )
        #expect(sum.perChannelPassing["488 nm"] == 1)
        #expect(sum.perChannelPassing["637 nm"] == 2)
        #expect(sum.passingCount == 3)

        // Colocalization honors per-channel thresholds: only pair (1, 3) passes because spot 2 (0.65) fails 488's 0.80 threshold!
        let coloc = SpotiflowReader.colocalize(
            spots: spots,
            channelALabel: "488 nm", channelANm: 488,
            channelBLabel: "637 nm", channelBNm: 637,
            scope: .fullImage, threshold: 0.50,
            perChannelThresholds: perCh,
            radiusPx: 2.0
        )
        #expect(coloc.totalA == 1 && coloc.totalB == 2 && coloc.colocalizedCount == 1)
        #expect(coloc.colocalizedSpotIDs == Set([1, 3]))
    }

    @Test func zOrthoCutoutSmartBrightnessAndMergeModes() throws {
        // Synthetic dim/empty 3D cutout: background ~500 ± 4 with a tiny faint punctum at 560 (invisible under a 0..10000 overall window!)
        let w = 24, h = 24, d = 6
        let count = w * h * d
        var voxA = [UInt16](repeating: 500, count: count)
        var voxB = [UInt16](repeating: 500, count: count)
        for i in 0..<count {
            voxA[i] = UInt16(496 + (i % 9))
            voxB[i] = UInt16(496 + ((i * 3) % 9))
        }
        // Small faint signal in center of Z=3
        let zBase = 3 * w * h
        for dy in 10...14 {
            for dx in 10...14 {
                voxA[zBase + dy * w + dx] = 560
                voxB[zBase + dy * w + dx] = 560
            }
        }
        let smart = ZOrthoExtractor.smartCutoutWindow(for: voxA)
        #expect(smart.black >= 496 && smart.black < 540, "expected local background black near 500, got \(smart.black)")
        #expect(smart.white <= 600 && smart.white > smart.black, "expected local cutout white near 560, got \(smart.white)")

        let chA = CellZOrthoVolume.ChannelVolume(
            id: 0, label: "488 nm", wavelengthNm: 488, tint: .green, lut: .tint,
            blackPoint: 450, whitePoint: 10_000, gamma: 1.0, isVisible: true, voxels: voxA
        )
        let chB = CellZOrthoVolume.ChannelVolume(
            id: 1, label: "637 nm", wavelengthNm: 637, tint: .magenta, lut: .tint,
            blackPoint: 450, whitePoint: 10_000, gamma: 1.0, isVisible: true, voxels: voxB
        )
        let vol = CellZOrthoVolume(
            title: "Dim Cutout", subtitle: "24×24×6", sourceDescription: "Synthetic",
            cropX: 0, cropY: 0, width: w, height: h, sizeZ: d,
            physicalSizeXUm: 0.12, physicalSizeYUm: 0.12, spacingZUm: 0.375, zAspectRatio: 3.1,
            channels: [chA, chB], maskCrop: nil, highlightCellID: nil, localSpots: []
        )

        // Compare overall-image render vs Cutout Smart override + Additive/Screen/Max merge modes
        let overallCG = try #require(ZOrthoExtractor.renderXY(volume: vol, zIndex: 3, mip: false, visibleChannelIDs: [0, 1]))
        let smartOverrides: [Int: ZChannelDisplayOverride] = [
            0: ZChannelDisplayOverride(blackPoint: smart.black, whitePoint: smart.white, gamma: smart.gamma, tint: .green, lut: .tint),
            1: ZChannelDisplayOverride(blackPoint: smart.black, whitePoint: smart.white, gamma: smart.gamma, tint: .magenta, lut: .tint)
        ]
        let smartAddCG = try #require(ZOrthoExtractor.renderXY(volume: vol, zIndex: 3, mip: false, visibleChannelIDs: [0, 1], displayOverrides: smartOverrides, mergeMode: .additive))
        let smartScreenCG = try #require(ZOrthoExtractor.renderXY(volume: vol, zIndex: 3, mip: false, visibleChannelIDs: [0, 1], displayOverrides: smartOverrides, mergeMode: .screen))
        let smartMaxCG = try #require(ZOrthoExtractor.renderXY(volume: vol, zIndex: 3, mip: false, visibleChannelIDs: [0, 1], displayOverrides: smartOverrides, mergeMode: .maxBlend))

        func centerBrightness(_ cg: CGImage) -> Int {
            guard let data = cg.dataProvider?.data as Data? else { return 0 }
            let idx = (12 * w + 12) * 4
            return Int(data[idx]) + Int(data[idx + 1]) + Int(data[idx + 2])
        }
        #expect(centerBrightness(smartAddCG) > centerBrightness(overallCG) * 5, "Cutout Smart must brightly reveal dim cutout signal")
        #expect(centerBrightness(smartScreenCG) > 200)
        #expect(centerBrightness(smartMaxCG) > 200)
    }
}
