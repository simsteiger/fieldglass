import CoreGraphics
import Foundation
import Testing
@testable import FieldglassCore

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
        let nrrdHdr = "NRRD0004\ntype: uint16\ndimension: 3\nsizes: 16 12 2\nspacings: 0.325 0.325 1.0\nspace units: \"um\" \"um\" \"um\"\nendian: little\nencoding: raw\n\n"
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
        #expect(abs(full.objects[0].channels[0].rawIntDen - 100_000.0) < 1e-6)
        #expect(abs(full.objects[0].channels[0].intDen - 25_000.0) < 1e-6)
        #expect(abs(full.objects[0].channels[1].mean - 2000.0) < 1e-6)
        #expect(abs(full.objects[1].channels[0].mean - 3000.0) < 1e-6)
        #expect(abs(full.objects[1].channels[1].rawIntDen - 400_000.0) < 1e-6)
        #expect(abs(full.objects[1].channels[1].intDen - 100_000.0) < 1e-6)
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
            case .overall, .byChannel, .byLayerAndChannel, .byCellMembership:
                // Multi-layer input MUST stratify by Layer × Channel (never pool Nuclei + Cytoplasm or DAPI + GFP!)
                #expect(tbl.effectiveGrouping == .byLayerAndChannel)
                #expect(groups.contains("Nuclei") && groups.contains("Cytoplasm"))
                #expect(groups.contains("Nuclei · 405 DAPI") && groups.contains("Nuclei · 488 GFP"))
                #expect(groups.contains("Cytoplasm · 405 DAPI") && groups.contains("Cytoplasm · 488 GFP"))
            case .byROI:
                #expect(groups.contains("Upper · Nuclei") && groups.contains("Upper · Cytoplasm"))
                #expect(groups.contains("Lower · Nuclei"))
                #expect(groups.contains("Upper · Nuclei · 405 DAPI") && groups.contains("Lower · Nuclei · 488 GFP"))
            case .byFlagStatus:
                #expect(groups.contains("Active · Nuclei") && groups.contains("Active · Cytoplasm"))
                #expect(groups.contains("Flagged · Nuclei"))
                #expect(groups.contains("Active · Nuclei · 405 DAPI") && groups.contains("Flagged · Nuclei · 488 GFP"))
            case .byMaskLayer:
                #expect(groups.contains("Nuclei") && groups.contains("Cytoplasm"))
                #expect(groups.contains("Nuclei · 405 DAPI") && groups.contains("Cytoplasm · 488 GFP"))
            case .bySignalProfile:
                #expect(groups.contains("488+ · Nuclei") && groups.contains("488+ · Cytoplasm"))
                #expect(groups.contains("488- · Nuclei"))
                #expect(groups.contains("488+ · Nuclei · 488 GFP") && groups.contains("488- · Nuclei · 405 DAPI"))
            case .perROIPivot, .perMaskLayerPivot:
                #expect(tbl.effectiveGrouping == .perMaskLayerPivot)
                #expect(groups == ["Nuclei", "Cytoplasm"])
                #expect(tbl.rows.count == 2)
                #expect(tbl.columns.contains(where: { $0.id == "layer" }) && tbl.columns.contains(where: { $0.id == "objects" }))
            case .perMaskObjectPivot:
                #expect(tbl.effectiveGrouping == .perMaskObjectPivot)
                #expect(tbl.rows.count == 3)
                #expect(tbl.columns.contains(where: { $0.id == "cell_id" }))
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
        #expect(spotByCell.effectiveGrouping == .byCellMembership)
        let spotCellGroups = Set(spotByCell.rows.map(\.groupLabel))
        #expect(spotCellGroups.contains("Inside Cell") && spotCellGroups.contains("Outside Cell"))
        #expect(spotCellGroups.contains("Inside Cell · 488 nm") && spotCellGroups.contains("Inside Cell · 561 nm"))
        #expect(spotCellGroups.contains("Outside Cell · 488 nm"))
        let hasFlagRemapNote = spotByCell.notes.contains { $0.localizedCaseInsensitiveContains("flag") }
        #expect(hasFlagRemapNote)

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
        let customAvailOpt = avail.first(where: { $0.kind == .customSummary })
        let customAvail = try #require(customAvailOpt)
        #expect(customAvail.isAvailable && customAvail.itemCount == 5)

        let preview = DataStatsExporter.previewTable(for: .customSummary, input: input, summaryConfig: .qcSpread)
        #expect(preview.contains("Dataset\tGroup\tMeasure\tN\tMean\tSD\tCV%\tP10\tP90"))
        #expect(preview.contains("ROIs\t"))
        #expect(preview.contains("Mask Objects\t"))
        #expect(preview.contains("Spots\t"))
        #expect(preview.contains("Particles\t"))
        #expect(preview.contains("Compartments\t"))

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

    @Test func waveWXSmartPalettesExternalLegendROICoordsAndWidePivots() throws {
        // 1. Reversed-wavelength 4-channel stack (637, 561, 488, 405 DAPI) — nuclear-role aware & collision-free
        let hints = [
            ChannelOpticalHint(label: "637 nm", wavelengthNm: 637),
            ChannelOpticalHint(label: "561 nm", wavelengthNm: 561),
            ChannelOpticalHint(label: "488 nm", wavelengthNm: 488),
            ChannelOpticalHint(label: "405 nm", wavelengthNm: 405),
        ]
        let cym = ColorHarmonyPalette.nuclearGrayCYM.assignTints(for: hints)
        #expect(cym.count == 4)
        #expect(cym[3] == .gray)
        #expect(Set(cym.map(\.name)).count == 4)
        #expect(ColorHarmonyPalette.detectMergeCollisionWarning(tints: cym, visibleIndices: [0, 1, 2, 3]) == nil)

        let badWarn = ColorHarmonyPalette.detectMergeCollisionWarning(
            tints: [.cyan, .magenta, .green, .blue],
            visibleIndices: [0, 1, 2, 3]
        )
        #expect(badWarn != nil)

        // 2. ROI Coordinate Exporter (CSV + GeoJSON)
        let rectROI = ImageJROI.rectangle(name: "Nucleus-1", rect: CGRect(x: 10, y: 20, width: 30, height: 40))
        let polyROI = ImageJROI.polygon(name: "Cell-7", points: [CGPoint(x: 5, y: 5), CGPoint(x: 25, y: 5), CGPoint(x: 15, y: 25)], closed: true)
        let coordCSV = ROICoordinateExporter.formatTable(rois: [rectROI, polyROI], physicalSizeXUm: 0.12, physicalSizeYUm: 0.12, delimiter: ",")
        #expect(coordCSV.contains("ROI_Name,ROI_ID,Type,Closed,Vertex_Index,X_px,Y_px,X_um,Y_um"))
        #expect(coordCSV.contains("Nucleus-1"))
        #expect(coordCSV.contains("Cell-7"))

        let geoJSON = ROICoordinateExporter.formatGeoJSON(rois: [rectROI, polyROI], imageWidth: 128, imageHeight: 128, physicalSizeXUm: 0.12, physicalSizeYUm: 0.12)
        #expect(geoJSON.contains("\"FeatureCollection\""))
        #expect(geoJSON.contains("\"Nucleus-1\""))
        #expect(geoJSON.contains("\"image_pixels_top_left_origin\""))

        // 3. External Legend & Scale Bar Margin Strip + Crisp Integer Upscale Floor + Exact predictedOutputLayout
        let tmp = try TempDir()
        defer { try? FileManager.default.removeItem(at: tmp.url) }
        let w = 160, h = 140
        let pxA = [UInt16](repeating: 2000, count: w * h)
        let pxB = [UInt16](repeating: 4500, count: w * h)
        let urlA = tmp.url.appendingPathComponent("tiny_637.tif")
        let urlB = tmp.url.appendingPathComponent("tiny_405.tif")
        try TIFFBytes.grayscale(width: w, height: h, samples: pxA).data.write(to: urlA)
        try TIFFBytes.grayscale(width: w, height: h, samples: pxB).data.write(to: urlB)
        let chA = LoadedChannel(index: 0, label: "637 nm", wavelengthNm: 637,
                                plane: TIFFPlane(url: urlA, metadata: TIFFMetadata(width: w, height: h, bitsPerSample: 16, samplesPerPixel: 1, compression: 1, photometricInterpretation: 1, isBigEndian: false, ifdOffset: 0, imageDescription: nil, pageIndex: 0, totalPages: 1, channelName: "637 nm", omeColorRGBA: nil, physicalSizeXUm: 0.12, physicalSizeYUm: 0.12), pixels: pxA),
                                stats: HistogramMath.computeStats(pixels: pxA), rawSiblingURL: nil, rawPlane: nil,
                                display: ChannelDisplaySettings(blackPoint: 0, whitePoint: 6000, gamma: 1.0, tint: .magenta, lut: .tint))
        let chB = LoadedChannel(index: 1, label: "405 nm", wavelengthNm: 405,
                                plane: TIFFPlane(url: urlB, metadata: TIFFMetadata(width: w, height: h, bitsPerSample: 16, samplesPerPixel: 1, compression: 1, photometricInterpretation: 1, isBigEndian: false, ifdOffset: 0, imageDescription: nil, pageIndex: 0, totalPages: 1, channelName: "405 nm", omeColorRGBA: nil, physicalSizeXUm: 0.12, physicalSizeYUm: 0.12), pixels: pxB),
                                stats: HistogramMath.computeStats(pixels: pxB), rawSiblingURL: nil, rawPlane: nil,
                                display: ChannelDisplaySettings(blackPoint: 0, whitePoint: 6000, gamma: 1.0, tint: .gray, lut: .tint))
        let tinyBundle = ChannelBundle(title: "tiny_crop", sourceDirectory: tmp.url, width: w, height: h, channels: [chA, chB], physicalSizeXUm: 0.12, physicalSizeYUm: 0.12)

        var cfg = ExportConfiguration()
        cfg.showScaleBar = true
        cfg.showChannelLegend = true
        cfg.channelLegendPlacement = .bottomStrip
        cfg.scaleBarInExternalStrip = true
        cfg.minOutputEdgePx = 560

        let pred = HeadlessExporter.predictedOutputLayout(bundle: tinyBundle, config: cfg)
        let rendered = try HeadlessExporter.renderConfiguredCGImage(bundle: tinyBundle, config: cfg)
        #expect(pred.width == rendered.width)
        #expect(pred.height == rendered.height)
        #expect(rendered.width == 160 * 4)
        #expect(rendered.height > 140 * 4)

        // 4. Wide Per-ROI Pivot & Display Preset Label + Multi-Pair Colocalization + ROI Coordinates Bundle
        var pivotCfg = SummaryConfig.publication
        #expect(pivotCfg.displayPresetLabel == "Mean ± SD")
        pivotCfg.grouping = .perROIPivot
        let measured = ROIMeasurementEngine.measure(rois: [rectROI, polyROI], in: tinyBundle)
        let pivotSummary = SummaryTableEngine.summarizeROIs(measured, config: pivotCfg)
        #expect(pivotSummary.effectiveGrouping == SummaryGrouping.perROIPivot)
        #expect(pivotSummary.rows.count == 2)
        let has637Col = pivotSummary.columns.contains { $0.title.contains("637 nm") }
        #expect(has637Col)

        let coloc1 = try #require(ColocalizationEngine.analyze(planeA: chA.plane, labelA: "637 nm", planeB: chB.plane, labelB: "405 nm"))
        let coloc2 = try #require(ColocalizationEngine.analyze(planeA: chB.plane, labelA: "405 nm", planeB: chA.plane, labelB: "637 nm"))
        let exportInput = DataExportInput(
            bundle: tinyBundle,
            managedROIs: [rectROI, polyROI],
            roiMeasurements: measured,
            colocalizations: [coloc1, coloc2]
        )
        var sel = DataExportSelection(
            includedKinds: [.colocalization, .roiCoordinates, .customSummary],
            includeManifest: true,
            summaryConfig: pivotCfg
        )
        sel.includeTidyLongFormROI = false
        let outDir = tmp.url.appendingPathComponent("wx_bundle", isDirectory: true)
        let written = try DataStatsExporter.exportBundle(input: exportInput, selection: sel, to: outDir)
        let names = Set(written.map { $0.lastPathComponent })
        #expect(names.contains("roi_coordinates.csv"))
        #expect(names.contains("rois.geojson"))
        #expect(names.contains("colocalization.csv"))
        let colocText = try String(contentsOf: outDir.appendingPathComponent("colocalization.csv"), encoding: .utf8)
        let colocLines = colocText.split(separator: "\n")
        #expect(colocLines.count == 3)
    }
}

