import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import FieldglassCore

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

