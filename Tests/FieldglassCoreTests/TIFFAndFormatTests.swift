import CoreGraphics
import Foundation
import ImageIO
import Testing
import zlib
@testable import FieldglassCore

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

