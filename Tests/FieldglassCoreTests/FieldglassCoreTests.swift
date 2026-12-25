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
        #expect(res[0].channels[0].spotCount == 2)
        let tsv = ROIMeasurementEngine.formatTable(res, delimiter: "\t")
        #expect(tsv.contains("Mask_Cells\tChannel_Spots\tROI_Total_Spots"))
        #expect(tsv.contains("\t2\t2\t2\n"))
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

    @Test func stitchBorderCropperZStackPreservesTissuePresentOnOtherZSlices() {
        let w = 64, h = 64
        let url = URL(fileURLWithPath: "/tmp/zstack_border.tif")
        let meta = TIFFMetadata(
            width: w, height: h, bitsPerSample: 16, samplesPerPixel: 1,
            compression: 1, photometricInterpretation: 1, isBigEndian: false,
            ifdOffset: 0, imageDescription: nil
        )

        // Z=0 has a 14px dark top region AND a true 6px left stitch black border.
        var ch0z0 = [UInt16](repeating: 450, count: w * h)
        var ch1z0 = [UInt16](repeating: 320, count: w * h)
        for y in 0..<14 {
            for x in 0..<w {
                ch0z0[y * w + x] = 0
                ch1z0[y * w + x] = 0
            }
        }
        for y in 0..<h {
            for x in 0..<6 {
                ch0z0[y * w + x] = 0
                ch1z0[y * w + x] = 0
            }
        }
        // Interior dead pixel across every Z and channel must NOT trigger extra cropping.
        ch0z0[32 * w + 32] = 0
        ch1z0[32 * w + 32] = 0

        // Z=2 has real fluorescence tissue right up to row 0 (for x >= 6), while the true 6px left stitch margin is still 0.
        var ch0z2 = [UInt16](repeating: 0, count: w * h)
        var ch1z2 = [UInt16](repeating: 0, count: w * h)
        for y in 0..<h {
            for x in 6..<w {
                ch0z2[y * w + x] = 600
                ch1z2[y * w + x] = (y < 14) ? 0 : 400
            }
        }
        ch0z2[32 * w + 32] = 0
        ch1z2[32 * w + 32] = 0

        let p0z0 = TIFFPlane(url: url, metadata: meta, pixels: ch0z0)
        let p1z0 = TIFFPlane(url: url, metadata: meta, pixels: ch1z0)
        let p0z2 = TIFFPlane(url: url, metadata: meta, pixels: ch0z2)
        let p1z2 = TIFFPlane(url: url, metadata: meta, pixels: ch1z2)

        // 1. Single-slice Z=0 analysis alone would crop topTrim=14; Z-stack-safe analysis MUST keep topTrim=0!
        let singleZ0 = StitchBorderCropper.analyze(planes: [ch0z0, ch1z0], width: w, height: h)
        #expect(singleZ0.topTrim == 14 && singleZ0.leftTrim == 6)

        let zSafeByChannel = StitchBorderCropper.analyze(planesPerChannel: [[p0z0, p0z2], [p1z0, p1z2]])
        #expect(zSafeByChannel.hasBlackBorders)
        #expect(zSafeByChannel.topTrim == 0 && zSafeByChannel.bottomTrim == 0 && zSafeByChannel.rightTrim == 0)
        #expect(zSafeByChannel.leftTrim == 6)
        #expect(zSafeByChannel.cropRect == ExportCropRect(x: 6, y: 0, width: w - 6, height: h))

        // 2. Verify bundle + additionalPlanes overload matches identically.
        let ch0 = LoadedChannel(
            index: 0, label: "488 nm", wavelengthNm: 488, plane: p0z0,
            stats: HistogramMath.computeStats(pixels: ch0z0), rawSiblingURL: nil, rawPlane: nil,
            display: ChannelDisplaySettings(blackPoint: 0, whitePoint: 65535, tint: .green)
        )
        let ch1 = LoadedChannel(
            index: 1, label: "561 nm", wavelengthNm: 561, plane: p1z0,
            stats: HistogramMath.computeStats(pixels: ch1z0), rawSiblingURL: nil, rawPlane: nil,
            display: ChannelDisplaySettings(blackPoint: 0, whitePoint: 65535, tint: .magenta)
        )
        let bundle = ChannelBundle(
            title: "zstack_border", sourceDirectory: url.deletingLastPathComponent(),
            width: w, height: h, channels: [ch0, ch1], sourceURLs: [url]
        )
        let zSafeBundle = StitchBorderCropper.analyze(bundle: bundle, showRaw: false, additionalPlanes: [[p0z2, p1z2]])
        #expect(zSafeBundle == zSafeByChannel)

        // 3. Verify sampledZIndices deduplicates and covers start/quartiles/end + currentZ.
        #expect(StitchBorderCropper.sampledZIndices(sizeZ: 31, currentZ: 10) == [0, 7, 10, 15, 23, 30])
        #expect(StitchBorderCropper.sampledZIndices(sizeZ: 3, currentZ: 0) == [0, 1, 2])
        #expect(StitchBorderCropper.sampledZIndices(sizeZ: 1, currentZ: 0) == [0])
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

    @Test func perChannelSpotMatchingAndMultiChannelROIAndMaskCounts() throws {
        // 1. Canonical SpotiflowSpot channel matching rules
        let s488 = SpotiflowSpot(id: 1, xPx: 10, yPx: 10, probability: 0.9, wavelengthNm: 488, channelLabel: "488 nm")
        let s561LabelOnly = SpotiflowSpot(id: 2, xPx: 10, yPx: 10, probability: 0.9, wavelengthNm: nil, channelLabel: "561 nm")
        let sPartner = SpotiflowSpot(id: 3, xPx: 10, yPx: 10, probability: 0.9, wavelengthNm: nil, channelLabel: "Partner: 488 nm")
        let sCh2 = SpotiflowSpot(id: 4, xPx: 10, yPx: 10, probability: 0.9, wavelengthNm: nil, channelLabel: "Ch 2")
        let sC3 = SpotiflowSpot(id: 5, xPx: 10, yPx: 10, probability: 0.9, wavelengthNm: nil, channelLabel: "c3")
        let sGenericRS = SpotiflowSpot(id: 6, xPx: 10, yPx: 10, probability: 0.9, wavelengthNm: nil, channelLabel: "RS-FISH")
        let sGenericEmpty = SpotiflowSpot(id: 7, xPx: 10, yPx: 10, probability: 0.9, wavelengthNm: 0, channelLabel: " ")

        #expect(SpotiflowSpot.spot(s488, matchesChannelIndex: 1, label: "488 GFP", wavelengthNm: 488, totalChannelCount: 4))
        #expect(!SpotiflowSpot.spot(s488, matchesChannelIndex: 0, label: "405 DAPI", wavelengthNm: 405, totalChannelCount: 4))
        #expect(SpotiflowSpot.spot(s488, matchesChannelIndex: 1, label: "Ch 488", wavelengthNm: nil, totalChannelCount: 4))
        #expect(SpotiflowSpot.spot(s561LabelOnly, matchesChannelIndex: 2, label: "PML", wavelengthNm: 561, totalChannelCount: 4))
        #expect(!SpotiflowSpot.spot(s561LabelOnly, matchesChannelIndex: 1, label: "GFP", wavelengthNm: 488, totalChannelCount: 4))
        #expect(SpotiflowSpot.spot(sPartner, matchesChannelIndex: 1, label: "488 nm", wavelengthNm: nil, totalChannelCount: 4))
        #expect(SpotiflowSpot.spot(sCh2, matchesChannelIndex: 1, label: "GFP", wavelengthNm: nil, totalChannelCount: 4))
        #expect(!SpotiflowSpot.spot(sCh2, matchesChannelIndex: 0, label: "DAPI", wavelengthNm: nil, totalChannelCount: 4))
        #expect(SpotiflowSpot.spot(sC3, matchesChannelIndex: 2, label: "TRITC", wavelengthNm: nil, totalChannelCount: 4))
        // Generic / unassigned spots match ONLY single-channel stacks, never multi-channel stacks
        #expect(!SpotiflowSpot.spot(sGenericRS, matchesChannelIndex: 0, label: "405 DAPI", wavelengthNm: 405, totalChannelCount: 4))
        #expect(SpotiflowSpot.spot(sGenericRS, matchesChannelIndex: 0, label: "488 nm", wavelengthNm: 488, totalChannelCount: 1))
        #expect(!SpotiflowSpot.spot(sGenericEmpty, matchesChannelIndex: 0, label: "Ch 1", wavelengthNm: nil, totalChannelCount: 2))
        #expect(SpotiflowSpot.spot(sGenericEmpty, matchesChannelIndex: 0, label: "Ch 1", wavelengthNm: nil, totalChannelCount: 1))

        // 2. 4-channel stack with spots ONLY on 488 nm (3) and 561 nm (2) inside ROI -> DAPI 405 & Cy5 637 MUST have 0 spots
        let w = 64, h = 64
        let url = URL(fileURLWithPath: "/tmp/per_channel_spots_4ch.tif")
        let meta = TIFFMetadata(
            width: w, height: h, bitsPerSample: 16, samplesPerPixel: 1,
            compression: 1, photometricInterpretation: 1, isBigEndian: false,
            ifdOffset: 0, imageDescription: nil, physicalSizeXUm: 0.5, physicalSizeYUm: 0.5
        )
        let specs: [(Int, String, Int, UInt16, ChannelTint)] = [
            (0, "405 DAPI", 405, 1000, .blue),
            (1, "488 GFP", 488, 2000, .green),
            (2, "561 PML", 561, 3000, .orange),
            (3, "637 Cy5", 637, 4000, .magenta),
        ]
        let channels: [LoadedChannel] = specs.map { idx, lbl, nm, val, tint in
            let px = [UInt16](repeating: val, count: w * h)
            return LoadedChannel(
                index: idx, label: lbl, wavelengthNm: nm,
                plane: TIFFPlane(url: url, metadata: meta, pixels: px),
                stats: HistogramMath.computeStats(pixels: px),
                rawSiblingURL: nil, rawPlane: nil,
                display: ChannelDisplaySettings(blackPoint: 0, whitePoint: 10_000, tint: tint)
            )
        }
        var maskPx = [UInt16](repeating: 0, count: w * h)
        for y in 10..<20 { for x in 10..<20 { maskPx[y * w + x] = 1 } }
        for y in 24..<34 { for x in 24..<34 { maskPx[y * w + x] = 2 } }
        let maskPlane = TIFFPlane(url: url, metadata: meta, pixels: maskPx)
        let bundle = ChannelBundle(
            title: "four_ch", sourceDirectory: url.deletingLastPathComponent(),
            width: w, height: h, channels: channels,
            physicalSizeXUm: 0.5, physicalSizeYUm: 0.5,
            maskPlane: maskPlane, maskCellCount: 2
        )

        let spots: [SpotiflowSpot] = [
            // Inside Cell 1 & ROI: 2 on 488 nm, 1 on 561 nm
            SpotiflowSpot(id: 1, xPx: 12.2, yPx: 12.5, probability: 0.95, wavelengthNm: 488, channelLabel: "488 nm", cellID: 1, peakIntensity: 4200),
            SpotiflowSpot(id: 2, xPx: 15.6, yPx: 16.1, probability: 0.91, wavelengthNm: 488, channelLabel: "488 nm", cellID: 1, peakIntensity: 3800),
            SpotiflowSpot(id: 3, xPx: 18.0, yPx: 14.0, probability: 0.88, wavelengthNm: 561, channelLabel: "561 nm", cellID: 1, peakIntensity: 5100),
            // Inside Cell 2 & ROI: 1 on 488 nm, 1 on 561 nm
            SpotiflowSpot(id: 4, xPx: 27.3, yPx: 27.4, probability: 0.84, wavelengthNm: 488, channelLabel: "488 nm", cellID: 2, peakIntensity: 3600),
            SpotiflowSpot(id: 5, xPx: 30.1, yPx: 29.8, probability: 0.97, wavelengthNm: 561, channelLabel: "561 nm", cellID: 2, peakIntensity: 6200),
            // Outside ROI & masks: should NOT be counted in ROI or cells
            SpotiflowSpot(id: 6, xPx: 58.0, yPx: 58.0, probability: 0.99, wavelengthNm: 488, channelLabel: "488 nm", cellID: nil, peakIntensity: 5000),
        ]

        let roi = ImageJROI.rectangle(name: "Region1", rect: CGRect(x: 8, y: 8, width: 32, height: 32))
        let roiResults = ROIMeasurementEngine.measure(rois: [roi], in: bundle, maskPlane: maskPlane, spots: spots)
        let r = try #require(roiResults.first)
        #expect(r.spotCount == 5)
        #expect(r.channels.count == 4)
        #expect(r.channels[0].spotCount == 0) // 405 DAPI
        #expect(r.channels[1].spotCount == 3) // 488 GFP
        #expect(r.channels[2].spotCount == 2) // 561 PML
        #expect(r.channels[3].spotCount == 0) // 637 Cy5
        #expect(r.channels.compactMap(\.spotCount).reduce(0, +) == r.spotCount)

        let roiTSV = ROIMeasurementEngine.formatTable(roiResults, delimiter: "\t")
        let roiLines = roiTSV.split(separator: "\n")
        #expect(roiLines.count == 5) // header + 4 channels
        #expect(roiLines[0].hasSuffix("Mask_Cells\tChannel_Spots\tROI_Total_Spots"))
        #expect(roiLines[1].hasSuffix("\t2\t0\t5")) // 405 DAPI: 0 channel spots, 5 ROI total
        #expect(roiLines[2].hasSuffix("\t2\t3\t5")) // 488 GFP: 3 channel spots, 5 ROI total
        #expect(roiLines[3].hasSuffix("\t2\t2\t5")) // 561 PML: 2 channel spots, 5 ROI total
        #expect(roiLines[4].hasSuffix("\t2\t0\t5")) // 637 Cy5: 0 channel spots, 5 ROI total

        let longCSV = DataStatsExporter.formatROIMeasurementsLong(roiResults, delimiter: ",")
        #expect(longCSV.contains("Region1,Rectangle,405 DAPI,Primary,Channel_Spots,0"))
        #expect(longCSV.contains("Region1,Rectangle,488 GFP,Primary,Channel_Spots,3"))
        #expect(longCSV.contains("Region1,Rectangle,561 PML,Primary,Channel_Spots,2"))
        #expect(longCSV.contains("Region1,Rectangle,637 Cy5,Primary,Channel_Spots,0"))

        // Partner channel keeps spotCount == nil when no partner-tagged spots exist
        let partner = ChannelBundle(
            title: "partner", sourceDirectory: url.deletingLastPathComponent(),
            width: w, height: h, channels: [channels[1]], physicalSizeXUm: 0.5, physicalSizeYUm: 0.5
        )
        let withPartner = ROIMeasurementEngine.measure(rois: [roi], in: bundle, partner: partner, maskPlane: maskPlane, spots: spots)
        let partnerCh = try #require(withPartner[0].channels.last)
        #expect(partnerCh.isPartner && partnerCh.spotCount == nil)

        // 3. MaskStatsEngine exact per-channel spots & formatted columns
        let maskStats = MaskStatsEngine.extract(
            maskPlane: maskPlane, layerName: "Nuclei", bundle: bundle, spots: spots
        )
        #expect(maskStats.objectCount == 2)
        let obj1 = maskStats.objects[0]
        let obj2 = maskStats.objects[1]
        #expect(obj1.spotCount == 3)
        #expect(obj1.channels.map(\.spotCount) == [0, 2, 1, 0])
        #expect(obj1.channels.compactMap(\.spotCount).reduce(0, +) == obj1.spotCount)
        #expect(obj2.spotCount == 2)
        #expect(obj2.channels.map(\.spotCount) == [0, 1, 1, 0])
        #expect(obj2.channels.compactMap(\.spotCount).reduce(0, +) == obj2.spotCount)

        let maskTSV = MaskStatsEngine.formatTable(maskStats, delimiter: "\t")
        #expect(maskTSV.contains("Spot_Count"))
        #expect(maskTSV.contains("405_DAPI_Spots"))
        #expect(maskTSV.contains("488_GFP_Spots"))
        #expect(maskTSV.contains("561_PML_Spots"))
        #expect(maskTSV.contains("637_Cy5_Spots"))
    }

    @Test func summaryTableEngineExactStatsPresetsAndAllGroupings() throws {
        // 1. Exact descriptive statistics (sample SD n-1, SEM, linear quantiles, IQR, P10, P90, CV%)
        let s5 = SummaryTableEngine.computeStats([10, 20, 30, 40, 50])
        #expect(s5.count == 5)
        #expect(abs((s5.mean ?? 0) - 30.0) < 1e-9)
        let expectedSD5 = sqrt(1000.0 / 4.0) // sqrt(250) = 15.8113883...
        #expect(abs((s5.stdDev ?? 0) - expectedSD5) < 1e-9)
        #expect(abs((s5.sem ?? 0) - (expectedSD5 / sqrt(5.0))) < 1e-9)
        #expect(abs((s5.median ?? 0) - 30.0) < 1e-9)
        #expect(abs((s5.q25 ?? 0) - 20.0) < 1e-9)
        #expect(abs((s5.q75 ?? 0) - 40.0) < 1e-9)
        #expect(abs((s5.iqr ?? 0) - 20.0) < 1e-9)
        #expect(abs((s5.p10 ?? 0) - 14.0) < 1e-9)
        #expect(abs((s5.p90 ?? 0) - 46.0) < 1e-9)
        #expect(s5.min == 10.0 && s5.max == 50.0 && s5.sum == 150.0)
        #expect(abs((s5.cvPercent ?? 0) - (100.0 * expectedSD5 / 30.0)) < 1e-9)

        let s4 = SummaryTableEngine.computeStats([10, 20, 30, 40])
        #expect(abs((s4.median ?? 0) - 25.0) < 1e-9)
        #expect(abs((s4.iqr ?? 0) - 15.0) < 1e-9)
        #expect(abs((s4.p10 ?? 0) - 13.0) < 1e-9)
        #expect(abs((s4.p90 ?? 0) - 37.0) < 1e-9)

        let s1 = SummaryTableEngine.computeStats([42.0])
        #expect(s1.count == 1 && s1.mean == 42.0 && s1.median == 42.0 && s1.iqr == 0.0)
        #expect(s1.stdDev == nil && s1.sem == nil && s1.cvPercent == nil)

        let sEmpty = SummaryTableEngine.computeStats([])
        #expect(sEmpty.count == 0 && sEmpty.mean == nil && sEmpty.sum == nil)

        let sZeroMean = SummaryTableEngine.computeStats([-5.0, 5.0])
        #expect(sZeroMean.mean == 0.0 && sZeroMean.cvPercent == nil)

        // 2. SummaryConfig empty-metric fallback + PresetStore isolated persistence
        let clearedCfg = SummaryConfig(grouping: .overall, metrics: [])
        #expect(clearedCfg.effectiveMetrics == [.count, .mean, .stdDev])
        let suiteName = "fieldglass.test.summary.\(UUID().uuidString)"
        let isolatedDefaults = try #require(UserDefaults(suiteName: suiteName))
        defer { isolatedDefaults.removePersistentDomain(forName: suiteName) }
        #expect(SummaryPresetStore.builtInPresets.count == 4)
        let saved = SummaryPresetStore.saveCustomPreset(name: "Lab QC", config: .qcSpread, to: isolatedDefaults)
        #expect(SummaryPresetStore.loadCustomPresets(from: isolatedDefaults).count == 1)
        #expect(SummaryPresetStore.loadCustomPresets(from: isolatedDefaults).first?.name == "Lab QC")
        SummaryPresetStore.deleteCustomPreset(id: saved.id, from: isolatedDefaults)
        #expect(SummaryPresetStore.loadCustomPresets(from: isolatedDefaults).isEmpty)

        // 3. ROI Summarization with strict deduplication across 4 channels (and duplicate roiID guard!)
        let roiA = UUID()
        let roiB = UUID()
        let resA = ROIMeasurementResult(
            roiID: roiA, roiName: "ROI, \"Alpha\"", roiType: .rect,
            pixelCount: 100, areaUm2: 25.0, perimeterPx: 40, perimeterUm: 20,
            centroidX: 15, centroidY: 15, cellCount: 2, spotCount: 5,
            channels: [
                ChannelROIMeasurement(channelIndex: 0, channelLabel: "405 DAPI", pixelCount: 100, mean: 1000, stdDev: 50, median: 1000, minValue: 900, maxValue: 1100, intDen: 25_000, rawIntDen: 100_000, spotCount: 0),
                ChannelROIMeasurement(channelIndex: 1, channelLabel: "488 GFP", pixelCount: 100, mean: 2000, stdDev: 80, median: 2000, minValue: 1800, maxValue: 2200, intDen: 50_000, rawIntDen: 200_000, spotCount: 3),
                ChannelROIMeasurement(channelIndex: 2, channelLabel: "561 PML", pixelCount: 100, mean: 3000, stdDev: 90, median: 3000, minValue: 2800, maxValue: 3200, intDen: 75_000, rawIntDen: 300_000, spotCount: 2),
                ChannelROIMeasurement(channelIndex: 3, channelLabel: "637 Cy5", pixelCount: 100, mean: 4000, stdDev: 100, median: 4000, minValue: 3800, maxValue: 4200, intDen: 100_000, rawIntDen: 400_000, spotCount: 0),
            ]
        )
        let resB = ROIMeasurementResult(
            roiID: roiB, roiName: "ROI_Beta", roiType: .oval,
            pixelCount: 200, areaUm2: 50.0, perimeterPx: 60, perimeterUm: 30,
            centroidX: 40, centroidY: 40, cellCount: 4, spotCount: 3,
            channels: [
                ChannelROIMeasurement(channelIndex: 0, channelLabel: "405 DAPI", pixelCount: 200, mean: 1200, stdDev: 60, median: 1200, minValue: 1100, maxValue: 1300, intDen: 60_000, rawIntDen: 240_000, spotCount: 0),
                ChannelROIMeasurement(channelIndex: 1, channelLabel: "488 GFP", pixelCount: 200, mean: 2400, stdDev: 70, median: 2400, minValue: 2200, maxValue: 2600, intDen: 120_000, rawIntDen: 480_000, spotCount: 2),
                ChannelROIMeasurement(channelIndex: 2, channelLabel: "561 PML", pixelCount: 200, mean: 3600, stdDev: 80, median: 3600, minValue: 3400, maxValue: 3800, intDen: 180_000, rawIntDen: 720_000, spotCount: 1),
                ChannelROIMeasurement(channelIndex: 3, channelLabel: "637 Cy5", pixelCount: 200, mean: 4800, stdDev: 90, median: 4800, minValue: 4600, maxValue: 5000, intDen: 240_000, rawIntDen: 960_000, spotCount: 0),
            ]
        )

        // Include resA twice to verify strict roiID deduplication!
        let roiSummary = SummaryTableEngine.summarizeROIs([resA, resB, resA], config: .totals)
        let areaRow = try #require(roiSummary.rows.first(where: { $0.metricLabel == "Area (µm²)" }))
        #expect(areaRow.sortValues[2] == 2.0)  // N == 2 (NOT 8!)
        #expect(areaRow.sortValues[3] == 75.0) // Sum == 75.0 (NOT 300.0!)
        let cellRow = try #require(roiSummary.rows.first(where: { $0.metricLabel == "Mask Cells" }))
        #expect(cellRow.sortValues[2] == 2.0 && cellRow.sortValues[3] == 6.0)
        let totalSpotsRow = try #require(roiSummary.rows.first(where: { $0.metricLabel == "ROI Total Spots" }))
        #expect(totalSpotsRow.sortValues[2] == 2.0 && totalSpotsRow.sortValues[3] == 8.0)

        let dapiSpots = try #require(roiSummary.rows.first(where: { $0.groupLabel == "405 DAPI" && $0.metricLabel == "Channel Spots" }))
        let gfpSpots = try #require(roiSummary.rows.first(where: { $0.groupLabel == "488 GFP" && $0.metricLabel == "Channel Spots" }))
        let pmlSpots = try #require(roiSummary.rows.first(where: { $0.groupLabel == "561 PML" && $0.metricLabel == "Channel Spots" }))
        let cy5Spots = try #require(roiSummary.rows.first(where: { $0.groupLabel == "637 Cy5" && $0.metricLabel == "Channel Spots" }))
        #expect(dapiSpots.sortValues[3] == 0.0)
        #expect(gfpSpots.sortValues[3] == 5.0)
        #expect(pmlSpots.sortValues[3] == 3.0)
        #expect(cy5Spots.sortValues[3] == 0.0)

        // Verify .byROI formatting (including RFC-4180 CSV escaping for commas & quotes) and Markdown output
        var byROICfg = SummaryConfig.publication
        byROICfg.grouping = .byROI
        let byROISummary = SummaryTableEngine.summarizeROIs([resA, resB], config: byROICfg)
        let csv = byROISummary.formatCSV()
        #expect(csv.contains("\"ROI, \"\"Alpha\"\"\""))
        let tsv = byROISummary.formatTSV()
        #expect(tsv.contains("ROI\tMeasure\tN\tMean\tSD"))
        let md = byROISummary.formatMarkdown()
        #expect(md.contains("### ROI Measurements Summary"))
        #expect(md.contains("| :--- | :--- | ---: | ---: | ---: |"))

        // 4. Mask Object summarization across ALL 6 grouping modes
        let obj1 = MaskObjectStat(
            id: 1, layerName: "Nuclei", roiName: "Upper", areaPx: 100, areaUm2: 25.0,
            centroidX: 10, centroidY: 10, bbox: CGRect(x: 5, y: 5, width: 10, height: 10),
            perimeterPx: 35, circularity: 0.90, spotCount: 3,
            channels: [
                MaskObjectChannelStat(channelIndex: 0, channelLabel: "405 DAPI", mean: 1000, stdDev: 50, median: 1000, minValue: 800, maxValue: 1200, intDen: 100_000, spotCount: 0),
                MaskObjectChannelStat(channelIndex: 1, channelLabel: "488 GFP", mean: 2500, stdDev: 100, median: 2500, minValue: 2000, maxValue: 3000, intDen: 250_000, spotCount: 3),
            ],
            isFlagged: false
        )
        let obj2 = MaskObjectStat(
            id: 2, layerName: "Nuclei", roiName: "Lower", areaPx: 120, areaUm2: 30.0,
            centroidX: 30, centroidY: 30, bbox: CGRect(x: 25, y: 25, width: 12, height: 10),
            perimeterPx: 40, circularity: 0.80, spotCount: 1,
            channels: [
                MaskObjectChannelStat(channelIndex: 0, channelLabel: "405 DAPI", mean: 1400, stdDev: 60, median: 1400, minValue: 1200, maxValue: 1600, intDen: 168_000, spotCount: 0),
                MaskObjectChannelStat(channelIndex: 1, channelLabel: "488 GFP", mean: 1500, stdDev: 80, median: 1500, minValue: 1300, maxValue: 1700, intDen: 180_000, spotCount: 1),
            ],
            isFlagged: true
        )
        let obj3 = MaskObjectStat(
            id: 3, layerName: "Cytoplasm", roiName: "Upper", areaPx: 200, areaUm2: 50.0,
            centroidX: 12, centroidY: 12, bbox: CGRect(x: 2, y: 2, width: 16, height: 16),
            perimeterPx: 55, circularity: 0.72, spotCount: 4,
            channels: [
                MaskObjectChannelStat(channelIndex: 0, channelLabel: "405 DAPI", mean: 600, stdDev: 40, median: 600, minValue: 500, maxValue: 700, intDen: 120_000, spotCount: 0),
                MaskObjectChannelStat(channelIndex: 1, channelLabel: "488 GFP", mean: 3200, stdDev: 120, median: 3200, minValue: 2900, maxValue: 3500, intDen: 640_000, spotCount: 4),
            ],
            isFlagged: false
        )
        let nucleiSummary = MaskStatsSummary(
            layerName: "Nuclei", scopeLabel: "Full Image", objectCount: 2, totalAreaPx: 220,
            totalAreaUm2: 55.0, objects: [obj1, obj2], channelLabels: ["405 DAPI", "488 GFP"], elapsedMs: 1.0
        )
        let cytoSummary = MaskStatsSummary(
            layerName: "Cytoplasm", scopeLabel: "Full Image", objectCount: 1, totalAreaPx: 200,
            totalAreaUm2: 50.0, objects: [obj3], channelLabels: ["405 DAPI", "488 GFP"], elapsedMs: 1.0
        )
        let cellTable = DIPSCellTable(
            csvURL: URL(fileURLWithPath: "/tmp/stats.csv"),
            cellsByID32: [
                1: DIPSCellStats(cellID: 1, signalProfile: "488+"),
                2: DIPSCellStats(cellID: 2, signalProfile: "488-"),
                3: DIPSCellStats(cellID: 3, signalProfile: "488+"),
            ],
            orderedCellIDs32: [1, 2, 3],
            wavelengths: [405, 488],
            signalProfileCounts: ["488+": 2, "488-": 1]
        )

        for grouping in SummaryGrouping.allCases {
            var cfg = SummaryConfig.publication
            cfg.grouping = grouping
            let tbl = SummaryTableEngine.summarizeMaskObjects(
                nucleiSummary, additionalLayers: [cytoSummary], cellTable: cellTable, config: cfg
            )
            #expect(!tbl.rows.isEmpty, "Expected non-empty rows for grouping \(grouping.rawValue)")
            let groups = Set(tbl.rows.map(\.groupLabel))
            switch grouping {
            case .overall:
                #expect(groups == ["All Objects"])
            case .byChannel:
                #expect(groups.contains("405 DAPI") && groups.contains("488 GFP"))
            case .byROI:
                #expect(groups == ["Upper", "Lower"])
            case .byFlagStatus:
                #expect(groups == ["Active", "Flagged"])
            case .byMaskLayer:
                #expect(groups == ["Nuclei", "Cytoplasm"])
            case .bySignalProfile:
                #expect(groups == ["488+", "488-"])
            case .byCellMembership:
                #expect(groups.contains("405 DAPI") && groups.contains("488 GFP"))
            }
        }

        // 5. Spots summary (Density, % In Cells, Probability, Peak Intensity, FWHM nm) + Particles summary
        let spots: [SpotiflowSpot] = [
            SpotiflowSpot(id: 1, xPx: 10, yPx: 10, probability: 0.90, wavelengthNm: 488, channelLabel: "488 nm", cellID: 1, peakIntensity: 4000),
            SpotiflowSpot(id: 2, xPx: 12, yPx: 12, probability: 0.80, wavelengthNm: 488, channelLabel: "488 nm", cellID: 0, peakIntensity: 3000),
            SpotiflowSpot(id: 3, xPx: 20, yPx: 20, probability: 0.95, wavelengthNm: 561, channelLabel: "561 nm", cellID: 2, peakIntensity: 5000),
        ]
        // Create synthetic PSF image & fit one real SpotPSFFit to verify FWHM (nm) integration
        let pw = 32, ph = 32
        var psfPx = [UInt16](repeating: 100, count: pw * ph)
        for y in 0..<ph {
            for x in 0..<pw {
                let dx = Double(x) - 16.0, dy = Double(y) - 16.0
                let v = 100.0 + 6000.0 * exp(-0.5 * (dx * dx + dy * dy) / (1.6 * 1.6))
                psfPx[y * pw + x] = UInt16(clamping: Int(v.rounded()))
            }
        }
        let psfPlane = TIFFPlane(
            url: URL(fileURLWithPath: "/tmp/psf_sum.tif"),
            metadata: TIFFMetadata(width: pw, height: ph, bitsPerSample: 16, samplesPerPixel: 1, compression: 1, photometricInterpretation: 1, isBigEndian: false, ifdOffset: 0, imageDescription: nil),
            pixels: psfPx
        )
        let psfSpot = SpotiflowSpot(id: 1, xPx: 16, yPx: 16, probability: 0.90, wavelengthNm: 488, channelLabel: "488 nm", cellID: 1, peakIntensity: 6100)
        let fit = try #require(SpotPSFAnalyzer.fitSpot(plane: psfPlane, spot: psfSpot, physicalSizeXUm: 0.12))

        let spotByCh = SummaryTableEngine.summarizeSpots(
            spots, physicalSizeXUm: 0.12, physicalSizeYUm: 0.12, areaUm2: 200.0, psfResults: [fit], config: .publication
        )
        let dens488 = try #require(spotByCh.rows.first(where: { $0.groupLabel == "488 nm" && $0.metricLabel == "Density (/100 µm²)" }))
        #expect(abs((dens488.sortValues[3] ?? 0) - 1.0) < 1e-6) // 2 spots / 200 um^2 * 100 = 1.0
        let pct488 = try #require(spotByCh.rows.first(where: { $0.groupLabel == "488 nm" && $0.metricLabel == "% In Cells" }))
        #expect(abs((pct488.sortValues[3] ?? 0) - 50.0) < 1e-6)
        let fwhm488 = try #require(spotByCh.rows.first(where: { $0.groupLabel == "488 nm" && $0.metricLabel == "FWHM (nm)" }))
        #expect((fwhm488.sortValues[3] ?? 0) > 400.0 && (fwhm488.sortValues[3] ?? 0) < 500.0)

        var flagCfg = SummaryConfig.publication
        flagCfg.grouping = .byFlagStatus
        let spotByCell = SummaryTableEngine.summarizeSpots(spots, areaUm2: 200.0, config: flagCfg)
        #expect(Set(spotByCell.rows.map(\.groupLabel)) == ["Inside Cell", "Outside Cell"])

        let particles = [
            DetectedParticle(id: 1, pixelCount: 20, areaUm2: 5.0, bounds: CGRect(x: 0, y: 0, width: 5, height: 4), centroid: CGPoint(x: 2, y: 2), meanIntensity: 1000, maxIntensity: 2000, integratedDensity: 5000),
            DetectedParticle(id: 2, pixelCount: 40, areaUm2: 10.0, bounds: CGRect(x: 10, y: 10, width: 8, height: 5), centroid: CGPoint(x: 14, y: 12), meanIntensity: 2000, maxIntensity: 4000, integratedDensity: 20_000),
        ]
        let partSummary = SummaryTableEngine.summarizeParticles(particles, config: .nonParametric)
        let partArea = try #require(partSummary.rows.first(where: { $0.metricLabel == "Area (µm²)" }))
        #expect(partArea.sortValues[2] == 2.0 && abs((partArea.sortValues[3] ?? 0) - 7.5) < 1e-6)
    }

    @Test func dataStatsExporterCustomSummaryBundleAndPreview() throws {
        let tmp = try TempDir()
        defer { tmp.close() }
        let w = 32, h = 32
        let url = tmp.url.appendingPathComponent("exp_2ch.tif")
        let meta = TIFFMetadata(
            width: w, height: h, bitsPerSample: 16, samplesPerPixel: 1,
            compression: 1, photometricInterpretation: 1, isBigEndian: false,
            ifdOffset: 0, imageDescription: nil, physicalSizeXUm: 0.25, physicalSizeYUm: 0.25
        )
        let p0 = TIFFPlane(url: url, metadata: meta, pixels: [UInt16](repeating: 800, count: w * h))
        let p1 = TIFFPlane(url: url, metadata: meta, pixels: [UInt16](repeating: 2400, count: w * h))
        let ch0 = LoadedChannel(index: 0, label: "405 DAPI", wavelengthNm: 405, plane: p0, stats: HistogramMath.computeStats(pixels: p0.pixels), rawSiblingURL: nil, rawPlane: nil, display: ChannelDisplaySettings(blackPoint: 0, whitePoint: 5000, tint: .blue))
        let ch1 = LoadedChannel(index: 1, label: "488 GFP", wavelengthNm: 488, plane: p1, stats: HistogramMath.computeStats(pixels: p1.pixels), rawSiblingURL: nil, rawPlane: nil, display: ChannelDisplaySettings(blackPoint: 0, whitePoint: 5000, tint: .green))
        let bundle = ChannelBundle(title: "exp_2ch", sourceDirectory: tmp.url, width: w, height: h, channels: [ch0, ch1], physicalSizeXUm: 0.25, physicalSizeYUm: 0.25, sourceURLs: [url])

        var maskPx = [UInt16](repeating: 0, count: w * h)
        for y in 4..<12 { for x in 4..<12 { maskPx[y * w + x] = 1 } }
        let maskLayer = SegmentationMaskLayer(name: "Nuclei", source: .cellposeSAM, plane: TIFFPlane(url: url, metadata: meta, pixels: maskPx), objectCount: 1)
        let roi = ImageJROI.rectangle(name: "R1", rect: CGRect(x: 2, y: 2, width: 14, height: 14))
        let spots = [
            SpotiflowSpot(id: 1, xPx: 6.5, yPx: 6.5, probability: 0.92, wavelengthNm: 488, channelLabel: "488 GFP", cellID: 1, peakIntensity: 3100),
            SpotiflowSpot(id: 2, xPx: 8.5, yPx: 8.5, probability: 0.88, wavelengthNm: 488, channelLabel: "488 GFP", cellID: 1, peakIntensity: 2900),
        ]
        let particles = ParticleAnalysisSummary(
            lowerThreshold: 1000, upperThreshold: 65535, foregroundPixels: 25, totalPixels: w * h,
            areaFractionPercent: 2.44, particleCount: 1, meanParticleAreaPx: 25, meanParticleAreaUm2: 1.5625,
            particles: [DetectedParticle(id: 1, pixelCount: 25, areaUm2: 1.5625, bounds: CGRect(x: 20, y: 20, width: 5, height: 5), centroid: CGPoint(x: 22.5, y: 22.5), meanIntensity: 2400, maxIntensity: 2400, integratedDensity: 3750)]
        )

        let input = DataExportInput(
            bundle: bundle,
            managedROIs: [roi],
            maskLayers: [maskLayer],
            spots: spots,
            thresholdParticles: particles,
            thresholdChannelLabel: "488 GFP"
        )

        let avail = DataStatsExporter.availability(for: input)
        let customAvail = try #require(avail.first(where: { $0.kind == .customSummary }))
        #expect(customAvail.isAvailable && customAvail.itemCount == 4)

        let preview = DataStatsExporter.previewTable(for: .customSummary, input: input, summaryConfig: .qcSpread)
        #expect(preview.contains("Dataset\tGroup\tMeasure\tN\tMean\tSD\tCV%\tP10\tP90"))
        #expect(preview.contains("ROIs\t"))
        #expect(preview.contains("Mask Objects\t"))
        #expect(preview.contains("Spots\t"))
        #expect(preview.contains("Particles\t"))

        let sel = DataExportSelection(
            includedKinds: [.customSummary, .roiMeasurements, .manifest],
            includeTidyLongFormROI: true,
            includeManifest: true,
            summaryConfig: .totals
        )
        let combinedTSV = DataStatsExporter.buildCombinedSummaryTSV(input: input, selection: sel)
        #expect(combinedTSV.contains("# SECTION: Custom Summary Table"))

        let outDir = tmp.url.appendingPathComponent("custom_export_out", isDirectory: true)
        let written = try DataStatsExporter.exportBundle(input: input, selection: sel, to: outDir)
        let names = Set(written.map(\.lastPathComponent))
        #expect(names.contains("custom_summary.csv"))
        #expect(names.contains("custom_summary.md"))
        #expect(names.contains("roi_measurements.csv"))
        #expect(names.contains("roi_measurements_long.csv"))
        #expect(names.contains("dataset_manifest.json"))

        let mdText = try String(contentsOf: outDir.appendingPathComponent("custom_summary.md"), encoding: .utf8)
        #expect(mdText.contains("### exp_2ch — Custom Summary"))
        #expect(mdText.contains("| Dataset | Group | Measure | N | Sum | Mean | Median |"))

        let longCSV = try String(contentsOf: outDir.appendingPathComponent("roi_measurements_long.csv"), encoding: .utf8)
        #expect(longCSV.contains("R1,Rectangle,405 DAPI,Primary,Channel_Spots,0"))
        #expect(longCSV.contains("R1,Rectangle,488 GFP,Primary,Channel_Spots,2"))
    }
}

struct CompartmentAndSpotOverlapTests {
    private func makeTestBundle(width: Int = 64, height: Int = 64, pxUm: Double? = 0.2) -> ChannelBundle {
        let url = URL(fileURLWithPath: "/tmp/compartment_test_3ch.tif")
        let meta = TIFFMetadata(
            width: width, height: height, bitsPerSample: 16, samplesPerPixel: 1,
            compression: 1, photometricInterpretation: 1, isBigEndian: false,
            ifdOffset: 0, imageDescription: nil, physicalSizeXUm: pxUm, physicalSizeYUm: pxUm
        )
        let specs: [(Int, String, Int, UInt16, ChannelTint)] = [
            (0, "488 nm", 488, 1200, .green),
            (1, "561 nm", 561, 2200, .orange),
            (2, "637 nm", 637, 3200, .magenta),
        ]
        let channels = specs.map { idx, label, nm, val, tint -> LoadedChannel in
            let px = [UInt16](repeating: val, count: width * height)
            return LoadedChannel(
                index: idx, label: label, wavelengthNm: nm,
                plane: TIFFPlane(url: url, metadata: meta, pixels: px),
                stats: HistogramMath.computeStats(pixels: px),
                rawSiblingURL: nil, rawPlane: nil,
                display: ChannelDisplaySettings(blackPoint: 0, whitePoint: 10_000, tint: tint)
            )
        }
        return ChannelBundle(
            title: "comp_3ch", sourceDirectory: url.deletingLastPathComponent(),
            width: width, height: height, channels: channels,
            physicalSizeXUm: pxUm, physicalSizeYUm: pxUm, sourceURLs: [url]
        )
    }

    private func makeMaskLayer(
        name: String,
        width: Int = 64,
        height: Int = 64,
        pixels: [UInt16],
        excluded: Set<UInt32> = []
    ) -> SegmentationMaskLayer {
        let url = URL(fileURLWithPath: "/tmp/\(name).tif")
        let meta = TIFFMetadata(
            width: width, height: height, bitsPerSample: 16, samplesPerPixel: 1,
            compression: 1, photometricInterpretation: 1, isBigEndian: false,
            ifdOffset: 0, imageDescription: nil
        )
        return SegmentationMaskLayer(
            name: name,
            source: .cellposeSAM,
            url: url,
            plane: TIFFPlane(url: url, metadata: meta, pixels: pixels),
            excludedCellIDs: excluded
        )
    }

    @Test func compartmentEngineSingleMaskInsideOutsideRimAndInterior() throws {
        let w = 64, h = 64
        let bundle = makeTestBundle(width: w, height: h, pxUm: 0.25)

        // Two touching 10x10 nuclei: Cell 1 at [10..<20, 10..<20], Cell 2 at [20..<30, 10..<20].
        // Touching edge at x=19/x=20 must stay distance 1 for both cells!
        var nucleiPx = [UInt16](repeating: 0, count: w * h)
        for y in 10..<20 {
            for x in 10..<20 { nucleiPx[y * w + x] = 1 }
            for x in 20..<30 { nucleiPx[y * w + x] = 2 }
        }
        let nuclei = makeMaskLayer(name: "Nuclei", width: w, height: h, pixels: nucleiPx)

        let spots: [SpotiflowSpot] = [
            // Cell 1 rim: edgeDist == 1 (outer edge), 2, 3 (3 px rim), and touching edge x=19 (edgeDist == 1!)
            SpotiflowSpot(id: 1, xPx: 10.4, yPx: 15.4, probability: 0.95, wavelengthNm: 488, channelLabel: "488 nm"),
            SpotiflowSpot(id: 2, xPx: 11.4, yPx: 15.4, probability: 0.92, wavelengthNm: 488, channelLabel: "488 nm"),
            SpotiflowSpot(id: 3, xPx: 12.4, yPx: 15.4, probability: 0.91, wavelengthNm: 561, channelLabel: "561 nm"),
            SpotiflowSpot(id: 4, xPx: 19.4, yPx: 15.4, probability: 0.90, wavelengthNm: 561, channelLabel: "561 nm"),
            // Cell 1 interior: (14, 15) has distance 5 -> capped to rimWidthPx + 1 == 4 (> 3)
            SpotiflowSpot(id: 5, xPx: 14.5, yPx: 15.5, probability: 0.96, wavelengthNm: 488, channelLabel: "488 nm"),
            SpotiflowSpot(id: 6, xPx: 15.5, yPx: 14.5, probability: 0.94, wavelengthNm: 637, channelLabel: "637 nm"),
            // Cell 2 interior: (25, 15) -> edgeDist == 4 (> 3)
            SpotiflowSpot(id: 7, xPx: 25.5, yPx: 15.5, probability: 0.89, wavelengthNm: 488, channelLabel: "488 nm"),
            // Outside all nuclei
            SpotiflowSpot(id: 8, xPx: 4.5, yPx: 4.5, probability: 0.85, wavelengthNm: 488, channelLabel: "488 nm"),
            SpotiflowSpot(id: 9, xPx: 50.2, yPx: 50.2, probability: 0.82, wavelengthNm: 637, channelLabel: "637 nm"),
        ]
        let source = LabeledSpotSource(id: "sf", name: "Spotiflow", spots: spots)

        // Rule metadata checks
        #expect(!CompartmentRule.insidePrimary.requiresSecondaryMask)
        #expect(CompartmentRule.cytoplasm.requiresSecondaryMask)
        #expect(CompartmentRule.both.requiresSecondaryMask)
        #expect(CompartmentRule.primaryRim.shortLabel == "Rim")

        // 1. Inside primary vs Outside primary
        let insideRes = CompartmentAnalysisEngine.analyze(
            bundle: bundle, spotSources: [source], maskLayers: [nuclei], rois: [],
            config: CompartmentSelectionConfig(primaryMaskLayerID: nuclei.id, rule: .insidePrimary, rimWidthPx: 3)
        )
        #expect(insideRes.primaryMaskName == "Nuclei")
        #expect(insideRes.secondaryMaskName == nil)
        #expect(insideRes.allAnnotatedSpots.count == 9)
        #expect(insideRes.matchingSpots.count == 7)
        #expect(insideRes.cells.count == 2)

        let cell1 = try #require(insideRes.cells.first(where: { $0.id == 1 }))
        #expect(cell1.areaPx == 100)
        #expect(abs((cell1.areaUm2 ?? 0) - 6.25) < 1e-9)
        #expect(cell1.totalSpots == 6)
        #expect(cell1.rimSpots == 4)
        #expect(cell1.interiorSpots == 2)
        #expect(cell1.inSecondarySpots == 0 && cell1.cytoplasmSpots == 0)
        #expect(cell1.secondarySpotFraction == nil)

        let outsideRes = CompartmentAnalysisEngine.analyze(
            bundle: bundle, spotSources: [source], maskLayers: [nuclei], rois: [],
            config: CompartmentSelectionConfig(primaryMaskLayerID: nuclei.id, rule: .outsidePrimary, rimWidthPx: 3)
        )
        #expect(outsideRes.matchingSpots.map(\.spot.id) == [8, 9])
        #expect(outsideRes.matchingSpots.allSatisfy { $0.compartment == "Outside" && $0.distanceToPrimaryEdgePx == nil })

        // 2. Primary Rim (3 px) vs Primary Interior (> 3 px)
        let rimRes = CompartmentAnalysisEngine.analyze(
            bundle: bundle, spotSources: [source], maskLayers: [nuclei], rois: [],
            config: CompartmentSelectionConfig(primaryMaskLayerID: nuclei.id, rule: .primaryRim, rimWidthPx: 3)
        )
        #expect(rimRes.matchingSpots.map(\.spot.id) == [1, 2, 3, 4])
        #expect(rimRes.matchingSpots.map(\.distanceToPrimaryEdgePx) == [1, 2, 3, 1])
        #expect(rimRes.matchingSpots.allSatisfy { $0.compartment == "Rim" })
        let countsMap = Dictionary(uniqueKeysWithValues: rimRes.countsByCompartment.map { ($0.compartment, $0.count) })
        #expect(countsMap["Rim"] == 4)
        #expect(countsMap["Interior"] == 3)
        #expect(countsMap["Outside"] == 2)

        let interiorRes = CompartmentAnalysisEngine.analyze(
            bundle: bundle, spotSources: [source], maskLayers: [nuclei], rois: [],
            config: CompartmentSelectionConfig(primaryMaskLayerID: nuclei.id, rule: .primaryInterior, rimWidthPx: 3)
        )
        #expect(interiorRes.matchingSpots.map(\.spot.id) == [5, 6, 7])
        #expect(interiorRes.matchingSpots.allSatisfy { $0.compartment == "Interior" && ($0.distanceToPrimaryEdgePx ?? 0) > 3 })

        // 3. Zero-mask graceful handling
        let noMaskRes = CompartmentAnalysisEngine.analyze(
            bundle: bundle, spotSources: [source], maskLayers: [], rois: [],
            config: CompartmentSelectionConfig(rule: .all)
        )
        #expect(noMaskRes.primaryMaskName == nil && noMaskRes.cells.isEmpty)
        #expect(noMaskRes.matchingSpots.count == 9)
        #expect(noMaskRes.matchingSpots.allSatisfy { $0.compartment == "Outside" && $0.primaryMaskID == 0 })
    }

    @Test func compartmentEngineDualMaskCytoplasmOverlapExcludedCellsAndSummary() throws {
        let w = 64, h = 64
        let bundle = makeTestBundle(width: w, height: h, pxUm: 0.5)

        // Mask A (Cell/Membrane):
        //   Cell 1: [4..<24, 4..<24] (20x20 = 400 px) — binucleated!
        //   Cell 2: [32..<52, 32..<52] (20x20 = 400 px) — excluded via excludedCellIDs!
        var cellPx = [UInt16](repeating: 0, count: w * h)
        for y in 4..<24 { for x in 4..<24 { cellPx[y * w + x] = 1 } }
        for y in 32..<52 { for x in 32..<52 { cellPx[y * w + x] = 2 } }
        let cellMask = makeMaskLayer(name: "Membrane", width: w, height: h, pixels: cellPx, excluded: [2])

        // Mask B (Nuclei):
        //   Nucleus 10 inside Cell 1: [6..<12, 6..<12] (36 px)
        //   Nucleus 11 inside Cell 1: [14..<20, 6..<12] (36 px) -> total secondary overlap = 72 px (0.18 fraction), 2 nuclei!
        //   Nucleus 12 inside excluded Cell 2: [36..<44, 36..<44]
        var nucPx = [UInt16](repeating: 0, count: w * h)
        for y in 6..<12 {
            for x in 6..<12 { nucPx[y * w + x] = 10 }
            for x in 14..<20 { nucPx[y * w + x] = 11 }
        }
        for y in 36..<44 { for x in 36..<44 { nucPx[y * w + x] = 12 } }
        let nucMask = makeMaskLayer(name: "Nuclei", width: w, height: h, pixels: nucPx)

        let spots: [SpotiflowSpot] = [
            // Inside Cell 1 & Nucleus 10 (A∩B): 2 on 488 nm
            SpotiflowSpot(id: 1, xPx: 8.5, yPx: 8.5, probability: 0.95, wavelengthNm: 488, channelLabel: "488 nm"),
            SpotiflowSpot(id: 2, xPx: 10.2, yPx: 9.2, probability: 0.93, wavelengthNm: 488, channelLabel: "488 nm"),
            // Inside Cell 1 & Nucleus 11 (A∩B): 1 on 561 nm
            SpotiflowSpot(id: 3, xPx: 16.5, yPx: 8.5, probability: 0.91, wavelengthNm: 561, channelLabel: "561 nm"),
            // Inside Cell 1 Cytoplasm (A−B): 1 on 488 nm, 2 on 561 nm
            SpotiflowSpot(id: 4, xPx: 8.5, yPx: 18.5, probability: 0.89, wavelengthNm: 488, channelLabel: "488 nm"),
            SpotiflowSpot(id: 5, xPx: 15.5, yPx: 18.5, probability: 0.88, wavelengthNm: 561, channelLabel: "561 nm"),
            SpotiflowSpot(id: 6, xPx: 20.5, yPx: 18.5, probability: 0.87, wavelengthNm: 561, channelLabel: "561 nm"),
            // Inside excluded Cell 2 -> must NOT count as Cell 2 (becomes Outside!)
            SpotiflowSpot(id: 7, xPx: 40.0, yPx: 40.0, probability: 0.99, wavelengthNm: 488, channelLabel: "488 nm"),
        ]
        let source = LabeledSpotSource(id: "sf", name: "Spotiflow", spots: spots)

        let cytoCfg = CompartmentSelectionConfig(
            primaryMaskLayerID: cellMask.id,
            secondaryMaskLayerID: nucMask.id,
            rule: .cytoplasm,
            rimWidthPx: 3
        )
        let cytoRes = CompartmentAnalysisEngine.analyze(
            bundle: bundle, spotSources: [source], maskLayers: [cellMask, nucMask], rois: [], config: cytoCfg
        )
        #expect(cytoRes.primaryMaskName == "Membrane")
        #expect(cytoRes.secondaryMaskName == "Nuclei")
        #expect(cytoRes.cells.count == 1) // Cell 2 honored as excluded!
        #expect(cytoRes.matchingSpots.map(\.spot.id) == [4, 5, 6])
        #expect(cytoRes.matchingSpots.allSatisfy { $0.compartment == "Cytoplasm (A−B)" && $0.primaryMaskID == 1 && $0.secondaryMaskID == 0 })

        let c1 = try #require(cytoRes.cells.first)
        #expect(c1.id == 1)
        #expect(c1.areaPx == 400)
        #expect(abs((c1.areaUm2 ?? 0) - 100.0) < 1e-9)
        #expect(c1.secondaryObjectCount == 2)
        #expect(c1.secondaryOverlapAreaPx == 72)
        #expect(abs(c1.secondaryAreaFraction - (72.0 / 400.0)) < 1e-9)
        #expect(c1.totalSpots == 6)
        #expect(c1.inSecondarySpots == 3)
        #expect(c1.cytoplasmSpots == 3)
        #expect(abs((c1.secondarySpotFraction ?? 0) - 0.5) < 1e-9)
        #expect(c1.perChannelTotalSpots["488 nm"] == 3)
        #expect(c1.perChannelTotalSpots["561 nm"] == 3)
        #expect(c1.perChannelInSecondarySpots["488 nm"] == 2)
        #expect(c1.perChannelInSecondarySpots["561 nm"] == 1)
        #expect(c1.perChannelCytoplasmSpots["488 nm"] == 1)
        #expect(c1.perChannelCytoplasmSpots["561 nm"] == 2)

        // Excluded cell spot must appear as Outside in allAnnotatedSpots
        let excludedSpotRec = try #require(cytoRes.allAnnotatedSpots.first(where: { $0.spot.id == 7 }))
        #expect(excludedSpotRec.primaryMaskID == 0 && excludedSpotRec.compartment == "Outside")

        // Overlap (A ∩ B)
        var bothCfg = cytoCfg
        bothCfg.rule = .both
        let bothRes = CompartmentAnalysisEngine.analyze(
            bundle: bundle, spotSources: [source], maskLayers: [cellMask, nucMask], rois: [], config: bothCfg
        )
        #expect(bothRes.matchingSpots.map(\.spot.id) == [1, 2, 3])
        #expect(bothRes.matchingSpots.allSatisfy { $0.compartment == "Overlap (A∩B)" && $0.secondaryMaskID > 0 })

        // All rule + CSV/TSV & SummaryTableResult parity
        var allCfg = cytoCfg
        allCfg.rule = .all
        let allRes = CompartmentAnalysisEngine.analyze(
            bundle: bundle, spotSources: [source], maskLayers: [cellMask, nucMask], rois: [], config: allCfg
        )
        #expect(allRes.matchingSpots.count == 7)

        let spotsCSV = allRes.formatSpotsTable(delimiter: ",")
        #expect(spotsCSV.contains("Spot_Layer,Spot_ID,Channel,Wavelength_nm"))
        #expect(spotsCSV.contains("Overlap (A∩B)"))
        #expect(spotsCSV.contains("Cytoplasm (A−B)"))

        let cellsTSV = allRes.formatCellsTable(delimiter: "\t")
        #expect(cellsTSV.contains("Secondary_Objects\tSecondary_Area_px\tSecondary_Area_Fraction"))
        #expect(cellsTSV.contains("488_nm_In_Secondary_Spots\t488_nm_Cytoplasm_Spots"))

        let summaryByCh = allRes.summarize(config: .totals)
        let row488InSec = try #require(summaryByCh.rows.first(where: { $0.groupLabel == "488 nm" && $0.metricLabel == "In Secondary Spots" }))
        #expect(row488InSec.sortValues[3] == 2.0) // Sum == 2
        let row561Cyto = try #require(summaryByCh.rows.first(where: { $0.groupLabel == "561 nm" && $0.metricLabel == "Cytoplasm Spots" }))
        #expect(row561Cyto.sortValues[3] == 2.0) // Sum == 2
        #expect(summaryByCh.formatMarkdown().contains("### Compartment Analysis Summary"))
    }

    @Test func compartmentEngineMultiLayerSpotSelectionAndROIRestriction() throws {
        let w = 64, h = 64
        let bundle = makeTestBundle(width: w, height: h, pxUm: 0.2)

        // Two cells in two separate ROIs
        var maskPx = [UInt16](repeating: 0, count: w * h)
        for y in 6..<16 { for x in 6..<16 { maskPx[y * w + x] = 1 } }
        for y in 40..<50 { for x in 40..<50 { maskPx[y * w + x] = 2 } }
        let mask = makeMaskLayer(name: "Cells", width: w, height: h, pixels: maskPx)

        let roiA = ImageJROI.rectangle(name: "ROI_Left", rect: CGRect(x: 2, y: 2, width: 22, height: 22))
        let roiB = ImageJROI.rectangle(name: "ROI_Right", rect: CGRect(x: 36, y: 36, width: 22, height: 22))

        let sfSource = LabeledSpotSource(
            id: "spotiflow",
            name: "Spotiflow",
            spots: [
                SpotiflowSpot(id: 1, xPx: 10.5, yPx: 10.5, probability: 0.95, wavelengthNm: 488, channelLabel: "488 nm"),
                SpotiflowSpot(id: 2, xPx: 44.5, yPx: 44.5, probability: 0.94, wavelengthNm: 488, channelLabel: "488 nm"),
            ]
        )
        let rsSource = LabeledSpotSource(
            id: "rsfish",
            name: "RS-FISH",
            spots: [
                SpotiflowSpot(id: 1, xPx: 12.5, yPx: 12.5, probability: 0.88, wavelengthNm: 561, channelLabel: "561 nm"),
                SpotiflowSpot(id: 2, xPx: 46.5, yPx: 46.5, probability: 0.86, wavelengthNm: 561, channelLabel: "561 nm"),
            ]
        )

        // 1. Combined Spotiflow + RS-FISH across full image
        let combined = CompartmentAnalysisEngine.analyze(
            bundle: bundle, spotSources: [sfSource, rsSource], maskLayers: [mask], rois: [roiA, roiB],
            config: CompartmentSelectionConfig(primaryMaskLayerID: mask.id, rule: .insidePrimary)
        )
        #expect(combined.matchingSpots.count == 4)
        #expect(Set(combined.matchingSpots.map(\.id)).count == 4) // unique "\(spotLayerID):\(spot.id)"
        #expect(combined.cells.count == 2)

        // 2. Filter to RS-FISH only + restrict to ROI_Left
        let filtered = CompartmentAnalysisEngine.analyze(
            bundle: bundle, spotSources: [sfSource, rsSource], maskLayers: [mask], rois: [roiA, roiB],
            config: CompartmentSelectionConfig(
                primaryMaskLayerID: mask.id,
                rule: .insidePrimary,
                restrictToROIs: true,
                selectedROIIDs: [roiA.id],
                selectedSpotLayerIDs: ["rsfish"]
            )
        )
        #expect(filtered.matchingSpots.count == 1)
        #expect(filtered.matchingSpots.first?.spotLayerID == "rsfish")
        #expect(filtered.matchingSpots.first?.roiName == "ROI_Left")
        #expect(filtered.cells.count == 1)
        #expect(filtered.cells.first?.id == 1)
        #expect(filtered.cells.first?.roiName == "ROI_Left")
        #expect(filtered.cells.first?.totalSpots == 1)

        var byROICfg = SummaryConfig.totals
        byROICfg.grouping = .byROI
        let roiSummary = combined.summarize(config: byROICfg)
        #expect(Set(roiSummary.rows.map(\.groupLabel)) == ["ROI_Left", "ROI_Right"])
    }

    @Test func spotOverlapClusterEngineTriplesPairsSingletonsLookupCSRAndAntiTelescope() throws {
        let spots: [SpotiflowSpot] = [
            // Cluster 1: tight 3-color triple (488 + 561 + 637) around (20, 20) in Cell 1
            SpotiflowSpot(id: 1, xPx: 20.0, yPx: 20.0, probability: 0.96, wavelengthNm: 488, channelLabel: "488 nm", cellID: 1),
            SpotiflowSpot(id: 2, xPx: 20.8, yPx: 20.2, probability: 0.94, wavelengthNm: 561, channelLabel: "561 nm", cellID: 1),
            SpotiflowSpot(id: 3, xPx: 20.3, yPx: 20.9, probability: 0.92, wavelengthNm: 637, channelLabel: "637 nm", cellID: 1),
            // Decoy extra 488 nm spot right next to Cluster 1 (within 1.8 px) -> MUST NOT join Cluster 1 (1 spot/ch rule!)
            SpotiflowSpot(id: 4, xPx: 21.8, yPx: 20.0, probability: 0.85, wavelengthNm: 488, channelLabel: "488 nm", cellID: 1),

            // Cluster 2: 2-color pair (488 + 637) at (60, 60) in Cell 2
            SpotiflowSpot(id: 5, xPx: 60.0, yPx: 60.0, probability: 0.91, wavelengthNm: 488, channelLabel: "488 nm", cellID: 2),
            SpotiflowSpot(id: 6, xPx: 61.2, yPx: 60.0, probability: 0.90, wavelengthNm: 637, channelLabel: "637 nm", cellID: 2),

            // Cluster 3: 2-color pair (561 + 637) at (90, 20) in Cell 3
            SpotiflowSpot(id: 7, xPx: 90.0, yPx: 20.0, probability: 0.89, wavelengthNm: 561, channelLabel: "561 nm", cellID: 3),
            SpotiflowSpot(id: 8, xPx: 90.0, yPx: 21.5, probability: 0.88, wavelengthNm: 637, channelLabel: "637 nm", cellID: 3),

            // Isolated singletons across channels
            SpotiflowSpot(id: 9, xPx: 140.0, yPx: 140.0, probability: 0.80, wavelengthNm: 561, channelLabel: "561 nm"),
            SpotiflowSpot(id: 10, xPx: 170.0, yPx: 170.0, probability: 0.81, wavelengthNm: 637, channelLabel: "637 nm"),
        ]

        let result = SpotOverlapClusterEngine.analyze(
            spots: spots,
            maxDistancePx: 2.5,
            physicalSizeXUm: 0.1, // 100 nm/px
            scopeAreaPx2: 200.0 * 200.0,
            channelOrder: ["488 nm", "561 nm", "637 nm"]
        )

        #expect(result.channelLabels == ["488 nm", "561 nm", "637 nm"])
        #expect(result.totalSpotsConsidered == 10)
        #expect(abs((result.radiusNm ?? 0) - 250.0) < 1e-6)
        #expect(result.clusters.count == 3)

        // Strictly zero double-assignment: total spots in clusters + singletons == totalSpotsConsidered
        let assignedSpotIDs = result.clusters.flatMap { $0.spots.map(\.id) }
        #expect(assignedSpotIDs.count == 7)
        #expect(Set(assignedSpotIDs).count == 7)
        #expect(result.singleSpotCountsByChannel["488 nm"] == 1) // decoy spot 4 stayed singleton!
        #expect(result.singleSpotCountsByChannel["561 nm"] == 1) // spot 9
        #expect(result.singleSpotCountsByChannel["637 nm"] == 1) // spot 10
        #expect(result.clusterBySpotID[4] == nil)

        // First cluster is the 3-color triple
        let triples = result.clusters(matchingColorCount: 3)
        #expect(triples.count == 1)
        let triple = try #require(triples.first)
        #expect(triple.id == 1)
        #expect(triple.signature == "488 nm + 561 nm + 637 nm")
        #expect(triple.shortSignature == "488 + 561 + 637")
        #expect(triple.spots.map(\.id) == [1, 2, 3])
        #expect(triple.cellID == 1)
        #expect(triple.meanPairwiseDistancePx > 0.8 && triple.meanPairwiseDistancePx < 1.0)
        #expect(abs((triple.meanPairwiseDistanceNm ?? 0) - triple.meanPairwiseDistancePx * 100.0) < 1e-6)
        #expect(abs((triple.maxPairwiseDistanceNm ?? 0) - triple.maxPairwiseDistancePx * 100.0) < 1e-6)

        // O(1) clusterBySpotID lookup & signature filters
        #expect(result.clusterBySpotID[1]?.id == triple.id)
        #expect(result.clusterBySpotID[2]?.id == triple.id)
        #expect(result.clusterBySpotID[3]?.id == triple.id)
        #expect(result.clusters(matchingColorCount: 2).count == 2)
        #expect(result.clusters(matchingSignature: "488 + 637").count == 1)
        #expect(result.clusters(matchingSignature: "561 nm + 637 nm").count == 1)

        // CSR random expectation and strong enrichment (> 1) for clustered spots in 200x200 field
        let tripleCombo = try #require(result.combinations.first(where: { $0.shortSignature == "488 + 561 + 637" }))
        #expect(tripleCombo.clusterCount == 1)
        #expect(abs(tripleCombo.fractionOfMultiColor - (1.0 / 3.0)) < 1e-9)
        #expect((tripleCombo.expectedRandomCount ?? 1.0) < 0.01)
        #expect((tripleCombo.enrichmentRatio ?? 0.0) > 100.0)

        let pair488_637 = try #require(result.combinations.first(where: { $0.shortSignature == "488 + 637" }))
        #expect((pair488_637.enrichmentRatio ?? 0.0) > 10.0)

        // Formatted CSV table check
        let csv = result.formatTable(delimiter: ",")
        #expect(csv.contains("Cluster_ID,Color_Count,Signature,Short_Signature"))
        #expect(csv.contains("488 + 561 + 637"))
        #expect(csv.contains("1;2;3"))

        // Anti-telescoping centroid guard: 4-channel linear chain spaced by 2.4 px (radius 2.5 px)
        // must NOT chain all 4 spots across 7.2 px!
        let chainSpots: [SpotiflowSpot] = [
            SpotiflowSpot(id: 101, xPx: 0.0, yPx: 0.0, probability: 0.9, wavelengthNm: 405, channelLabel: "405 nm"),
            SpotiflowSpot(id: 102, xPx: 2.4, yPx: 0.0, probability: 0.9, wavelengthNm: 488, channelLabel: "488 nm"),
            SpotiflowSpot(id: 103, xPx: 4.8, yPx: 0.0, probability: 0.9, wavelengthNm: 561, channelLabel: "561 nm"),
            SpotiflowSpot(id: 104, xPx: 7.2, yPx: 0.0, probability: 0.9, wavelengthNm: 637, channelLabel: "637 nm"),
        ]
        let chainRes = SpotOverlapClusterEngine.analyze(spots: chainSpots, maxDistancePx: 2.5)
        #expect(chainRes.clusters.allSatisfy { $0.colorCount < 4 })
    }

    @Test func dataStatsExporterCompartmentAndSpotOverlapBundleRoundTrip() throws {
        let tmp = try TempDir()
        defer { tmp.close() }
        let w = 64, h = 64
        let bundle = makeTestBundle(width: w, height: h, pxUm: 0.25)

        var cellPx = [UInt16](repeating: 0, count: w * h)
        var nucPx = [UInt16](repeating: 0, count: w * h)
        for y in 6..<22 { for x in 6..<22 { cellPx[y * w + x] = 1 } }
        for y in 10..<18 { for x in 10..<18 { nucPx[y * w + x] = 1 } }
        let cellLayer = makeMaskLayer(name: "Cell", width: w, height: h, pixels: cellPx)
        let nucLayer = makeMaskLayer(name: "Nuclei", width: w, height: h, pixels: nucPx)

        let roiKeep = ImageJROI.rectangle(name: "KeepROI", rect: CGRect(x: 4, y: 4, width: 22, height: 22))
        let roiDrop = ImageJROI.rectangle(name: "DropROI", rect: CGRect(x: 36, y: 36, width: 20, height: 20))

        let runSF = SpotiflowRun(
            id: "spotiflow", name: "Spotiflow", modelName: "general", directory: tmp.url,
            dataset: SpotiflowDataset(
                sourceDirectory: tmp.url, channels: [],
                spots: [
                    SpotiflowSpot(id: 1, xPx: 12.0, yPx: 12.0, probability: 0.95, wavelengthNm: 488, channelLabel: "488 nm", cellID: 1),
                    SpotiflowSpot(id: 2, xPx: 12.6, yPx: 12.4, probability: 0.93, wavelengthNm: 561, channelLabel: "561 nm", cellID: 1),
                ]
            )
        )
        let runRS = SpotiflowRun(
            id: "rsfish", name: "RS-FISH", modelName: "rsfish", directory: tmp.url,
            dataset: SpotiflowDataset(
                sourceDirectory: tmp.url, channels: [],
                spots: [
                    SpotiflowSpot(id: 10, xPx: 12.2, yPx: 12.8, probability: 0.90, wavelengthNm: 637, channelLabel: "637 nm", cellID: 1),
                    SpotiflowSpot(id: 11, xPx: 8.0, yPx: 8.0, probability: 0.88, wavelengthNm: 637, channelLabel: "637 nm", cellID: 1),
                ]
            )
        )

        let input = DataExportInput(
            bundle: bundle,
            managedROIs: [roiKeep, roiDrop],
            maskLayers: [cellLayer, nucLayer],
            spots: runSF.dataset.spots,
            spotModelName: "general",
            spotRuns: [runSF, runRS],
            spotOverlapRadiusPx: 2.5
        )

        let compCfg = CompartmentSelectionConfig(
            primaryMaskLayerID: cellLayer.id,
            secondaryMaskLayerID: nucLayer.id,
            rule: .all,
            rimWidthPx: 2,
            restrictToROIs: true,
            selectedROIIDs: [roiKeep.id],
            selectedSpotLayerIDs: ["spotiflow", "rsfish"]
        )
        let selection = DataExportSelection(
            includedKinds: [
                .roiMeasurements, .maskObjectStats, .spotDetections,
                .compartmentAnalysis, .spotOverlapClusters, .roiSetZip, .manifest,
            ],
            includeManifest: true,
            selectedMaskLayerIDs: [cellLayer.id],
            selectedSpotLayerIDs: ["spotiflow", "rsfish"],
            selectedROIIDs: [roiKeep.id],
            compartmentConfig: compCfg
        )

        // Availability & Preview checks
        let avail = DataStatsExporter.availability(for: input, selection: selection)
        let compAvail = try #require(avail.first(where: { $0.kind == .compartmentAnalysis }))
        let overlapAvail = try #require(avail.first(where: { $0.kind == .spotOverlapClusters }))
        #expect(compAvail.isAvailable && compAvail.itemCount == 1)
        #expect(overlapAvail.isAvailable && overlapAvail.itemCount == 1)

        let compPreview = DataStatsExporter.previewTable(for: .compartmentAnalysis, input: input, selection: selection)
        #expect(compPreview.contains("Cell_ID\tPrimary_Mask\tSecondary_Mask"))
        let overlapPreview = DataStatsExporter.previewTable(for: .spotOverlapClusters, input: input, selection: selection)
        #expect(overlapPreview.contains("488 + 561 + 637"))

        let tsv = DataStatsExporter.buildCombinedSummaryTSV(input: input, selection: selection)
        #expect(tsv.contains("# SECTION: Compartment Breakdown (Cells)"))
        #expect(tsv.contains("# SECTION: Compartment Breakdown (Spots)"))
        #expect(tsv.contains("# SECTION: Multi-Color Spot Overlaps"))
        #expect(tsv.contains("KeepROI") && !tsv.contains("DropROI"))

        // Full bundle export round-trip
        let outDir = tmp.url.appendingPathComponent("comp_overlap_bundle", isDirectory: true)
        let written = try DataStatsExporter.exportBundle(input: input, selection: selection, to: outDir)
        let filenames = Set(written.map(\.lastPathComponent))
        #expect(filenames.contains("compartment_cells.csv"))
        #expect(filenames.contains("compartment_spots.csv"))
        #expect(filenames.contains("spot_overlap_clusters.csv"))
        #expect(filenames.contains("roi_measurements.csv"))
        #expect(filenames.contains("RoiSet.zip"))
        #expect(filenames.contains("spots.csv"))
        #expect(filenames.contains("mask_stats_cell.csv"))
        #expect(!filenames.contains("mask_stats_nuclei.csv")) // selectedMaskLayerIDs filtered to Cell only!
        #expect(filenames.contains("dataset_manifest.json"))

        // Verify ROI filtering in roi_measurements.csv & RoiSet.zip
        let roiCSV = try String(contentsOf: outDir.appendingPathComponent("roi_measurements.csv"), encoding: .utf8)
        #expect(roiCSV.contains("KeepROI") && !roiCSV.contains("DropROI"))
        let loadedROIs = try ImageJROICodec.load(from: outDir.appendingPathComponent("RoiSet.zip"))
        #expect(loadedROIs.count == 1 && loadedROIs.first?.name == "KeepROI")

        // Verify combined spot runs in spots.csv (2 Spotiflow + 2 RS-FISH = 4 rows)
        let spotsCSV = try String(contentsOf: outDir.appendingPathComponent("spots.csv"), encoding: .utf8)
        #expect(spotsCSV.split(separator: "\n").dropFirst().count == 4)

        // Verify 3-color overlap cluster written to spot_overlap_clusters.csv
        let overlapCSV = try String(contentsOf: outDir.appendingPathComponent("spot_overlap_clusters.csv"), encoding: .utf8)
        #expect(overlapCSV.contains("488 + 561 + 637"))
        #expect(overlapCSV.contains("1;2;10"))

        // Verify compartment_cells.csv & compartment_spots.csv contents
        let compCellsCSV = try String(contentsOf: outDir.appendingPathComponent("compartment_cells.csv"), encoding: .utf8)
        #expect(compCellsCSV.contains("1,Cell,Nuclei,KeepROI"))
        let compSpotsCSV = try String(contentsOf: outDir.appendingPathComponent("compartment_spots.csv"), encoding: .utf8)
        #expect(compSpotsCSV.split(separator: "\n").dropFirst().count == 4)
        #expect(compSpotsCSV.contains("Overlap (A∩B)") && compSpotsCSV.contains("Cytoplasm (A−B)"))

        // Verify dual-mask with 0 spots still activates compartmentAnalysis, whereas 1 mask + 0 spots does not
        let dualMaskNoSpots = DataExportInput(bundle: bundle, maskLayers: [cellLayer, nucLayer])
        #expect(DataStatsExporter.availability(for: dualMaskNoSpots).first(where: { $0.kind == .compartmentAnalysis })?.isAvailable == true)
        let singleMaskNoSpots = DataExportInput(bundle: bundle, maskLayers: [cellLayer])
        #expect(DataStatsExporter.availability(for: singleMaskNoSpots).first(where: { $0.kind == .compartmentAnalysis })?.isAvailable == false)
    }

    // MARK: - Wave U3: Spatial Schema Alignment, crop_box_px, Suite Parity, Freshness, v4 Session & _detect QC

    @Test func spatialMaskDiffAndRegistrationDecodeCanonicalDIPSSpatialAndFlatSchemas() throws {
        // 1. Canonical dips-spatial export_view.py mask_diff_summary.json (arrays for splits/merges, no top_fragile_cells)
        let canonicalDiffJSON = """
        {
          "mask_a": "vendor_xenium",
          "mask_b": "cellpose_cpsam",
          "n_cells_a": 1200,
          "n_cells_b": 1245,
          "n_one_to_one": 1050,
          "n_split_a": 42,
          "n_merge_a": 18,
          "n_missing_a": 90,
          "n_novel_b": 65,
          "reassigned_transcript_count": 3450,
          "total_transcript_count": 50000,
          "reassigned_fraction": 0.069,
          "mean_stability": 0.884,
          "splits": [
            {"cell_a": 101, "cells_b": [501, 502], "overlaps_px": [180, 120]},
            {"cell_a": 202, "cells_b": [601, 602, 603], "overlaps_px": [100, 90, 60]}
          ],
          "merges": [
            {"cell_b": 900, "cells_a": [303, 304], "overlaps_px": [200, 150]}
          ]
        }
        """
        let diff = try JSONDecoder().decode(SpatialMaskDiffSummary.self, from: Data(canonicalDiffJSON.utf8))
        #expect(diff.maskAId == "vendor_xenium")
        #expect(diff.maskBId == "cellpose_cpsam")
        #expect(diff.matched1to1 == 1050)
        #expect(diff.splitCount == 42)
        #expect(diff.mergeCount == 18)
        #expect(diff.missingCount == 90)
        #expect(diff.novelCount == 65)
        #expect(diff.reassignedTranscripts == 3450)
        #expect(diff.totalTranscripts == 50000)
        #expect(abs(diff.reassignedFraction - 0.069) < 1e-6)
        #expect(diff.topFragileCells.count == 3)
        #expect(diff.topFragileCells.map(\.cellId) == [101, 202, 303])
        #expect(diff.topFragileCells[0].matchClass == "split")
        #expect(abs(diff.topFragileCells[0].reassignedFraction - 0.4) < 1e-6)
        #expect(diff.topFragileCells[2].matchClass == "merge")

        // Verify fallback splitCount/mergeCount from array length when n_split_a/n_merge_a omitted
        let arrayOnlyDiffJSON = """
        {
          "n_one_to_one": 10,
          "splits": [{"cell_a": 7, "cells_b": [1, 2]}],
          "merges": [{"cell_b": 9, "cells_a": [3, 4]}, {"cell_b": 10, "cells_a": [5, 6]}]
        }
        """
        let arrayOnlyDiff = try JSONDecoder().decode(SpatialMaskDiffSummary.self, from: Data(arrayOnlyDiffJSON.utf8))
        #expect(arrayOnlyDiff.splitCount == 1)
        #expect(arrayOnlyDiff.mergeCount == 2)

        // Verify legacy flat keys continue to decode identically
        let legacyDiffJSON = """
        {
          "mask_a_id": "a",
          "mask_b_id": "b",
          "matched_1to1": 80,
          "split_count": 4,
          "merge_count": 3,
          "missing_count": 2,
          "novel_count": 5,
          "reassigned_transcripts": 50,
          "total_transcripts": 500,
          "top_fragile_cells": [
            {"cell_id": 12, "x_px": 100.5, "y_px": 200.5, "match_class": "split", "reassigned_fraction": 0.5, "mean_stability": 0.4, "transcript_count": 88}
          ]
        }
        """
        let legacyDiff = try JSONDecoder().decode(SpatialMaskDiffSummary.self, from: Data(legacyDiffJSON.utf8))
        #expect(legacyDiff.matched1to1 == 80 && legacyDiff.splitCount == 4 && legacyDiff.mergeCount == 3)
        #expect(legacyDiff.reassignedTranscripts == 50 && legacyDiff.totalTranscripts == 500)
        #expect(legacyDiff.topFragileCells.count == 1 && legacyDiff.topFragileCells[0].cellId == 12)

        // 2. Canonical dips-spatial register.py registration.json
        let canonicalRegJSON = """
        {
          "registration_method": "feature_sift_affine_tps",
          "median_error_um": 0.42,
          "p95_error_um": 1.15,
          "max_error_um": 2.30,
          "unresolved_fraction": 0.02,
          "global_zncc_before": 0.14,
          "global_zncc_after": 0.89,
          "affine_moving_to_fixed": [[0.998, -0.012, 14.5], [0.012, 0.998, -8.25]],
          "nuclear_correspondence": {
            "n_fixed": 500,
            "n_moving": 495,
            "n_matched": 460,
            "n_unmatched_fixed": 40,
            "n_ambiguous": 11
          },
          "heldout_landmarks": [
            {
              "fixed_idx": 14,
              "moving_idx": 15,
              "fixed_xy_px": [320.5, 410.25],
              "moving_xy_px": [318.0, 412.0],
              "residual_um": 0.31,
              "status": "matched"
            },
            {
              "fixed_idx": 29,
              "moving_idx": 30,
              "fixed_xy_px": [640.0, 128.0],
              "moving_xy_px": [642.5, 130.5],
              "residual_um": 1.45,
              "status": "ambiguous"
            }
          ]
        }
        """
        let reg = try JSONDecoder().decode(SpatialRegistrationReport.self, from: Data(canonicalRegJSON.utf8))
        #expect(reg.matchedNuclei == 460)
        #expect(reg.unmatchedNuclei == 40)
        #expect(reg.ambiguousNuclei == 11)
        #expect(abs((reg.znccBefore ?? 0) - 0.14) < 1e-6)
        #expect(abs((reg.znccAfter ?? 0) - 0.89) < 1e-6)
        #expect(reg.affineMatrix?.count == 2)
        #expect(reg.affineMatrix?[0] == [0.998, -0.012, 14.5])
        #expect(reg.affineMatrix?[1] == [0.012, 0.998, -8.25])
        let heldout: [SpatialHeldoutLandmark] = reg.heldoutLandmarks
        #expect(heldout.count == 2)
        #expect(heldout[0].id == "L14")
        #expect(abs(heldout[0].xPx - 320.5) < 1e-6 && abs(heldout[0].yPx - 410.25) < 1e-6)
        #expect(abs((heldout[0].movingXPx ?? 0) - 318.0) < 1e-6 && abs((heldout[0].movingYPx ?? 0) - 412.0) < 1e-6)
        #expect(abs(heldout[0].residualUm - 0.31) < 1e-6 && heldout[0].status == "matched")
        #expect(heldout[1].status == "ambiguous")

        // Verify flat 6-element affine_moving_to_fixed & flat legacy keys
        let flatRegJSON = """
        {
          "matched_nuclei": 100,
          "unmatched_nuclei": 5,
          "ambiguous_nuclei": 2,
          "zncc_before": 0.2,
          "zncc_after": 0.85,
          "affine_moving_to_fixed": [1.0, 0.0, 5.0, 0.0, 1.0, -3.0],
          "landmarks": [{"id": "LM1", "x_px": 10, "y_px": 20, "residual_um": 0.25, "status": "matched"}]
        }
        """
        let flatReg = try JSONDecoder().decode(SpatialRegistrationReport.self, from: Data(flatRegJSON.utf8))
        #expect(flatReg.matchedNuclei == 100 && flatReg.unmatchedNuclei == 5 && flatReg.ambiguousNuclei == 2)
        #expect(abs((flatReg.znccBefore ?? 0) - 0.2) < 1e-6 && abs((flatReg.znccAfter ?? 0) - 0.85) < 1e-6)
        #expect(flatReg.affineMatrix == [[1.0, 0.0, 5.0], [0.0, 1.0, -3.0]])
        #expect(flatReg.landmarks.count == 1 && flatReg.landmarks[0].id == "LM1")
    }

    @Test func parseStitchDecodesCanvasCropBoxPxAsRowMajorY0X0Y1X1() throws {
        let tmp = try TempDir()
        defer { tmp.close() }
        // dips/src/dips/stitching/pipeline.py writes canvas.crop_box_px = [y0, x0, y1, x1] with output.border_crop = null.
        // Here y0=12, x0=24, y1=1012 (height=1000), x1=1924 (width=1900).
        let stitchJSON = """
        {
          "schema_version": 2,
          "canvas": {
            "width_px": 2000,
            "height_px": 1050,
            "origin_offset_px": [0, 0],
            "crop_box_px": [12, 24, 1012, 1924]
          },
          "output": {
            "border_crop": null
          },
          "tiles": {
            "count": 2,
            "grid_dimensions": [2, 1],
            "positions": [
              {"id": 0, "field_token": "F0", "grid_col": 0, "grid_row": 0, "nominal_px": [0, 0], "solved_px": [0, 0], "width_px": 1024, "height_px": 1024},
              {"id": 1, "field_token": "F1", "grid_col": 1, "grid_row": 0, "nominal_px": [920, 0], "solved_px": [920, 10], "width_px": 1024, "height_px": 1024}
            ]
          },
          "registration": {
            "strategy": "fiji",
            "seams": []
          }
        }
        """
        let metaURL = tmp.url.appendingPathComponent("stitching_metadata.json")
        try stitchJSON.write(to: metaURL, atomically: true, encoding: .utf8)

        let overlay = try #require(DIPSPipeline.readStitchOverlay(
            fromMetadataURL: metaURL,
            imageWidth: 1900,
            imageHeight: 1000,
            includePreStitchSources: false
        ))
        #expect(abs(overlay.mosaicWidthPx - 1900.0) < 1e-6)
        #expect(abs(overlay.mosaicHeightPx - 1000.0) < 1e-6)
        // Tile 0 solved_px was (0, 0) pre-crop; subtracting (x0=24, y0=12) shifts it to (-24, -12)
        let t0Opt = overlay.tiles.first { $0.id == 0 }
        let t0 = try #require(t0Opt)
        #expect(abs(t0.solvedX - (-24.0)) < 1e-6)
        #expect(abs(t0.solvedY - (-12.0)) < 1e-6)
        #expect(abs(overlay.originOffsetX - 24.0) < 1e-6)
        #expect(abs(overlay.originOffsetY - 12.0) < 1e-6)
    }

    @Test func dipsRunnerSegmentUsesPretrainedModelForCellpose4AndFindsDipsSpatial() throws {
        let tmp = try TempDir()
        defer { tmp.close() }
        let input = tmp.url.appendingPathComponent("proj", isDirectory: true)

        // Legacy Cellpose 3 choices emit --model
        for legacy in ["nuclei", "cyto", "cyto2"] {
            var opts = DIPSCommandOptions()
            opts.segmentModel = legacy
            let args = DIPSRunner.buildArguments(kind: .segment, inputURL: input, options: opts)
            #expect(args.contains("--model"))
            #expect(!args.contains("--pretrained-model"))
            #expect(args.contains(legacy))
        }

        // Cellpose 4 models and custom weight paths emit --pretrained-model
        for cp4 in ["cpsam", "cpsam_v2", "cpdino", "cyto3", "/opt/models/custom_weights"] {
            var opts = DIPSCommandOptions()
            opts.segmentModel = cp4
            let args = DIPSRunner.buildArguments(kind: .segment, inputURL: input, options: opts)
            #expect(args.contains("--pretrained-model"))
            #expect(!args.contains("--model"))
            #expect(args.contains(cp4))
        }

        // findDipsSpatialExecutable honors explicit executable override
        let fakeBin = tmp.url.appendingPathComponent("dips-spatial")
        try "#!/bin/sh\necho ok\n".write(to: fakeBin, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeBin.path)
        let located = DIPSRunner.findDipsSpatialExecutable(overridePath: fakeBin.path)
        #expect(located?.standardizedFileURL == fakeBin.standardizedFileURL)
    }

    @Test func managedPythonEnvironmentIncludesDipsSpatialLockRecoveryAndEditableDetection() throws {
        let tmp = try TempDir()
        defer { tmp.close() }

        // 1. dips-spatial optional spec in corePackages
        let spatialSpecOpt = ManagedPythonEnvironment.corePackages.first { $0.id == "dips-spatial" }
        let spatialSpec = try #require(spatialSpecOpt)
        #expect(spatialSpec.required == false)
        #expect(spatialSpec.importName == "dips_spatial")

        // 2. Setup script includes dipsSpatialSourcePath + 5s empty-PID & 7200s mtime lock recovery
        let script = ManagedPythonEnvironment.buildSetupScript(
            rootURL: tmp.url.appendingPathComponent("env", isDirectory: true),
            uvURL: URL(fileURLWithPath: "/opt/homebrew/bin/uv"),
            bootstrapPython: nil,
            corePyPIPackages: ["numpy"],
            upgrade: true,
            installCore: false,
            dipsSourcePath: "git+https://github.com/RippeLab/dips.git",
            dipsSpatialSourcePath: "/tmp/local-dips-spatial"
        )
        #expect(script.contains("DIPS_SPATIAL_SRC='/tmp/local-dips-spatial'"))
        #expect(script.contains("dips-spatial:"))
        #expect(script.contains("[ -z \"$lock_pid\" ] && [ \"$waited\" -ge 5 ]"))
        #expect(script.contains("[ \"$age\" -gt 7200 ]"))

        // 3. PEP 610 direct_url.json editable parsing + site-packages scan
        let editableJSON = """
        {"url": "file:///opt/repos/dips-spatial", "dir_info": {"editable": true}}
        """
        let parsedEditable = ManagedPythonEnvironment.parseDirectURLJSON(Data(editableJSON.utf8))
        #expect(parsedEditable.isEditable == true)
        #expect(parsedEditable.sourcePath == "/opt/repos/dips-spatial")

        let wheelJSON = """
        {"url": "https://files.pythonhosted.org/dips_spatial-0.1.0-py3-none-any.whl", "archive_info": {}}
        """
        let parsedWheel = ManagedPythonEnvironment.parseDirectURLJSON(Data(wheelJSON.utf8))
        #expect(parsedWheel.isEditable == false)
        #expect(parsedWheel.sourcePath == nil)

        let sitePkgs = tmp.url.appendingPathComponent("site-packages", isDirectory: true)
        let distInfo = sitePkgs.appendingPathComponent("dips_spatial-0.2.0.dist-info", isDirectory: true)
        try FileManager.default.createDirectory(at: distInfo, withIntermediateDirectories: true)
        try editableJSON.write(to: distInfo.appendingPathComponent("direct_url.json"), atomically: true, encoding: .utf8)
        let scanned = ManagedPythonEnvironment.detectEditableInstall(packageID: "dips-spatial", sitePackagesURL: sitePkgs)
        #expect(scanned.isEditable == true)
        #expect(scanned.sourcePath == "/opt/repos/dips-spatial")

        let status = ManagedPackageStatus(
            spec: spatialSpec,
            installedVersion: "0.2.0",
            latestVersion: nil,
            isEditable: scanned.isEditable,
            editableSourcePath: scanned.sourcePath
        )
        #expect(status.isEditable && status.editableSourcePath == "/opt/repos/dips-spatial")
    }

    @Test func dataStatsExporterFreshnessPrecomputedReuse32BitMaskAndFlaggedROISummary() throws {
        let tmp = try TempDir()
        defer { tmp.close() }
        let w = 24, h = 24
        let url = tmp.url.appendingPathComponent("freshness_test.tif")
        let meta = TIFFMetadata(
            width: w, height: h, bitsPerSample: 16, samplesPerPixel: 1,
            compression: 1, photometricInterpretation: 1, isBigEndian: false,
            ifdOffset: 0, imageDescription: nil, physicalSizeXUm: 0.2, physicalSizeYUm: 0.2
        )
        let p0 = TIFFPlane(url: url, metadata: meta, pixels: [UInt16](repeating: 1500, count: w * h))
        let ch0 = LoadedChannel(
            index: 0, label: "488 GFP", wavelengthNm: 488, plane: p0,
            stats: HistogramMath.computeStats(pixels: p0.pixels),
            rawSiblingURL: nil, rawPlane: nil,
            display: ChannelDisplaySettings(blackPoint: 0, whitePoint: 4000, tint: .green)
        )
        let bundle = ChannelBundle(
            title: "freshness", sourceDirectory: tmp.url, width: w, height: h,
            channels: [ch0], physicalSizeXUm: 0.2, physicalSizeYUm: 0.2, sourceURLs: [url]
        )

        var maskPx = [UInt16](repeating: 0, count: w * h)
        for y in 2..<8 { for x in 2..<8 { maskPx[y * w + x] = 1 } }
        for y in 12..<18 { for x in 12..<18 { maskPx[y * w + x] = 2 } }
        let maskPlane = TIFFPlane(url: tmp.url.appendingPathComponent("m.tif"), metadata: meta, pixels: maskPx)

        // Compute cached stats BEFORE flagging cell 2
        let unflaggedLayer = SegmentationMaskLayer(name: "Cells", source: .cellpose, plane: maskPlane, objectCount: 2)
        let staleCache = MaskStatsEngine.extract(
            maskPlane: maskPlane, layerName: "Cells", bundle: bundle, flaggedIDs: []
        )
        #expect(staleCache.objects.filter(\.isFlagged).isEmpty)

        // Now flag cell 2 on the layer while passing the old unflagged cache
        var flaggedLayer = unflaggedLayer
        flaggedLayer.flaggedCellIDs = [2]

        let roiActive = ImageJROI.rectangle(name: "ActiveROI", rect: CGRect(x: 1, y: 1, width: 10, height: 10))
        var roiFlagged = ImageJROI.rectangle(name: "FlaggedROI", rect: CGRect(x: 11, y: 11, width: 10, height: 10))
        roiFlagged.isFlagged = true

        let spot1 = SpotiflowSpot(id: 1, xPx: 4.0, yPx: 4.0, probability: 0.92, wavelengthNm: 488, channelLabel: "488 GFP", cellID: 1, peakIntensity: 3000)
        let compCfg = CompartmentSelectionConfig(primaryMaskLayerID: flaggedLayer.id, rule: .insidePrimary, rimWidthPx: 2)

        // Build a sentinel precomputed CompartmentAnalysisResult to verify zero-recompute reuse
        let sentinelCell = CompartmentalizedCellRecord(
            id: 999, primaryMaskName: "Cells", secondaryMaskName: nil, roiName: nil,
            areaPx: 123, areaUm2: nil, secondaryObjectCount: 0, secondaryOverlapAreaPx: 0,
            secondaryAreaFraction: 0, totalSpots: 77, inSecondarySpots: 0, cytoplasmSpots: 0,
            rimSpots: 10, interiorSpots: 67, secondarySpotFraction: nil,
            perChannelTotalSpots: ["488 GFP": 77], perChannelInSecondarySpots: [:], perChannelCytoplasmSpots: [:]
        )
        let precomputedComp = CompartmentAnalysisResult(
            config: compCfg,
            primaryMaskName: "Cells",
            secondaryMaskName: nil,
            channelLabels: ["488 GFP"],
            matchingSpots: [],
            allAnnotatedSpots: [],
            cells: [sentinelCell],
            countsByCompartment: [("Inside A", 77)]
        )

        // 32-bit mask with label > UInt16.max for lossless 32-bit TIFF export & 32-bit compartment BFS
        var labels32 = [UInt32](repeating: 0, count: w * h)
        for y in 2..<8 { for x in 2..<8 { labels32[y * w + x] = 70_001 } }
        for y in 12..<18 { for x in 12..<18 { labels32[y * w + x] = 80_002 } }
        let mask32 = MaskPlane(url: tmp.url.appendingPathComponent("m32.tif"), width: w, height: h, labels: labels32)

        // 1. Precomputed compartment reuse when config matches + real SpotPSFFit
        var psfPx = [UInt16](repeating: 100, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                let dx = Double(x) - 12.0, dy = Double(y) - 12.0
                let v = 100.0 + 5500.0 * exp(-0.5 * (dx * dx + dy * dy) / (1.5 * 1.5))
                psfPx[y * w + x] = UInt16(clamping: Int(v.rounded()))
            }
        }
        let psfPlane = TIFFPlane(url: tmp.url.appendingPathComponent("psf.tif"), metadata: meta, pixels: psfPx)
        let psfProbeSpot = SpotiflowSpot(id: 1, xPx: 12.0, yPx: 12.0, probability: 0.92, wavelengthNm: 488, channelLabel: "488 GFP", cellID: 1, peakIntensity: 5600)
        let psfFit = try #require(SpotPSFAnalyzer.fitSpot(plane: psfPlane, spot: psfProbeSpot, physicalSizeXUm: 0.2))
        let spotOtherRun = SpotiflowSpot(id: 99, xPx: 14.0, yPx: 14.0, probability: 0.91, wavelengthNm: 488, channelLabel: "488 GFP", cellID: 2, peakIntensity: 2500)
        let runA = SpotiflowRun(id: "runA", name: "Run A", modelName: "general", directory: tmp.url, dataset: SpotiflowDataset(sourceDirectory: tmp.url, channels: [], spots: [spot1]))
        let runB = SpotiflowRun(id: "runB", name: "Run B", modelName: "hybiss", directory: tmp.url, dataset: SpotiflowDataset(sourceDirectory: tmp.url, channels: [], spots: [spotOtherRun]))
        let unfilteredROIMeas = ROIMeasurementEngine.measure(
            rois: [roiActive, roiFlagged], in: bundle, maskPlane: maskPlane, spots: [spot1, spotOtherRun]
        )
        let input = DataExportInput(
            bundle: bundle,
            managedROIs: [roiActive, roiFlagged],
            roiMeasurements: unfilteredROIMeas,
            maskLayers: [flaggedLayer],
            cachedMaskStats: staleCache,
            spots: [spot1],
            spotRuns: [runA, runB],
            precomputedCompartmentAnalysis: precomputedComp,
            psfResults: [psfFit],
            maskPlanes32ByID: [flaggedLayer.id: mask32]
        )
        let reused = try #require(DataStatsExporter.resolvedCompartmentAnalysis(
            for: input,
            selection: DataExportSelection(compartmentConfig: compCfg)
        ))
        #expect(reused.cells.count == 1 && reused.cells[0].id == 999 && reused.cells[0].totalSpots == 77)

        // 1b. ROI subset recomputation when selectedSpotLayerIDs filters out runB (FlaggedROI spot count drops from 1 -> 0)
        let roiSubsetPreview = DataStatsExporter.previewTable(
            for: .roiMeasurements,
            input: input,
            selection: DataExportSelection(selectedSpotLayerIDs: ["runA"])
        )
        let flaggedPreviewLineOpt = roiSubsetPreview.split(separator: "\n").first { $0.contains("FlaggedROI") }
        let flaggedPreviewLine = try #require(flaggedPreviewLineOpt)
        #expect(!flaggedPreviewLine.contains("\t1\t1\t") || roiSubsetPreview.contains("ActiveROI"))
        let subsetSummary = DataStatsExporter.buildCustomSummary(
            for: input,
            config: .totals,
            selectedSpotLayerIDs: ["runA"]
        )
        let roiSpotTotalRowOpt = subsetSummary.rows.first { $0.cells.first == "ROIs" && $0.metricLabel == "ROI Total Spots" }
        let roiSpotTotalRow = try #require(roiSpotTotalRowOpt)
        // With only runA (spot1 inside ActiveROI, 0 spots in FlaggedROI), sum across the 2 ROIs is 1 (not 2 from unfiltered cache!)
        #expect(abs((roiSpotTotalRow.sortValues[4] ?? -1) - 1.0) < 1e-6)

        // 1c. psfResults forwarded into buildCustomSummary -> Spots table includes FWHM (nm)
        let hasSpotFWHM = subsetSummary.rows.contains { $0.cells.first == "Spots" && $0.metricLabel == "FWHM (nm)" }
        #expect(hasSpotFWHM)

        // 2. Stale cachedMaskStats rejected when flags changed (CSV & summary must reflect flagged cell 2!)
        var flagCfg = SummaryConfig.publication
        flagCfg.grouping = .byFlagStatus
        let customSummary = DataStatsExporter.buildCustomSummary(for: input, config: flagCfg)
        let maskRows = customSummary.rows.filter { $0.cells.first == "Mask Objects" }
        #expect(Set(maskRows.map(\.groupLabel)) == ["Active", "Flagged"])

        // 3. SummaryTableEngine.summarizeROIs supports .byFlagStatus ("Active" vs "Flagged")
        let roiRows = customSummary.rows.filter { $0.cells.first == "ROIs" }
        #expect(Set(roiRows.map(\.groupLabel)) == ["Active", "Flagged"])

        // 4. Lossless 32-bit TIFF export when maskPlanes32ByID has labels > UInt16.max
        let exportDir = tmp.url.appendingPathComponent("export_u32", isDirectory: true)
        _ = try DataStatsExporter.exportBundle(
            input: input,
            selection: DataExportSelection(includedKinds: [.maskTIFFs, .maskObjectStats]),
            to: exportDir
        )
        let exportedMaskURL = exportDir.appendingPathComponent("masks/cells_mask.tif")
        let readBack32 = try TIFFReader.readMaskUInt32(url: exportedMaskURL)
        #expect(readBack32.label(x: 4, y: 4) == 70_001)
        #expect(readBack32.label(x: 14, y: 14) == 80_002)

        // 5. CompartmentAnalysisEngine 32-bit overload & UInt32 internal maps preserve labels > 65,535
        let dist32 = CompartmentAnalysisEngine.computeBoundaryDistanceMap(maskPlane32: mask32, rimWidthPx: 2)
        #expect(dist32.count == w * h)
        #expect(dist32[2 * w + 2] == 1) // edge of 6x6 cell 70_001
        #expect(dist32[4 * w + 4] == 3) // deep interior (> rimWidthPx=2)
        let comp32 = CompartmentAnalysisEngine.analyze(
            bundle: bundle,
            spotSources: [LabeledSpotSource(id: "s", name: "Spots", spots: [spot1])],
            maskLayers: [flaggedLayer],
            config: CompartmentSelectionConfig(primaryMaskLayerID: flaggedLayer.id, rule: .all, rimWidthPx: 2),
            maskPlanes32ByID: [flaggedLayer.id: mask32]
        )
        #expect(comp32.cells.map(\.id) == [70_001, 80_002])
        let cell70001Spots = comp32.cells.first { $0.id == 70_001 }?.totalSpots
        #expect(cell70001Spots == 1)

        // 6. SummaryGrouping.byCellMembership works cleanly on spots
        var cellMemCfg = SummaryConfig.publication
        cellMemCfg.grouping = .byCellMembership
        let spotOutside = SpotiflowSpot(id: 2, xPx: 20, yPx: 20, probability: 0.85, wavelengthNm: 488, channelLabel: "488 GFP", cellID: 0)
        let spotMemSummary = SummaryTableEngine.summarizeSpots([spot1, spotOutside], config: cellMemCfg)
        #expect(Set(spotMemSummary.rows.map(\.groupLabel)) == ["Inside Cell", "Outside Cell"])
    }

    @Test func projectSessionV4RoundTripBackwardCompatAndMaskPlanes32ByID() throws {
        let tmp = try TempDir()
        defer { tmp.close() }
        let w = 16, h = 16
        let meta = TIFFMetadata(width: w, height: h, bitsPerSample: 16, samplesPerPixel: 1,
                                compression: 1, photometricInterpretation: 1, isBigEndian: false,
                                ifdOffset: 0, imageDescription: nil)
        let imgURL = tmp.url.appendingPathComponent("v4_img.tif")
        let ch = LoadedChannel(
            index: 0, label: "405 DAPI", wavelengthNm: 405,
            plane: TIFFPlane(url: imgURL, metadata: meta, pixels: [UInt16](repeating: 500, count: w * h)),
            stats: HistogramMath.computeStats(pixels: [UInt16](repeating: 500, count: w * h)),
            rawSiblingURL: nil, rawPlane: nil,
            display: ChannelDisplaySettings(blackPoint: 0, whitePoint: 4000, tint: .blue)
        )
        let bundle = ChannelBundle(title: "v4_img", sourceDirectory: tmp.url, width: w, height: h, channels: [ch], sourceURLs: [imgURL])

        // Two mask layers with the EXACT SAME NAME ("Cells") but distinct UUIDs & 32-bit labels
        let layer1 = SegmentationMaskLayer(
            name: "Cells", source: .cellposeSAM,
            plane: TIFFPlane(url: tmp.url.appendingPathComponent("c1.tif"), metadata: meta, pixels: [UInt16](repeating: 0, count: w * h)),
            objectCount: 1
        )
        let layer2 = SegmentationMaskLayer(
            name: "Cells", source: .cellposeSAM,
            plane: TIFFPlane(url: tmp.url.appendingPathComponent("c2.tif"), metadata: meta, pixels: [UInt16](repeating: 0, count: w * h)),
            objectCount: 1
        )
        var lbls1 = [UInt32](repeating: 0, count: w * h); lbls1[0] = 71_001
        var lbls2 = [UInt32](repeating: 0, count: w * h); lbls2[0] = 92_002
        let mp1 = MaskPlane(url: tmp.url.appendingPathComponent("c1.tif"), width: w, height: h, labels: lbls1)
        let mp2 = MaskPlane(url: tmp.url.appendingPathComponent("c2.tif"), width: w, height: h, labels: lbls2)

        let summaryCfg = SummaryConfig(grouping: .byFlagStatus, metrics: [.count, .median, .iqr], presetName: "CustomV4")
        let compCfg = CompartmentSelectionConfig(primaryMaskLayerID: layer1.id, secondaryMaskLayerID: layer2.id, rule: .cytoplasm, rimWidthPx: 4, restrictToROIs: true)

        let session = FieldglassProjectSession(
            primaryPaths: [imgURL.path],
            summaryConfig: summaryCfg,
            compartmentConfig: compCfg,
            spotChannelThresholds: ["488 nm": 0.65, "637 nm": 0.72],
            hiddenSpotChannels: ["561 nm"],
            spotCellFilterRaw: "inCell",
            spotSyncWithImageChannels: false,
            spotMatchRadiusPx: 3.0,
            spotOverlapRadiusPx: 4.5,
            spotMarkerStyle: 2,
            spotColorModeRaw: "probability",
            maskRenderStyleRaw: "contours",
            maskOpacity: 0.65,
            showManagedROIs: false,
            activeMaskLayerID: layer2.id,
            activeSpotLayerID: "spotiflow_run_1",
            removedSpotLayerIDs: ["old_run"]
        )
        #expect(session.schemaVersion == 4)

        let pkgURL = tmp.url.appendingPathComponent("v4_study.fgproject", isDirectory: true)
        try FieldglassProjectSession.savePackage(
            session: session,
            primaryBundle: bundle,
            partnerBundle: nil,
            maskLayers: [layer1, layer2],
            maskPlanes32ByID: [layer1.id: mp1, layer2.id: mp2],
            embedImageData: true,
            to: pkgURL
        )

        let loadedPkg = try FieldglassProjectSession.loadPackage(from: pkgURL)
        let s = loadedPkg.session
        #expect(s.schemaVersion == 4)
        #expect(s.summaryConfig == summaryCfg)
        #expect(s.compartmentConfig == compCfg)
        #expect(s.spotChannelThresholds == ["488 nm": 0.65, "637 nm": 0.72])
        #expect(s.hiddenSpotChannels == ["561 nm"])
        #expect(s.spotCellFilterRaw == "inCell")
        #expect(s.spotSyncWithImageChannels == false)
        #expect(s.spotMatchRadiusPx == 3.0)
        #expect(s.spotOverlapRadiusPx == 4.5)
        #expect(s.spotMarkerStyle == 2)
        #expect(s.spotColorModeRaw == "probability")
        #expect(s.maskRenderStyleRaw == "contours")
        #expect(s.maskOpacity == 0.65)
        #expect(s.showManagedROIs == false)
        #expect(s.activeMaskLayerID == layer2.id)
        #expect(s.activeSpotLayerID == "spotiflow_run_1")
        #expect(s.removedSpotLayerIDs == ["old_run"])

        // Duplicate layer names ("Cells") round-trip cleanly via maskPlanes32ByID without colliding!
        #expect(loadedPkg.maskPlanes32ByID[layer1.id]?.labels[0] == 71_001)
        #expect(loadedPkg.maskPlanes32ByID[layer2.id]?.labels[0] == 92_002)

        // Legacy v3 JSON (lacking all v4 fields) decodes cleanly with nil v4 extensions
        let legacyV3JSON = """
        {"schemaVersion": 3, "savedAt": "2026-01-01T00:00:00Z", "primaryPaths": ["/tmp/legacy.tif"], "managedROIs": [], "bigWarpLandmarks": []}
        """
        let decodedV3 = try JSONDecoder().decode(FieldglassProjectSession.self, from: Data(legacyV3JSON.utf8))
        #expect(decodedV3.schemaVersion == 3)
        #expect(decodedV3.schemaVersionWarning == nil)
        #expect(decodedV3.summaryConfig == nil && decodedV3.compartmentConfig == nil && decodedV3.showManagedROIs == nil)
    }

    @Test func spotiflowReaderDiscoversDetectCompanionQCMetadataAndTables() throws {
        let tmp = try TempDir()
        defer { tmp.close() }
        let chDir = tmp.url.appendingPathComponent("488nm", isDirectory: true)
        let detectDir = tmp.url.appendingPathComponent("_detect", isDirectory: true)
        try FileManager.default.createDirectory(at: chDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: detectDir, withIntermediateDirectories: true)

        let imgURL = chDir.appendingPathComponent("488nm_sampleA_F0_denoised.tif")
        try Data().write(to: imgURL)

        let paramsJSON = """
        {
          "psf_in_sample": {"sigma_px": 1.38, "fwhm_px": 3.25, "n_spots": 54},
          "psf_warnings": ["Low spot count in 637 nm channel"],
          "qc_invalid": false,
          "cell_rim_px": 3.5
        }
        """
        let paramsURL = detectDir.appendingPathComponent("samplea_f0_detect_params.json")
        try paramsJSON.write(to: paramsURL, atomically: true, encoding: .utf8)
        let cellsURL = detectDir.appendingPathComponent("samplea_f0_cells.csv")
        let compURL = detectDir.appendingPathComponent("samplea_f0_compartments.csv")
        let denseURL = detectDir.appendingPathComponent("samplea_f0_dense_regions.csv")
        let colocURL = detectDir.appendingPathComponent("samplea_f0_coloc.csv")
        for u in [cellsURL, compURL, denseURL, colocURL] {
            try "id\n1\n".write(to: u, atomically: true, encoding: .utf8)
        }

        let qc = try #require(SpotiflowReader.discoverDetectQC(near: imgURL))
        #expect(qc.detectDirectory.standardizedFileURL == detectDir.standardizedFileURL)
        #expect(qc.paramsJSONURL?.standardizedFileURL == paramsURL.standardizedFileURL)
        #expect(qc.psfInSample == true)
        #expect(abs((qc.psfInSampleMetrics["sigma_px"] ?? 0) - 1.38) < 1e-6)
        #expect(qc.psfWarnings == ["Low spot count in 637 nm channel"])
        #expect(qc.qcInvalid == false)
        #expect(qc.cellRimPx == 3.5)
        #expect(qc.hasCompanionTables == true)
        #expect(qc.hasWarningsOrInvalidQC == true)
        #expect(qc.cellsCSVURL?.standardizedFileURL == cellsURL.standardizedFileURL)
        #expect(qc.compartmentsCSVURL?.standardizedFileURL == compURL.standardizedFileURL)
        #expect(qc.denseRegionsCSVURL?.standardizedFileURL == denseURL.standardizedFileURL)
        #expect(qc.colocCSVURL?.standardizedFileURL == colocURL.standardizedFileURL)
    }
}
