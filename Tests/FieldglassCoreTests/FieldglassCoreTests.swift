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
        guard let dipsEnv = ProcessInfo.processInfo.environment["FIELDGLASS_TEST_DIPS_DIR"] else { return }
        let root = URL(fileURLWithPath: dipsEnv, isDirectory: true).appendingPathComponent("verify_single/_TIF_MaxProj/_uncorrected")
        let stem = ProcessInfo.processInfo.environment["FIELDGLASS_TEST_STEM"] ?? "MAX_sample_F0.tif"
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
        // Standalone label masks render over Fieldglass darkroom #0B0E13 (matching Metal canvas & QuickLook).
        #expect(Array(pixels[32..<35]) == [11, 14, 19])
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
    private var root: URL? {
        ProcessInfo.processInfo.environment["FIELDGLASS_TEST_DIPS_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
    }
    private let stem = ProcessInfo.processInfo.environment["FIELDGLASS_TEST_MOSAIC_STEM"] ?? "sample_mosaic"

    @Test func liveDIPSStitchedMaskAndFolder() throws {
        guard let root else { return }
        let folder = root.appendingPathComponent("mosaic_sample/_TIF_MaxProj")
        guard FileManager.default.fileExists(atPath: folder.path) else { return }
        let bundle = try ChannelLoader.load(urls: [folder])
        #expect(bundle.channels.map(\.label) == ["637 nm", "561 nm", "488 nm", "405 nm"])
        #expect(bundle.width == 2860 && bundle.height == 2868)
        #expect(bundle.hasMaskOverlay)
        #expect(bundle.dipsInfo?.stitchGrid == "3×3 (9 tiles)")
        #expect(bundle.dipsInfo?.stitchQuality == "12/12 excellent")
        let mask = try #require(bundle.maskURL)
        let standalone = try ChannelLoader.load(urls: [mask])
        #expect(standalone.isLabelMask && standalone.maskCellCount == bundle.maskCellCount)
    }

    @Test func liveDIPSDenoisedStagesAndSidecars() throws {
        guard let root else { return }
        let url = root.appendingPathComponent("mosaic_sample/_TIF_MaxProj/_denoised/_405/405nm_corr_MAX_\(stem)_F0_denoised.tif")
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
        guard let root else { return }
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
        guard let root else { return }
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
        guard let root else { return }
        let stage = root.appendingPathComponent("verify_tiled/_TIF_MaxProj/_denoised")
        guard FileManager.default.fileExists(atPath: stage.path) else { return }
        let tile = try ChannelLoader.load(urls: [stage])
        #expect(tile.hasMaskOverlay && tile.maskCellCount > 0)
        #expect(tile.maskURL?.deletingLastPathComponent().lastPathComponent == "_masks")
        #expect(tile.dipsStages.map(\.token) == ["_uncorrected", "_denoised"])
    }

    @Test func liveDIPSTimeSeriesAndFormats() throws {
        guard let root else { return }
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
    private var root: URL? {
        ProcessInfo.processInfo.environment["FIELDGLASS_TEST_DIPS_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
    }
    private var run: URL? {
        ProcessInfo.processInfo.environment["FIELDGLASS_TEST_IMS_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
    }
    private let stem = ProcessInfo.processInfo.environment["FIELDGLASS_TEST_IMS_STEM"] ?? "sample_tile"

    @Test func imarisF7SlicesAndProjection() throws {
        guard let run else { return }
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
        guard let root else { return }
        let mosaicStem = ProcessInfo.processInfo.environment["FIELDGLASS_TEST_MOSAIC_STEM"] ?? "sample_mosaic"
        let url = root.appendingPathComponent("mosaic_sample/\(mosaicStem)_F0.ims")
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        let image = try ChannelLoader.load(urls: [url], zIndex: 31)
        #expect(image.channels.map(\.wavelengthNm) == [637, 561, 488, 405])
        #expect(image.stackDimensions?.sizeZ == 26 && image.stackDimensions?.currentZ == 25)
        #expect(abs((image.stackDimensions?.spacingZUm ?? 0) - 10.0 / 26) < 1e-8)
    }

    @Test(arguments: ["imagej", "ome"])
    func freshDIPSStacks(format: String) throws {
        guard let scratchEnv = ProcessInfo.processInfo.environment["FIELDGLASS_TEST_SCRATCH_DIR"] else { return }
        let base = URL(fileURLWithPath: scratchEnv, isDirectory: true)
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
        guard let run else { return }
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
        guard let run else { return }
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
            // Adaptive proportional scale bar renders crisp white pixels in the bottom-right band.
            var whiteBarPx = 0
            for y in 112..<127 {
                for x in 420..<508 {
                    let offset = (y * 512 + x) * 4
                    if Array(bytes[offset..<offset + 4]) == [255, 255, 255, 255] { whiteBarPx += 1 }
                }
            }
            #expect(whiteBarPx >= 120)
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
    private var root: URL? {
        ProcessInfo.processInfo.environment["FIELDGLASS_TEST_DIPS_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
    }
    private var sas2: URL? {
        ProcessInfo.processInfo.environment["FIELDGLASS_TEST_IMS_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
    }
    private let sas2Stem = ProcessInfo.processInfo.environment["FIELDGLASS_TEST_IMS_STEM"] ?? "sample_tile"
    private let sasStem = ProcessInfo.processInfo.environment["FIELDGLASS_TEST_MOSAIC_STEM"] ?? "sample_mosaic"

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
        guard let root, let sas2 else { return }
        let ims = sas2.appendingPathComponent(sas2Stem + ".ims")
        let fused = root.appendingPathComponent("mosaic_sample/_TIF_MaxProj/_stitched/\(sasStem)/\(sasStem)_Fused_multichannel.tif")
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
        #expect(fromMosaic.experimentRoot.lastPathComponent == "mosaic_sample")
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
        guard let root, let sas2 else { return }
        let fused = root.appendingPathComponent("mosaic_sample/_TIF_MaxProj/_stitched/\(sasStem)/\(sasStem)_Fused_multichannel.tif")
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

        // Interactive Pre-Stitch Seam Loader on optional external tiles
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
        guard let dir = sas2 else { return }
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
        guard let root else { return }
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
            "zproject", input.path, "/tmp/dips-input_maximum.tif", "--method", "maximum"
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
            "zproject", input.path, "/tmp/dips-input_maximum.tif", "--method", "maximum"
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
        #expect(capture.text.lowercased().contains("version"))
        #expect(capture.text.range(of: #"\d+\.\d+\.\d+"#, options: .regularExpression) != nil)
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
        guard let dipsEnv = ProcessInfo.processInfo.environment["FIELDGLASS_TEST_DIPS_DIR"] else { return }
        let root = URL(fileURLWithPath: dipsEnv, isDirectory: true)
        let f7IMS = ProcessInfo.processInfo.environment["FIELDGLASS_TEST_IMS"].map { URL(fileURLWithPath: $0) } ?? root.appendingPathComponent("sample.ims")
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

        // Verify Process Correction Analyzer on optional stitched mosaic
        let fused = ProcessInfo.processInfo.environment["FIELDGLASS_TEST_STITCHED"].map { URL(fileURLWithPath: $0) } ?? root.appendingPathComponent("__none_stitched__.tif")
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
        guard let dipsEnv = ProcessInfo.processInfo.environment["FIELDGLASS_TEST_DIPS_DIR"] else { return }
        let root = URL(fileURLWithPath: dipsEnv, isDirectory: true)
        let f7IMS = ProcessInfo.processInfo.environment["FIELDGLASS_TEST_IMS"].map { URL(fileURLWithPath: $0) } ?? root.appendingPathComponent("sample.ims")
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

        // Reverse-map a 2D stitched mosaic coordinate straight back into its original `F<k>.ims` tile
        let fused = ProcessInfo.processInfo.environment["FIELDGLASS_TEST_STITCHED"].map { URL(fileURLWithPath: $0) } ?? root.appendingPathComponent("__none_stitched__.tif")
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

    // MARK: - Spatial Companion & dips-coords/v2 Contract Tests (100% Synthetic)

    @Test func dipsCoordsV2AuthoritativeParsingAndPixelProvenance() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fg-v2-coords-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let metaURL = dir.appendingPathComponent("synthetic_stitching_metadata.json")
        let v2JSON: [String: Any] = [
            "schema_version": 2,
            "coordinate_frame": [
                "unit": "px",
                "origin": "top_left",
                "axis_order": ["x", "y", "z"],
                "pixel_size_um": [0.125, 0.125, 0.375],
                "projection": "maximum",
            ],
            "canvas": [
                "width_px": 1924,
                "height_px": 1028,
                "origin_offset_px": [12.0, -4.0],
            ],
            "tiles": [
                "count": 2,
                "grid_dimensions": [2, 1],
                "positions": [
                    [
                        "id": 0,
                        "field_token": "F0",
                        "grid_col": 0,
                        "grid_row": 0,
                        "nominal_px": [0.0, 0.0],
                        "solved_px": [2.0, 4.0],
                        "width_px": 1024,
                        "height_px": 1024,
                        "physical_origin_um": [100.0, 200.0, 50.0],
                        "source_channels": ["405": "_denoised/405nm_F0.tif", "488": "_denoised/488nm_F0.tif"],
                    ],
                    [
                        "id": 1,
                        "field_token": "F1",
                        "grid_col": 1,
                        "grid_row": 0,
                        "nominal_px": [921.6, 0.0],
                        "solved_px": [900.0, 0.0],
                        "width_px": 1024,
                        "height_px": 1024,
                        "physical_origin_um": [212.25, 199.5, 50.0],
                        "source_channels": ["405": "_denoised/405nm_F1.tif"],
                    ],
                ],
            ],
            "registration": [
                "strategy": "fiji",
                "offset_convention": "tile_b_minus_tile_a_delta_from_nominal",
                "seams": [
                    [
                        "tiles": [0, 1],
                        "orientation": "vertical",
                        "offset": [-23.6, -4.0],
                        "confidence": 0.96,
                        "shift_magnitude": 23.9,
                        "solver_residual_px": 0.14,
                        "robust_weight": 0.98,
                    ]
                ],
                "rejected_seams": [
                    [
                        "tiles": [0, 1],
                        "orientation": "horizontal",
                        "offset": [45.0, -18.0],
                        "confidence": 0.19,
                        "reason": "below_threshold",
                    ]
                ],
            ],
        ]
        let data = try JSONSerialization.data(withJSONObject: v2JSON, options: [.prettyPrinted])
        try data.write(to: metaURL)

        let overlay = try #require(DIPSPipeline.readStitchOverlay(fromMetadataURL: metaURL, includePreStitchSources: false))
        #expect(overlay.schemaVersion == 2)
        #expect(overlay.isAuthoritativeV2)
        #expect(overlay.irlsIterations == 0, "v2 must consume authoritative solved_px without re-running IRLS")
        #expect(overlay.tiles.count == 2)
        #expect(overlay.tiles[0].solvedX == 2.0 && overlay.tiles[0].solvedY == 4.0)
        #expect(overlay.tiles[0].fieldToken == "F0")
        #expect(overlay.tiles[1].solvedX == 900.0 && overlay.tiles[1].solvedY == 0.0)
        #expect(overlay.seams.count == 1)
        #expect(abs(overlay.seams[0].residualPx - 0.14) < 1e-6)
        #expect(abs(overlay.seams[0].robustWeight - 0.98) < 1e-6)
        #expect(overlay.rejectedSeams.count == 1)
        #expect(overlay.rejectedSeams[0].reason == "below_threshold")
        #expect(overlay.offsetConvention == "tile_b_minus_tile_a_delta_from_nominal")

        // Pixel inside tile 0 only: (102, 204) -> local (100, 200), 0.0 px round-trip error!
        let prov0 = try #require(overlay.reconstructPixelProvenance(x: 102.0, y: 204.0))
        #expect(prov0.tileID == 0)
        #expect(prov0.fieldToken == "F0")
        #expect(abs(prov0.localX - 100.0) < 1e-9)
        #expect(abs(prov0.localY - 200.0) < 1e-9)
        #expect(abs((prov0.physicalXUm ?? 0) - (100.0 + 100.0 * 0.125)) < 1e-9)
        #expect(abs((prov0.physicalYUm ?? 0) - (200.0 + 200.0 * 0.125)) < 1e-9)
        #expect(prov0.physicalZUm == 50.0)
        #expect(prov0.sourceChannelURLs["405"]?.lastPathComponent == "405nm_F0.tif")
        #expect(prov0.overlappingTileIDs == [0])

        // Pixel inside overlap corridor [900, 1026) x [4, 1024): closer to tile 0 center (514) vs tile 1 center (1412)
        let provOv = try #require(DIPSPipeline.reconstructPixelProvenance(overlay: overlay, x: 920.0, y: 500.0))
        #expect(provOv.tileID == 0)
        #expect(provOv.overlappingTileIDs.count == 2)

        // Pixel inside tile 1 only: (1500, 300) -> local (600, 300)
        let prov1 = try #require(overlay.reconstructPixelProvenance(x: 1500.0, y: 300.0))
        #expect(prov1.tileID == 1 && prov1.fieldToken == "F1")
        #expect(abs(prov1.localX - 600.0) < 1e-9 && abs(prov1.localY - 300.0) < 1e-9)
    }

    @Test func uint32MasksAnd16BitPNGDecodingExceeding65535Cells() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fg-masks-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. Raw .u32bin with cell IDs > 70,000
        let w = 16, h = 12
        var labels = [UInt32](repeating: 0, count: w * h)
        labels[1 * w + 2] = 70_001
        labels[3 * w + 4] = 95_432
        labels[5 * w + 6] = 120_000
        labels[5 * w + 7] = 120_000
        var bin = Data(count: labels.count * 4)
        bin.withUnsafeMutableBytes { raw in
            for (i, v) in labels.enumerated() {
                raw.storeBytes(of: v.littleEndian, toByteOffset: i * 4, as: UInt32.self)
            }
        }
        let u32URL = dir.appendingPathComponent("seg_vendor.u32bin")
        try bin.write(to: u32URL)

        let decodedU32 = try MaskReader.read(url: u32URL, expectedWidth: w, expectedHeight: h)
        #expect(decodedU32.width == w && decodedU32.height == h)
        #expect(decodedU32.uniqueCellCount == 3)
        #expect(decodedU32.maxLabelID == 120_000)
        #expect(decodedU32.label(x: 2, y: 1) == 70_001)
        #expect(decodedU32.label(x: 4, y: 3) == 95_432)
        #expect(decodedU32.label(x: 6, y: 5) == 120_000)
        #expect(decodedU32.label(x: 0, y: 0) == 0)

        // 2. Synthetic 16-bit grayscale PNG (*_cp_masks.png) lossless label decode
        let pngURL = dir.appendingPathComponent("synthetic_cp_masks.png")
        #expect(DIPSInspector.isLabelMaskFilename(pngURL.path))
        var pngSamples = [UInt16](repeating: 0, count: w * h)
        pngSamples[0] = 1
        pngSamples[1 * w + 3] = 4095
        pngSamples[4 * w + 5] = 50_000
        let pngBytes = pngSamples.withUnsafeBytes { Data($0) }
        let graySpace = CGColorSpaceCreateDeviceGray()
        let provider = try #require(CGDataProvider(data: pngBytes as CFData))
        let bitmapInfo = CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder16Little.rawValue | CGImageAlphaInfo.none.rawValue)
        let cgImg = try #require(CGImage(
            width: w, height: h, bitsPerComponent: 16, bitsPerPixel: 16, bytesPerRow: w * 2,
            space: graySpace, bitmapInfo: bitmapInfo, provider: provider, decode: nil,
            shouldInterpolate: false, intent: .defaultIntent
        ))
        let dest = try #require(CGImageDestinationCreateWithURL(pngURL as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(dest, cgImg, nil)
        #expect(CGImageDestinationFinalize(dest))

        let decodedPNG = try MaskReader.read(url: pngURL, expectedWidth: w, expectedHeight: h)
        #expect(decodedPNG.sourceFormat == "png16")
        #expect(decodedPNG.uniqueCellCount == 3)
        #expect(decodedPNG.label(x: 0, y: 0) == 1)
        #expect(decodedPNG.label(x: 3, y: 1) == 4095)
        #expect(decodedPNG.label(x: 5, y: 4) == 50_000)

        // 3. Synthetic 32-bit unsigned integer TIFF mask (>65,535 cell IDs)
        let tifURL = dir.appendingPathComponent("seg_32bit_mask.tif")
        var tiffData = Data()
        // Classic LE TIFF header
        tiffData.append(contentsOf: [0x49, 0x49, 42, 0])
        let pixelStart: UInt32 = 8
        let pixelBytes = bin // exact w*h*4 little-endian UInt32 bytes
        let ifdOffset = pixelStart + UInt32(pixelBytes.count)
        var offLE = ifdOffset.littleEndian
        withUnsafeBytes(of: &offLE) { tiffData.append(contentsOf: $0) }
        tiffData.append(pixelBytes)
        // IFD with 9 tags: width, height, bps=32, compression=1, photo=1, stripOffset, spp=1, rps=h, stripByteCount, sampleFormat=1
        struct Tag { let id: UInt16; let type: UInt16; let count: UInt32; let val: UInt32 }
        let tags: [Tag] = [
            Tag(id: 256, type: 4, count: 1, val: UInt32(w)),
            Tag(id: 257, type: 4, count: 1, val: UInt32(h)),
            Tag(id: 258, type: 3, count: 1, val: 32),
            Tag(id: 259, type: 3, count: 1, val: 1),
            Tag(id: 262, type: 3, count: 1, val: 1),
            Tag(id: 273, type: 4, count: 1, val: pixelStart),
            Tag(id: 277, type: 3, count: 1, val: 1),
            Tag(id: 278, type: 4, count: 1, val: UInt32(h)),
            Tag(id: 279, type: 4, count: 1, val: UInt32(pixelBytes.count)),
            Tag(id: 339, type: 3, count: 1, val: 1), // unsigned integer
        ]
        var countLE = UInt16(tags.count).littleEndian
        withUnsafeBytes(of: &countLE) { tiffData.append(contentsOf: $0) }
        for t in tags {
            var id = t.id.littleEndian, ty = t.type.littleEndian, cnt = t.count.littleEndian, v = t.val.littleEndian
            withUnsafeBytes(of: &id) { tiffData.append(contentsOf: $0) }
            withUnsafeBytes(of: &ty) { tiffData.append(contentsOf: $0) }
            withUnsafeBytes(of: &cnt) { tiffData.append(contentsOf: $0) }
            withUnsafeBytes(of: &v) { tiffData.append(contentsOf: $0) }
        }
        var nextZero: UInt32 = 0
        withUnsafeBytes(of: &nextZero) { tiffData.append(contentsOf: $0) }
        try tiffData.write(to: tifURL)

        let decodedTif32 = try MaskReader.read(url: tifURL, expectedWidth: w, expectedHeight: h)
        #expect(decodedTif32.sourceFormat == "tiff32")
        #expect(decodedTif32.uniqueCellCount == 3)
        #expect(decodedTif32.maxLabelID == 120_000)
        #expect(decodedTif32.label(x: 2, y: 1) == 70_001)
    }

    @Test func spatialPointGPULayoutAndFGPTS001BinaryRoundTrip() throws {
        // Frozen 32-byte wire layout check (MUST match Python np.dtype and Metal SpatialPointGPU bit-for-bit!)
        #expect(MemoryLayout<SpatialPointGPU>.size == 32)
        #expect(MemoryLayout<SpatialPointGPU>.stride == 32)
        #expect(MemoryLayout<SpatialPointGPU>.alignment == 4)
        #expect(MemoryLayout<SpatialPointGPU>.offset(of: \SpatialPointGPU.x) == 0)
        #expect(MemoryLayout<SpatialPointGPU>.offset(of: \SpatialPointGPU.y) == 4)
        #expect(MemoryLayout<SpatialPointGPU>.offset(of: \SpatialPointGPU.z) == 8)
        #expect(MemoryLayout<SpatialPointGPU>.offset(of: \SpatialPointGPU.geneId) == 12)
        #expect(MemoryLayout<SpatialPointGPU>.offset(of: \SpatialPointGPU.qv100) == 14)
        #expect(MemoryLayout<SpatialPointGPU>.offset(of: \SpatialPointGPU.cellA) == 16)
        #expect(MemoryLayout<SpatialPointGPU>.offset(of: \SpatialPointGPU.cellB) == 20)
        #expect(MemoryLayout<SpatialPointGPU>.offset(of: \SpatialPointGPU.stability1000) == 24)
        #expect(MemoryLayout<SpatialPointGPU>.offset(of: \SpatialPointGPU.flags) == 26)
        #expect(MemoryLayout<SpatialPointGPU>.offset(of: \SpatialPointGPU.reserved) == 28)

        let pts: [SpatialPointGPU] = [
            SpatialPointGPU(
                x: 123.5, y: 456.25, z: 3.75,
                geneId: 7, qv100: 3850,
                cellA: 70_001, cellB: 70_002,
                stability1000: 420,
                flags: SpatialPointGPU.flagReassigned | SpatialPointGPU.flagVerticalZConflict,
                reserved: 0
            ),
            SpatialPointGPU(
                x: 10.0, y: 20.0, z: 1.0,
                geneId: 42, qv100: 4000,
                cellA: 85_000, cellB: 85_000,
                stability1000: 990,
                flags: SpatialPointGPU.flagOverlapsNucleus,
                reserved: 0
            ),
        ]
        let encoded = SpatialMappedPoints.encode(pts)
        #expect(encoded.count == 32 + pts.count * 32)
        // Verify exact 32-byte header bytes: "FGPTS001" + version=1 + record_size=32 + point_count=2 + 8B zero
        #expect(String(decoding: encoded.prefix(8), as: UTF8.self) == "FGPTS001")
        encoded.withUnsafeBytes { raw in
            #expect(UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 8, as: UInt32.self)) == 1)
            #expect(UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 12, as: UInt32.self)) == 32)
            #expect(UInt64(littleEndian: raw.loadUnaligned(fromByteOffset: 16, as: UInt64.self)) == 2)
            #expect(UInt64(littleEndian: raw.loadUnaligned(fromByteOffset: 24, as: UInt64.self)) == 0)
        }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fg-pts-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let ptsURL = dir.appendingPathComponent("points.fgpts")
        try encoded.write(to: ptsURL)

        let mapped = try SpatialCompanionLoader.loadMappedPoints(at: ptsURL)
        #expect(mapped.pointCount == 2)
        #expect(mapped.point(at: 0) == pts[0])
        #expect(mapped.point(at: 1) == pts[1])
        let rawCount = mapped.withRawPointBytes { $0.count }
        #expect(rawCount == 64)
    }

    @Test func spatialBundleLoaderAndAdjudicationsRoundTrip() throws {
        let bundleDir = FileManager.default.temporaryDirectory.appendingPathComponent("synthetic_study.fgspatial", isDirectory: true)
        try? FileManager.default.removeItem(at: bundleDir)
        try FileManager.default.createDirectory(at: bundleDir.appendingPathComponent("masks", isDirectory: true), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: bundleDir.appendingPathComponent("transcripts", isDirectory: true), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: bundleDir) }

        let w = 32, h = 24
        // Write dual UInt32 masks with >70,000 IDs
        var mA = [UInt32](repeating: 0, count: w * h)
        var mB = [UInt32](repeating: 0, count: w * h)
        for y in 4..<12 {
            for x in 4..<12 {
                mA[y * w + x] = 70_001
                mB[y * w + x] = (x < 9) ? 70_001 : 70_002
            }
        }
        func writeU32(_ arr: [UInt32], to url: URL) throws {
            var d = Data(count: arr.count * 4)
            d.withUnsafeMutableBytes { raw in
                for (i, v) in arr.enumerated() { raw.storeBytes(of: v.littleEndian, toByteOffset: i * 4, as: UInt32.self) }
            }
            try d.write(to: url)
        }
        try writeU32(mA, to: bundleDir.appendingPathComponent("masks/mask_a.u32bin"))
        try writeU32(mB, to: bundleDir.appendingPathComponent("masks/mask_b.u32bin"))

        // Write float32 registration error map (4x3 grid)
        let errGrid: [Float] = [0.1, 0.2, 0.4, 0.8, 0.3, 0.6, 1.2, 2.0, 0.2, 0.5, 1.0, 1.5]
        var errData = Data(count: errGrid.count * 4)
        errData.withUnsafeMutableBytes { raw in
            for (i, v) in errGrid.enumerated() { raw.storeBytes(of: v.bitPattern.littleEndian, toByteOffset: i * 4, as: UInt32.self) }
        }
        try errData.write(to: bundleDir.appendingPathComponent("registration_error_um.f32bin"))

        let regJSON = """
        {
          "method": "affine_bspline",
          "error_map_path": "registration_error_um.f32bin",
          "error_map_width": 4,
          "error_map_height": 3,
          "median_error_um": 0.55,
          "p95_error_um": 1.85,
          "matched_nuclei": 120,
          "unmatched_nuclei": 5,
          "ambiguous_nuclei": 3,
          "unresolved_fraction": 0.02,
          "landmarks": [{"id": "L1", "x_px": 10.0, "y_px": 8.0, "residual_um": 0.42, "status": "matched"}]
        }
        """
        try Data(regJSON.utf8).write(to: bundleDir.appendingPathComponent("registration.json"))

        let diffJSON = """
        {
          "mask_a_id": "vendor",
          "mask_b_id": "cellpose",
          "total_transcripts": 100,
          "reassigned_transcripts": 18,
          "reassigned_fraction": 0.18,
          "matched_1to1": 40,
          "split_count": 3,
          "merge_count": 2,
          "mean_stability": 0.84
        }
        """
        try Data(diffJSON.utf8).write(to: bundleDir.appendingPathComponent("masks/mask_diff_summary.json"))

        // Test wrapper {genes: [...]} format with snake_case keys
        let genesJSON = """
        {"genes": [
          {"id": 0, "name": "SYN_GENE_A", "total_count": 60, "color_hex": 16724787},
          {"id": 1, "name": "SYN_GENE_B", "total_count": 40, "color_hex": 2418940}
        ]}
        """
        try Data(genesJSON.utf8).write(to: bundleDir.appendingPathComponent("transcripts/genes.json"))

        let samplePts = [
            SpatialPointGPU(x: 8, y: 8, z: 1.5, geneId: 0, qv100: 3500, cellA: 70_001, cellB: 70_002, stability1000: 450, flags: SpatialPointGPU.flagReassigned),
            SpatialPointGPU(x: 6, y: 6, z: 0.5, geneId: 1, qv100: 4000, cellA: 70_001, cellB: 70_001, stability1000: 980, flags: SpatialPointGPU.flagOverlapsNucleus),
        ]
        try SpatialMappedPoints.encode(samplePts).write(to: bundleDir.appendingPathComponent("transcripts/points.fgpts"))

        let roisJSON = """
        [
          {"id": "roi_01", "rank": 1, "bbox_px": [2, 2, 14, 14], "u_score": 0.912, "ambiguity": 0.78, "reason": "High boundary disagreement", "status": "pending"}
        ]
        """
        try Data(roisJSON.utf8).write(to: bundleDir.appendingPathComponent("priority_rois.json"))

        let manifestJSON = """
        {
          "schema": "fieldglass-spatial/v1",
          "study_name": "Synthetic Validation Study",
          "width_px": \(w),
          "height_px": \(h),
          "pixel_size_um": 0.2125,
          "z_step_um": 0.5,
          "registration_path": "registration.json",
          "masks": [
            {"id": "vendor", "label": "Vendor Mask", "tool": "xoa", "path": "masks/mask_a.u32bin", "format": "u32bin", "width": \(w), "height": \(h), "cell_count": 1},
            {"id": "cellpose", "label": "Confocal Cellpose", "tool": "cellpose", "path": "masks/mask_b.u32bin", "format": "u32bin", "width": \(w), "height": \(h), "cell_count": 2}
          ],
          "default_mask_a": "vendor",
          "default_mask_b": "cellpose",
          "mask_diff_path": "masks/mask_diff_summary.json",
          "genes_path": "transcripts/genes.json",
          "points_path": "transcripts/points.fgpts",
          "point_count": 2,
          "priority_rois_path": "priority_rois.json",
          "adjudications_path": "adjudications.jsonl"
        }
        """
        try Data(manifestJSON.utf8).write(to: bundleDir.appendingPathComponent("manifest.json"))

        #expect(SpatialCompanionLoader.isSpatialBundle(bundleDir))
        let bundle = try SpatialCompanionLoader.loadBundle(at: bundleDir)
        #expect(bundle.manifest.studyName == "Synthetic Validation Study")
        #expect(bundle.maskA?.maxLabelID == 70_001)
        #expect(bundle.maskB?.uniqueCellCount == 2)
        #expect(bundle.maskB?.label(x: 10, y: 6) == 70_002)
        #expect(bundle.errorMap?.width == 4 && bundle.errorMap?.height == 3)
        #expect((bundle.errorMap?.maxErrorUm ?? 0) >= 1.99)
        #expect(bundle.genes.count == 2 && bundle.genes[0].name == "SYN_GENE_A")
        #expect(bundle.points?.pointCount == 2)
        #expect(bundle.priorityROIs.count == 1 && bundle.priorityROIs[0].rank == 1)

        // Atomic append-only adjudications.jsonl covering all 6 frozen verdicts
        for verdict in SpatialAdjudicationVerdict.allCases {
            let rec = SpatialAdjudicationRecord(roiId: "roi_01", cellIdA: 70_001, cellIdB: 70_002, xPx: 8, yPx: 8, verdict: verdict, note: "test \(verdict.rawValue)")
            try SpatialCompanionLoader.appendAdjudication(rec, to: bundle.adjudicationsURL)
        }
        let loadedAdj = try SpatialCompanionLoader.loadAdjudications(from: bundle.adjudicationsURL)
        #expect(loadedAdj.count == SpatialAdjudicationVerdict.allCases.count)
        #expect(loadedAdj.map(\.verdict) == SpatialAdjudicationVerdict.allCases)

        // Stage list CSV & JSON export
        let csv = SpatialCompanionLoader.exportStageListCSV(rois: bundle.priorityROIs, adjudications: loadedAdj, pixelSizeUm: 0.2125)
        #expect(csv.contains("roi_01") && csv.contains("unresolved"))
        let jsonOut = try SpatialCompanionLoader.exportStageListJSON(rois: bundle.priorityROIs, adjudications: loadedAdj, studyName: bundle.manifest.studyName, pixelSizeUm: 0.2125)
        #expect(!jsonOut.isEmpty)
    }

    @Test func bigWarpCSV2DAnd3DRoundTripAndAffineResidual() throws {
        // 1. Exact Fiji BigWarp 2D CSV format (no header, quoted name & boolean, blank lines + unquoted fallback)
        let csv2D = """
        "Pt-0","true",100.0,100.0,112.5,91.75
        "Pt-1","true",300.0,100.0,278.48,218.23
        "Pt-2","true",100.0,300.0,-13.98,257.73
        "Pt-3","true",300.0,300.0,152.0,384.21

        Pt-4,false,50.0,50.0,999.0,999.0
        """
        let parsed2D = BigWarpCSV.parse(csv2D)
        #expect(parsed2D.count == 5)
        #expect(parsed2D[0].name == "Pt-0" && parsed2D[0].active && !parsed2D[0].is3D)
        #expect(parsed2D[4].name == "Pt-4" && !parsed2D[4].active)

        let serialized2D = BigWarpCSV.serialize(parsed2D)
        #expect(serialized2D.contains("\"Pt-0\",\"true\",100.0,100.0,112.5,91.75"))
        #expect(serialized2D.contains("\"Pt-4\",\"false\",50.0,50.0,999.0,999.0"))
        let reparsed2D = BigWarpCSV.parse(serialized2D)
        #expect(reparsed2D.count == parsed2D.count)
        for (a, b) in zip(parsed2D, reparsed2D) {
            #expect(a.name == b.name && a.active == b.active && !b.is3D)
            #expect(abs(a.movingX - b.movingX) < 1e-9 && abs(a.movingY - b.movingY) < 1e-9)
            #expect(abs(a.fixedX - b.fixedX) < 1e-9 && abs(a.fixedY - b.fixedY) < 1e-9)
        }

        // 2. Exact Fiji BigWarp 3D (8-col) CSV round-trip
        let landmarks3D = [
            BigWarpLandmark(name: "Pt-0", active: true, movingX: 10.5, movingY: 20.25, movingZ: 3.5, fixedX: 12.0, fixedY: 22.0, fixedZ: 4.25, is3D: true),
            BigWarpLandmark(name: "Pt-1", active: false, movingX: 40.0, movingY: 80.0, movingZ: 7.0, fixedX: 41.5, fixedY: 79.25, fixedZ: 8.1, is3D: true),
        ]
        let csv3D = BigWarpCSV.serialize(landmarks3D)
        let reparsed3D = BigWarpCSV.parse(csv3D)
        #expect(reparsed3D.count == 2)
        #expect(reparsed3D[0].is3D && abs((reparsed3D[0].movingZ ?? 0) - 3.5) < 1e-9 && abs((reparsed3D[0].fixedZ ?? 0) - 4.25) < 1e-9)
        #expect(reparsed3D[1].is3D && !reparsed3D[1].active && abs((reparsed3D[1].fixedZ ?? 0) - 8.1) < 1e-9)

        // 3. Synthetic 2D affine least-squares recovery (37° rotation, 1.05x scale, (+12.5, -8.25) translation)
        let theta = 37.0 * Double.pi / 180.0
        let scale = 1.05
        let a = scale * cos(theta)
        let b = -scale * sin(theta)
        let c = scale * sin(theta)
        let d = scale * cos(theta)
        let tx = 12.5
        let ty = -8.25
        let srcPts: [(Double, Double)] = [(20, 30), (220, 40), (35, 240), (240, 230), (130, 120)]
        var syntheticLMs: [BigWarpLandmark] = srcPts.enumerated().map { idx, pt in
            let jitter = idx == 4 ? 0.5 : 0.0
            let fx = a * pt.0 + b * pt.1 + tx + jitter
            let fy = c * pt.0 + d * pt.1 + ty
            return BigWarpLandmark(name: "Pt-\(idx)", active: true, movingX: pt.0, movingY: pt.1, fixedX: fx, fixedY: fy)
        }
        // Add an extreme inactive outlier to verify inactive landmarks are excluded from the fit.
        syntheticLMs.append(BigWarpLandmark(name: "Outlier", active: false, movingX: 50, movingY: 50, fixedX: 5000, fixedY: -4000))

        let fit = BigWarpCSV.fitAffine2D(landmarks: syntheticLMs, pixelSizeUm: 0.2125)
        #expect(fit != nil)
        if let fit {
            #expect(fit.activeCount == 5)
            #expect(fit.residualsPx.count == 5 && fit.residualsUm.count == 5)
            #expect(abs(fit.rotationDeg - 37.0) < 0.25)
            #expect(abs(fit.scaleX - 1.05) < 0.01 && abs(fit.scaleY - 1.05) < 0.01)
            #expect(fit.medianResidualUm < 0.2 && fit.p95ResidualUm < 0.25)
            #expect((fit.residualUmByID[syntheticLMs[5].id] ?? 0) > 500.0)
        }
        // Fewer than 3 active landmarks returns nil cleanly.
        #expect(BigWarpCSV.fitAffine2D(landmarks: Array(syntheticLMs.prefix(2)), pixelSizeUm: 0.2125) == nil)

        // 4. Verify SpatialManualNudge inverse matrix math (translation + flip + scale + rotation)
        let nudge = SpatialManualNudge(dxPx: 8.0, dyPx: -4.0, dthetaDeg: 0.0, dscale: 1.0, flipX: false, flipY: false)
        let rows = nudge.inverseMatrixRows(imageWidth: 512, imageHeight: 512)
        let sx = rows.0.x * 108.0 + rows.0.y * 96.0 + rows.0.z
        let sy = rows.1.x * 108.0 + rows.1.y * 96.0 + rows.1.z
        #expect(abs(sx - 100.0) < 1e-4 && abs(sy - 100.0) < 1e-4)
    }

    @Test func spatialMultiChannelManifestAndZAlignmentParsing() throws {
        let tmp = try TempDir()
        defer { tmp.close() }
        let bundleDir = tmp.url.appendingPathComponent("synthetic_multichannel.fgspatial", isDirectory: true)
        try FileManager.default.createDirectory(at: bundleDir.appendingPathComponent("images", isDirectory: true), withIntermediateDirectories: true)

        let w = 16, h = 16
        let primaryPixels = [UInt16](repeating: 2_500, count: w * h)
        let primaryTIFF = TIFFBytes.grayscale(width: w, height: h, samples: primaryPixels).data
        try primaryTIFF.write(to: bundleDir.appendingPathComponent("images/primary.tif"))

        // 4-channel contiguous ImageJ 16-bit partner TIFF (405 / 488 / 561 / 637)
        let ijDesc = "ImageJ=1.54\nimages=4\nchannels=4\nslices=1\nframes=1\n"
        var partnerData = TIFFBytes.grayscale(
            width: w, height: h, samples: [UInt16](repeating: 4_000, count: w * h), description: ijDesc
        ).data
        for ch in 1..<4 {
            let val = UInt16(5_000 + ch * 2_000)
            for _ in 0..<(w * h) {
                partnerData.append(UInt8(val & 0xFF))
                partnerData.append(UInt8(val >> 8))
            }
        }
        try partnerData.write(to: bundleDir.appendingPathComponent("images/partner.tif"))

        let bwCSV = """
        "Pt-0","true",1.0,2.0,1.5,2.5
        "Pt-1","true",12.0,2.0,12.5,2.5
        "Pt-2","true",2.0,13.0,2.5,13.5
        "Pt-3","true",13.0,13.0,13.5,13.5
        """
        try Data(bwCSV.utf8).write(to: bundleDir.appendingPathComponent("bigwarp_landmarks.csv"))

        let regJSON = """
        {
          "registration_method": "sift_ransac_affine_tps",
          "median_error_um": 0.42,
          "p95_error_um": 0.91,
          "detected_rotation_deg": 37.5,
          "detected_flip_x": true,
          "detected_flip_y": false,
          "detected_scale_ratio": 1.0572,
          "whole_slide_bbox_px": [1200, 2400, 2048, 2048],
          "bigwarp_landmarks_path": "bigwarp_landmarks.csv",
          "z_alignment": {
            "z_offset_um": -1.75,
            "z_tilt_x": 0.0012,
            "z_tilt_y": -0.0008,
            "z_correlation": 0.91,
            "moving_z_step_um": 0.30,
            "fixed_z_step_um": 0.75
          },
          "manual_nudge": {
            "dx_px": 2.5,
            "dy_px": -1.5,
            "dtheta_deg": 0.75,
            "dscale": 1.01,
            "flip_x": false,
            "flip_y": true
          }
        }
        """
        try Data(regJSON.utf8).write(to: bundleDir.appendingPathComponent("registration.json"))

        let manifestJSON = """
        {
          "schema": "fieldglass-spatial/v1",
          "study_name": "Synthetic 4ch Confocal on Spatial",
          "width_px": \(w),
          "height_px": \(h),
          "pixel_size_um": 0.2125,
          "primary_image": "images/primary.tif",
          "partner_image": "images/partner.tif",
          "primary_label": "Widefield DAPI",
          "partner_label": "Confocal 4ch",
          "primary_wavelengths_nm": [405],
          "partner_channels": ["405 DAPI", "488 MarkerA", "561 MarkerB", "637 MarkerC"],
          "partner_wavelengths_nm": [405, 488, 561, 637],
          "partner_dapi_channel": 0,
          "bigwarp_landmarks_path": "bigwarp_landmarks.csv",
          "registration_path": "registration.json"
        }
        """
        try Data(manifestJSON.utf8).write(to: bundleDir.appendingPathComponent("manifest.json"))

        let loaded = try SpatialCompanionLoader.loadBundle(at: bundleDir)
        #expect(loaded.manifest.partnerWavelengthsNm == [405, 488, 561, 637])
        #expect(loaded.manifest.partnerDapiChannel == 0)
        #expect(loaded.manifest.primaryWavelengthsNm == [405])
        #expect(loaded.manifest.bigwarpLandmarksPath == "bigwarp_landmarks.csv")
        #expect(loaded.bigWarpLandmarks.count == 4)

        let reg = try #require(loaded.registration)
        #expect(reg.effectiveMethod == "sift_ransac_affine_tps")
        #expect(abs((reg.detectedRotationDeg ?? 0) - 37.5) < 1e-6)
        #expect(reg.detectedFlipX == true && reg.detectedFlipY == false)
        #expect(abs((reg.detectedScaleRatio ?? 0) - 1.0572) < 1e-6)
        #expect(reg.wholeSlideBboxPx == [1200, 2400, 2048, 2048])

        let z = try #require(reg.zAlignment)
        #expect(abs(z.zOffsetUm - (-1.75)) < 1e-6)
        #expect(abs(z.zTiltX - 0.0012) < 1e-6 && abs(z.zTiltY - (-0.0008)) < 1e-6)
        #expect(abs(z.zCorrelation - 0.91) < 1e-6)
        #expect(abs((z.movingZStepUm ?? 0) - 0.30) < 1e-6 && abs((z.fixedZStepUm ?? 0) - 0.75) < 1e-6)

        let nudge = try #require(reg.manualNudge)
        #expect(abs(nudge.dxPx - 2.5) < 1e-6 && abs(nudge.dyPx - (-1.5)) < 1e-6 && nudge.flipY)

        // Multi-channel partner loading preserves all 4 channels, fluorophore tints, and calibration
        let primaryBundle = try SpatialCompanionLoader.loadPrimaryChannels(at: try #require(loaded.primaryImageURL), manifest: loaded.manifest)
        #expect(primaryBundle.hasValidCalibration && abs((primaryBundle.physicalSizeXUm ?? 0) - 0.2125) < 1e-6)
        #expect(primaryBundle.channels[0].display.tint == .blue)

        let partnerBundle = try SpatialCompanionLoader.loadPartnerChannels(at: try #require(loaded.partnerImageURL), manifest: loaded.manifest)
        #expect(partnerBundle.channels.count == 4)
        #expect(partnerBundle.channels.map(\.wavelengthNm) == [405, 488, 561, 637])
        #expect(partnerBundle.channels[0].display.tint == .blue)
        #expect(partnerBundle.channels[1].display.tint == .green)
        #expect(partnerBundle.channels[2].display.tint == .orange)
        #expect(partnerBundle.channels[3].display.tint == .magenta)

        // Saving updated manual_nudge preserves all existing registration.json fields
        let updatedNudge = SpatialManualNudge(dxPx: 8.0, dyPx: -3.0, dthetaDeg: 3.0, dscale: 1.0, flipX: false, flipY: false)
        try SpatialCompanionLoader.saveManualNudge(updatedNudge, toRegistrationURL: loaded.registrationURL)
        let reloaded = try SpatialCompanionLoader.loadBundle(at: bundleDir)
        #expect(reloaded.registration?.manualNudge == updatedNudge)
        #expect(reloaded.registration?.zAlignment == z)
        #expect(reloaded.registration?.detectedRotationDeg == 37.5)
    }

    @Test func smartCrossModalityPaletteHasZeroCollisionsAcrossEightChannels() {
        #expect(ChannelTint.presets.count == 12)
        let res = ChannelTint.smartCrossModalityPalettes(
            primaryLabels: ["DAPI", "Membrane", "18S", "Stroma"],
            primaryWavelengths: [405, 488, 561, 637],
            partnerLabels: ["405 DAPI", "488 MarkerA", "561 MarkerB", "637 MarkerC"],
            partnerWavelengths: [405, 488, 561, 637]
        )
        #expect(res.primary.count == 4 && res.partner.count == 4)
        #expect(res.primary[0] == .blue)
        #expect(res.partner[0] == .cyan)
        let all = res.primary + res.partner
        #expect(Set(all).count == 8)
    }
}

// MARK: - Multimodal Scale, Fiji Interop, Native Analysis & Universal Format Suites

@Suite("MultimodalFijiAndUniversalFormats")
struct MultimodalFijiAndUniversalFormatsTests {

    private func tempDir(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fg-mm-\(name)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func cachedSmartWindowAndBlockMeanDownsamplePreserveCalibration() {
        let w = 256, h = 256
        var pixels = [UInt16](repeating: 450, count: w * h)
        for y in 40..<120 {
            for x in 50..<130 { pixels[y * w + x] = 14_000 }
        }
        let stats = HistogramMath.computeStats(pixels: pixels)
        #expect(stats.hasPrecomputedSmartWindow)
        #expect(stats.smartWhite > stats.smartBlack)
        let smart = HistogramMath.smartFluorescenceWindow(pixels: pixels, stats: stats)
        #expect(smart.black == stats.smartBlack && smart.white == stats.smartWhite)

        let meta = TIFFMetadata(
            width: w, height: h, bitsPerSample: 16, samplesPerPixel: 1,
            compression: 1, photometricInterpretation: 1, isBigEndian: false,
            ifdOffset: 0, imageDescription: nil, physicalSizeXUm: 0.2125, physicalSizeYUm: 0.2125
        )
        let plane = TIFFPlane(url: URL(fileURLWithPath: "/tmp/test.tif"), metadata: meta, pixels: pixels)
        let ds = plane.downsampledBlockMean(factor: 2)
        #expect(ds.width == 128 && ds.height == 128)
        #expect(abs((ds.metadata.physicalSizeXUm ?? 0) - 0.425) < 1e-6)
        #expect(ds.sample(x: 40, y: 40) == 14_000)
        #expect(ds.sample(x: 5, y: 5) == 450)
    }

    @Test func imageJROIBinaryAndRoiSetZipRoundTripAllShapes() throws {
        let dir = try tempDir("rois")
        defer { try? FileManager.default.removeItem(at: dir) }

        let rectROI = ImageJROI.rectangle(name: "Nucleus_Box", rect: CGRect(x: 12, y: 20, width: 64, height: 48), colorARGB: 0xFF34D399)
        let ovalROI = ImageJROI.oval(name: "Cell_Oval", rect: CGRect(x: 100, y: 80, width: 50, height: 40), colorARGB: 0xFF38BDF8)
        let lineROI = ImageJROI.line(name: "Cross_Line", start: CGPoint(x: 10, y: 15), end: CGPoint(x: 90, y: 75), colorARGB: 0xFFFACC15)
        let polyROI = ImageJROI.polygon(name: "Tissue_Poly", points: [
            CGPoint(x: 20, y: 20), CGPoint(x: 80, y: 25), CGPoint(x: 75, y: 90), CGPoint(x: 15, y: 70),
        ], closed: true, colorARGB: 0xFFF472B6)
        let ptsROI = ImageJROI.multiPoint(name: "Centroids", points: [
            CGPoint(x: 30, y: 40), CGPoint(x: 60, y: 55), CGPoint(x: 95, y: 25),
        ], colorARGB: 0xFFFACC15)

        // Single .roi round-trip
        let singleURL = dir.appendingPathComponent("single.roi")
        try ImageJROICodec.save([rectROI], to: singleURL)
        let decodedSingle = try ImageJROICodec.load(from: singleURL)
        #expect(decodedSingle.count == 1)
        #expect(decodedSingle[0].type == .rect)
        #expect(decodedSingle[0].bounds == rectROI.bounds)
        #expect(decodedSingle[0].strokeColorARGB == rectROI.strokeColorARGB)

        // Full RoiSet.zip round-trip
        let zipURL = dir.appendingPathComponent("RoiSet.zip")
        let all = [rectROI, ovalROI, lineROI, polyROI, ptsROI]
        try ImageJROICodec.save(all, to: zipURL)
        let loaded = try ImageJROICodec.load(from: zipURL)
        #expect(loaded.count == 5)
        #expect(loaded[0].name == "Nucleus_Box" && loaded[0].type == .rect)
        #expect(loaded[1].name == "Cell_Oval" && loaded[1].type == .oval)
        #expect(loaded[2].name == "Cross_Line" && loaded[2].type == .line)
        #expect(loaded[3].name == "Tissue_Poly" && loaded[3].type == .polygon && loaded[3].points.count == 4)
        #expect(loaded[4].name == "Centroids" && loaded[4].type == .point && loaded[4].points.count == 3)
    }

    @Test func fijiLUTBinaryNIHAndASCIIParsing() {
        // 768-byte binary ImageJ LUT (256 R + 256 G + 256 B)
        var bin768 = Data(count: 768)
        for i in 0..<256 {
            bin768[i] = UInt8(i)
            bin768[256 + i] = UInt8(255 - i)
            bin768[512 + i] = 128
        }
        let lut = FijiLUTLibrary.parse(data: bin768, name: "SyntheticRamp")
        #expect(lut != nil)
        let c0 = lut!.sample(0.0)
        let c1 = lut!.sample(1.0)
        #expect(abs(c0.x - 0.0) < 0.01 && abs(c0.y - 1.0) < 0.01 && abs(c0.z - 0.5) < 0.02)
        #expect(abs(c1.x - 1.0) < 0.01 && abs(c1.y - 0.0) < 0.01)

        // 800-byte NIH LUT (32-byte header + 768 bytes)
        var bin800 = Data(count: 32)
        bin800.append(bin768)
        #expect(FijiLUTLibrary.parse(data: bin800, name: "NIH") != nil)

        // ASCII 4-column LUT
        let ascii = Data("0 0 0 255\n1 255 128 0\n".utf8)
        let aLut = FijiLUTLibrary.parse(data: ascii, name: "AsciiRamp")
        #expect(aLut != nil)
        #expect(aLut!.sample(0).z > 0.95 && aLut!.sample(1).x > 0.95)
    }

    @Test func roiMeasurementEngineExactStatsAndTSV() {
        let w = 64, h = 64
        var ch0 = [UInt16](repeating: 100, count: w * h)
        var ch1 = [UInt16](repeating: 200, count: w * h)
        for y in 10..<20 {
            for x in 10..<20 {
                ch0[y * w + x] = 1000
                ch1[y * w + x] = 4000
            }
        }
        let meta = TIFFMetadata(
            width: w, height: h, bitsPerSample: 16, samplesPerPixel: 1,
            compression: 1, photometricInterpretation: 1, isBigEndian: false,
            ifdOffset: 0, imageDescription: nil, physicalSizeXUm: 0.5, physicalSizeYUm: 0.5
        )
        let url = URL(fileURLWithPath: "/tmp/measure.tif")
        let c0 = LoadedChannel(index: 0, label: "405 nm", wavelengthNm: 405, plane: TIFFPlane(url: url, metadata: meta, pixels: ch0),
                               stats: HistogramMath.computeStats(pixels: ch0), rawSiblingURL: nil, rawPlane: nil,
                               display: ChannelDisplaySettings(blackPoint: 0, whitePoint: 2000, tint: .blue))
        let c1 = LoadedChannel(index: 1, label: "488 nm", wavelengthNm: 488, plane: TIFFPlane(url: url, metadata: meta, pixels: ch1),
                               stats: HistogramMath.computeStats(pixels: ch1), rawSiblingURL: nil, rawPlane: nil,
                               display: ChannelDisplaySettings(blackPoint: 0, whitePoint: 5000, tint: .green))
        let bundle = ChannelBundle(
            title: "m.tif", sourceDirectory: url.deletingLastPathComponent(), width: w, height: h,
            channels: [c0, c1], isStandardRGB: false, physicalSizeXUm: 0.5, physicalSizeYUm: 0.5,
            fileFormat: "TIFF", isLabelMask: false, maskURL: nil, maskPlane: nil, maskCellCount: 0,
            stackDimensions: nil, sourceURLs: [url]
        )

        let roi = ImageJROI.rectangle(name: "Box10", rect: CGRect(x: 10, y: 10, width: 10, height: 10))
        let results = ROIMeasurementEngine.measure(rois: [roi], in: bundle)
        #expect(results.count == 1)
        let r = results[0]
        #expect(r.pixelCount == 100)
        #expect(abs((r.areaUm2 ?? 0) - 25.0) < 1e-6) // 100 * 0.5 * 0.5
        #expect(abs(r.channels[0].mean - 1000.0) < 1e-6 && r.channels[0].rawIntDen == 100_000.0)
        #expect(abs(r.channels[1].mean - 4000.0) < 1e-6 && abs(r.channels[1].intDen - 100_000.0) < 1e-3)
        let tsv = ROIMeasurementEngine.formatTable(results)
        #expect(tsv.contains("Box10") && tsv.contains("405 nm") && tsv.contains("488 nm"))
    }

    @Test func thresholdEngineAllFiveAutoMethodsAndParticleCounter() {
        let w = 100, h = 100
        var pixels = [UInt16](repeating: 300, count: w * h)
        // Paint 3 disjoint bright spots of size 6x6 = 36 px each
        for (ox, oy) in [(10, 10), (45, 25), (75, 70)] {
            for dy in 0..<6 {
                for dx in 0..<6 { pixels[(oy + dy) * w + (ox + dx)] = 12_000 }
            }
        }
        for method in AutoThresholdMethod.allCases {
            let t = ThresholdEngine.autoThreshold(method: method, pixels: pixels)
            #expect(t > 300 && t < 12_000, "Method \(method.rawValue) produced out-of-band threshold \(t)")
        }
        let meta = TIFFMetadata(
            width: w, height: h, bitsPerSample: 16, samplesPerPixel: 1,
            compression: 1, photometricInterpretation: 1, isBigEndian: false,
            ifdOffset: 0, imageDescription: nil, physicalSizeXUm: 0.25, physicalSizeYUm: 0.25
        )
        let plane = TIFFPlane(url: URL(fileURLWithPath: "/tmp/p.tif"), metadata: meta, pixels: pixels)
        let otsu = ThresholdEngine.autoThreshold(method: .otsu, pixels: pixels)
        let summary = ThresholdEngine.analyzeParticles(plane: plane, lower: otsu, minAreaPx: 4, physicalSizeXUm: 0.25)
        #expect(summary.particleCount == 3)
        #expect(summary.foregroundPixels == 108)
        #expect(abs(summary.areaFractionPercent - 1.08) < 0.01)
    }

    @Test func colocalizationEngineExactPearsonMandersAndICQ() {
        let w = 64, h = 64
        var a = [UInt16](repeating: 50, count: w * h)
        var b = [UInt16](repeating: 50, count: w * h)
        var anti = [UInt16](repeating: 8000, count: w * h)
        for y in 12..<48 {
            for x in 12..<48 {
                let v = UInt16(1000 + ((x + y) * 120))
                a[y * w + x] = v
                b[y * w + x] = v &* 2
                anti[y * w + x] = 100
            }
        }
        let meta = TIFFMetadata(
            width: w, height: h, bitsPerSample: 16, samplesPerPixel: 1,
            compression: 1, photometricInterpretation: 1, isBigEndian: false,
            ifdOffset: 0, imageDescription: nil
        )
        let url = URL(fileURLWithPath: "/tmp/c.tif")
        let pA = TIFFPlane(url: url, metadata: meta, pixels: a)
        let pB = TIFFPlane(url: url, metadata: meta, pixels: b)
        let pAnti = TIFFPlane(url: url, metadata: meta, pixels: anti)

        let pos = ColocalizationEngine.analyze(planeA: pA, labelA: "A", planeB: pB, labelB: "B")
        #expect(pos != nil)
        #expect(pos!.pearsonR > 0.999)
        #expect(pos!.mandersM1 > 0.90 && pos!.mandersM2 > 0.90)
        #expect(pos!.liICQ > 0.45)
        #expect(pos!.cytofluorogram.count == 128 * 128)

        let neg = ColocalizationEngine.analyze(planeA: pA, labelA: "A", planeB: pAnti, labelB: "Anti")
        #expect(neg != nil && neg!.pearsonR < -0.75 && neg!.liICQ < -0.35)
    }

    @Test func zProjectionEngineAllFiveModes() {
        let w = 4, h = 4
        let s0 = [UInt16](repeating: 100, count: 16)
        var s1 = [UInt16](repeating: 200, count: 16); s1[5] = 900
        let s2 = [UInt16](repeating: 300, count: 16)
        let slices = [s0, s1, s2]

        let maxP = ZProjectionEngine.project(slices: slices, width: w, height: h, kind: .max)
        #expect(maxP[0] == 300 && maxP[5] == 900)
        let meanP = ZProjectionEngine.project(slices: slices, width: w, height: h, kind: .mean)
        #expect(meanP[0] == 200 && meanP[5] == 433)
        let sumP = ZProjectionEngine.project(slices: slices, width: w, height: h, kind: .sum)
        #expect(sumP[0] == 600 && sumP[5] == 1300)
        let stdP = ZProjectionEngine.project(slices: slices, width: w, height: h, kind: .stdDev)
        #expect(stdP[0] == 100 && stdP[5] > 400)
        let depthP = ZProjectionEngine.project(slices: slices, width: w, height: h, kind: .depthColor)
        #expect(depthP[5] > 0 && depthP[0] > depthP[5]) // slice 2 > slice 1 in depth color
    }

    @Test func numpyNRRDAndOMEZarrUniversalReadersRoundTrip() throws {
        let dir = try tempDir("formats")
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. NumPy .npy (3, 16, 20) <u2
        let npyURL = dir.appendingPathComponent("stack.npy")
        var npyHeader = "{'descr': '<u2', 'fortran_order': False, 'shape': (3, 16, 20), }"
        while (10 + npyHeader.utf8.count + 1) % 64 != 0 { npyHeader.append(" ") }
        npyHeader.append("\n")
        var npyData = Data([0x93, 0x4E, 0x55, 0x4D, 0x50, 0x59, 0x01, 0x00])
        var hLen = UInt16(npyHeader.utf8.count).littleEndian
        npyData.append(Data(bytes: &hLen, count: 2))
        npyData.append(Data(npyHeader.utf8))
        for c in 0..<3 {
            for i in 0..<(16 * 20) {
                var v = UInt16(500 + c * 2000 + i).littleEndian
                npyData.append(Data(bytes: &v, count: 2))
            }
        }
        try npyData.write(to: npyURL)
        let npyBundle = try ChannelLoader.load(urls: [npyURL])
        #expect(npyBundle.width == 20 && npyBundle.height == 16 && npyBundle.channels.count == 3)
        #expect(npyBundle.channels[1].plane.sample(x: 0, y: 0) == 2500)

        // 2. NRRD .nrrd raw calibrated volume
        let nrrdURL = dir.appendingPathComponent("vol.nrrd")
        let nrrdHdr = "NRRD0004\ntype: uint16\ndimension: 3\nsizes: 16 12 2\nspacings: 0.325 0.325 1.0\nendian: little\nencoding: raw\n\n"
        var nrrdData = Data(nrrdHdr.utf8)
        for p in 0..<2 {
            for i in 0..<(16 * 12) {
                var v = UInt16(1000 + p * 3000 + i).littleEndian
                nrrdData.append(Data(bytes: &v, count: 2))
            }
        }
        try nrrdData.write(to: nrrdURL)
        let nrrdBundle = try ChannelLoader.load(urls: [nrrdURL])
        #expect(nrrdBundle.width == 16 && nrrdBundle.height == 12 && nrrdBundle.channels.count == 2)
        #expect(abs((nrrdBundle.physicalSizeXUm ?? 0) - 0.325) < 1e-6)
        #expect(nrrdBundle.channels[1].plane.sample(x: 0, y: 0) == 4000)

        // 3. Native OME-Zarr / NGFF v0.4 multiscale store (uncompressed chunks + OMERO channel metadata)
        let zarrURL = dir.appendingPathComponent("sample.ome.zarr", isDirectory: true)
        let lvl0 = zarrURL.appendingPathComponent("0", isDirectory: true)
        try FileManager.default.createDirectory(at: lvl0, withIntermediateDirectories: true)
        try Data("{\"zarr_format\": 2}".utf8).write(to: zarrURL.appendingPathComponent(".zgroup"))
        let zattrs = """
        {
          "multiscales": [{
            "version": "0.4",
            "axes": [
              {"name": "c", "type": "channel"},
              {"name": "y", "type": "space", "unit": "micrometer"},
              {"name": "x", "type": "space", "unit": "micrometer"}
            ],
            "datasets": [{
              "path": "0",
              "coordinateTransformations": [{"type": "scale", "scale": [1.0, 0.2125, 0.2125]}]
            }]
          }],
          "omero": {
            "channels": [
              {"label": "DAPI", "color": "3B82F6"},
              {"label": "GFP", "color": "22C55E"}
            ]
          }
        }
        """
        try Data(zattrs.utf8).write(to: zarrURL.appendingPathComponent(".zattrs"))
        let zarray = """
        {"zarr_format":2,"shape":[2,16,16],"chunks":[1,16,16],"dtype":"<u2","compressor":null,"fill_value":0,"order":"C","dimension_separator":"."}
        """
        try Data(zarray.utf8).write(to: lvl0.appendingPathComponent(".zarray"))
        for c in 0..<2 {
            var chunk = Data()
            for i in 0..<(16 * 16) {
                var v = UInt16(800 + c * 5000 + i).littleEndian
                chunk.append(Data(bytes: &v, count: 2))
            }
            try chunk.write(to: lvl0.appendingPathComponent("\(c).0.0"))
        }
        let zarrBundle = try ChannelLoader.load(urls: [zarrURL])
        #expect(zarrBundle.fileFormat == "OME-Zarr")
        #expect(zarrBundle.width == 16 && zarrBundle.height == 16 && zarrBundle.channels.count == 2)
        #expect(zarrBundle.channels[0].label == "DAPI" && zarrBundle.channels[1].label == "GFP")
        #expect(abs((zarrBundle.physicalSizeXUm ?? 0) - 0.2125) < 1e-6)
        #expect(zarrBundle.channels[1].plane.sample(x: 0, y: 0) == 5800)
    }

    @Test func projectSessionAndCustomLUTRecipeRoundTrip() throws {
        let dir = try tempDir("project")
        defer { try? FileManager.default.removeItem(at: dir) }

        let recipe = DisplayRecipe(
            sourceTitle: "sample.tif",
            channels: [
                DisplayRecipeChannel(
                    index: 0, wavelengthNm: 405, label: "DAPI",
                    blackPoint: 100, whitePoint: 12000, gamma: 0.85,
                    tint: .blue, lut: .tint, isVisible: true,
                    customLUTName: "Cyan Hot", customLUTPath: "/tmp/Cyan Hot.lut"
                )
            ]
        )
        let roi = ImageJROI.oval(name: "Nucleus1", rect: CGRect(x: 20, y: 30, width: 40, height: 40))
        let lm = BigWarpLandmark(name: "Pt-0", movingX: 10, movingY: 20, fixedX: 12, fixedY: 21)
        let session = FieldglassProjectSession(
            primaryPaths: ["/tmp/primary.tif"],
            partnerPath: "/tmp/partner.tif",
            primaryRecipe: recipe,
            partnerNudge: SpatialManualNudge(dxPx: 3, dyPx: -2, dthetaDeg: 0.5, dscale: 1.0, flipX: false, flipY: false),
            compareModeRaw: "wipe",
            wipePosition: 0.42,
            managedROIs: [roi],
            bigWarpLandmarks: [lm],
            viewportCenterX: 128, viewportCenterY: 128, viewportScale: 2.0
        )
        let url = dir.appendingPathComponent("study.fgproject")
        try session.save(to: url)
        let loaded = try FieldglassProjectSession.load(from: url)
        #expect(loaded == session)
        #expect(loaded.primaryRecipe?.channels.first?.customLUTName == "Cyan Hot")
        #expect(loaded.managedROIs.count == 1 && loaded.bigWarpLandmarks.count == 1)
    }

    @Test func roiMeasurementIncludesMaskCellsAndSpotCounts() throws {
        let w = 64, h = 64
        var pixels = [UInt16](repeating: 200, count: w * h)
        var maskPixels = [UInt16](repeating: 0, count: w * h)
        // Place two segmented cells inside [10..40, 10..40] and one outside at (55, 55)
        for y in 12..<22 { for x in 12..<22 { maskPixels[y * w + x] = 1; pixels[y * w + x] = 4000 } }
        for y in 26..<36 { for x in 26..<36 { maskPixels[y * w + x] = 2; pixels[y * w + x] = 6000 } }
        for y in 52..<60 { for x in 52..<60 { maskPixels[y * w + x] = 3 } }

        let url = URL(fileURLWithPath: "/tmp/roi_cells_spots.tif")
        let meta = TIFFMetadata(width: w, height: h, bitsPerSample: 16, samplesPerPixel: 1,
                                compression: 1, photometricInterpretation: 1, isBigEndian: false,
                                ifdOffset: 0, imageDescription: nil)
        let plane = TIFFPlane(url: url, metadata: meta, pixels: pixels)
        let maskPlane = TIFFPlane(url: url, metadata: meta, pixels: maskPixels)
        let ch = LoadedChannel(index: 0, label: "488 nm", wavelengthNm: 488, plane: plane,
                               stats: HistogramMath.computeStats(pixels: pixels),
                               rawSiblingURL: nil, rawPlane: nil,
                               display: ChannelDisplaySettings(blackPoint: 0, whitePoint: 65535, tint: .green))
        let bundle = ChannelBundle(title: "test", sourceDirectory: url.deletingLastPathComponent(),
                                   width: w, height: h, channels: [ch], physicalSizeXUm: 0.25, maskPlane: maskPlane, maskCellCount: 3)
        let spots: [SpotiflowSpot] = [
            SpotiflowSpot(id: 1, xPx: 16, yPx: 16, probability: 0.92, wavelengthNm: 488, channelLabel: "488 nm", cellID: 1, peakIntensity: 4000),
            SpotiflowSpot(id: 2, xPx: 30, yPx: 30, probability: 0.85, wavelengthNm: 488, channelLabel: "488 nm", cellID: 2, peakIntensity: 6000),
            SpotiflowSpot(id: 3, xPx: 55, yPx: 55, probability: 0.95, wavelengthNm: 488, channelLabel: "488 nm", cellID: 3, peakIntensity: 1000),
        ]
        let roi = ImageJROI.rectangle(name: "RegionA", rect: CGRect(x: 10, y: 10, width: 30, height: 30))
        let res = ROIMeasurementEngine.measure(rois: [roi], in: bundle, maskPlane: maskPlane, spots: spots)
        #expect(res.count == 1)
        #expect(res[0].cellCount == 2)
        #expect(res[0].spotCount == 2)
        let tsv = ROIMeasurementEngine.formatTable(res, delimiter: "\t")
        #expect(tsv.contains("Mask_Cells\tSpots"))
        #expect(tsv.contains("\t2\t2\n"))
    }

    @Test func cellposeRunnerSpecAndROICrop() throws {
        let w = 256, h = 256
        let url = URL(fileURLWithPath: "/tmp/sample_4ch.tif")
        let meta = TIFFMetadata(width: w, height: h, bitsPerSample: 16, samplesPerPixel: 1,
                                compression: 1, photometricInterpretation: 1, isBigEndian: false,
                                ifdOffset: 0, imageDescription: nil)
        let plane = TIFFPlane(url: url, metadata: meta, pixels: [UInt16](repeating: 100, count: w * h))
        let stats = HistogramMath.computeStats(pixels: plane.pixels)
        let ch0 = LoadedChannel(index: 0, label: "488 GFP", wavelengthNm: 488, plane: plane,
                                stats: stats, rawSiblingURL: nil, rawPlane: nil,
                                display: ChannelDisplaySettings(blackPoint: 0, whitePoint: 65535, tint: .green))
        let ch1 = LoadedChannel(index: 1, label: "405 DAPI", wavelengthNm: 405, plane: plane,
                                stats: stats, rawSiblingURL: nil, rawPlane: nil,
                                display: ChannelDisplaySettings(blackPoint: 0, whitePoint: 65535, tint: .blue))
        let bundle = ChannelBundle(title: "sample", sourceDirectory: url.deletingLastPathComponent(), width: w, height: h, channels: [ch0, ch1])

        #expect(CellposeRunner.defaultNuclearChannelIndex(in: bundle) == 1)
        #expect(CellposeRunner.defaultCytoChannelIndex(in: bundle) == 0)

        let cfg = CellposeRunConfig(modelNameOrPath: "cpsam", primaryChannelIndex: 1, diameterPx: 30, restrictToActiveROI: true)
        let spec = CellposeRunner.buildSpec(bundle: bundle, config: cfg, activeROIRect: CGRect(x: 40, y: 50, width: 120, height: 100))
        #expect(spec.crop == CellposeRunner.CropRegion(x: 40, y: 50, width: 120, height: 100))
        #expect(spec.outputMaskPath.hasSuffix("_mask.tif"))
        let preview = CellposeRunner.shellPreview(python: URL(fileURLWithPath: "/usr/bin/python3"), spec: spec)
        #expect(preview.contains("model=cpsam") && preview.contains("Active_ROI (120x100)"))

        let logCfg = CellposeRunConfig(modelNameOrPath: "cpsam", primaryChannelIndex: 0, intensityScaling: .log)
        let logSpec = CellposeRunner.buildSpec(bundle: bundle, config: logCfg)
        #expect(logSpec.config.intensityScaling == .log)
        #expect(logSpec.channels[0].displayWhite == 65535.0)
        #expect(CellposeRunner.shellPreview(python: nil, spec: logSpec).contains("scale=log"))
    }

    @Test func stitchBorderCropperRemovesEdgeZeroWedgesAndPreservesDeadPixels() {
        let w = 64, h = 64
        // Case 1: Clean image with isolated interior dead pixel -> 0 trim
        var clean = [UInt16](repeating: 400, count: w * h)
        clean[32 * w + 32] = 0
        let cleanRes = StitchBorderCropper.analyze(planes: [clean], width: w, height: h)
        #expect(!cleanRes.hasBlackBorders)
        #expect(cleanRes.cropRect == ExportCropRect(x: 0, y: 0, width: w, height: h))

        // Case 2: Inward-shifted top-left tile leaves a 10x24 zero wedge in top-left + 4px bottom strip
        var shifted = [UInt16](repeating: 500, count: w * h)
        for y in 0..<10 { for x in 0..<24 { shifted[y * w + x] = 0 } }
        for y in (h - 4)..<h { for x in 0..<w { shifted[y * w + x] = 0 } }
        shifted[30 * w + 30] = 0 // interior dead pixel must NOT cause extra cropping
        let res = StitchBorderCropper.analyze(planes: [shifted], width: w, height: h)
        #expect(res.hasBlackBorders)
        // Optimal max-area crop trims top=10 and bottom=4 (keeping full width=64 -> 64*50=3200 > 40*60=2400)
        #expect(res.topTrim == 10 && res.bottomTrim == 4 && res.leftTrim == 0 && res.rightTrim == 0)
        #expect(res.cropRect == ExportCropRect(x: 0, y: 10, width: 64, height: 50))

        // Case 3: Multi-channel where only channel 2 has a 6px right border shift
        var ch2 = [UInt16](repeating: 300, count: w * h)
        for y in 0..<h { for x in (w - 6)..<w { ch2[y * w + x] = 0 } }
        let multi = StitchBorderCropper.analyze(planes: [clean, ch2], width: w, height: h)
        #expect(multi.rightTrim == 6 && multi.cropRect.width == 58 && multi.cropRect.height == 64)
    }

    @Test func thresholdExcludeEdgesAndColocalizationQuadrants() {
        let w = 48, h = 48
        var px = [UInt16](repeating: 100, count: w * h)
        // Object 1 touching top edge (y=0..4, x=10..14)
        for y in 0..<5 { for x in 10..<15 { px[y * w + x] = 8000 } }
        // Object 2 strictly interior (y=20..25, x=20..25)
        for y in 20..<26 { for x in 20..<26 { px[y * w + x] = 9000 } }
        let meta = TIFFMetadata(width: w, height: h, bitsPerSample: 16, samplesPerPixel: 1,
                                compression: 1, photometricInterpretation: 1, isBigEndian: false,
                                ifdOffset: 0, imageDescription: nil)
        let plane = TIFFPlane(url: URL(fileURLWithPath: "/tmp/edge.tif"), metadata: meta, pixels: px)

        let withEdge = ThresholdEngine.analyzeParticles(plane: plane, lower: 3000, minAreaPx: 4, excludeEdges: false)
        let noEdge = ThresholdEngine.analyzeParticles(plane: plane, lower: 3000, minAreaPx: 4, excludeEdges: true)
        #expect(withEdge.particleCount == 2)
        #expect(noEdge.particleCount == 1 && noEdge.excludedEdgeCount == 1)
        #expect(noEdge.particles[0].integratedDensity == Double(36 * 9000))

        // Manual threshold colocalization quadrant breakdown
        var a = [UInt16](repeating: 100, count: w * h)
        var b = [UInt16](repeating: 100, count: w * h)
        for y in 0..<10 { for x in 0..<10 { a[y * w + x] = 5000; b[y * w + x] = 5000 } } // 100 A+B+
        for y in 20..<30 { for x in 0..<5 { a[y * w + x] = 5000 } }                       // 50 A+B-
        for y in 30..<40 { for x in 0..<5 { b[y * w + x] = 5000 } }                       // 50 A-B+
        let pA = TIFFPlane(url: plane.url, metadata: meta, pixels: a)
        let pB = TIFFPlane(url: plane.url, metadata: meta, pixels: b)
        let coloc = ColocalizationEngine.analyze(planeA: pA, labelA: "A", planeB: pB, labelB: "B",
                                                 manualThresholdA: 2000, manualThresholdB: 2000)
        #expect(coloc != nil)
        #expect(coloc!.doublePositivePixels == 100)
        #expect(coloc!.aOnlyPixels == 50 && coloc!.bOnlyPixels == 50)
        #expect(coloc!.doubleNegativePixels == w * h - 200)
        #expect(abs(coloc!.jaccardOverlapPercent - 50.0) < 0.01)
    }

    @Test func raw16BitTIFFSingleChannelVsCompositeAndSoloedModes() throws {
        let dir = try tempDir("fiji_modes")
        defer { try? FileManager.default.removeItem(at: dir) }
        let w = 24, h = 24
        let url = dir.appendingPathComponent("src.tif")
        let meta = TIFFMetadata(width: w, height: h, bitsPerSample: 16, samplesPerPixel: 1,
                                compression: 1, photometricInterpretation: 1, isBigEndian: false,
                                ifdOffset: 0, imageDescription: nil, physicalSizeXUm: 0.25)
        let p0 = TIFFPlane(url: url, metadata: meta, pixels: [UInt16](repeating: 1200, count: w * h))
        let p1 = TIFFPlane(url: url, metadata: meta, pixels: [UInt16](repeating: 2400, count: w * h))
        let ch0 = LoadedChannel(index: 0, label: "488 nm", wavelengthNm: 488, plane: p0,
                                stats: HistogramMath.computeStats(pixels: p0.pixels),
                                rawSiblingURL: nil, rawPlane: nil,
                                display: ChannelDisplaySettings(blackPoint: 200, whitePoint: 4000, tint: .green, isVisible: true))
        let ch1 = LoadedChannel(index: 1, label: "405 nm", wavelengthNm: 405, plane: p1,
                                stats: HistogramMath.computeStats(pixels: p1.pixels),
                                rawSiblingURL: nil, rawPlane: nil,
                                display: ChannelDisplaySettings(blackPoint: 100, whitePoint: 5000, tint: .blue, isVisible: false))
        let bundle = ChannelBundle(title: "test", sourceDirectory: dir, width: w, height: h,
                                   channels: [ch0, ch1], physicalSizeXUm: 0.25)

        // 1. Visible-only crop with 1 channel visible -> single-plane 2D TIFF (NO hyperstack=true, NO mode=composite, HAS min/max)
        let singleURL = dir.appendingPathComponent("single_crop.tif")
        try HeadlessExporter.writeRaw16BitTIFF(bundle: bundle, to: singleURL, preserveAllChannels: false)
        let singleMeta = try TIFFReader.readMetadata(url: singleURL)
        let singleDesc = singleMeta.imageDescription ?? ""
        #expect(singleMeta.totalPages == 1)
        #expect(!singleDesc.contains("hyperstack=true"))
        #expect(!singleDesc.contains("mode=composite"))
        #expect(singleDesc.contains("min=200.0") && singleDesc.contains("max=4000.0"))

        // 2. All channels preserved when only 1 is visible -> mode=color (NOT mode=composite!)
        let soloAllURL = dir.appendingPathComponent("solo_stack.tif")
        try HeadlessExporter.writeRaw16BitTIFF(bundle: bundle, to: soloAllURL, preserveAllChannels: true)
        let soloDesc = (try TIFFReader.readMetadata(url: soloAllURL)).imageDescription ?? ""
        #expect(soloDesc.contains("mode=color") && !soloDesc.contains("mode=composite"))

        // 3. Both channels visible -> mode=composite
        var both = bundle
        both.channels[1].display.isVisible = true
        let compURL = dir.appendingPathComponent("comp_stack.tif")
        try HeadlessExporter.writeRaw16BitTIFF(bundle: both, to: compURL, preserveAllChannels: false)
        let compDesc = (try TIFFReader.readMetadata(url: compURL)).imageDescription ?? ""
        #expect(compDesc.contains("mode=composite"))
    }

    @Test func maskStatsCurationExcludesAndFlagsAndDipsStitchCropArg() {
        let w = 24, h = 24
        var img = [UInt16](repeating: 300, count: w * h)
        var msk = [UInt16](repeating: 0, count: w * h)
        for y in 2..<8 { for x in 2..<8 { msk[y * w + x] = 1; img[y * w + x] = 2000 } }
        for y in 12..<18 { for x in 12..<18 { msk[y * w + x] = 2; img[y * w + x] = 4000 } }
        let url = URL(fileURLWithPath: "/tmp/curation.tif")
        let meta = TIFFMetadata(width: w, height: h, bitsPerSample: 16, samplesPerPixel: 1,
                                compression: 1, photometricInterpretation: 1, isBigEndian: false,
                                ifdOffset: 0, imageDescription: nil)
        let imgPlane = TIFFPlane(url: url, metadata: meta, pixels: img)
        let maskPlane = TIFFPlane(url: url, metadata: meta, pixels: msk)
        let ch = LoadedChannel(index: 0, label: "488 nm", wavelengthNm: 488, plane: imgPlane,
                               stats: HistogramMath.computeStats(pixels: img),
                               rawSiblingURL: nil, rawPlane: nil,
                               display: ChannelDisplaySettings(blackPoint: 0, whitePoint: 65535, tint: .green))
        let bundle = ChannelBundle(title: "cur", sourceDirectory: url.deletingLastPathComponent(), width: w, height: h, channels: [ch])

        let layer = SegmentationMaskLayer(name: "Cells", source: .cellposeSAM, plane: maskPlane, excludedCellIDs: [1], flaggedCellIDs: [2])
        let eff = layer.effectivePlane()
        #expect(eff.pixels[4 * w + 4] == 0 && eff.pixels[14 * w + 14] == 2)
        let stats = MaskStatsEngine.extract(maskPlane: maskPlane, layerName: "Cells", bundle: bundle, excludedIDs: [1], flaggedIDs: [2])
        #expect(stats.objectCount == 1 && stats.objects[0].id == 2 && stats.objects[0].isFlagged)
        let tsv = MaskStatsEngine.formatTable(stats, delimiter: "\t")
        #expect(tsv.contains("Flagged") && tsv.contains("\t1\t"))

        var opts = DIPSCommandOptions()
        opts.stitchCropBlackBorders = true
        let args = DIPSRunner.buildArguments(kind: .stitch, inputURL: url.deletingLastPathComponent(), options: opts)
        #expect(args.contains("--crop-black-borders"))
    }

    @Test func mcpServerJSONRPCEndToEnd() throws {
        let dir = try tempDir("mcp")
        defer { try? FileManager.default.removeItem(at: dir) }

        // Write a 2-channel 16-bit synthetic .npy stack (fastest zero-dependency 2ch scientific test file)
        let npyURL = dir.appendingPathComponent("mcp_2ch.npy")
        var hdr = "{'descr': '<u2', 'fortran_order': False, 'shape': (2, 32, 32), }"
        while (10 + hdr.utf8.count + 1) % 64 != 0 { hdr.append(" ") }
        hdr.append("\n")
        var npy = Data([0x93, 0x4E, 0x55, 0x4D, 0x50, 0x59, 0x01, 0x00])
        var hLen = UInt16(hdr.utf8.count).littleEndian
        npy.append(Data(bytes: &hLen, count: 2))
        npy.append(Data(hdr.utf8))
        for c in 0..<2 {
            for y in 0..<32 {
                for x in 0..<32 {
                    let bright = (x >= 8 && x < 24 && y >= 8 && y < 24)
                    var v = UInt16(bright ? (12000 + c * 3000) : 300).littleEndian
                    npy.append(Data(bytes: &v, count: 2))
                }
            }
        }
        try npy.write(to: npyURL)

        func callRPC(_ req: [String: Any]) throws -> [String: Any] {
            let data = try JSONSerialization.data(withJSONObject: req)
            let resp = try #require(FieldglassMCPServer.handleRequestData(data))
            return try #require(JSONSerialization.jsonObject(with: resp) as? [String: Any])
        }

        // 1. initialize
        let initResp = try callRPC(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": [:]])
        let initRes = try #require(initResp["result"] as? [String: Any])
        #expect(initRes["protocolVersion"] as? String == FieldglassMCPServer.protocolVersion)

        // 2. tools/list
        let listResp = try callRPC(["jsonrpc": "2.0", "id": 2, "method": "tools/list"])
        let tools = try #require((listResp["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        #expect(tools.count == 12)
        let toolNames = Set(tools.compactMap { $0["name"] as? String })
        #expect(toolNames.contains("inspect_image") && toolNames.contains("render_preview") && toolNames.contains("measure_rois"))

        // 3. resources/read
        let resResp = try callRPC(["jsonrpc": "2.0", "id": 3, "method": "resources/read", "params": ["uri": "fieldglass://capabilities"]])
        let contents = try #require((resResp["result"] as? [String: Any])?["contents"] as? [[String: Any]])
        #expect((contents.first?["text"] as? String)?.contains("fieldglass") == true)

        // 4. inspect_image
        let inspResp = try callRPC(["jsonrpc": "2.0", "id": 4, "method": "tools/call",
                                    "params": ["name": "inspect_image", "arguments": ["path": npyURL.path]]])
        let inspResult = try #require(inspResp["result"] as? [String: Any])
        #expect((inspResult["isError"] as? Bool) != true)
        let inspBlocks = try #require(inspResult["content"] as? [[String: Any]])
        #expect((inspBlocks.first?["text"] as? String)?.contains("32") == true)

        // 5. render_preview (verify real base64 PNG image content block!)
        let prevResp = try callRPC(["jsonrpc": "2.0", "id": 5, "method": "tools/call",
                                    "params": ["name": "render_preview", "arguments": ["path": npyURL.path, "inline_image": true]]])
        let prevBlocks = try #require((prevResp["result"] as? [String: Any])?["content"] as? [[String: Any]])
        let imgBlock = try #require(prevBlocks.first { ($0["type"] as? String) == "image" })
        #expect(imgBlock["mimeType"] as? String == "image/png")
        let b64 = try #require(imgBlock["data"] as? String)
        let pngBytes = try #require(Data(base64Encoded: b64))
        #expect(pngBytes.prefix(4) == Data([0x89, 0x50, 0x4E, 0x47])) // %PNG header!

        // 6. measure_rois + threshold_and_particles + colocalization + create_imagej_rois
        let roiZip = dir.appendingPathComponent("mcp_RoiSet.zip")
        let createResp = try callRPC(["jsonrpc": "2.0", "id": 6, "method": "tools/call",
                                      "params": ["name": "create_imagej_rois",
                                                 "arguments": ["output_path": roiZip.path,
                                                               "rois": [["name": "Core", "type": "rect", "x": 8, "y": 8, "width": 16, "height": 16]]]]])
        #expect(((createResp["result"] as? [String: Any])?["isError"] as? Bool) != true)
        #expect(FileManager.default.fileExists(atPath: roiZip.path))

        let measResp = try callRPC(["jsonrpc": "2.0", "id": 7, "method": "tools/call",
                                    "params": ["name": "measure_rois",
                                               "arguments": ["path": npyURL.path, "roi_path": roiZip.path]]])
        let measText = try #require(((measResp["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first?["text"] as? String)
        #expect(measText.contains("12000") && measText.contains("15000"))

        let colocResp = try callRPC(["jsonrpc": "2.0", "id": 8, "method": "tools/call",
                                     "params": ["name": "colocalization",
                                                "arguments": ["path": npyURL.path, "channel_a": 0, "channel_b": 1]]])
        let colocText = try #require(((colocResp["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first?["text"] as? String)
        #expect(colocText.contains("pearsonR"))
    }

    @Test func raw16BitTIFFWritesNativeImageJMetadataAndLUTs() throws {
        let dir = try tempDir("ijmeta-tiff")
        defer { try? FileManager.default.removeItem(at: dir) }

        let w = 64, h = 48
        let srcURL = dir.appendingPathComponent("synthetic_4ch_src.tif")
        let outURL = dir.appendingPathComponent("native_imagej_4ch.tif")
        let meta = TIFFMetadata(
            width: w, height: h, bitsPerSample: 16, samplesPerPixel: 1,
            compression: 1, photometricInterpretation: 1, isBigEndian: false,
            ifdOffset: 0, imageDescription: nil, physicalSizeXUm: 0.212, physicalSizeYUm: 0.212
        )

        let specs: [(label: String, nm: Int, tint: ChannelTint, black: UInt16, white: UInt16, base: UInt16)] = [
            ("405 DAPI", 405, .blue, 100, 4000, 500),
            ("488 GFP", 488, .green, 250, 12000, 1500),
            ("561 TRITC", 561, .orange, 400, 24000, 2500),
            ("637 Cy5", 637, .magenta, 600, 42000, 3500),
        ]

        var expectedPlanes: [[UInt16]] = []
        var channels: [LoadedChannel] = []
        for (idx, s) in specs.enumerated() {
            var px = [UInt16](repeating: 0, count: w * h)
            for y in 0..<h {
                for x in 0..<w {
                    px[y * w + x] = UInt16(clamping: Int(s.base) + x * 17 + y * 31 + idx * 97)
                }
            }
            expectedPlanes.append(px)
            let plane = TIFFPlane(url: srcURL, metadata: meta, pixels: px)
            channels.append(LoadedChannel(
                index: idx, label: s.label, wavelengthNm: s.nm, plane: plane,
                stats: HistogramMath.computeStats(pixels: px),
                rawSiblingURL: nil, rawPlane: nil,
                display: ChannelDisplaySettings(blackPoint: s.black, whitePoint: s.white, tint: s.tint)
            ))
        }

        let bundle = ChannelBundle(
            title: "synthetic_4ch.tif",
            sourceDirectory: dir,
            width: w, height: h,
            channels: channels,
            isStandardRGB: false,
            physicalSizeXUm: 0.212,
            physicalSizeYUm: 0.212,
            fileFormat: "TIFF",
            sourceURLs: [srcURL]
        )

        try HeadlessExporter.writeRaw16BitTIFF(bundle: bundle, to: outURL, showRaw: false, preserveAllChannels: true)
        let data = try Data(contentsOf: outURL)

        func readU16(_ offset: Int) -> UInt16 {
            UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
        }
        func readU32(_ offset: Int) -> UInt32 {
            UInt32(data[offset])
                | (UInt32(data[offset + 1]) << 8)
                | (UInt32(data[offset + 2]) << 16)
                | (UInt32(data[offset + 3]) << 24)
        }

        // Verify classic little-endian TIFF header ("II", 42) and IFD[0] == 8
        #expect(data.count > 16)
        #expect(data[0] == 0x49 && data[1] == 0x49) // "II"
        #expect(readU16(2) == 42)
        let firstIFDOffset = readU32(4)
        #expect(firstIFDOffset == 8)

        // Parse all IFDs by walking the linked list
        struct ParsedTag { let tag: UInt16; let type: UInt16; let count: UInt32; let value: UInt32 }
        var ifds: [[UInt16: ParsedTag]] = []
        var cur = Int(firstIFDOffset)
        while cur != 0 && ifds.count < 16 {
            let entryCount = Int(readU16(cur))
            var map: [UInt16: ParsedTag] = [:]
            for i in 0..<entryCount {
                let off = cur + 2 + i * 12
                let tag = readU16(off)
                let type = readU16(off + 2)
                let cnt = readU32(off + 4)
                let val = readU32(off + 8)
                map[tag] = ParsedTag(tag: tag, type: type, count: cnt, value: val)
            }
            ifds.append(map)
            cur = Int(readU32(cur + 2 + entryCount * 12))
        }

        #expect(ifds.count == 4)

        // ImageDescription (tag 270) present on IFD[0] ONLY
        let descTag = try #require(ifds[0][270])
        let descStart = Int(descTag.value)
        let descEnd = descStart + Int(descTag.count)
        let descStr = String(decoding: data[descStart..<descEnd], as: UTF8.self)
        #expect(descStr.contains("ImageJ="))
        #expect(descStr.contains("channels=4"))
        #expect(descStr.contains("mode=composite"))
        #expect(descStr.contains("unit=um"))
        #expect(ifds[1][270] == nil)
        #expect(ifds[2][270] == nil)
        #expect(ifds[3][270] == nil)

        // IJMetadataByteCounts (50838) & IJMetadata (50839) present on IFD[0] with "IJIJ", "labl", "rang", "luts"
        let ijCountsTag = try #require(ifds[0][50838])
        let ijMetaTag = try #require(ifds[0][50839])
        #expect(ijCountsTag.count == UInt32(1 + 4 + 1 + 4)) // header + 4 labels + 1 rang + 4 luts
        #expect(ifds[1][50838] == nil && ifds[1][50839] == nil)

        let metaOff = Int(ijMetaTag.value)
        #expect(metaOff + 28 <= data.count)
        #expect(readU32(metaOff) == 0x494A494A)      // "IJIJ"
        #expect(readU32(metaOff + 4) == 0x6C61626C)  // "labl"
        #expect(readU32(metaOff + 8) == 4)
        #expect(readU32(metaOff + 12) == 0x72616E67) // "rang"
        #expect(readU32(metaOff + 16) == 1)
        #expect(readU32(metaOff + 20) == 0x6C757473) // "luts"
        #expect(readU32(metaOff + 24) == 4)

        // Reload via ChannelLoader and assert exact 4 channels, dimensions, calibration & uint16 pixel preservation
        let reloaded = try ChannelLoader.load(urls: [outURL])
        #expect(reloaded.channels.count == 4)
        #expect(reloaded.width == w && reloaded.height == h)
        #expect(abs((reloaded.physicalSizeXUm ?? 0) - 0.212) < 1e-4)
        for c in 0..<4 {
            #expect(reloaded.channels[c].plane.pixels == expectedPlanes[c])
        }
    }

    @Test func maskStatsEngineExtractsPerObjectMultiChannelStatsAndLayerMerge() {
        let w = 64, h = 64
        var ch0 = [UInt16](repeating: 100, count: w * h)
        var ch1 = [UInt16](repeating: 200, count: w * h)
        var maskPixels = [UInt16](repeating: 0, count: w * h)

        // Object 1: [4..<14, 4..<14] = 100 px
        for y in 4..<14 {
            for x in 4..<14 {
                maskPixels[y * w + x] = 1
                ch0[y * w + x] = 1000
                ch1[y * w + x] = 2000
            }
        }
        // Object 2: [20..<30, 20..<28] = 80 px
        for y in 20..<28 {
            for x in 20..<30 {
                maskPixels[y * w + x] = 2
                ch0[y * w + x] = 3000
                ch1[y * w + x] = 5000
            }
        }
        // Object 3: [48..<56, 48..<56] = 64 px (outside Rect ROI)
        for y in 48..<56 {
            for x in 48..<56 {
                maskPixels[y * w + x] = 3
                ch0[y * w + x] = 7000
                ch1[y * w + x] = 9000
            }
        }

        let url = URL(fileURLWithPath: "/tmp/mask_stats_test.tif")
        let meta = TIFFMetadata(
            width: w, height: h, bitsPerSample: 16, samplesPerPixel: 1,
            compression: 1, photometricInterpretation: 1, isBigEndian: false,
            ifdOffset: 0, imageDescription: nil, physicalSizeXUm: 0.5, physicalSizeYUm: 0.5
        )
        let c0 = LoadedChannel(
            index: 0, label: "405 nm", wavelengthNm: 405,
            plane: TIFFPlane(url: url, metadata: meta, pixels: ch0),
            stats: HistogramMath.computeStats(pixels: ch0),
            rawSiblingURL: nil, rawPlane: nil,
            display: ChannelDisplaySettings(blackPoint: 0, whitePoint: 10_000, tint: .blue)
        )
        let c1 = LoadedChannel(
            index: 1, label: "488 nm", wavelengthNm: 488,
            plane: TIFFPlane(url: url, metadata: meta, pixels: ch1),
            stats: HistogramMath.computeStats(pixels: ch1),
            rawSiblingURL: nil, rawPlane: nil,
            display: ChannelDisplaySettings(blackPoint: 0, whitePoint: 10_000, tint: .green)
        )
        let baseMask = TIFFPlane(url: url, metadata: meta, pixels: maskPixels)
        let bundle = ChannelBundle(
            title: "mask_stats_test.tif", sourceDirectory: url.deletingLastPathComponent(),
            width: w, height: h, channels: [c0, c1],
            physicalSizeXUm: 0.5, physicalSizeYUm: 0.5,
            maskPlane: baseMask, maskCellCount: 3
        )

        // Full-image extraction
        let full = MaskStatsEngine.extract(maskPlane: baseMask, layerName: "Nuclei", bundle: bundle)
        #expect(full.objectCount == 3)
        #expect(full.totalAreaPx == 244)
        #expect(full.objects.map(\.id) == [1, 2, 3])
        #expect(full.objects.map(\.areaPx) == [100, 80, 64])
        #expect(abs(full.objects[0].channels[0].mean - 1000.0) < 1e-6)
        #expect(abs(full.objects[0].channels[0].intDen - 100_000.0) < 1e-6)
        #expect(abs(full.objects[0].channels[1].mean - 2000.0) < 1e-6)
        #expect(abs(full.objects[1].channels[0].mean - 3000.0) < 1e-6)
        #expect(abs(full.objects[1].channels[1].intDen - 400_000.0) < 1e-6)
        #expect(abs(full.objects[2].channels[1].mean - 9000.0) < 1e-6)
        #expect(abs((full.objects[0].areaUm2 ?? 0) - 25.0) < 1e-6)

        let tsv = MaskStatsEngine.formatTable(full)
        #expect(tsv.contains("Object_ID\tMask_Layer") && tsv.contains("405_nm_Mean") && tsv.contains("Nuclei"))

        // ROI-scoped extraction covering Objects 1 & 2 only
        let roi = ImageJROI.rectangle(name: "UpperLeft", rect: CGRect(x: 0, y: 0, width: 40, height: 40))
        let scoped = MaskStatsEngine.extract(
            maskPlane: baseMask, layerName: "Nuclei", bundle: bundle,
            scopeROIs: [roi], scopeLabel: "ROI: UpperLeft"
        )
        #expect(scoped.objectCount == 2)
        #expect(scoped.objects.map(\.id) == [1, 2])
        #expect(scoped.totalAreaPx == 180)
        #expect(scoped.objects.allSatisfy { $0.roiName == "UpperLeft" })

        // Layer merge offsets incoming label IDs cleanly above base max (3 -> 4, 5) with zero collisions
        var incomingPixels = [UInt16](repeating: 0, count: w * h)
        for y in 40..<46 {
            for x in 4..<10 { incomingPixels[y * w + x] = 1 }
            for x in 14..<20 { incomingPixels[y * w + x] = 2 }
        }
        let incomingMask = TIFFPlane(url: url, metadata: meta, pixels: incomingPixels)
        let merged = SegmentationMaskLayer.merge(base: baseMask, incoming: incomingMask)
        #expect(merged != nil)
        #expect(merged?.objectCount == 5)
        #expect(merged?.plane.sample(x: 6, y: 6) == 1)
        #expect(merged?.plane.sample(x: 24, y: 24) == 2)
        #expect(merged?.plane.sample(x: 50, y: 50) == 3)
        #expect(merged?.plane.sample(x: 6, y: 42) == 4)
        #expect(merged?.plane.sample(x: 16, y: 42) == 5)
    }

    @Test func radialSymmetrySpotCallerDetectsSyntheticSubpixelSpotsAndRSFishRoundTrip() throws {
        let dir = try tempDir("rsfish-spots")
        defer { try? FileManager.default.removeItem(at: dir) }

        let w = 128, h = 128
        let trueCenters: [(x: Double, y: Double)] = [
            (30.35, 40.70),
            (90.20, 35.15),
            (45.80, 95.40),
            (100.10, 100.60),
        ]
        let sigma = 1.5
        let invTwoSig2 = 1.0 / (2.0 * sigma * sigma)
        var pixels = [UInt16](repeating: 400, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                var val = 400.0
                for c in trueCenters {
                    let dx = Double(x) - c.x
                    let dy = Double(y) - c.y
                    let d2 = dx * dx + dy * dy
                    if d2 < 64.0 {
                        val += 24_000.0 * exp(-d2 * invTwoSig2)
                    }
                }
                pixels[y * w + x] = UInt16(clamping: Int(val.rounded()))
            }
        }

        let imgURL = dir.appendingPathComponent("spots_488nm.tif")
        let meta = TIFFMetadata(
            width: w, height: h, bitsPerSample: 16, samplesPerPixel: 1,
            compression: 1, photometricInterpretation: 1, isBigEndian: false,
            ifdOffset: 0, imageDescription: nil, physicalSizeXUm: 0.12, physicalSizeYUm: 0.12
        )
        let plane = TIFFPlane(url: imgURL, metadata: meta, pixels: pixels)
        let ch = LoadedChannel(
            index: 0, label: "488 nm", wavelengthNm: 488, plane: plane,
            stats: HistogramMath.computeStats(pixels: pixels),
            rawSiblingURL: nil, rawPlane: nil,
            display: ChannelDisplaySettings(blackPoint: 0, whitePoint: 30_000, tint: .green)
        )
        let bundle = ChannelBundle(
            title: "spots_488nm.tif", sourceDirectory: dir,
            width: w, height: h, channels: [ch],
            physicalSizeXUm: 0.12, physicalSizeYUm: 0.12, sourceURLs: [imgURL]
        )

        let params = RadialSymmetryParams(
            sigmaSpot: 1.5, sigmaBackground: 2.4, dogThreshold: 0.0,
            snrMultiplier: 5.0, minDistancePx: 3, supportRadiusPx: 2
        )
        let detected = RadialSymmetrySpotCaller.detect(bundle: bundle, channelIndices: [0], params: params)
        #expect(detected.spots.count == 4)

        for truth in trueCenters {
            let bestDist = detected.spots.map { hypot($0.xPx - truth.x, $0.yPx - truth.y) }.min() ?? 999.0
            #expect(bestDist < 0.15, "Spot near (\(truth.x), \(truth.y)) error \(bestDist) px exceeded 0.15 px")
        }

        // Rect ROI scoping keeps only the top-left spot
        let rectScope = ROIScopeGeometry(name: "TopLeft", shape: "rect", x: 15, y: 25, width: 35, height: 35)
        let rectDetected = RadialSymmetrySpotCaller.detect(bundle: bundle, channelIndices: [0], params: params, rois: [rectScope])
        #expect(rectDetected.spots.count == 1)
        #expect(hypot(rectDetected.spots[0].xPx - 30.35, rectDetected.spots[0].yPx - 40.70) < 0.15)

        // Polygon ROI scoping keeps only the two left-side spots
        let polyScope = ROIScopeGeometry(
            name: "LeftHalf", shape: "polygon", x: 10, y: 20, width: 55, height: 95,
            polygon: [[10, 20], [65, 20], [65, 115], [10, 115]]
        )
        let polyDetected = RadialSymmetrySpotCaller.detect(bundle: bundle, channelIndices: [0], params: params, rois: [polyScope])
        #expect(polyDetected.spots.count == 2)

        // Export RS-FISH CSV and round-trip reload via SpotiflowReader.load
        let rsFishURL = dir.appendingPathComponent("spots_488nm_rsfish.csv")
        try RadialSymmetrySpotCaller.exportRSFishCSV(spots: detected.spots, to: rsFishURL)
        let reloadedRS = try #require(SpotiflowReader.load(
            csvURLs: [rsFishURL], sourceDirectory: dir,
            channels: bundle.channels, maskPlane: nil, width: w, height: h
        ))
        #expect(reloadedRS.spots.count == 4)
        #expect(reloadedRS.modelName == "RS-FISH")
        for orig in detected.spots {
            let d = reloadedRS.spots.map { hypot($0.xPx - orig.xPx, $0.yPx - orig.yPx) }.min() ?? 999.0
            #expect(d < 0.001)
        }

        // TrackMate CSV with 3 leading metadata rows (human labels, short labels, units)
        let tmURL = dir.appendingPathComponent("spots_488nm_trackmate.csv")
        let tmCSV = """
        LABEL,ID,TRACK_ID,QUALITY,POSITION_X,POSITION_Y,POSITION_Z,POSITION_T,FRAME
        Label,Spot ID,Track ID,Quality,X,Y,Z,T,Frame
        Label,ID,Track ID,Quality,X,Y,Z,T,Frame
        ,,,(quality),(pixel),(pixel),(pixel),(sec),(frame)
        ID1,1,0,85.2,30.35,40.70,0.0,0.0,0
        ID2,2,0,120.5,90.20,35.15,0.0,0.0,0
        """
        try tmCSV.write(to: tmURL, atomically: true, encoding: .utf8)
        let reloadedTM = try #require(SpotiflowReader.load(
            csvURLs: [tmURL], sourceDirectory: dir,
            channels: bundle.channels, maskPlane: nil, width: w, height: h
        ))
        #expect(reloadedTM.spots.count == 2)
        #expect(reloadedTM.modelName == "TrackMate")
        #expect(abs(reloadedTM.spots[0].xPx - 30.35) < 1e-4 && abs(reloadedTM.spots[0].yPx - 40.70) < 1e-4)
        #expect(abs(reloadedTM.spots[1].xPx - 90.20) < 1e-4 && abs(reloadedTM.spots[1].yPx - 35.15) < 1e-4)

        // Big-FISH / Napari 2D `axis-0,axis-1` CSV (axis-0 = Y, axis-1 = X)
        let bfURL = dir.appendingPathComponent("spots_488nm_bigfish.csv")
        let bfCSV = """
        index,axis-0,axis-1
        0,40.70,30.35
        1,95.40,45.80
        """
        try bfCSV.write(to: bfURL, atomically: true, encoding: .utf8)
        let reloadedBF = try #require(SpotiflowReader.load(
            csvURLs: [bfURL], sourceDirectory: dir,
            channels: bundle.channels, maskPlane: nil, width: w, height: h
        ))
        #expect(reloadedBF.spots.count == 2)
        #expect(abs(reloadedBF.spots[0].xPx - 30.35) < 1e-4 && abs(reloadedBF.spots[0].yPx - 40.70) < 1e-4)
        #expect(abs(reloadedBF.spots[1].xPx - 45.80) < 1e-4 && abs(reloadedBF.spots[1].yPx - 95.40) < 1e-4)
    }

    @Test func projectSessionPackageSaveAndRestoreWithMasksAndROIs() throws {
        let dir = try tempDir("fgproject-pkg")
        defer { try? FileManager.default.removeItem(at: dir) }

        let w = 32, h = 32
        let srcURL = dir.appendingPathComponent("raw_2ch.tif")
        let meta = TIFFMetadata(
            width: w, height: h, bitsPerSample: 16, samplesPerPixel: 1,
            compression: 1, photometricInterpretation: 1, isBigEndian: false,
            ifdOffset: 0, imageDescription: nil, physicalSizeXUm: 0.25, physicalSizeYUm: 0.25
        )
        var p0 = [UInt16](repeating: 300, count: w * h)
        var p1 = [UInt16](repeating: 600, count: w * h)
        var mPx = [UInt16](repeating: 0, count: w * h)
        for y in 6..<16 {
            for x in 6..<16 {
                p0[y * w + x] = 4200
                p1[y * w + x] = 8400
                mPx[y * w + x] = 1
            }
        }

        let c0 = LoadedChannel(
            index: 0, label: "405 DAPI", wavelengthNm: 405,
            plane: TIFFPlane(url: srcURL, metadata: meta, pixels: p0),
            stats: HistogramMath.computeStats(pixels: p0),
            rawSiblingURL: nil, rawPlane: nil,
            display: ChannelDisplaySettings(blackPoint: 100, whitePoint: 6000, tint: .blue)
        )
        let c1 = LoadedChannel(
            index: 1, label: "488 GFP", wavelengthNm: 488,
            plane: TIFFPlane(url: srcURL, metadata: meta, pixels: p1),
            stats: HistogramMath.computeStats(pixels: p1),
            rawSiblingURL: nil, rawPlane: nil,
            display: ChannelDisplaySettings(blackPoint: 200, whitePoint: 12000, tint: .green)
        )
        let bundle = ChannelBundle(
            title: "raw_2ch.tif", sourceDirectory: dir,
            width: w, height: h, channels: [c0, c1],
            physicalSizeXUm: 0.25, physicalSizeYUm: 0.25, sourceURLs: [srcURL]
        )

        let roiRect = ImageJROI.rectangle(name: "CoreBox", rect: CGRect(x: 4, y: 4, width: 16, height: 16), colorARGB: 0xFF34D399)
        let roiPoly = ImageJROI.polygon(
            name: "BorderPoly",
            points: [CGPoint(x: 18, y: 6), CGPoint(x: 28, y: 8), CGPoint(x: 26, y: 24), CGPoint(x: 16, y: 22)],
            closed: true, colorARGB: 0xFF38BDF8
        )
        let maskLayer = SegmentationMaskLayer(
            name: "NucleiSAM", source: .cellposeSAM,
            plane: TIFFPlane(url: dir.appendingPathComponent("nuclei_mask.tif"), metadata: meta, pixels: mPx),
            objectCount: 1, isVisible: true, colorARGB: 0xFF34D399, modelLabel: "cpsam"
        )

        let baseSession = FieldglassProjectSession(
            primaryPaths: [srcURL.path],
            managedROIs: [roiRect, roiPoly],
            activeMaskLayerName: maskLayer.name
        )
        let pkgURL = dir.appendingPathComponent("portable_study.fgproject", isDirectory: true)
        try FieldglassProjectSession.savePackage(
            session: baseSession,
            primaryBundle: bundle,
            partnerBundle: nil,
            maskLayers: [maskLayer],
            embedImageData: true,
            to: pkgURL
        )

        let fm = FileManager.default
        #expect(fm.fileExists(atPath: pkgURL.appendingPathComponent("project.json").path))
        #expect(fm.fileExists(atPath: pkgURL.appendingPathComponent("images/primary.tif").path))
        #expect(fm.fileExists(atPath: pkgURL.appendingPathComponent("rois.zip").path))
        var isMasksDir: ObjCBool = false
        #expect(fm.fileExists(atPath: pkgURL.appendingPathComponent("masks").path, isDirectory: &isMasksDir) && isMasksDir.boolValue)

        let reloaded = try FieldglassProjectSession.load(from: pkgURL)
        let resolvedURLs = reloaded.resolvedPrimaryURLs(projectURL: pkgURL)
        #expect(resolvedURLs.count == 1)
        #expect(resolvedURLs[0].lastPathComponent == "primary.tif")
        #expect(fm.fileExists(atPath: resolvedURLs[0].path))
        #expect(reloaded.managedROIs.count == 2)
        #expect(reloaded.maskLayerRecords?.count == 1)
        if let relMask = reloaded.maskLayerRecords?.first?.relativePath {
            #expect(fm.fileExists(atPath: pkgURL.appendingPathComponent(relMask).path))
        }
        let reloadedImg = try ChannelLoader.load(urls: resolvedURLs)
        #expect(reloadedImg.channels.count == 2 && reloadedImg.width == w && reloadedImg.height == h)
    }

    @Test func timeSeriesAnalyzerLoadsPhotobleachingSidecarAndFormatsTSV() throws {
        let dir = try tempDir("timeseries-bleach")
        defer { try? FileManager.default.removeItem(at: dir) }

        let imgURL = dir.appendingPathComponent("live_movie.tif")
        let sidecarURL = dir.appendingPathComponent("live_movie_photobleaching.json")
        let sidecarJSON = """
        {
          "channels": {
            "488": [1000.0, 900.0, 800.0, 700.0],
            "637": [2000.0, 1900.0, 1800.0, 1700.0]
          }
        }
        """
        try sidecarJSON.write(to: sidecarURL, atomically: true, encoding: .utf8)

        let meta = TIFFMetadata(
            width: 8, height: 8, bitsPerSample: 16, samplesPerPixel: 1,
            compression: 1, photometricInterpretation: 1, isBigEndian: false,
            ifdOffset: 0, imageDescription: nil
        )
        let plane = TIFFPlane(url: imgURL, metadata: meta, pixels: [UInt16](repeating: 500, count: 64))
        let stats = HistogramMath.computeStats(pixels: plane.pixels)
        let c0 = LoadedChannel(
            index: 0, label: "488 nm", wavelengthNm: 488, plane: plane, stats: stats,
            rawSiblingURL: nil, rawPlane: nil,
            display: ChannelDisplaySettings(blackPoint: 0, whitePoint: 4000, tint: .green)
        )
        let c1 = LoadedChannel(
            index: 1, label: "637 nm", wavelengthNm: 637, plane: plane, stats: stats,
            rawSiblingURL: nil, rawPlane: nil,
            display: ChannelDisplaySettings(blackPoint: 0, whitePoint: 4000, tint: .magenta)
        )
        let bundle = ChannelBundle(
            title: "live_movie.tif", sourceDirectory: dir,
            width: 8, height: 8, channels: [c0, c1], sourceURLs: [imgURL]
        )

        let profile = try #require(TimeSeriesAnalyzer.loadPhotobleachingSidecar(for: bundle))
        #expect(profile.frameCount == 4)
        #expect(profile.curves.count == 2)
        #expect(abs(profile.curves[0].normalizedByT[0] - 1.0) < 1e-6)
        #expect(abs(profile.curves[0].normalizedByT[3] - 0.7) < 1e-6)
        #expect(abs(profile.curves[0].retentionFraction - 0.7) < 1e-6)
        #expect(abs(profile.curves[0].bleachingPercent - 30.0) < 1e-6)
        #expect(abs(profile.curves[1].normalizedByT[3] - 0.85) < 1e-6)

        let tsv = TimeSeriesProfile.formatTSV(profile)
        #expect(tsv.contains("Frame_T\t488_nm_Mean\t488_nm_F_over_F0\t637_nm_Mean\t637_nm_F_over_F0"))
        #expect(tsv.contains("4\t700.00\t0.7000\t1700.00\t0.8500"))
    }

    @Test func cellposeAndSpotiflowRunnersBuildMultiROISpecs() throws {
        let w = 256, h = 256
        let url = URL(fileURLWithPath: "/tmp/multi_roi_2ch.tif")
        let meta = TIFFMetadata(
            width: w, height: h, bitsPerSample: 16, samplesPerPixel: 1,
            compression: 1, photometricInterpretation: 1, isBigEndian: false,
            ifdOffset: 0, imageDescription: nil
        )
        let plane = TIFFPlane(url: url, metadata: meta, pixels: [UInt16](repeating: 250, count: w * h))
        let stats = HistogramMath.computeStats(pixels: plane.pixels)
        let ch0 = LoadedChannel(
            index: 0, label: "405 DAPI", wavelengthNm: 405, plane: plane, stats: stats,
            rawSiblingURL: nil, rawPlane: nil,
            display: ChannelDisplaySettings(blackPoint: 0, whitePoint: 65535, tint: .blue)
        )
        let ch1 = LoadedChannel(
            index: 1, label: "488 GFP", wavelengthNm: 488, plane: plane, stats: stats,
            rawSiblingURL: nil, rawPlane: nil,
            display: ChannelDisplaySettings(blackPoint: 0, whitePoint: 65535, tint: .green)
        )
        let bundle = ChannelBundle(
            title: "multi_roi_2ch.tif", sourceDirectory: url.deletingLastPathComponent(),
            width: w, height: h, channels: [ch0, ch1], sourceURLs: [url]
        )

        let rectROI = ImageJROI.rectangle(name: "RegionRect", rect: CGRect(x: 20, y: 24, width: 72, height: 64))
        let polyROI = ImageJROI.polygon(
            name: "RegionPoly",
            points: [CGPoint(x: 120, y: 110), CGPoint(x: 210, y: 115), CGPoint(x: 204, y: 205), CGPoint(x: 118, y: 196)],
            closed: true
        )
        let rectGeom = try #require(ROIScopeGeometry.from(roi: rectROI, imageWidth: w, imageHeight: h))
        let polyGeom = try #require(ROIScopeGeometry.from(roi: polyROI, imageWidth: w, imageHeight: h))
        let geometries = [rectGeom, polyGeom]

        // Cellpose multi-ROI spec + driver context padding
        let cpConfig = CellposeRunConfig(
            modelNameOrPath: "cpsam", layerName: "MultiROI_Nuclei",
            primaryChannelIndex: 0, diameterPx: 30, device: "auto",
            roiScope: .selectedROIs, outputMode: .addNewLayer
        )
        let cpSpec = CellposeRunner.buildSpec(bundle: bundle, config: cpConfig, roiGeometries: geometries)
        #expect(cpSpec.rois.count == 2)
        #expect(cpSpec.rois[0].shape == "rect" && cpSpec.rois[0].name == "RegionRect")
        #expect(cpSpec.rois[1].shape == "polygon" && cpSpec.rois[1].name == "RegionPoly" && cpSpec.rois[1].polygon?.count == 4)
        #expect(cpSpec.crop == nil)
        let cpPreview = CellposeRunner.shellPreview(python: URL(fileURLWithPath: "/usr/bin/python3"), spec: cpSpec)
        #expect(cpPreview.contains("2 ROIs") && cpPreview.contains("model=cpsam"))

        let (scriptURL, specURL) = try CellposeRunner.prepareExecutionFiles(spec: cpSpec)
        defer {
            try? FileManager.default.removeItem(at: scriptURL)
            try? FileManager.default.removeItem(at: specURL)
        }
        let driverSrc = try String(contentsOf: scriptURL, encoding: .utf8)
        #expect(driverSrc.contains("pad_ctx"))
        let decodedSpec = try JSONDecoder().decode(CellposeRunner.JobSpec.self, from: Data(contentsOf: specURL))
        #expect(decodedSpec.rois == geometries)

        // Spotiflow multi-ROI batch spec
        let sfRuns = SpotiflowRunner.singleDefaultPreset(for: bundle)
        let sfSpec = SpotiflowRunner.buildSpec(bundle: bundle, runs: sfRuns, roiGeometries: geometries)
        #expect(sfSpec.rois.count == 2)
        #expect(sfSpec.rois == geometries)
        let sfPreview = SpotiflowRunner.shellPreview(python: URL(fileURLWithPath: "/usr/bin/python3"), spec: sfSpec)
        #expect(sfPreview.contains("2 ROI(s)"))
    }

    @Test func dataStatsExporterColorPalettesAndAdaptiveScaleBar() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fg-data-export-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let w = 48, h = 48
        let url = dir.appendingPathComponent("sample_2ch.tif")
        let meta = TIFFMetadata(
            width: w, height: h, bitsPerSample: 16, samplesPerPixel: 1,
            compression: 1, photometricInterpretation: 1, isBigEndian: false,
            ifdOffset: 8, imageDescription: nil, pageIndex: 0, totalPages: 1,
            channelName: "405 DAPI", omeColorRGBA: nil, physicalSizeXUm: 0.2, physicalSizeYUm: 0.2,
            fileFormat: "TIFF", isFloat32Source: false, floatMin: nil, floatMax: nil
        )
        let p0 = TIFFPlane(url: url, metadata: meta, pixels: [UInt16](repeating: 1000, count: w * h))
        let p1 = TIFFPlane(url: url, metadata: meta, pixels: [UInt16](repeating: 3000, count: w * h))
        let ch0 = LoadedChannel(index: 0, label: "405 DAPI", wavelengthNm: 405, plane: p0,
                                stats: HistogramMath.computeStats(pixels: p0.pixels), rawSiblingURL: nil, rawPlane: nil,
                                display: ChannelDisplaySettings(blackPoint: 0, whitePoint: 65535, tint: .blue))
        let ch1 = LoadedChannel(index: 1, label: "488 GFP", wavelengthNm: 488, plane: p1,
                                stats: HistogramMath.computeStats(pixels: p1.pixels), rawSiblingURL: nil, rawPlane: nil,
                                display: ChannelDisplaySettings(blackPoint: 0, whitePoint: 65535, tint: .green))
        let bundle = ChannelBundle(title: "sample_2ch", sourceDirectory: dir, width: w, height: h,
                                   channels: [ch0, ch1], physicalSizeXUm: 0.2, physicalSizeYUm: 0.2, sourceURLs: [url])

        var maskPixels = [UInt16](repeating: 0, count: w * h)
        for y in 10..<22 { for x in 10..<22 { maskPixels[y * w + x] = 1 } }
        let maskPlane = TIFFPlane(url: dir.appendingPathComponent("nuclei_mask.tif"), metadata: meta, pixels: maskPixels)
        let maskLayer = SegmentationMaskLayer(name: "Nuclei", source: .cellposeSAM, plane: maskPlane, objectCount: 1)
        let roi = ImageJROI.rectangle(name: "ROI-1", rect: CGRect(x: 8, y: 8, width: 20, height: 20))
        let meas = ROIMeasurementEngine.measure(rois: [roi], in: bundle, partner: nil, showRaw: false)

        let input = DataExportInput(
            bundle: bundle,
            managedROIs: [roi],
            roiMeasurements: meas,
            maskLayers: [maskLayer]
        )
        let selection = DataExportSelection(includeTidyLongFormROI: true, includeManifest: true)
        let outFolder = dir.appendingPathComponent("bundle_out", isDirectory: true)
        let written: [URL] = try DataStatsExporter.exportBundle(input: input, selection: selection, to: outFolder)
        let names = Set(written.map(\.lastPathComponent))
        #expect(names.contains("roi_measurements.csv"))
        #expect(names.contains("roi_measurements_long.csv"))
        #expect(names.contains("RoiSet.zip"))
        #expect(names.contains("dataset_manifest.json"))
        #expect(written.contains { $0.lastPathComponent.hasPrefix("mask_stats_") && $0.pathExtension == "csv" })
        let tsv = DataStatsExporter.buildCombinedSummaryTSV(input: input, selection: selection)
        #expect(tsv.contains("ROI-1"))

        // Adaptive scale bar across tiny 128px crop AND giant 8192px mosaic
        let tinyBar = HeadlessExporter.computeAdaptiveScaleBar(viewportWidthPx: 128, scalePxPerImagePx: 1.0, physicalSizeXUm: 0.108)
        #expect(tinyBar != nil)
        #expect((tinyBar?.lengthDisplayPixels ?? 0) <= 128.0 * 0.38)
        let hugeBar = HeadlessExporter.computeAdaptiveScaleBar(viewportWidthPx: 8192, scalePxPerImagePx: 1.0, physicalSizeXUm: 1.5)
        #expect(hugeBar != nil && hugeBar!.label.contains("mm"))

        // ColorHarmonyPalette distinct tints
        let okabe = ColorHarmonyPalette.okabeItoColorblind.tints(count: 4)
        #expect(Set(okabe.map(\.name)).count == 4)
    }

    @Test func radialSymmetryRejectsZeroPaddedCornersAndEdges() throws {
        let dir = try tempDir("rsfish-zero-pad-reject")
        defer { try? FileManager.default.removeItem(at: dir) }

        let w = 128, h = 128
        let trueCenters: [(x: Double, y: Double)] = [
            (64.3, 64.7),
            (92.2, 48.6),
        ]
        let sigma = 1.5
        let invTwoSig2 = 1.0 / (2.0 * sigma * sigma)
        var pixels = [UInt16](repeating: 300, count: w * h)

        for y in 0..<h {
            for x in 0..<w {
                // Sharp 10 px zero-padded border on top & left (CA-shift / stitched step)
                // plus a tilted zero-padded vignette corner at bottom-right.
                if x < 10 || y < 10 || (x + y > (w + h) - 24) {
                    pixels[y * w + x] = 0
                    continue
                }
                var val = 300.0
                for c in trueCenters {
                    let dx = Double(x) - c.x
                    let dy = Double(y) - c.y
                    let d2 = dx * dx + dy * dy
                    if d2 < 64.0 {
                        val += 4000.0 * exp(-d2 * invTwoSig2)
                    }
                }
                pixels[y * w + x] = UInt16(clamping: Int(val.rounded()))
            }
        }

        let imgURL = dir.appendingPathComponent("zero_padded_488nm.tif")
        let meta = TIFFMetadata(
            width: w, height: h, bitsPerSample: 16, samplesPerPixel: 1,
            compression: 1, photometricInterpretation: 1, isBigEndian: false,
            ifdOffset: 0, imageDescription: nil, physicalSizeXUm: 0.12, physicalSizeYUm: 0.12
        )
        let plane = TIFFPlane(url: imgURL, metadata: meta, pixels: pixels)
        let ch = LoadedChannel(
            index: 0, label: "488 nm", wavelengthNm: 488, plane: plane,
            stats: HistogramMath.computeStats(pixels: pixels),
            rawSiblingURL: nil, rawPlane: nil,
            display: ChannelDisplaySettings(blackPoint: 0, whitePoint: 6000, tint: .green)
        )
        let bundle = ChannelBundle(
            title: "zero_padded_488nm.tif", sourceDirectory: dir,
            width: w, height: h, channels: [ch],
            physicalSizeXUm: 0.12, physicalSizeYUm: 0.12, sourceURLs: [imgURL]
        )

        let params = RadialSymmetryParams(
            sigmaSpot: 1.5, sigmaBackground: 2.4, dogThreshold: 0.0,
            snrMultiplier: 5.0, minDistancePx: 3, supportRadiusPx: 2
        )
        let detected = RadialSymmetrySpotCaller.detect(bundle: bundle, channelIndices: [0], params: params)

        #expect(detected.spots.count == 2, "Expected exactly 2 interior spots, got \(detected.spots.count): \(detected.spots.map { "(\($0.xPx),\($0.yPx))" })")
        for sp in detected.spots {
            #expect(sp.xPx > 18.0 && sp.yPx > 18.0, "False spot near zero-padded border/corner at (\(sp.xPx), \(sp.yPx))")
            #expect(sp.xPx + sp.yPx < Double(w + h - 28), "False spot near tilted vignette corner at (\(sp.xPx), \(sp.yPx))")
        }
        for truth in trueCenters {
            let bestDist = detected.spots.map { hypot($0.xPx - truth.x, $0.yPx - truth.y) }.min() ?? 999.0
            #expect(bestDist < 0.15, "Spot near (\(truth.x), \(truth.y)) localized error \(bestDist) px exceeded 0.15 px")
        }
    }

    @Test func cellposeRunnerNeverOverwritesDIPSMasks() throws {
        let dir = try tempDir("cellpose-dips-mask-protect")
        defer { try? FileManager.default.removeItem(at: dir) }

        let fm = FileManager.default
        let w = 32, h = 32
        let imgURL = dir.appendingPathComponent("sample.tif")
        try TIFFBytes.grayscale(width: w, height: h, samples: [UInt16](repeating: 400, count: w * h)).data.write(to: imgURL)

        let dipsMasksDir = dir.appendingPathComponent("_masks", isDirectory: true)
        try fm.createDirectory(at: dipsMasksDir, withIntermediateDirectories: true)
        let existingDIPSMaskURL = dipsMasksDir.appendingPathComponent("sample_mask.tif")
        let sentinel = Data(repeating: 0x2A, count: 42)
        try sentinel.write(to: existingDIPSMaskURL)

        let meta = TIFFMetadata(
            width: w, height: h, bitsPerSample: 16, samplesPerPixel: 1,
            compression: 1, photometricInterpretation: 1, isBigEndian: false,
            ifdOffset: 0, imageDescription: nil
        )
        let plane = TIFFPlane(url: imgURL, metadata: meta, pixels: [UInt16](repeating: 400, count: w * h))
        let ch = LoadedChannel(
            index: 0, label: "405 DAPI", wavelengthNm: 405, plane: plane,
            stats: HistogramMath.computeStats(pixels: plane.pixels),
            rawSiblingURL: nil, rawPlane: nil,
            display: ChannelDisplaySettings(blackPoint: 0, whitePoint: 4000, tint: .blue)
        )
        let bundle = ChannelBundle(
            title: "sample.tif", sourceDirectory: dir,
            width: w, height: h, channels: [ch], sourceURLs: [imgURL]
        )

        let defaultOut = CellposeRunner.defaultOutputMaskURL(for: bundle, modelName: "cpsam", layerName: "")
        #expect(defaultOut.deletingLastPathComponent().lastPathComponent == "_fieldglass_masks")
        #expect(defaultOut.lastPathComponent.contains("_fg_"))
        #expect(defaultOut.lastPathComponent != "sample_mask.tif")
        #expect(defaultOut.standardizedFileURL != existingDIPSMaskURL.standardizedFileURL)

        // Creating the first output must cause subsequent calls to auto-increment (_2_mask.tif) and never collide
        try fm.createDirectory(at: defaultOut.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([0x01, 0x02]).write(to: defaultOut)

        let secondOut = CellposeRunner.defaultOutputMaskURL(for: bundle, modelName: "cpsam", layerName: "")
        #expect(secondOut != defaultOut)
        #expect(secondOut.lastPathComponent.contains("_2_mask.tif"))
        #expect(!fm.fileExists(atPath: secondOut.path))

        // Passing the existing DIPS mask path explicitly into buildSpec must be redirected safely away
        let cfg = CellposeRunConfig(modelNameOrPath: "cpsam", layerName: "", primaryChannelIndex: 0)
        let spec = CellposeRunner.buildSpec(bundle: bundle, config: cfg, outputMaskURL: existingDIPSMaskURL)
        let resolvedSpecOut = URL(fileURLWithPath: spec.outputMaskPath)
        #expect(resolvedSpecOut.standardizedFileURL != existingDIPSMaskURL.standardizedFileURL)
        #expect(resolvedSpecOut.deletingLastPathComponent().lastPathComponent != "_masks" || resolvedSpecOut.lastPathComponent != "sample_mask.tif")
        #expect((try Data(contentsOf: existingDIPSMaskURL)).count == 42)
    }

    @Test func v131MultiFileSiblingsRecipeMergeAndAtomicProject() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("fg-v131-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        // 1. Two 2-channel TIFFs with 3-digit numbers in 350...850 must NOT auto-stack as single-FOV wavelength siblings
        let w = 16, h = 16
        func writeMulti(_ name: String) throws -> URL {
            let url = dir.appendingPathComponent(name)
            let px = [UInt16](repeating: 300, count: w * h)
            let meta0 = TIFFMetadata(width: w, height: h, bitsPerSample: 16, samplesPerPixel: 1,
                                     compression: 1, photometricInterpretation: 1, isBigEndian: false,
                                     ifdOffset: 0, imageDescription: nil, pageIndex: 0, totalPages: 2)
            let meta1 = TIFFMetadata(width: w, height: h, bitsPerSample: 16, samplesPerPixel: 1,
                                     compression: 1, photometricInterpretation: 1, isBigEndian: false,
                                     ifdOffset: 0, imageDescription: nil, pageIndex: 1, totalPages: 2)
            let c0 = LoadedChannel(index: 0, label: "405 nm", wavelengthNm: 405,
                                   plane: TIFFPlane(url: url, metadata: meta0, pixels: px),
                                   stats: HistogramMath.computeStats(pixels: px),
                                   rawSiblingURL: nil, rawPlane: nil,
                                   display: ChannelDisplaySettings(blackPoint: 100, whitePoint: 4000, tint: .blue))
            let c1 = LoadedChannel(index: 1, label: "488 nm", wavelengthNm: 488,
                                   plane: TIFFPlane(url: url, metadata: meta1, pixels: px),
                                   stats: HistogramMath.computeStats(pixels: px),
                                   rawSiblingURL: nil, rawPlane: nil,
                                   display: ChannelDisplaySettings(blackPoint: 200, whitePoint: 8000, tint: .green))
            let b = ChannelBundle(title: name, sourceDirectory: dir, width: w, height: h,
                                  channels: [c0, c1], fileFormat: "ImageJ", sourceURLs: [url])
            try HeadlessExporter.writeRaw16BitTIFF(bundle: b, to: url, showRaw: false, preserveAllChannels: true)
            return url
        }
        let m1 = try writeMulti("slide_405.tif")
        let m2 = try writeMulti("slide_488.tif")
        #expect(!ChannelLoader.shouldStackAsMultiChannelSiblings([m1, m2]))

        // 2. DisplayRecipe.merging preserves wavelengths absent from a smaller 2-ch visit
        let fourCh = DisplayRecipe(
            showScaleBar: true, showMasks: true, showClipOverlay: false,
            channels: [
                .init(index: 0, wavelengthNm: 405, label: "405 nm", blackPoint: 100, whitePoint: 2000, gamma: 1.0, tint: .blue, lut: .tint, isVisible: true),
                .init(index: 1, wavelengthNm: 488, label: "488 nm", blackPoint: 150, whitePoint: 3000, gamma: 1.0, tint: .green, lut: .tint, isVisible: true),
                .init(index: 2, wavelengthNm: 561, label: "561 nm", blackPoint: 200, whitePoint: 4000, gamma: 1.0, tint: .magenta, lut: .tint, isVisible: true),
                .init(index: 3, wavelengthNm: 637, label: "637 nm", blackPoint: 250, whitePoint: 5000, gamma: 1.0, tint: .cyan, lut: .tint, isVisible: true),
            ]
        )
        let twoCh = DisplayRecipe(
            showScaleBar: true, showMasks: true, showClipOverlay: false,
            channels: [
                .init(index: 0, wavelengthNm: 405, label: "405 nm", blackPoint: 111, whitePoint: 2222, gamma: 1.0, tint: .blue, lut: .tint, isVisible: true),
                .init(index: 1, wavelengthNm: 488, label: "488 nm", blackPoint: 160, whitePoint: 3333, gamma: 1.0, tint: .green, lut: .tint, isVisible: true),
            ]
        )
        let merged = fourCh.merging(with: twoCh)
        #expect(merged.channels.count == 4)
        #expect(merged.channels.first(where: { $0.wavelengthNm == 405 })?.whitePoint == 2222)
        #expect(merged.channels.first(where: { $0.wavelengthNm == 637 })?.whitePoint == 5000)

        // 3. Atomic .fgproject save preserves high-ID 32-bit masks (>65535) cleanly
        let pkgURL = dir.appendingPathComponent("atomic_test.fgproject", isDirectory: true)
        let loadedBundle = try ChannelLoader.load(urls: [m1])
        var highLabels = [UInt32](repeating: 0, count: w * h)
        highLabels[0] = 70_001
        highLabels[1] = 80_002
        let maskPlane32 = MaskPlane(url: dir.appendingPathComponent("mask32.tif"), width: w, height: h, labels: highLabels, uniqueCellCount: 2, maxLabelID: 80_002)
        let maskMeta = TIFFMetadata(width: w, height: h, bitsPerSample: 16, samplesPerPixel: 1,
                                    compression: 1, photometricInterpretation: 1, isBigEndian: false,
                                    ifdOffset: 0, imageDescription: nil)
        let maskLayer = SegmentationMaskLayer(
            name: "WholeSlide32", source: .cellpose, url: nil,
            plane: TIFFPlane(url: dir.appendingPathComponent("mask32.tif"), metadata: maskMeta, pixels: [UInt16](repeating: 0, count: w * h)),
            objectCount: 2, isVisible: true, colorARGB: 0xFF34D399
        )
        let session = FieldglassProjectSession(primaryPaths: [m1.path])
        try FieldglassProjectSession.savePackage(
            session: session, primaryBundle: loadedBundle, partnerBundle: nil,
            maskLayers: [maskLayer], maskPlanes32: ["WholeSlide32": maskPlane32],
            embedImageData: true, to: pkgURL
        )
        let restored = try FieldglassProjectSession.loadPackage(from: pkgURL)
        let restoredMask = try #require(restored.maskPlanes.first)
        #expect(restoredMask.plane.labels[0] == 70_001 && restoredMask.plane.labels[1] == 80_002)
    }

    @Test func sampleDatasetGeneratorProducesCalibratedMultichannelFolderAndMask() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("fg-sample-dataset-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: dir) }

        let result = try SampleDatasetGenerator.ensureSampleDataset(in: dir)
        #expect(result.directory.standardizedFileURL == dir.standardizedFileURL)
        #expect(result.fieldURLs.count == 2)
        #expect(result.firstFieldURL.lastPathComponent == "field_01_fluorescence.tif")
        #expect(result.fieldURLs[1].lastPathComponent == "field_02_fluorescence.tif")
        #expect(result.maskURL.lastPathComponent == "field_01_fluorescence_mask.tif")
        #expect(result.maskURL.deletingLastPathComponent().lastPathComponent == "_masks")

        for fieldURL in result.fieldURLs {
            #expect(fm.fileExists(atPath: fieldURL.path))
        }
        #expect(fm.fileExists(atPath: result.maskURL.path))

        let bundle = try ChannelLoader.load(urls: [result.firstFieldURL])
        #expect(bundle.width == 1024)
        #expect(bundle.height == 1024)
        #expect(bundle.channels.count == 4)
        #expect(bundle.hasValidCalibration == true)
        #expect(abs((bundle.physicalSizeXUm ?? 0) - 0.12) < 0.001)
        #expect(bundle.channels.map(\.display.tint) == [.blue, .green, .magenta, .cyan])

        let folderImages = ChannelLoader.listTIFFsInDirectory(of: result.firstFieldURL)
        #expect(folderImages.count == 2)
        #expect(folderImages.map(\.lastPathComponent) == ["field_01_fluorescence.tif", "field_02_fluorescence.tif"])

        let mask = try MaskReader.read(url: result.maskURL, expectedWidth: 1024, expectedHeight: 1024)
        #expect(mask.uniqueCellCount > 10)
        #expect(bundle.maskURL?.standardizedFileURL == result.maskURL.standardizedFileURL)
        #expect(bundle.maskCellCount == mask.uniqueCellCount)

        // Second call hits cache without regenerating files on disk
        let mtimeBefore = (try fm.attributesOfItem(atPath: result.firstFieldURL.path)[.modificationDate]) as? Date
        let cached = try SampleDatasetGenerator.ensureSampleDataset(in: dir)
        let mtimeAfter = (try fm.attributesOfItem(atPath: cached.firstFieldURL.path)[.modificationDate]) as? Date
        #expect(cached.firstFieldURL == result.firstFieldURL)
        #expect(mtimeBefore == mtimeAfter)
    }

    @Test func cropBundleRecomputesStatsAndDataStatsExporterRespectsExcludedCells() throws {
        let tmp = try TempDir()
        defer { tmp.close() }
        let w = 64, h = 64
        // Bright corner outside the crop (x >= 40) vs dim interior inside the crop (0..<32, 0..<32)
        var px = [UInt16](repeating: 200, count: w * h)
        for y in 0..<h {
            for x in 40..<w { px[y * w + x] = 50_000 }
        }
        let meta = TIFFMetadata(
            width: w, height: h, bitsPerSample: 16, samplesPerPixel: 1,
            compression: 1, photometricInterpretation: 1, isBigEndian: false,
            ifdOffset: 0, imageDescription: nil, physicalSizeXUm: 0.25, physicalSizeYUm: 0.25
        )
        let imgURL = tmp.url.appendingPathComponent("bright_corner.tif")
        let plane = TIFFPlane(url: imgURL, metadata: meta, pixels: px)
        let ch = LoadedChannel(
            index: 0, label: "488 nm", wavelengthNm: 488, plane: plane,
            stats: HistogramMath.computeStats(pixels: px),
            rawSiblingURL: nil, rawPlane: nil,
            display: ChannelDisplaySettings(blackPoint: 100, whitePoint: 1000, gamma: 1.0, tint: .green, lut: .tint)
        )
        let bundle = ChannelBundle(
            title: "bright_corner", sourceDirectory: tmp.url, width: w, height: h,
            channels: [ch], physicalSizeXUm: 0.25, physicalSizeYUm: 0.25, sourceURLs: [imgURL]
        )
        #expect(bundle.channels[0].stats.maxValue == 50_000)

        let crop = ExportCropRect(x: 0, y: 0, width: 32, height: 32)
        let cropped = HeadlessExporter.cropBundle(bundle, to: crop, recomputeStats: true)
        #expect(cropped.width == 32 && cropped.height == 32)
        #expect(cropped.channels[0].stats.maxValue == 200)
        #expect(cropped.channels[0].display.whitePoint == 1000)

        // Build a 2-cell mask where Cell #2 is excluded and Cell #1 is flagged
        var maskPx = [UInt16](repeating: 0, count: w * h)
        for y in 4..<12 { for x in 4..<12 { maskPx[y * w + x] = 1 } }
        for y in 20..<28 { for x in 20..<28 { maskPx[y * w + x] = 2 } }
        let maskPlane = TIFFPlane(url: tmp.url.appendingPathComponent("m.tif"), metadata: meta, pixels: maskPx)
        var layer = SegmentationMaskLayer(
            name: "Nuclei", source: .cellposeSAM, url: nil, plane: maskPlane,
            objectCount: 2, isVisible: true, colorARGB: 0xFF34D399
        )
        layer.excludedCellIDs = [2]
        layer.flaggedCellIDs = [1]

        let input = DataExportInput(bundle: bundle, maskLayers: [layer])
        let avail = DataStatsExporter.availability(for: input)
        let maskStatsAvail = try #require(avail.first(where: { $0.kind == .maskObjectStats }))
        #expect(maskStatsAvail.itemCount == 1)

        let exportDir = tmp.url.appendingPathComponent("bundle_out", isDirectory: true)
        let sel = DataExportSelection(includedKinds: [.maskObjectStats, .maskTIFFs, .manifest])
        _ = try DataStatsExporter.exportBundle(input: input, selection: sel, to: exportDir)

        let statsCSV = try String(contentsOf: exportDir.appendingPathComponent("mask_stats_Nuclei.csv"), encoding: .utf8)
        let dataLines = statsCSV.split(separator: "\n").dropFirst()
        #expect(dataLines.count == 1)
        #expect(!statsCSV.contains(",2,"))

        let exportedMask = try MaskReader.read(url: exportDir.appendingPathComponent("masks/Nuclei_mask.tif"), expectedWidth: w, expectedHeight: h)
        #expect(exportedMask.uniqueCellCount == 1)
    }

    @Test func dipsRunnerBorderCropGuardZProjectOutputAndDeepLink() throws {
        let dir = URL(fileURLWithPath: "/tmp/My Experiment/_TIF_MaxProj", isDirectory: true)
        var opts = DIPSCommandOptions()
        opts.stitchRegistration = "fiji"
        opts.stitchCropBlackBorders = true

        let withCrop = DIPSRunner.buildArguments(kind: .stitch, inputURL: dir, options: opts, supportsBorderCrop: true)
        #expect(withCrop.contains("--crop-black-borders"))

        let withoutCrop = DIPSRunner.buildArguments(kind: .stitch, inputURL: dir, options: opts, supportsBorderCrop: false)
        #expect(!withoutCrop.contains("--crop-black-borders"))

        let zproj = DIPSRunner.buildArguments(kind: .zproject, inputURL: dir, options: opts)
        #expect(zproj.count == 5)
        #expect(zproj[0] == "zproject")
        #expect(zproj[1] == dir.path)
        #expect(zproj[3] == "--method")

        let link = try #require(DIPSRunner.dipsStudioDeepLink(
            path: dir, stage: .stitch, singleStageOnly: true, options: opts
        ))
        #expect(link.scheme == "dipsstudio")
        #expect(link.host == "open")
        let query = URLComponents(url: link, resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(query.first(where: { $0.name == "path" })?.value == dir.standardizedFileURL.path)
        #expect(query.first(where: { $0.name == "stage" })?.value == "stitch")
        #expect(query.first(where: { $0.name == "mode" })?.value == "single")
        #expect(query.first(where: { $0.name == "crop_black_borders" })?.value == "1")
        #expect(query.first(where: { $0.name == "source" })?.value == "fieldglass")
    }

    @Test func managedPythonSolverDryRunParsersAndGitDipsScript() throws {
        // 1. uv pip install --upgrade --dry-run parser (PEP 503 normalization + ignores removals)
        let uvOutput = """
        Resolved 42 packages in 412ms
        Would uninstall 2 packages
         - cellpose==4.0.6
         - scikit-image==0.25.0
        Would install 2 packages
         + cellpose==4.0.9
         + scikit_image==0.25.2
         + TorchVision==0.22.1
        """
        let uvUpgrades = ManagedPythonEnvironment.parseUVDryRunUpgrades(uvOutput)
        #expect(uvUpgrades["cellpose"] == "4.0.9")
        #expect(uvUpgrades["scikit-image"] == "0.25.2")
        #expect(uvUpgrades["torchvision"] == "0.22.1")
        #expect(uvUpgrades["numpy"] == nil)

        // 2. pip --dry-run --report - parser (handles wrapped warning prefix)
        let pipStdout = """
        WARNING: some benign pip notice
        {
          "version": "1",
          "install": [
            {"metadata": {"name": "scikit_image", "version": "0.25.2"}},
            {"metadata": {"name": "cellpose", "version": "4.0.9"}}
          ]
        }
        """
        let pipUpgrades = try #require(ManagedPythonEnvironment.parsePipReportUpgrades(Data(pipStdout.utf8)))
        #expect(pipUpgrades["scikit-image"] == "0.25.2")
        #expect(pipUpgrades["cellpose"] == "4.0.9")
        #expect(ManagedPythonEnvironment.parsePipReportUpgrades(Data("not json".utf8)) == nil)

        // 3. Solver latest resolution: Python-3.11-constrained packages with no solver upgrade show zero updates
        let installed: [String: String] = [
            "numpy": "2.2.6",
            "scipy": "1.15.3",
            "tifffile": "2025.5.10",
            "cellpose": "4.0.6",
            "scikit-image": "0.25.2"
        ]
        let resolved = ManagedPythonEnvironment.resolveSolverLatestVersions(
            installedVersions: installed,
            proposedUpgrades: ["cellpose": "4.0.9", "scikit-image": "0.25.2", "numpy": "2.2.1"]
        )
        #expect(resolved["numpy"] == "2.2.6")
        #expect(resolved["scipy"] == "1.15.3")
        #expect(resolved["tifffile"] == "2025.5.10")
        #expect(resolved["cellpose"] == "4.0.9")
        #expect(resolved["scikit-image"] == "0.25.2")

        let statuses = ManagedPythonEnvironment.corePackages.map { spec in
            ManagedPackageStatus(spec: spec, installedVersion: installed[spec.id], latestVersion: resolved[spec.id])
        }
        #expect(statuses.filter(\.hasUpdate).map(\.id) == ["cellpose"])

        // 4. git+https / git+ssh validation & setup script generation
        #expect(ManagedPythonEnvironment.validateDipsSourcePath("git+https://github.com/RippeLab/dips.git").isValidForInstall)
        #expect(ManagedPythonEnvironment.validateDipsSourcePath("git+https://github.com/RippeLab/dips.git@main").isValidForInstall)
        #expect(ManagedPythonEnvironment.validateDipsSourcePath("git+ssh://git@github.com/RippeLab/dips.git").isValidForInstall)
        #expect(ManagedPythonEnvironment.validateDipsSourcePath("git+https://github.com/RippeLab/dips.git; rm -rf /").isInvalid)
        #expect(ManagedPythonEnvironment.validateDipsSourcePath("git+https://github.com/RippeLab/dips.git $(id)").isInvalid)

        let script = ManagedPythonEnvironment.buildSetupScript(
            rootURL: URL(fileURLWithPath: "/tmp/fg-test-env", isDirectory: true),
            uvURL: URL(fileURLWithPath: "/opt/homebrew/bin/uv"),
            bootstrapPython: nil,
            corePyPIPackages: ["numpy", "cellpose>=4,<5"],
            upgrade: true,
            installCore: true,
            dipsSourcePath: "git+https://github.com/RippeLab/dips.git"
        )
        #expect(script.contains("git+https://github.com/RippeLab/dips.git"))
        #expect(script.contains("git+https://*"))
        #expect(script.contains("git+ssh://*"))
        #expect(script.contains("rm -f \"$0\""))
        #expect(script.contains("trap cleanup EXIT INT TERM"))
    }

    @Test func dipsRunnerDenoiseRootRecursiveZProjectAndGenericDeepLinkParams() throws {
        let tmp = try TempDir()
        defer { tmp.close() }
        let expRoot = tmp.url.appendingPathComponent("exp_01", isDirectory: true)
        let maxProj = expRoot.appendingPathComponent("_TIF_MaxProj", isDirectory: true)
        let stackDir = expRoot.appendingPathComponent("_TIF_Stack", isDirectory: true)
        try FileManager.default.createDirectory(at: maxProj, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: stackDir, withIntermediateDirectories: true)

        let defaultOverview = DIPSDatasetOverview(
            experimentRoot: expRoot,
            projectionRoot: maxProj,
            experimentName: "exp_01",
            experimentYAMLURL: nil,
            steps: []
        )
        let stackOverview = DIPSDatasetOverview(
            experimentRoot: expRoot,
            projectionRoot: stackDir,
            experimentName: "exp_01",
            experimentYAMLURL: nil,
            steps: []
        )

        #expect(DIPSRunner.recommendedInputURL(for: .denoise, overview: defaultOverview, fallbackDirectory: tmp.url) == expRoot)
        #expect(DIPSRunner.recommendedInputURL(for: .stitch, overview: defaultOverview, fallbackDirectory: tmp.url) == maxProj)
        #expect(DIPSRunner.denoiseSourceFolder(for: defaultOverview) == nil)
        #expect(DIPSRunner.denoiseSourceFolder(for: stackOverview) == "_TIF_Stack")

        let opts = DIPSCommandOptions()
        let defaultDenoise = DIPSRunner.buildArguments(
            kind: .denoise,
            inputURL: expRoot,
            options: opts,
            denoiseSourceFolder: DIPSRunner.denoiseSourceFolder(for: defaultOverview)
        )
        #expect(!defaultDenoise.contains("--source-folder"))

        let stackDenoise = DIPSRunner.buildArguments(
            kind: .denoise,
            inputURL: expRoot,
            options: opts,
            denoiseSourceFolder: DIPSRunner.denoiseSourceFolder(for: stackOverview)
        )
        #expect(stackDenoise.contains("--source-folder"))
        #expect(stackDenoise.contains("_TIF_Stack"))

        // Existing directory -> zproject includes --recursive; single file omits it
        let dirZProj = DIPSRunner.buildArguments(kind: .zproject, inputURL: stackDir, options: opts)
        #expect(dirZProj.contains("--recursive"))
        let singleFile = try tmp.write(Data([0, 1]), "stack.tif")
        let fileZProj = DIPSRunner.buildArguments(kind: .zproject, inputURL: singleFile, options: opts)
        #expect(!fileZProj.contains("--recursive"))

        // Generic param.<key>=<value> and init-experiment stage override in dipsstudio:// deep link
        let link = try #require(DIPSRunner.dipsStudioDeepLink(
            path: expRoot,
            singleStageOnly: true,
            parameters: ["epochs": "25", "source_folder": "_TIF_Stack"],
            stageNameOverride: "init-experiment"
        ))
        let qItems = URLComponents(url: link, resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(qItems.first(where: { $0.name == "stage" })?.value == "init-experiment")
        #expect(qItems.first(where: { $0.name == "mode" })?.value == "single")
        #expect(qItems.first(where: { $0.name == "param.epochs" })?.value == "25")
        #expect(qItems.first(where: { $0.name == "param.source_folder" })?.value == "_TIF_Stack")
    }

    @Test func dipsInspectorBareStitchingMetadataAndDenoiseQCSevereThreshold() throws {
        let tmp = try TempDir()
        defer { tmp.close() }
        let exp = tmp.url.appendingPathComponent("exp_qc", isDirectory: true)
        let proj = exp.appendingPathComponent("_TIF_MaxProj", isDirectory: true)
        let stitched = proj.appendingPathComponent("_stitched", isDirectory: true)
        let denoised405 = proj.appendingPathComponent("_denoised/_405", isDirectory: true)
        let qcDir = denoised405.appendingPathComponent("_qc", isDirectory: true)
        let fm = FileManager.default
        for d in [stitched, qcDir] {
            try fm.createDirectory(at: d, withIntermediateDirectories: true)
        }
        try "experiment:\n  name: qc_test\n".write(
            to: exp.appendingPathComponent("experiment.yaml"),
            atomically: true,
            encoding: .utf8
        )

        // 1. Bare stitching_metadata.json (no leading underscore) discovered by DIPSInspector
        let tiffData = TIFFBytes.grayscale(width: 4, height: 4, samples: [UInt16](repeating: 500, count: 16)).data
        let mosaicURL = stitched.appendingPathComponent("405nm_stitched.tif")
        try tiffData.write(to: mosaicURL)
        let bareMeta = """
        {
          "tiles": { "grid_dimensions": [3, 2] },
          "registration": {
            "strategy": "fiji",
            "resolution_um": [0.16, 0.16, 0.5],
            "quality_summary": { "excellent": 5, "good": 1 }
          }
        }
        """
        try bareMeta.write(
            to: stitched.appendingPathComponent("stitching_metadata.json"),
            atomically: true,
            encoding: .utf8
        )
        let summary = try #require(DIPSInspector.readMetadataSummary(for: [mosaicURL]))
        #expect(summary.stitchGrid == "3×2 (6 tiles)")
        #expect(summary.stitchStrategy == "fiji")
        #expect(summary.stitchQuality == "5/6 excellent")
        #expect(summary.resolutionXUm == 0.16)

        // 2. Denoise QC badge: >=50% concerning verdicts (including minimal_effect) -> "QC fail", <50% -> "QC warn"
        let denoisedImg = denoised405.appendingPathComponent("405nm_f1_denoised.tif")
        try tiffData.write(to: denoisedImg)
        let qcCSV = qcDir.appendingPathComponent("denoise_qc.csv")

        try """
        file,verdict
        405nm_f1.tif,minimal_effect
        405nm_f2.tif,denoising_as_expected
        405nm_f3.tif,denoising_as_expected
        405nm_f4.tif,denoising_as_expected
        """.write(to: qcCSV, atomically: true, encoding: .utf8)
        let warnOverview = try #require(DIPSPipeline.inspectOverview(for: [denoisedImg], currentMaskURL: nil, currentMaskCellCount: 0))
        #expect(warnOverview.steps.first(where: { $0.step == .denoise })?.badge == "QC warn")

        try """
        file,verdict
        405nm_f1.tif,minimal_effect
        405nm_f2.tif,background_noise_increased
        405nm_f3.tif,denoising_as_expected
        405nm_f4.tif,denoising_as_expected
        """.write(to: qcCSV, atomically: true, encoding: .utf8)
        let failOverview = try #require(DIPSPipeline.inspectOverview(for: [denoisedImg], currentMaskURL: nil, currentMaskCellCount: 0))
        #expect(failOverview.steps.first(where: { $0.step == .denoise })?.badge == "QC fail")
    }

    @Test func dipsStatsReaderSupportsUInt32CellIDsOmeStatsAndGMMLabelPreference() throws {
        let tmp = try TempDir()
        defer { tmp.close() }
        let fm = FileManager.default
        let statsDir = tmp.url.appendingPathComponent("_statistics", isDirectory: true)
        try fm.createDirectory(at: statsDir, withIntermediateDirectories: true)

        let imgURL = tmp.url.appendingPathComponent("sample_f1.ome.tif")
        let maskURL = tmp.url.appendingPathComponent("sample_f1_mask.ome.tif")
        try TIFFBytes.grayscale(width: 2, height: 2, samples: [1, 2, 3, 4]).data.write(to: imgURL)
        try TIFFBytes.grayscale(width: 2, height: 2, samples: [1, 1, 0, 0]).data.write(to: maskURL)

        let omeStatsCSV = statsDir.appendingPathComponent("sample_f1_mask.ome_stats.csv")
        let csvBody = """
        cell_id,area,area_um2,centroid_x,centroid_y,signal_profile,n_positive_channels,mean_intensity_488,snr_488,signal_positive_488,gmm_state_488,gmm_label_488
        1,120,12.5,10,20,488+,1,950.0,6.2,true,2,on
        65535,110,11.0,30,40,488-,0,120.0,1.1,false,0,off
        65536,130,13.5,50,60,488+,1,810.0,4.8,true,1,dim
        120000,140,14.2,70,80,488-,0,95.0,0.8,false,0,excluded
        200000.0,150,15.0,90,100,488+,1,900.0,5.5,true,2,
        """
        try csvBody.write(to: omeStatsCSV, atomically: true, encoding: .utf8)

        let table = try #require(DIPSStatsReader.findAndLoadCellTable(for: imgURL, maskURL: maskURL))
        #expect(table.csvURL.lastPathComponent == "sample_f1_mask.ome_stats.csv")
        #expect(table.cellCount == 5)
        #expect(table.orderedCellIDs32 == [1, 65_535, 65_536, 120_000, 200_000])
        #expect(table.orderedCellIDs == [1, 65_535])

        // Subscripts work seamlessly for UInt32, UInt16, and Int
        let highCell = try #require(table[UInt32(120_000)])
        #expect(highCell.cellID == 120_000)
        #expect(table[120_000]?.cellID == 120_000)
        #expect(table[UInt16(1)]?.cellID == 1)
        #expect(table.cellsByID[65_535]?.cellID == 65_535)

        // Prefers gmm_label_<ch> over gmm_state_<ch>, falling back to gmm_state_<ch> when label is blank
        #expect(table[1]?.channels.first(where: { $0.wavelengthNm == 488 })?.gmmState == "on")
        #expect(table[65_535]?.channels.first(where: { $0.wavelengthNm == 488 })?.gmmState == "off")
        #expect(table[65_536]?.channels.first(where: { $0.wavelengthNm == 488 })?.gmmState == "dim")
        #expect(table[120_000]?.channels.first(where: { $0.wavelengthNm == 488 })?.gmmState == "excluded")
        #expect(table[200_000]?.channels.first(where: { $0.wavelengthNm == 488 })?.gmmState == "2")
    }

    @Test func cellposeDriverAllowsV4BuiltinsAndBioFormatsChecksAllThreeFijiLocations() throws {
        let tmp = try TempDir()
        defer { tmp.close() }
        let spec = CellposeRunner.JobSpec(
            outputMaskPath: tmp.url.appendingPathComponent("out_mask.tif").path,
            outputMetaPath: tmp.url.appendingPathComponent("out_mask.cellpose.json").path,
            imageWidth: 16,
            imageHeight: 16,
            channels: [
                CellposeRunner.ChannelInput(
                    wavelengthNm: 405, channelIndex: 0, label: "405 nm",
                    filePath: tmp.url.appendingPathComponent("in.tif").path,
                    isMultichannelFile: false, isIMS: false, zIndex: nil, useMIP: false
                )
            ],
            config: CellposeRunConfig(modelNameOrPath: "cpsam_v2"),
            crop: nil,
            rois: []
        )
        let files = try CellposeRunner.prepareExecutionFiles(spec: spec)
        defer {
            try? FileManager.default.removeItem(at: files.scriptURL)
            try? FileManager.default.removeItem(at: files.specURL)
        }
        let driver = try String(contentsOf: files.scriptURL, encoding: .utf8)
        #expect(driver.contains("getattr(models, \"MODEL_NAMES\""))
        #expect(driver.contains("model_name in builtin_v4"))

        let fakeHome = URL(fileURLWithPath: "/Users/example", isDirectory: true)
        let appPaths = BioFormatsImportCache.fijiAppCandidateURLs(homeDirectory: fakeHome).map(\.path)
        #expect(appPaths == [
            "/Applications/Fiji.app",
            "/Applications/Fiji/Fiji.app",
            "/Users/example/Applications/Fiji.app"
        ])
        let exePaths = BioFormatsImportCache.fijiExecutableCandidatePaths(homeDirectory: fakeHome)
        #expect(exePaths.contains("/Applications/Fiji.app/Contents/MacOS/ImageJ-macosx"))
        #expect(exePaths.contains("/Applications/Fiji/Fiji.app/Contents/MacOS/fiji-macos-arm64"))
        #expect(exePaths.contains("/Users/example/Applications/Fiji.app/Contents/MacOS/fiji-macos"))
    }

    @Test func spotPSFAnalyzerRecoversSubpixelEllipticalGaussianFWHMAndEnsembleMeanPSF() throws {
        let width = 128
        let height = 128
        let bg = 200.0
        let amp = 8000.0
        let trueSigmaMajor = 2.1
        let trueSigmaMinor = 1.4
        let trueTheta = 0.45
        let cosT = cos(trueTheta)
        let sinT = sin(trueTheta)
        let centers: [(Double, Double)] = [
            (32.35, 34.70),
            (64.20, 62.80),
            (95.60, 40.25),
            (48.80, 96.15),
        ]

        var pixels = [UInt16](repeating: UInt16(bg), count: width * height)
        for y in 0..<height {
            for x in 0..<width {
                var val = bg
                for (cx, cy) in centers {
                    let dx = Double(x) - cx
                    let dy = Double(y) - cy
                    let u = dx * cosT + dy * sinT
                    let v = -dx * sinT + dy * cosT
                    let q = (u * u) / (trueSigmaMajor * trueSigmaMajor) + (v * v) / (trueSigmaMinor * trueSigmaMinor)
                    if q < 30.0 {
                        val += amp * exp(-0.5 * q)
                    }
                }
                pixels[y * width + x] = UInt16(min(65535.0, max(0.0, val.rounded())))
            }
        }
        let plane = TIFFPlane(
            url: URL(fileURLWithPath: "/tmp/synthetic_psf.tif"),
            metadata: TIFFMetadata(
                width: width,
                height: height,
                bitsPerSample: 16,
                samplesPerPixel: 1,
                compression: 1,
                photometricInterpretation: 1,
                isBigEndian: false,
                ifdOffset: UInt64(0),
                imageDescription: nil
            ),
            pixels: pixels
        )
        let pixelUm = 0.12
        let spots = centers.enumerated().map { idx, c in
            SpotiflowSpot(
                id: idx + 1,
                xPx: c.0.rounded(),
                yPx: c.1.rounded(),
                probability: 0.99,
                wavelengthNm: 561,
                channelLabel: "561 nm",
                peakIntensity: UInt16(bg + amp)
            )
        }

        let fit = try #require(SpotPSFAnalyzer.fitSpot(plane: plane, spot: spots[0], physicalSizeXUm: pixelUm, halfRadiusPx: 7))
        #expect(fit.isReliable)
        #expect(abs(fit.centerX - centers[0].0) < 0.08)
        #expect(abs(fit.centerY - centers[0].1) < 0.08)
        let expectedFWHM = sqrt(trueSigmaMajor * trueSigmaMinor) * SpotPSFFit.sigmaToFWHM
        #expect(abs(fit.fwhmXYPx - expectedFWHM) / expectedFWHM < 0.03)
        #expect(abs(fit.ellipticity - (trueSigmaMajor / trueSigmaMinor)) < 0.08)
        #expect(fit.rSquared > 0.995)
        let fwhmNm = try #require(fit.fwhmXYNm)
        #expect(abs(fwhmNm - expectedFWHM * pixelUm * 1000.0) < 10.0)

        let ch = LoadedChannel(
            index: 0,
            label: "561 nm",
            wavelengthNm: 561,
            plane: plane,
            stats: HistogramMath.computeStats(pixels: plane.pixels),
            rawSiblingURL: nil,
            rawPlane: nil,
            display: ChannelDisplaySettings(blackPoint: 150, whitePoint: 9000, tint: ChannelTint(name: "Magenta", r: 1, g: 0.3, b: 0.8))
        )
        let ensemble = SpotPSFAnalyzer.analyzeEnsemble(spots: spots, channels: [ch], physicalSizeXUm: pixelUm)
        #expect(ensemble.totalReliable == 4)
        #expect(abs(ensemble.overallMedianFWHMPx - expectedFWHM) / expectedFWHM < 0.03)
        let chSum = try #require(ensemble.channels.first)
        #expect(chSum.meanPatch.count == 15 * 15)
        let meanCG = SpotPSFAnalyzer.renderMeanPSFCGImage(patch: chSum.meanPatch, patchSize: chSum.patchSize, tint: ch.display.tint, pixelScale: 8)
        #expect(meanCG != nil && meanCG?.width == 120 && meanCG?.height == 120)
    }

    @Test func colocalizationRegressionThresholdedMandersNarrowCostesAndConstantChannels() throws {
        let meta = TIFFMetadata(
            width: 32, height: 32, bitsPerSample: 16, samplesPerPixel: 1,
            compression: 1, photometricInterpretation: 1, isBigEndian: false,
            ifdOffset: 0, imageDescription: nil
        )
        let url = URL(fileURLWithPath: "/tmp/coloc_reg.tif")

        // 1. Thresholded Manders tM1/tM2 must exclude below-threshold noise in A under B+ pixels (and vice versa)
        var a1 = [UInt16](repeating: 0, count: 32 * 32)
        var b1 = [UInt16](repeating: 0, count: 32 * 32)
        for y in 0..<10 {
            for x in 0..<10 { a1[y * 32 + x] = 5000; b1[y * 32 + x] = 5000 } // 100 A+B+
        }
        for y in 0..<10 {
            for x in 10..<30 { a1[y * 32 + x] = 200; b1[y * 32 + x] = 5000 } // 200 A-B+ (below-threshold A noise!)
        }
        for y in 10..<20 {
            for x in 0..<10 { a1[y * 32 + x] = 5000; b1[y * 32 + x] = 300 } // 100 A+B- (below-threshold B noise!)
        }
        let mRes = try #require(ColocalizationEngine.analyze(
            planeA: TIFFPlane(url: url, metadata: meta, pixels: a1), labelA: "A",
            planeB: TIFFPlane(url: url, metadata: meta, pixels: b1), labelB: "B",
            manualThresholdA: 2000, manualThresholdB: 2000
        ))
        let expectedM1 = 500_000.0 / 1_040_000.0
        let expectedM2 = 500_000.0 / 1_530_000.0
        #expect(abs(mRes.mandersM1 - expectedM1) < 1e-6)
        #expect(abs(mRes.mandersM2 - expectedM2) < 1e-6)

        // 2. Narrow-range channel Costes (span < 127) must not distort stepB and must find clean foreground thresholds
        let w = 64, h = 64
        let meta64 = TIFFMetadata(
            width: w, height: h, bitsPerSample: 16, samplesPerPixel: 1,
            compression: 1, photometricInterpretation: 1, isBigEndian: false,
            ifdOffset: 0, imageDescription: nil
        )
        var aNarrow = [UInt16](repeating: 1, count: w * h)
        var bNarrow = [UInt16](repeating: 2, count: w * h)
        for y in 16..<40 {
            for x in 16..<40 {
                let v = UInt16(20 + ((x - 16) + (y - 16)) / 2) // 20...43 -> spanA = 42 < 127
                aNarrow[y * w + x] = v
                bNarrow[y * w + x] = v + 5                     // 25...48 -> spanB = 46 < 127
            }
        }
        let narrowRes = try #require(ColocalizationEngine.analyze(
            planeA: TIFFPlane(url: url, metadata: meta64, pixels: aNarrow), labelA: "NarrowA",
            planeB: TIFFPlane(url: url, metadata: meta64, pixels: bNarrow), labelB: "NarrowB"
        ))
        #expect(narrowRes.thresholdA >= 15 && narrowRes.thresholdA <= 25)
        #expect(narrowRes.thresholdB >= 20 && narrowRes.thresholdB <= 30)
        #expect(narrowRes.mandersM1 > 0.80 && narrowRes.mandersM2 > 0.70)
        #expect(narrowRes.pearsonAboveThreshold > 0.99 && narrowRes.pearsonAboveThreshold <= 1.0)

        // 3. Anti-correlated channels fall back to Otsu (not pinned at 99.2% of max) with valid r_thr in [-1, 1]
        var aAnti = [UInt16](repeating: 100, count: w * h)
        var bAnti = [UInt16](repeating: 10_000, count: w * h)
        for y in 12..<44 {
            for x in 12..<44 { aAnti[y * w + x] = 10_000; bAnti[y * w + x] = 100 }
        }
        let antiRes = try #require(ColocalizationEngine.analyze(
            planeA: TIFFPlane(url: url, metadata: meta64, pixels: aAnti), labelA: "A",
            planeB: TIFFPlane(url: url, metadata: meta64, pixels: bAnti), labelB: "Anti"
        ))
        #expect(antiRes.pearsonR < -0.9)
        #expect(antiRes.thresholdA > 100 && antiRes.thresholdA < 9_500)
        #expect(antiRes.thresholdB > 100 && antiRes.thresholdB < 9_500)
        #expect(antiRes.pearsonAboveThreshold >= -1.0 && antiRes.pearsonAboveThreshold <= 1.0)

        // 4. Constant channel returns liICQ == 0.0 (not -0.5) and valid r_thr in [-1, 1]
        let constPlane = TIFFPlane(url: url, metadata: meta64, pixels: [UInt16](repeating: 500, count: w * h))
        let constRes = try #require(ColocalizationEngine.analyze(
            planeA: constPlane, labelA: "Const",
            planeB: TIFFPlane(url: url, metadata: meta64, pixels: aAnti), labelB: "Var"
        ))
        #expect(constRes.liICQ == 0.0)
        #expect(constRes.pearsonR == 0.0)
        #expect(constRes.pearsonAboveThreshold >= -1.0 && constRes.pearsonAboveThreshold <= 1.0)

        // 5. High-pedestal r_thr has zero catastrophic cancellation and stays clamped to [-1, 1]
        let highW = 200, highH = 200
        let highMeta = TIFFMetadata(
            width: highW, height: highH, bitsPerSample: 16, samplesPerPixel: 1,
            compression: 1, photometricInterpretation: 1, isBigEndian: false,
            ifdOffset: 0, imageDescription: nil
        )
        var hpA = [UInt16](repeating: 65_000, count: highW * highH)
        var hpB = [UInt16](repeating: 65_000, count: highW * highH)
        for i in 0..<(highW * highH) where i % 2 == 1 {
            hpA[i] = 65_001
            hpB[i] = 65_001
        }
        let hpRes = try #require(ColocalizationEngine.analyze(
            planeA: TIFFPlane(url: url, metadata: highMeta, pixels: hpA), labelA: "HighA",
            planeB: TIFFPlane(url: url, metadata: highMeta, pixels: hpB), labelB: "HighB",
            manualThresholdA: 60_000, manualThresholdB: 60_000
        ))
        #expect(hpRes.pearsonAboveThreshold >= -1.0 && hpRes.pearsonAboveThreshold <= 1.0)
        #expect(abs(hpRes.pearsonAboveThreshold - 1.0) < 1e-9)
    }

    @Test func thresholdEngineTrianglePicksValleyNotProtrudingSecondaryPeak() {
        // Dark-background bimodal histogram (0...255 -> 1:1 bin mapping) where secondary foreground peak
        // at bin 220 protrudes farther ABOVE the peak-to-tail chord (~8071) than the valley at bin 105
        // drops BELOW it (~6022). Old abs(...) picked 220; signed distance strictly picks the valley!
        var histRight = [Int](repeating: 0, count: 65536)
        histRight[0] = 10
        histRight[10] = 10_000 // primary background peak (bin 10)
        for b in 11..<255 {
            let chord = Int((10_000.0 * Double(255 - b) / 245.0).rounded())
            histRight[b] = chord
        }
        for b in 105...115 { histRight[b] = 100 } // deep valley below chord
        histRight[220] = 9_500                    // secondary peak protruding far ABOVE chord
        histRight[255] = 10                       // tail endpoint (bin 255)

        let tRight = ThresholdEngine.autoThreshold(method: .triangle, histogram65536: histRight)
        #expect(tRight >= 105 && tRight <= 120, "Expected valley threshold near 105...116, got \(tRight)")

        // Mirrored bright-background bimodal histogram (searchRight == false)
        var histLeft = [Int](repeating: 0, count: 65536)
        histLeft[0] = 10
        for b in 1..<245 {
            let chord = Int((10_000.0 * Double(b) / 245.0).rounded())
            histLeft[b] = chord
        }
        histLeft[35] = 9_500                      // protruding secondary peak ABOVE chord
        for b in 140...150 { histLeft[b] = 100 }  // deep valley below chord
        histLeft[245] = 10_000                    // primary peak on right (bin 245)
        histLeft[255] = 10

        let tLeft = ThresholdEngine.autoThreshold(method: .triangle, histogram65536: histLeft)
        #expect(tLeft >= 135 && tLeft <= 155, "Expected valley threshold near 140...150, got \(tLeft)")
    }

    @Test func timeSeriesChannelCurveUsesFirstPositiveBaselineAndSafeAllZero() {
        let darkStart = TimeSeriesChannelCurve(
            channelIndex: 0, label: "488 nm", tint: .green,
            meanByT: [0.0, 1000.0, 800.0, 600.0]
        )
        #expect(darkStart.normalizedByT.count == 4)
        #expect(abs(darkStart.normalizedByT[0] - 0.0) < 1e-9)
        #expect(abs(darkStart.normalizedByT[1] - 1.0) < 1e-9)
        #expect(abs(darkStart.normalizedByT[2] - 0.8) < 1e-9)
        #expect(abs(darkStart.normalizedByT[3] - 0.6) < 1e-9)
        #expect(abs(darkStart.retentionFraction - 0.6) < 1e-9)
        #expect(abs(darkStart.bleachingPercent - 40.0) < 1e-9)

        let allZero = TimeSeriesChannelCurve(
            channelIndex: 1, label: "637 nm", tint: .cyan,
            meanByT: [0.0, 0.0, 0.0]
        )
        #expect(allZero.normalizedByT == [0.0, 0.0, 0.0])
        #expect(allZero.retentionFraction == 1.0)
        #expect(allZero.bleachingPercent == 0.0)
    }

    @Test func roiMeasurementAnisotropicPerimeterOneDAreaNilAndHighPedestalStdDev() throws {
        let w = 512, h = 512
        var pixels = [UInt16](repeating: 65_000, count: w * h)
        for y in 0..<h {
            for x in 0..<w where (x + y) % 2 == 1 {
                pixels[y * w + x] = 65_001
            }
        }
        let pxX = 0.5
        let pxY = 2.0
        let url = URL(fileURLWithPath: "/tmp/aniso_roi.tif")
        let meta = TIFFMetadata(
            width: w, height: h, bitsPerSample: 16, samplesPerPixel: 1,
            compression: 1, photometricInterpretation: 1, isBigEndian: false,
            ifdOffset: 0, imageDescription: nil, physicalSizeXUm: pxX, physicalSizeYUm: pxY
        )
        let plane = TIFFPlane(url: url, metadata: meta, pixels: pixels)
        let ch = LoadedChannel(
            index: 0, label: "488 nm", wavelengthNm: 488, plane: plane,
            stats: HistogramMath.computeStats(pixels: pixels), rawSiblingURL: nil, rawPlane: nil,
            display: ChannelDisplaySettings(blackPoint: 64_000, whitePoint: 65_535, tint: .green)
        )
        let bundle = ChannelBundle(
            title: "aniso", sourceDirectory: url.deletingLastPathComponent(),
            width: w, height: h, channels: [ch],
            physicalSizeXUm: pxX, physicalSizeYUm: pxY, sourceURLs: [url]
        )

        let rectROI = ImageJROI.rectangle(name: "AnisoRect", rect: CGRect(x: 10, y: 10, width: 10, height: 20))
        let lineROI = ImageJROI.line(name: "DiagLine", start: CGPoint(x: 10, y: 10), end: CGPoint(x: 16, y: 18))
        let ovalROI = ImageJROI.oval(name: "AnisoOval", rect: CGRect(x: 20, y: 20, width: 20, height: 10))
        let fullROI = ImageJROI.rectangle(name: "FullHighPedestal", rect: CGRect(x: 0, y: 0, width: w, height: h))

        let results = ROIMeasurementEngine.measure(rois: [rectROI, lineROI, ovalROI, fullROI], in: bundle)
        #expect(results.count == 4)

        // Rect 10x20 px with (0.5, 2.0) um/px -> perim = 2*(5 + 40) = 90 um, area = 200 * 1.0 = 200 um^2
        #expect(abs(results[0].perimeterPx - 60.0) < 1e-6)
        #expect(abs((results[0].perimeterUm ?? 0) - 90.0) < 1e-6)
        #expect(abs((results[0].areaUm2 ?? 0) - 200.0) < 1e-6)

        // 1D line ROI: areaUm2 MUST be nil, anisotropic length = hypot(6*0.5, 8*2.0) = hypot(3, 16)
        #expect(results[1].areaUm2 == nil)
        #expect(abs(results[1].perimeterPx - 10.0) < 1e-6)
        #expect(abs((results[1].perimeterUm ?? 0) - hypot(3.0, 16.0)) < 1e-6)

        // Oval 20x10 px -> scaled semi-axes a = 10*0.5 = 5.0 um, b = 5*2.0 = 10.0 um (Ramanujan)
        let a = 5.0, b = 10.0
        let hOval = pow(a - b, 2) / pow(a + b, 2)
        let expectedOvalPerim = Double.pi * (a + b) * (1.0 + (3.0 * hOval) / (10.0 + sqrt(4.0 - 3.0 * hOval)))
        #expect(abs((results[2].perimeterUm ?? 0) - expectedOvalPerim) < 1e-6)
        #expect(results[2].areaUm2 != nil)

        // Large high-pedestal ROI (262,144 pixels alternating 65000/65001): exact sample StdDev without cancellation
        let fullCh = try #require(results[3].channels.first)
        let n = Double(w * h)
        let expectedStdDev = sqrt(0.25 * n / (n - 1.0))
        #expect(abs(fullCh.mean - 65_000.5) < 1e-9)
        #expect(abs(fullCh.stdDev - expectedStdDev) < 1e-6)
    }

    @Test func cellposeAndSpotiflowDriversSliceIMSXYTIFFAxesAndSafeROIMask() throws {
        let w = 64, h = 64
        let url = URL(fileURLWithPath: "/tmp/stack_12ch.ims")
        let meta = TIFFMetadata(
            width: w, height: h, bitsPerSample: 16, samplesPerPixel: 1,
            compression: 1, photometricInterpretation: 1, isBigEndian: false,
            ifdOffset: 0, imageDescription: nil
        )
        let plane = TIFFPlane(url: url, metadata: meta, pixels: [UInt16](repeating: 100, count: w * h))
        let ch = LoadedChannel(
            index: 0, label: "488 nm", wavelengthNm: 488, plane: plane,
            stats: HistogramMath.computeStats(pixels: plane.pixels), rawSiblingURL: nil, rawPlane: nil,
            display: ChannelDisplaySettings(blackPoint: 0, whitePoint: 65535, tint: .green)
        )
        let bundle = ChannelBundle(
            title: "stack_12ch.ims", sourceDirectory: url.deletingLastPathComponent(),
            width: w, height: h, channels: [ch], sourceURLs: [url]
        )

        let cpSpec = CellposeRunner.buildSpec(
            bundle: bundle,
            config: CellposeRunConfig(modelNameOrPath: "cpsam", primaryChannelIndex: 0),
            currentZ: 3, useMIP: false, currentT: 2
        )
        #expect(cpSpec.channels.first?.tIndex == 2)
        let cpFiles = try CellposeRunner.prepareExecutionFiles(spec: cpSpec)
        defer {
            try? FileManager.default.removeItem(at: cpFiles.scriptURL)
            try? FileManager.default.removeItem(at: cpFiles.specURL)
        }
        let cpScript = try String(contentsOf: cpFiles.scriptURL, encoding: .utf8)

        let sfSpec = SpotiflowRunner.buildSpec(
            bundle: bundle,
            runs: SpotiflowRunner.singleDefaultPreset(for: bundle),
            currentZ: 3, useMIP: false, currentT: 2
        )
        #expect(sfSpec.channels.first?.tIndex == 2)
        let sfFiles = try SpotiflowRunner.prepareExecutionFiles(spec: sfSpec)
        defer {
            try? FileManager.default.removeItem(at: sfFiles.scriptURL)
            try? FileManager.default.removeItem(at: sfFiles.specURL)
        }
        let sfScript = try String(contentsOf: sfFiles.scriptURL, encoding: .utf8)

        for script in [cpScript, sfScript] {
            #expect(script.contains("ImageSizeY"))
            #expect(script.contains("ImageSizeX"))
            #expect(script.contains("[:y_len, :x_len]"))
            #expect(script.contains("TimePoint "))
            #expect(script.contains("series[0].axes"))
            #expect(script.contains("<= 12"))
            #expect(script.contains("ext == \".npy\""))
            #expect(script.contains("from PIL import Image"))
            #expect(script.contains("min(full_w - x0, max(1, int(roi[\"width\"])))"))
            #expect(script.contains("min(full_h - y0, max(1, int(roi[\"height\"])))"))
        }
        #expect(cpScript.contains("build_roi_interior_mask(roi, x0, y0, masks_sub.shape[1], masks_sub.shape[0])"))
    }
}
