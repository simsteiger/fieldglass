import CoreGraphics
import Foundation
import ImageIO
import simd
import Testing
@testable import FieldglassCore

@Suite("Scientific Reliability v1.5 Regression Tests")
struct ScientificReliabilityV15Tests {

    private func makeSingleChannelBundle(
        width: Int,
        height: Int,
        pixels: [UInt16],
        wavelengthNm: Int? = 488,
        label: String = "488 nm",
        blackPoint: UInt16 = 0,
        whitePoint: UInt16 = 4000,
        physicalSizeXUm: Double = 0.2,
        bitsPerSample: Int = 16,
        calibration: IntensityCalibration = .identity
    ) -> ChannelBundle {
        let url = URL(fileURLWithPath: "/tmp/fieldglass_v15_test_\(width)x\(height).tif")
        let meta = TIFFMetadata(
            width: width,
            height: height,
            bitsPerSample: bitsPerSample,
            samplesPerPixel: 1,
            compression: 1,
            photometricInterpretation: 1,
            isBigEndian: false,
            ifdOffset: 0,
            imageDescription: nil,
            physicalSizeXUm: physicalSizeXUm,
            physicalSizeYUm: physicalSizeXUm
        )
        let plane = TIFFPlane(url: url, metadata: meta, pixels: pixels)
        let stats = HistogramMath.computeStats(pixels: pixels)
        let display = ChannelDisplaySettings(
            blackPoint: blackPoint,
            whitePoint: whitePoint,
            gamma: 1.0,
            tint: .green,
            lut: .tint,
            isVisible: true
        )
        let ch = LoadedChannel(
            id: UUID(),
            index: 0,
            label: label,
            wavelengthNm: wavelengthNm,
            plane: plane,
            stats: stats,
            rawSiblingURL: nil,
            rawPlane: nil,
            display: display
        )
        return ChannelBundle(
            title: "Synthetic_\(width)x\(height)",
            sourceDirectory: url.deletingLastPathComponent(),
            width: width,
            height: height,
            channels: [ch],
            physicalSizeXUm: physicalSizeXUm,
            physicalSizeYUm: physicalSizeXUm
        )
    }

    @Test("Finding #1A: Mismatched 64x64 primary vs 80x80 partner centers identically in GPU, Exporter, and Quantitative Sampler")
    func mismatchedDimensionsCenteredParity() {
        let fW = 64, fH = 64
        let pW = 80, pH = 80

        // Primary 64x64: uniform background 100
        let primaryPixels = [UInt16](repeating: 100, count: fW * fH)
        let primary = makeSingleChannelBundle(width: fW, height: fH, pixels: primaryPixels)

        // Partner 80x80: bright 10x10 object (intensity 1500) at partner (8..<18, 8..<18),
        // which under centered mapping (offset = (80 - 64)/2 = +8) sits directly under primary (0..<10, 0..<10).
        // Put intensity 0 at partner (0..<8, 0..<8) so top-left uncentered indexing would measure drastically lower.
        var partnerPixels = [UInt16](repeating: 0, count: pW * pH)
        for y in 8..<18 {
            for x in 8..<18 {
                partnerPixels[y * pW + x] = 1500
            }
        }
        let partner = makeSingleChannelBundle(width: pW, height: pH, pixels: partnerPixels)

        // 1. Verify coordinate parity between GPU `SpatialManualNudge.identity.inverseMatrixRows`
        //    and `RegisteredPartnerSampler.movingCoord` for BOTH `.identity` and `.manualNudge(.identity)`.
        let (r0, r1, _) = SpatialManualNudge.identity.inverseMatrixRows(
            fixedWidth: Double(fW),
            fixedHeight: Double(fH),
            partnerWidth: Double(pW),
            partnerHeight: Double(pH)
        )
        for (fx, fy) in [(0, 0), (5, 5), (31, 32), (63, 63)] {
            let gpuPX = Double(r0.x) * (Double(fx) + 0.5) + Double(r0.y) * (Double(fy) + 0.5) + Double(r0.z) - 0.5
            let gpuPY = Double(r1.x) * (Double(fx) + 0.5) + Double(r1.y) * (Double(fy) + 0.5) + Double(r1.z) - 0.5
            let idCoord = RegisteredPartnerSampler.movingCoord(
                forFixedX: Double(fx), fixedY: Double(fy),
                fixedWidth: fW, fixedHeight: fH,
                partnerWidth: pW, partnerHeight: pH,
                transform: .identity
            )
            let nudgeCoord = RegisteredPartnerSampler.movingCoord(
                forFixedX: Double(fx), fixedY: Double(fy),
                fixedWidth: fW, fixedHeight: fH,
                partnerWidth: pW, partnerHeight: pH,
                transform: .manualNudge(.identity)
            )
            #expect(idCoord != nil)
            #expect(nudgeCoord != nil)
            #expect(abs((idCoord?.mx ?? -999) - gpuPX) < 1e-5)
            #expect(abs((idCoord?.my ?? -999) - gpuPY) < 1e-5)
            #expect(abs((nudgeCoord?.mx ?? -999) - gpuPX) < 1e-5)
            #expect(abs((nudgeCoord?.my ?? -999) - gpuPY) < 1e-5)
        }

        // 2. Verify ROI measurement on primary (0..<10, 0..<10) reads exact centered partner object (mean == 1500.0).
        let roi = ImageJROI.rectangle(name: "CenteredObj", rect: CGRect(x: 0, y: 0, width: 10, height: 10))
        let resIdentity = ROIMeasurementEngine.measure(
            rois: [roi],
            in: primary,
            partner: partner,
            partnerTransform: .identity
        )
        let resNudge = ROIMeasurementEngine.measure(
            rois: [roi],
            in: primary,
            partner: partner,
            partnerTransform: .manualNudge(.identity)
        )
        let partnerMeanId = resIdentity.first?.channels.first(where: { $0.isPartner })?.mean ?? -1
        let partnerMeanNudge = resNudge.first?.channels.first(where: { $0.isPartner })?.mean ?? -1
        #expect(abs(partnerMeanId - 1500.0) < 1e-3)
        #expect(abs(partnerMeanNudge - 1500.0) < 1e-3)
    }

    @Test("Finding #1B: Affine rotation+scale pixel-center parity across GPU matrix, Sampler, and HeadlessExporter")
    func affineAndWarpPixelCenterParity() throws {
        // Exact 90° CCW rotation + 2× scale in pixel-index space:
        // x_fixed = 0 * x_m - 2 * y_m + 30
        // y_fixed = 2 * x_m + 0 * y_m + 2
        // Check: moving (5, 5) -> fixed (20, 12); moving (10, 5) -> fixed (20, 22); moving (5, 10) -> fixed (10, 12)
        let landmarks: [BigWarpLandmark] = [
            BigWarpLandmark(name: "P1", movingX: 5, movingY: 5, fixedX: 20, fixedY: 12),
            BigWarpLandmark(name: "P2", movingX: 10, movingY: 5, fixedX: 20, fixedY: 22),
            BigWarpLandmark(name: "P3", movingX: 5, movingY: 10, fixedX: 10, fixedY: 12),
            BigWarpLandmark(name: "P4", movingX: 10, movingY: 10, fixedX: 10, fixedY: 22),
        ]
        let fit = try #require(BigWarpCSV.fitAffine2D(landmarks: landmarks))
        let gpuRows = try #require(fit.inverseMatrix3x3PixelCenter)

        // 1. Verify GPU pixel-center evaluation (img = fx + 0.5 -> M_gpu * img -> - 0.5)
        //    matches `RegisteredPartnerSampler.movingCoord` to < 1e-4 px (unlike unconjugated inverseMatrix3x3!).
        for (fx, fy) in [(20, 12), (20, 22), (10, 12), (16, 18), (12, 14)] {
            let samp = try #require(RegisteredPartnerSampler.movingCoord(
                forFixedX: Double(fx), fixedY: Double(fy),
                fixedWidth: 32, fixedHeight: 32,
                partnerWidth: 20, partnerHeight: 20,
                transform: .affine(fit)
            ))
            let cx = Double(fx) + 0.5
            let cy = Double(fy) + 0.5
            let gpuMX = Double(gpuRows.0.x) * cx + Double(gpuRows.0.y) * cy + Double(gpuRows.0.z) - 0.5
            let gpuMY = Double(gpuRows.1.x) * cx + Double(gpuRows.1.y) * cy + Double(gpuRows.1.z) - 0.5
            #expect(abs(gpuMX - samp.mx) < 1e-4)
            #expect(abs(gpuMY - samp.my) < 1e-4)
        }

        // 2. Verify HeadlessExporter with `affineFit` places a single bright impulse pixel at moving (5, 5)
        //    at EXACTLY fixed (20, 12) (no half-pixel shift!).
        let pW = 20, pH = 20
        var movingPix = [UInt16](repeating: 0, count: pW * pH)
        movingPix[5 * pW + 5] = 4000
        let primary = makeSingleChannelBundle(width: 32, height: 32, pixels: [UInt16](repeating: 0, count: 32 * 32))
        let partner = makeSingleChannelBundle(width: pW, height: pH, pixels: movingPix)
        let partnerSpec = ExportPartnerSpec(
            mode: .blinkPartner,
            partnerChannelDisplay: [partner.channels[0].display],
            partnerChannelOpacities: [1.0],
            affineFit: fit
        )
        let cg = try HeadlessExporter.renderCGImage(
            bundle: primary,
            partner: partner,
            partnerSpec: partnerSpec,
            partnerIsUncropped: true
        )
        let cfData = try #require(cg.dataProvider?.data)
        let data = [UInt8](cfData as Data)
        func greenAt(_ x: Int, _ y: Int) -> UInt8 {
            let idx = (y * 32 + x) * 4 + 1
            return data[idx]
        }
        // Exact center pixel (20, 12) maps to moving (5.0, 5.0) -> full green tint (0.96 * 255 = 245).
        // Under 2× scale, all four immediate diagonal neighbors (19,11), (21,11), (19,13), (21,13) map to
        // moving (5±0.5, 5±0.5) -> symmetric bilinear weight 0.25 (~61), proving ZERO half-pixel bias!
        // One full moving pixel away at (18, 10) -> moving (4.0, 6.0) -> exact 0!
        let gAtExpected = greenAt(20, 12)
        let gDiagNW = greenAt(19, 11)
        let gDiagNE = greenAt(21, 11)
        let gDiagSW = greenAt(19, 13)
        let gDiagSE = greenAt(21, 13)
        let gOneMovingPxAway = greenAt(18, 10)
        #expect(gAtExpected >= 240)
        #expect(gDiagNW == gDiagNE && gDiagNW == gDiagSW && gDiagNW == gDiagSE)
        #expect(gOneMovingPxAway <= 2)
    }

    @Test("Finding #4: Residual difference ignores partner display B/W/gamma windowing for identical images")
    func residualDifferenceInvariantToPartnerContrast() throws {
        let w = 24, h = 24
        var pix = [UInt16](repeating: 200, count: w * h)
        for y in 6..<18 {
            for x in 6..<18 {
                pix[y * w + x] = 2500
            }
        }
        let primary = makeSingleChannelBundle(width: w, height: h, pixels: pix, blackPoint: 0, whitePoint: 4000)
        // Identical pixel counts, completely different display window on partner!
        let partner = makeSingleChannelBundle(width: w, height: h, pixels: pix, blackPoint: 500, whitePoint: 1200)
        let spec = ExportPartnerSpec(
            mode: .difference(gain: 8.0),
            partnerChannelDisplay: [partner.channels[0].display],
            partnerChannelOpacities: [1.0]
        )
        let cg = try HeadlessExporter.renderCGImage(
            bundle: primary,
            partner: partner,
            partnerSpec: spec,
            partnerIsUncropped: true
        )
        let cfData = try #require(cg.dataProvider?.data)
        let data = cfData as Data
        // Obsidian background is RGB ≈ (11, 14, 19); zero difference must stay exact obsidian everywhere!
        for i in 0..<(w * h) {
            let r = Int(data[i * 4])
            let g = Int(data[i * 4 + 1])
            let b = Int(data[i * 4 + 2])
            #expect(abs(r - 11) <= 1 && abs(g - 14) <= 1 && abs(b - 19) <= 1)
        }
    }

    @Test("Audit 9cd15245 Finding #4: Subpixel edge [0, 1000] at x=0.25 clamps identically to Metal GPU and Sampler")
    func headlessExporterSubpixelEdgeClampsIdenticallyToMetalAndSampler() throws {
        // 4x4 image where column x == 0 is 0 and columns x >= 1 are 1000.
        // With manual nudge dx = +0.25 px (shifting partner right by 0.25 px), fixed pixel (0, 0) canvas center
        // x = 0.5 maps to partner canvas coord px = 0.25 -> moving index -0.25, which MUST clamp to pixel 0 (0),
        // NEVER interpolating 75% of pixel 1 (750)!
        let w = 4, h = 4
        var partnerPix = [UInt16](repeating: 1000, count: w * h)
        for y in 0..<h { partnerPix[y * w + 0] = 0 }

        let primary = makeSingleChannelBundle(width: w, height: h, pixels: [UInt16](repeating: 0, count: w * h), blackPoint: 0, whitePoint: 1000)
        let partner = makeSingleChannelBundle(width: w, height: h, pixels: partnerPix, blackPoint: 0, whitePoint: 1000)
        let nudge = SpatialManualNudge(dxPx: 0.25, dyPx: 0)

        let sampled = RegisteredPartnerSampler.samplePoint(
            plane: partner.channels[0].plane,
            fixedX: 0, fixedY: 0,
            fixedWidth: w, fixedHeight: h,
            transform: .manualNudge(nudge)
        )
        #expect(sampled == 0.0)

        let spec = ExportPartnerSpec(
            mode: .blinkPartner,
            partnerNudge: nudge,
            partnerChannelDisplay: [partner.channels[0].display],
            partnerChannelOpacities: [1.0]
        )
        let cg = try HeadlessExporter.renderCGImage(
            bundle: primary,
            partner: partner,
            partnerSpec: spec,
            partnerIsUncropped: true
        )
        let cfData = try #require(cg.dataProvider?.data)
        let bytes = [UInt8](cfData as Data)
        // Pixel (0, 0) must be black (0), NOT ~184 (75% of 245)!
        #expect(bytes[0] == 0 && bytes[1] == 0 && bytes[2] == 0)
    }

    @Test("Audit 9cd15245 Finding #3: CellposeSAM Foci log1p driver preserves uniform signal on zero background")
    func cellposeFociLogScalingPreservesUniformSignalOnZeroBackground() throws {
        let bundle = makeSingleChannelBundle(width: 16, height: 16, pixels: [UInt16](repeating: 0, count: 16 * 16))
        let cfg = CellposeRunConfig(
            modelNameOrPath: "cpsam",
            layerName: "Foci",
            primaryChannelIndex: 0,
            secondaryChannelIndex: nil,
            diameterPx: 8,
            flowThreshold: 0.80,
            cellprobThreshold: -1.5,
            minSizePx: 5,
            intensityScaling: .log
        )
        let spec = CellposeRunner.buildSpec(bundle: bundle, config: cfg)
        let (scriptURL, specURL) = try CellposeRunner.prepareExecutionFiles(spec: spec)
        defer {
            try? FileManager.default.removeItem(at: scriptURL)
            try? FileManager.default.removeItem(at: specURL)
        }
        let driver = try String(contentsOf: scriptURL, encoding: .utf8)
        #expect(driver.contains("has_camera_bg = (nz.size * 2 >= arr.size)"))
        #expect(driver.contains("lo = 0.0"))
    }

    @Test("Audit 9cd15245: Anisotropic X/Y pixel calibration round-trips through 16-bit and 32-bit TIFF exports")
    func anisotropicCalibrationRoundTripsThroughTIFFExports() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fg-aniso-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let w = 8, h = 8
        let pix = [UInt16](repeating: 400, count: w * h)
        let meta = TIFFMetadata(
            width: w, height: h, bitsPerSample: 16, samplesPerPixel: 1,
            compression: 1, photometricInterpretation: 1, isBigEndian: false,
            ifdOffset: 0, imageDescription: nil, pageIndex: 0, totalPages: 1,
            channelName: "488 nm", physicalSizeXUm: 0.2, physicalSizeYUm: 0.5,
            fileFormat: "TIFF"
        )
        let plane = TIFFPlane(url: dir.appendingPathComponent("src.tif"), metadata: meta, pixels: pix)
        let ch = LoadedChannel(
            index: 0, label: "488 nm", wavelengthNm: 488, plane: plane,
            stats: HistogramMath.computeStats(pixels: pix),
            rawSiblingURL: nil, rawPlane: nil,
            display: ChannelDisplaySettings(blackPoint: 0, whitePoint: 1000, gamma: 1, tint: .green, lut: .tint)
        )
        let bundle = ChannelBundle(
            title: "AnisoTest", sourceDirectory: dir, width: w, height: h,
            channels: [ch], physicalSizeXUm: 0.2, physicalSizeYUm: 0.5
        )

        let rawOut = dir.appendingPathComponent("aniso_raw16.tif")
        try HeadlessExporter.writeRaw16BitTIFF(bundle: bundle, to: rawOut, preserveAllChannels: true)
        let loadedRaw = try TIFFReader.read(url: rawOut)
        let rx = try #require(loadedRaw.metadata.physicalSizeXUm)
        let ry = try #require(loadedRaw.metadata.physicalSizeYUm)
        #expect(abs(rx - 0.2) < 1e-4)
        #expect(abs(ry - 0.5) < 1e-4)

        let maskOut = dir.appendingPathComponent("aniso_mask32.tif")
        let labels = [UInt32](repeating: 70_000, count: w * h)
        try FieldglassProjectSession.writeUInt32LabelTIFF(
            labels: labels, width: w, height: h,
            physicalSizeXUm: 0.2, physicalSizeYUm: 0.5, to: maskOut
        )
        let loadedMask = try TIFFReader.readMaskUInt32(url: maskOut)
        #expect(loadedMask.labels.first == 70_000)
        let imgSrc = try #require(CGImageSourceCreateWithURL(maskOut as CFURL, nil))
        let props = try #require(CGImageSourceCopyPropertiesAtIndex(imgSrc, 0, nil) as? [CFString: Any])
        let tiffDict = try #require(props[kCGImagePropertyTIFFDictionary] as? [CFString: Any])
        let xRes = try #require(tiffDict[kCGImagePropertyTIFFXResolution] as? Double)
        let yRes = try #require(tiffDict[kCGImagePropertyTIFFYResolution] as? Double)
        // ResolutionUnit=None with unit=um stores pixels/um: 1/0.2 = 5.0, 1/0.5 = 2.0.
        #expect(abs((1.0 / xRes) - 0.2) < 1e-4)
        #expect(abs((1.0 / yRes) - 0.5) < 1e-4)
    }

    @Test("Audit 9cd15245: Partial and zero-overlap partner ROI exports emit valid partner pixels, area, and blank empty stats")
    func partialAndZeroOverlapPartnerROIRowsExportValidMetrics() throws {
        let w = 20, h = 20
        let primary = makeSingleChannelBundle(
            width: w, height: h,
            pixels: [UInt16](repeating: 100, count: w * h),
            physicalSizeXUm: 0.5
        )
        let partner = makeSingleChannelBundle(
            width: w, height: h,
            pixels: [UInt16](repeating: 500, count: w * h),
            physicalSizeXUm: 0.5
        )
        // 10x10 ROI at x=[0,10), y=[0,10) = 100 px (25.0 um^2).
        let roi = ImageJROI(
            id: UUID(), name: "EdgeROI", type: .rect,
            bounds: CGRect(x: 0, y: 0, width: 10, height: 10),
            points: [], isVisible: true
        )

        // Shift partner right by +6 px -> only x=[6..9] (4x10 = 40 px, 10.0 um^2) overlap!
        let partialRes = ROIMeasurementEngine.measure(
            rois: [roi], in: primary,
            partner: partner,
            partnerTransform: .manualNudge(SpatialManualNudge(dxPx: 6, dyPx: 0))
        )
        let partialTSV = ROIMeasurementEngine.formatTable(partialRes, delimiter: "\t")
        let partialLines = partialTSV.split(separator: "\n").map(String.init)
        #expect(partialLines.count == 3)
        let partialPartnerCols = partialLines[2].split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
        #expect(partialPartnerCols[4] == "40")
        #expect(partialPartnerCols[5] == "10.0000")

        // Shift partner right by +25 px -> 0 valid partner pixels! Mean/StdDev/Median/Min/Max must be empty, NOT 0.000!
        let zeroRes = ROIMeasurementEngine.measure(
            rois: [roi], in: primary,
            partner: partner,
            partnerTransform: .manualNudge(SpatialManualNudge(dxPx: 25, dyPx: 0))
        )
        let zeroTSV = ROIMeasurementEngine.formatTable(zeroRes, delimiter: "\t")
        let zeroLines = zeroTSV.split(separator: "\n").map(String.init)
        #expect(zeroLines.count == 3)
        let zeroPartnerCols = zeroLines[2].split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
        #expect(zeroPartnerCols[4] == "0")
        #expect(zeroPartnerCols[5] == "0.0000")
        #expect(zeroPartnerCols[10] == "") // Mean
        #expect(zeroPartnerCols[11] == "") // StdDev
        #expect(zeroPartnerCols[12] == "") // Median
        #expect(zeroPartnerCols[13] == "") // Min
        #expect(zeroPartnerCols[14] == "") // Max
        #expect(zeroPartnerCols[15] == "") // IntDen
        #expect(zeroPartnerCols[16] == "") // RawIntDen

        // Audit ed958f4 High #1: Long-format ROI CSV must match wide format bit-for-bit on partner pixels,
        // proportional Area_um2, and omit fake 0.000 intensity rows when partner overlap is 0 px.
        let partialLong = DataStatsExporter.formatROIMeasurementsLong(partialRes, delimiter: ",")
        let partialLongLines = partialLong.split(separator: "\n").map(String.init)
        #expect(partialLongLines.contains { $0.contains(",Partner,Pixels,40") })
        #expect(partialLongLines.contains { $0.contains(",Partner,Area_um2,10.0000") })
        #expect(!partialLongLines.contains { $0.contains(",Partner,Pixels,100") })

        let zeroLong = DataStatsExporter.formatROIMeasurementsLong(zeroRes, delimiter: ",")
        let zeroLongLines = zeroLong.split(separator: "\n").map(String.init)
        #expect(zeroLongLines.contains { $0.contains(",Partner,Pixels,0") })
        #expect(zeroLongLines.contains { $0.contains(",Partner,Area_um2,0.0000") })
        #expect(!zeroLongLines.contains { $0.contains(",Partner,Mean,") })
        #expect(!zeroLongLines.contains { $0.contains(",Partner,Min,") })
        #expect(!zeroLongLines.contains { $0.contains(",Partner,Max,") })
    }
}
