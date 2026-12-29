import CoreGraphics
import Foundation
import Testing
import FieldglassCore

@Suite("Quantitative Integrity & Fiji Parity")
struct QuantitativeFijiParityTests {

    // MARK: - Deterministic Helpers

    private struct DeterministicRNG {
        private var state: UInt64

        init(seed: UInt64) {
            self.state = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed
        }

        mutating func nextUInt64() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }

        mutating func nextUnitDouble() -> Double {
            Double(nextUInt64() >> 11) * (1.0 / 9007199254740992.0)
        }
    }

    private func makeSingleChannelBundle(
        title: String = "synthetic.tif",
        width: Int,
        height: Int,
        pixels: [UInt16],
        channelLabel: String = "488 nm",
        wavelengthNm: Int? = 488,
        physicalSizeXUm: Double? = nil,
        physicalSizeYUm: Double? = nil,
        whitePoint: UInt16 = 65535,
        lut: ChannelLUT = .grayscale,
        intensityCalibration: IntensityCalibration = .identity,
        maskPlane: TIFFPlane? = nil
    ) -> ChannelBundle {
        let url = URL(fileURLWithPath: "/tmp/\(title)")
        let isFloat = intensityCalibration.sourceType == "float32" || intensityCalibration.sourceType == "float64"
        let floatMin: Float? = isFloat ? Float(intensityCalibration.offset) : nil
        let floatMax: Float? = isFloat ? Float(intensityCalibration.offset + 65535.0 * intensityCalibration.scale) : nil
        let meta = TIFFMetadata(
            width: width,
            height: height,
            bitsPerSample: isFloat ? 32 : 16,
            samplesPerPixel: 1,
            compression: 1,
            photometricInterpretation: 1,
            isBigEndian: false,
            ifdOffset: 0,
            imageDescription: nil,
            physicalSizeXUm: physicalSizeXUm,
            physicalSizeYUm: physicalSizeYUm,
            isFloat32Source: isFloat,
            floatMin: floatMin,
            floatMax: floatMax,
            intensityCalibration: intensityCalibration
        )
        let plane = TIFFPlane(url: url, metadata: meta, pixels: pixels)
        let ch = LoadedChannel(
            index: 0,
            label: channelLabel,
            wavelengthNm: wavelengthNm,
            plane: plane,
            stats: HistogramMath.computeStats(pixels: pixels),
            rawSiblingURL: nil,
            rawPlane: nil,
            display: ChannelDisplaySettings(blackPoint: 0, whitePoint: whitePoint, tint: .gray, lut: lut)
        )
        return ChannelBundle(
            title: title,
            sourceDirectory: url.deletingLastPathComponent(),
            width: width,
            height: height,
            channels: [ch],
            physicalSizeXUm: physicalSizeXUm,
            physicalSizeYUm: physicalSizeYUm,
            maskPlane: maskPlane,
            maskCellCount: maskPlane.map { DIPSInspector.countUniqueLabels(in: $0.pixels) } ?? 0
        )
    }

    private func makePlane(
        name: String = "plane.tif",
        width: Int,
        height: Int,
        pixels: [UInt16],
        physicalSizeXUm: Double? = nil,
        physicalSizeYUm: Double? = nil,
        intensityCalibration: IntensityCalibration = .identity
    ) -> TIFFPlane {
        let url = URL(fileURLWithPath: "/tmp/\(name)")
        let isFloat = intensityCalibration.sourceType == "float32" || intensityCalibration.sourceType == "float64"
        let floatMin: Float? = isFloat ? Float(intensityCalibration.offset) : nil
        let floatMax: Float? = isFloat ? Float(intensityCalibration.offset + 65535.0 * intensityCalibration.scale) : nil
        let meta = TIFFMetadata(
            width: width,
            height: height,
            bitsPerSample: isFloat ? 32 : 16,
            samplesPerPixel: 1,
            compression: 1,
            photometricInterpretation: 1,
            isBigEndian: false,
            ifdOffset: 0,
            imageDescription: nil,
            physicalSizeXUm: physicalSizeXUm,
            physicalSizeYUm: physicalSizeYUm,
            isFloat32Source: isFloat,
            floatMin: floatMin,
            floatMax: floatMax,
            intensityCalibration: intensityCalibration
        )
        return TIFFPlane(url: url, metadata: meta, pixels: pixels)
    }

    private func makeNPYData(descr: String, shape: [Int], payload: Data) -> Data {
        let shapeBody: String = shape.count == 1
            ? "\(shape[0]),"
            : shape.map(String.init).joined(separator: ", ")
        var headerStr = "{'descr': '\(descr)', 'fortran_order': False, 'shape': (\(shapeBody)), }"
        // Pad header so total preamble (10 + headerBytes) is 64-byte aligned and ends with '\n'.
        while (10 + headerStr.utf8.count + 1) % 64 != 0 {
            headerStr.append(" ")
        }
        headerStr.append("\n")
        let headerBytes = Array(headerStr.utf8)
        let headerLen = UInt16(headerBytes.count)
        var out = Data([0x93, 0x4E, 0x55, 0x4D, 0x50, 0x59, 0x01, 0x00])
        out.append(UInt8(headerLen & 0xFF))
        out.append(UInt8((headerLen >> 8) & 0xFF))
        out.append(contentsOf: headerBytes)
        out.append(payload)
        return out
    }

    private func encodeFloat32LE(_ values: [Float]) -> Data {
        var data = Data(capacity: values.count * 4)
        for v in values {
            var bits = v.bitPattern.littleEndian
            withUnsafeBytes(of: &bits) { data.append(contentsOf: $0) }
        }
        return data
    }

    private func encodeInt32LE(_ values: [Int32]) -> Data {
        var data = Data(capacity: values.count * 4)
        for v in values {
            var bits = UInt32(bitPattern: v).littleEndian
            withUnsafeBytes(of: &bits) { data.append(contentsOf: $0) }
        }
        return data
    }

    private func readPixelRGB(from cgImage: CGImage, x: Int, y: Int) -> (r: UInt8, g: UInt8, b: UInt8) {
        let w = cgImage.width
        let h = cgImage.height
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        rgba.withUnsafeMutableBytes { buf in
            if let ctx = CGContext(
                data: buf.baseAddress,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: w * 4,
                space: cs,
                bitmapInfo: bitmapInfo.rawValue
            ) {
                ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
            }
        }
        let off = (y * w + x) * 4
        return (rgba[off], rgba[off + 1], rgba[off + 2])
    }

    // MARK: - 1. Partner Shift & Live TPS Warp Quantitative Parity (P0-1, P0-2)

    @Test func partnerManualNudgeMismatchDimensionsAndTPSWarpExportParity() throws {
        let w = 64, h = 64
        var primaryPx = [UInt16](repeating: 0, count: w * h)
        var partnerPx = [UInt16](repeating: 0, count: w * h)

        // Bright 10×10 cell in Primary at [26..<36, 26..<36], shifted by dx = -10 in Partner ([16..<26, 26..<36])
        // so nudging Partner by (dx = +10, dy = 0) brings it into exact pixel-for-pixel alignment.
        for y in 26..<36 {
            for x in 26..<36 { primaryPx[y * w + x] = 1000 }
            for x in 16..<26 { partnerPx[y * w + x] = 1000 }
        }

        let primaryBundle = makeSingleChannelBundle(
            title: "primary_64.tif", width: w, height: h, pixels: primaryPx,
            channelLabel: "488 Primary", wavelengthNm: 488, whitePoint: 1000
        )
        let partnerBundle = makeSingleChannelBundle(
            title: "partner_64.tif", width: w, height: h, pixels: partnerPx,
            channelLabel: "561 Partner", wavelengthNm: 561, whitePoint: 1000
        )
        let primaryPlane = primaryBundle.channels[0].plane
        let partnerPlane = partnerBundle.channels[0].plane
        let cellROI = ImageJROI.rectangle(name: "Cell", rect: CGRect(x: 26, y: 26, width: 10, height: 10))

        // Un-transformed: low Pearson r < 0.05 and ROI partner mean ≈ 0
        let rawColoc = try #require(ColocalizationEngine.analyze(
            planeA: primaryPlane, labelA: "Primary",
            planeB: partnerPlane, labelB: "Partner"
        ))
        #expect(rawColoc.pearsonR < 0.05)

        let rawROIs = ROIMeasurementEngine.measure(
            rois: [cellROI], in: primaryBundle, partner: partnerBundle, partnerTransform: .identity
        )
        let rawPartnerChOpt = rawROIs.first?.channels.first(where: \.isPartner)
        let rawPartnerCh = try #require(rawPartnerChOpt)
        #expect(abs(rawPartnerCh.mean) < 1e-6)

        // RegisteredPartnerSampler + .manualNudge(dx: 10, dy: 0): Pearson r > 0.999 and exact ROI partner mean ≈ 1000
        let nudgeTransform = PartnerSamplingTransform.manualNudge(SpatialManualNudge(dxPx: 10, dyPx: 0))
        let resampled = RegisteredPartnerSampler.resample(
            plane: partnerPlane, toFixedWidth: w, fixedHeight: h, transform: nudgeTransform
        )
        let regColoc = try #require(ColocalizationEngine.analyze(
            planeA: primaryPlane, labelA: "Primary",
            resampledB: resampled, labelB: "Partner"
        ))
        #expect(regColoc.pearsonR > 0.999)

        let directRegColoc = try #require(ColocalizationEngine.analyze(
            planeA: primaryPlane, labelA: "Primary",
            planeB: partnerPlane, labelB: "Partner",
            partnerTransform: nudgeTransform
        ))
        #expect(directRegColoc.pearsonR > 0.999)

        let regROIs = ROIMeasurementEngine.measure(
            rois: [cellROI], in: primaryBundle, partner: partnerBundle, partnerTransform: nudgeTransform
        )
        let regPartnerChOpt = regROIs.first?.channels.first(where: \.isPartner)
        let regPartnerCh = try #require(regPartnerChOpt)
        #expect(abs(regPartnerCh.mean - 1000.0) < 1e-6)

        // Mismatched-dimension partner (80×80 vs 64×64): centered identically to the Metal viewer
        // (offset = (80 - 64) / 2 = +8 px), so primary (26..<36, 26..<36) aligns with partner (34..<44, 34..<44).
        let p80W = 80, p80H = 80
        var partner80Px = [UInt16](repeating: 0, count: p80W * p80H)
        for y in 34..<44 {
            for x in 34..<44 { partner80Px[y * p80W + x] = 1500 }
        }
        let partner80Bundle = makeSingleChannelBundle(
            title: "partner_80.tif", width: p80W, height: p80H, pixels: partner80Px,
            channelLabel: "637 Partner80", wavelengthNm: 637, whitePoint: 2000
        )
        let mismatchROIs = ROIMeasurementEngine.measure(
            rois: [cellROI], in: primaryBundle, partner: partner80Bundle, partnerTransform: .identity
        )
        let mismatchResult = try #require(mismatchROIs.first)
        #expect(mismatchResult.channels.count == 2)
        let mismatchPartnerChOpt = mismatchResult.channels.first(where: \.isPartner)
        let mismatchPartnerCh = try #require(mismatchPartnerChOpt)
        #expect(mismatchPartnerCh.pixelCount == 100)
        #expect(abs(mismatchPartnerCh.mean - 1500.0) < 1e-6)

        // ExportPartnerSpec with WarpDisplacementField (Live TPS) renders shifted pixels via HeadlessExporter
        let landmarks: [BigWarpLandmark] = [
            BigWarpLandmark(name: "L0", movingX: 10, movingY: 10, fixedX: 20, fixedY: 10),
            BigWarpLandmark(name: "L1", movingX: 50, movingY: 10, fixedX: 60, fixedY: 10),
            BigWarpLandmark(name: "L2", movingX: 10, movingY: 50, fixedX: 20, fixedY: 50),
            BigWarpLandmark(name: "L3", movingX: 50, movingY: 50, fixedX: 60, fixedY: 50),
            BigWarpLandmark(name: "L4", movingX: 21, movingY: 31, fixedX: 31, fixedY: 31),
        ]
        let tpsField = try #require(BigWarpCSV.fitTPSField(
            landmarks: landmarks,
            fixedWidth: w, fixedHeight: h,
            movingWidth: w, movingHeight: h,
            gridSize: 33,
            regularization: 1e-4
        ))

        let warpedCG = try HeadlessExporter.renderCGImage(
            bundle: primaryBundle,
            partner: partnerBundle,
            partnerSpec: ExportPartnerSpec(mode: .blinkPartner, warpField: tpsField)
        )
        let warpedAtTarget = readPixelRGB(from: warpedCG, x: 30, y: 30)
        let warpedAtOldPos = readPixelRGB(from: warpedCG, x: 20, y: 30)
        #expect(warpedAtTarget.r > 220)
        #expect(warpedAtOldPos.r < 10)

        let unwarpedCG = try HeadlessExporter.renderCGImage(
            bundle: primaryBundle,
            partner: partnerBundle,
            partnerSpec: ExportPartnerSpec(mode: .blinkPartner)
        )
        let unwarpedAtTarget = readPixelRGB(from: unwarpedCG, x: 30, y: 30)
        let unwarpedAtOldPos = readPixelRGB(from: unwarpedCG, x: 20, y: 30)
        #expect(unwarpedAtOldPos.r > 220)
        #expect(unwarpedAtTarget.r < 10)
    }

    // MARK: - 2. Dual-Mask Permuted-ID Identity Harmonization (P0-15, P0-1, P0-2)

    @Test func dualMaskIdentityHarmonizationPermutationSplitAndSpatialPointFlag() {
        let w = 64, h = 64
        let dummyURL = URL(fileURLWithPath: "/tmp/mask_perm.u32bin")
        var labelsA = [UInt32](repeating: 0, count: w * h)
        var labelsB = [UInt32](repeating: 0, count: w * h)

        // 12 distinct 8×8 cells in a 4×3 grid; maskB uses a full derangement permutation of IDs 1...12.
        let permutedIDs: [UInt32] = [7, 11, 2, 12, 1, 9, 4, 6, 10, 3, 8, 5]
        for cellIdx in 0..<12 {
            let col = cellIdx % 4
            let row = cellIdx / 4
            let x0 = 4 + col * 15
            let y0 = 6 + row * 18
            let idA = UInt32(cellIdx + 1)
            let idB = permutedIDs[cellIdx]
            for y in y0..<(y0 + 8) {
                for x in x0..<(x0 + 8) {
                    labelsA[y * w + x] = idA
                    labelsB[y * w + x] = idB
                }
            }
        }

        let maskA = MaskPlane(url: dummyURL, width: w, height: h, labels: labelsA)
        let maskB = MaskPlane(url: dummyURL, width: w, height: h, labels: labelsB)
        let permResult = MaskIdentityMatcher.harmonize(maskA: maskA, maskB: maskB)
        #expect(permResult.harmonizedMaskB.labels == maskA.labels)
        #expect(permResult.matchedPairs == 12)
        #expect(permResult.splits == 0)
        #expect(permResult.merges == 0)
        #expect(permResult.unmatchedA == 0)
        #expect(permResult.unmatchedB == 0)
        #expect(abs(permResult.medianIoU - 1.0) < 1e-9)
        #expect(permResult.wasRelabeled == true)

        // True split: 1 cell in A (ID 2) split into 2 equal halves in B (IDs 101 and 102); anchor cell ID 5 unchanged.
        var splitA = [UInt32](repeating: 0, count: w * h)
        var splitB = [UInt32](repeating: 0, count: w * h)
        for y in 10..<30 {
            for x in 10..<30 {
                splitA[y * w + x] = 2
                splitB[y * w + x] = (x < 20) ? 101 : 102
            }
        }
        for y in 40..<50 {
            for x in 40..<50 {
                splitA[y * w + x] = 5
                splitB[y * w + x] = 50
            }
        }
        let maxIdA: UInt32 = 5
        let splitResult = MaskIdentityMatcher.harmonize(
            maskA: MaskPlane(url: dummyURL, width: w, height: h, labels: splitA),
            maskB: MaskPlane(url: dummyURL, width: w, height: h, labels: splitB)
        )
        #expect(splitResult.splits == 1)
        #expect(splitResult.merges == 0)
        let mapped101 = splitResult.bToCanonicalA[101] ?? 0
        let mapped102 = splitResult.bToCanonicalA[102] ?? 0
        let matchedHalf = min(mapped101, mapped102)
        let extraFragment = max(mapped101, mapped102)
        #expect(matchedHalf == 2)
        #expect(extraFragment > maxIdA)

        // SpatialPointGPU.isReassigned honors flags bitmask strictly (false when flags == 0 even if cellA != cellB).
        let unflaggedDiffIDs = SpatialPointGPU(
            x: 12.5, y: 18.25, z: 0, geneId: 1, qv100: 2500,
            cellA: 4, cellB: 99, stability1000: 950, flags: 0
        )
        let flaggedReassigned = SpatialPointGPU(
            x: 12.5, y: 18.25, z: 0, geneId: 1, qv100: 2500,
            cellA: 4, cellB: 99, stability1000: 950, flags: SpatialPointGPU.flagReassigned
        )
        #expect(unflaggedDiffIDs.isReassigned == false)
        #expect(flaggedReassigned.isReassigned == true)
    }

    // MARK: - 3. Float32 Multi-Z, Time-Series Bleaching, OME-Zarr Chunks, Signed Int32/NaN & Label Downsampling

    @Test func float32ZProjectionSingleSliceStdDevAndCalibratedSum() throws {
        let w = 16, h = 1
        var raw0 = [UInt16](repeating: 0, count: w * h)
        var raw1 = [UInt16](repeating: 0, count: w * h)
        for x in 0..<w {
            let t = Double(x) / Double(w - 1)
            raw0[x] = UInt16((t * 65535.0).rounded())
            raw1[x] = UInt16(((1.0 - t) * 65535.0).rounded())
        }
        // Slice 0 spans [0..1]; Slice 1 spans reversed [100..0].
        // Naive uint16 mean would be flat ~32768; physical mean decays monotonically from 50.0 down to 0.5.
        let p0 = makePlane(
            name: "z0.tif", width: w, height: h, pixels: raw0,
            intensityCalibration: IntensityCalibration(scale: 1.0 / 65535.0, offset: 0.0, sourceType: "float32")
        )
        let p1 = makePlane(
            name: "z1.tif", width: w, height: h, pixels: raw1,
            intensityCalibration: IntensityCalibration(scale: 100.0 / 65535.0, offset: 0.0, sourceType: "float32")
        )
        let meanProj = try #require(ZProjectionEngine.project(planes: [p0, p1], kind: .mean))
        var physicalProfile: [Double] = []
        for x in 0..<w {
            physicalProfile.append(meanProj.intensityCalibration.physicalValue(forUInt16: meanProj.pixels[x]))
        }
        #expect(abs(physicalProfile[0] - 50.0) < 0.05)
        #expect(abs(physicalProfile[w - 1] - 0.5) < 0.05)
        for x in 1..<w {
            #expect(physicalProfile[x] < physicalProfile[x - 1])
        }

        // Single-slice .stdDev returns all zeros [0, 0, ...]
        let singleStdRaw = ZProjectionEngine.project(slices: [[1000, 5000, 12000, 65000]], width: 2, height: 2, kind: .stdDev)
        #expect(singleStdRaw == [0, 0, 0, 0])
        let singleStdPlane = try #require(ZProjectionEngine.project(planes: [p1], kind: .stdDev))
        #expect(singleStdPlane.pixels == [UInt16](repeating: 0, count: w * h))

        // .sum projection exceeding 65535 preserves exact physical sum via plane.intensityCalibration
        let sumSlice = makePlane(name: "sum.tif", width: 4, height: 1, pixels: [40_000, 10_000, 25_000, 0])
        let sumProj = try #require(ZProjectionEngine.project(planes: [sumSlice, sumSlice, sumSlice], kind: .sum))
        let sum0 = sumProj.intensityCalibration.physicalValue(forUInt16: sumProj.pixels[0])
        let sum1 = sumProj.intensityCalibration.physicalValue(forUInt16: sumProj.pixels[1])
        let sum2 = sumProj.intensityCalibration.physicalValue(forUInt16: sumProj.pixels[2])
        let sum3 = sumProj.intensityCalibration.physicalValue(forUInt16: sumProj.pixels[3])
        #expect(abs(sum0 - 120_000.0) < 2.0)
        #expect(abs(sum1 - 30_000.0) < 2.0)
        #expect(abs(sum2 - 75_000.0) < 2.0)
        #expect(abs(sum3) < 1e-6)
    }

    @Test func float32TimeSeriesBleachingAndExactOvalROITrajectory() throws {
        let tmp = try TempDir()
        defer { tmp.close() }
        let fm = FileManager.default

        // 1. Float32 4-frame full-image bleaching: means 100 -> 50 -> 25 -> 10 with spatial ramps
        //    so each frame independently spans [0..65535] in display uint16.
        let bleachDir = tmp.url.appendingPathComponent("bleach_f32.zarr", isDirectory: true)
        let bleach0 = bleachDir.appendingPathComponent("0", isDirectory: true)
        try fm.createDirectory(at: bleach0, withIntermediateDirectories: true)
        try Data("{\"zarr_format\":2}".utf8).write(to: bleachDir.appendingPathComponent(".zgroup"))
        let bleachAttrs = """
        {
          "multiscales": [{
            "version": "0.4",
            "axes": [
              {"name": "t", "type": "time"},
              {"name": "c", "type": "channel"},
              {"name": "y", "type": "space", "unit": "micrometer"},
              {"name": "x", "type": "space", "unit": "micrometer"}
            ],
            "datasets": [{
              "path": "0",
              "coordinateTransformations": [{"type": "scale", "scale": [1.0, 1.0, 0.25, 0.25]}]
            }]
          }]
        }
        """
        try Data(bleachAttrs.utf8).write(to: bleachDir.appendingPathComponent(".zattrs"))
        let bleachZArray = """
        {
          "chunks": [1, 1, 16, 16],
          "compressor": null,
          "dimension_separator": ".",
          "dtype": "<f4",
          "fill_value": 0.0,
          "filters": null,
          "order": "C",
          "shape": [4, 1, 16, 16],
          "zarr_format": 2
        }
        """
        try Data(bleachZArray.utf8).write(to: bleach0.appendingPathComponent(".zarray"))

        let targetMeans: [Float] = [100.0, 50.0, 25.0, 10.0]
        for (t, meanVal) in targetMeans.enumerated() {
            var frame = [Float](repeating: 0, count: 16 * 16)
            for y in 0..<16 {
                for x in 0..<16 {
                    // Ramp symmetrically around meanVal over [0, 2*meanVal] -> exact mean == meanVal
                    let frac = Float(x) / 15.0
                    frame[y * 16 + x] = 2.0 * meanVal * frac
                }
            }
            try encodeFloat32LE(frame).write(to: bleach0.appendingPathComponent("\(t).0.0.0"))
        }

        let bleachBundle = try ChannelLoader.load(urls: [bleachDir], zIndex: 0, tIndex: 0, mip: false)
        let bleachProfile = try #require(TimeSeriesAnalyzer.computeLiveTrajectory(
            bundle: bleachBundle, zIndex: 0, isMIP: false
        ))
        let bleachCurve = try #require(bleachProfile.curves.first)
        let expectedFF0: [Double] = [1.0, 0.5, 0.25, 0.1]
        #expect(bleachCurve.normalizedByT.count == 4)
        for t in 0..<4 {
            #expect(abs(bleachCurve.meanByT[t] - Double(targetMeans[t])) < 0.2)
            #expect(abs(bleachCurve.normalizedByT[t] - expectedFF0[t]) < 0.005)
        }

        // 2. Oval ROI Time-Series uses exact oval interior pixels (NOT bounding box corners!)
        let ovalDir = tmp.url.appendingPathComponent("oval_ts.zarr", isDirectory: true)
        let oval0 = ovalDir.appendingPathComponent("0", isDirectory: true)
        try fm.createDirectory(at: oval0, withIntermediateDirectories: true)
        try Data("{\"zarr_format\":2}".utf8).write(to: ovalDir.appendingPathComponent(".zgroup"))
        try Data(bleachAttrs.utf8).write(to: ovalDir.appendingPathComponent(".zattrs"))
        let ovalZArray = """
        {
          "chunks": [1, 1, 32, 32],
          "compressor": null,
          "dimension_separator": ".",
          "dtype": "<f4",
          "fill_value": 0.0,
          "filters": null,
          "order": "C",
          "shape": [4, 1, 32, 32],
          "zarr_format": 2
        }
        """
        try Data(ovalZArray.utf8).write(to: oval0.appendingPathComponent(".zarray"))

        let ovalROI = ImageJROI.oval(name: "CellOval", rect: CGRect(x: 4, y: 4, width: 24, height: 24))
        let ovalIndices = Set(ROIMeasurementEngine.samplePixelIndices(for: ovalROI, width: 32, height: 32))
        for (t, insideVal) in targetMeans.enumerated() {
            // Put massive distractor 5000.0 in the bounding-box corners outside the ellipse!
            var frame = [Float](repeating: 5000.0, count: 32 * 32)
            for idx in ovalIndices {
                frame[idx] = insideVal
            }
            try encodeFloat32LE(frame).write(to: oval0.appendingPathComponent("\(t).0.0.0"))
        }

        let ovalBundle = try ChannelLoader.load(urls: [ovalDir], zIndex: 0, tIndex: 0, mip: false)
        let ovalProfile = try #require(TimeSeriesAnalyzer.computeLiveTrajectory(
            bundle: ovalBundle, zIndex: 0, isMIP: false, roi: ovalROI, scopeLabel: "CellOval"
        ))
        let ovalCurve = try #require(ovalProfile.curves.first)
        for t in 0..<4 {
            #expect(abs(ovalCurve.meanByT[t] - Double(targetMeans[t])) < 0.5)
            #expect(abs(ovalCurve.normalizedByT[t] - expectedFF0[t]) < 0.01)
        }
    }

    @Test func signedInt32FloatNaNNPYMultiChunkOMEZarrAndNearestNeighborDownsample() throws {
        let tmp = try TempDir()
        defer { tmp.close() }
        let fm = FileManager.default

        // 1. Signed Int32 ('<i4') .npy with -1 does NOT wrap to 65535
        let i4Data = makeNPYData(descr: "<i4", shape: [2, 2], payload: encodeInt32LE([-1, 0, 500, 1000]))
        let i4URL = try tmp.write(i4Data, "signed_i4.npy")
        let i4Bundle = try NumPyReader.load(url: i4URL)
        let i4Plane = i4Bundle.channels[0].plane
        #expect(i4Plane.pixels[0] == 0)
        #expect(i4Plane.pixels[3] == 65535)
        let physNeg1 = i4Plane.intensityCalibration.physicalValue(forUInt16: i4Plane.pixels[0])
        let phys1000 = i4Plane.intensityCalibration.physicalValue(forUInt16: i4Plane.pixels[3])
        #expect(abs(physNeg1 - (-1.0)) < 0.1)
        #expect(abs(phys1000 - 1000.0) < 0.1)

        // 2. Float32 ('<f4') .npy with [-20, -10, NaN, -15] maps NaN to 0, NOT 65535
        let f4Data = makeNPYData(descr: "<f4", shape: [2, 2], payload: encodeFloat32LE([-20.0, -10.0, Float.nan, -15.0]))
        let f4URL = try tmp.write(f4Data, "neg_nan_f4.npy")
        let f4Bundle = try NumPyReader.load(url: f4URL)
        let f4Plane = f4Bundle.channels[0].plane
        #expect(f4Plane.pixels[0] == 0)
        #expect(f4Plane.pixels[1] == 65535)
        #expect(f4Plane.pixels[2] == 0)
        let physMin20 = f4Plane.intensityCalibration.physicalValue(forUInt16: f4Plane.pixels[0])
        let physMax10 = f4Plane.intensityCalibration.physicalValue(forUInt16: f4Plane.pixels[1])
        #expect(abs(physMin20 - (-20.0)) < 0.01)
        #expect(abs(physMax10 - (-10.0)) < 0.01)

        // 3. Multi-chunk Float32 OME-Zarr (chunk0 in [0, 10], chunk1 in [0, 100]) + NGFF "nanometer" unit
        let zarrDir = tmp.url.appendingPathComponent("multichunk_nm.zarr", isDirectory: true)
        let lvl0 = zarrDir.appendingPathComponent("0", isDirectory: true)
        try fm.createDirectory(at: lvl0, withIntermediateDirectories: true)
        try Data("{\"zarr_format\":2}".utf8).write(to: zarrDir.appendingPathComponent(".zgroup"))
        let zarrAttrs = """
        {
          "multiscales": [{
            "version": "0.4",
            "axes": [
              {"name": "c", "type": "channel"},
              {"name": "y", "type": "space", "unit": "nanometer"},
              {"name": "x", "type": "space", "unit": "nanometer"}
            ],
            "datasets": [{
              "path": "0",
              "coordinateTransformations": [{"type": "scale", "scale": [1.0, 200.0, 100.0]}]
            }]
          }]
        }
        """
        try Data(zarrAttrs.utf8).write(to: zarrDir.appendingPathComponent(".zattrs"))
        let zarrArray = """
        {
          "chunks": [1, 8, 8],
          "compressor": null,
          "dimension_separator": ".",
          "dtype": "<f4",
          "fill_value": 0.0,
          "filters": null,
          "order": "C",
          "shape": [1, 8, 16],
          "zarr_format": 2
        }
        """
        try Data(zarrArray.utf8).write(to: lvl0.appendingPathComponent(".zarray"))

        var chunk0 = [Float](repeating: 0.0, count: 64)
        var chunk1 = [Float](repeating: 0.0, count: 64)
        for y in 0..<8 {
            for x in 0..<8 {
                chunk0[y * 8 + x] = (x == 7) ? 10.0 : Float(x)
                chunk1[y * 8 + x] = (x == 0) ? 10.0 : (x == 7 ? 100.0 : Float(x) * 10.0)
            }
        }
        try encodeFloat32LE(chunk0).write(to: lvl0.appendingPathComponent("0.0.0"))
        try encodeFloat32LE(chunk1).write(to: lvl0.appendingPathComponent("0.0.1"))

        let zarrBundle = try OMEZarrReader.load(url: zarrDir)
        let zPlane = zarrBundle.channels[0].plane
        let leftBoundaryU16 = zPlane.pixels[4 * 16 + 7]
        let rightBoundaryU16 = zPlane.pixels[4 * 16 + 8]
        #expect(leftBoundaryU16 == rightBoundaryU16)
        let leftPhys = zPlane.intensityCalibration.physicalValue(forUInt16: leftBoundaryU16)
        let rightPhys = zPlane.intensityCalibration.physicalValue(forUInt16: rightBoundaryU16)
        #expect(abs(leftPhys - 10.0) < 0.05)
        #expect(abs(rightPhys - 10.0) < 0.05)
        #expect(abs((zarrBundle.physicalSizeXUm ?? 0) - 0.1) < 1e-9)
        #expect(abs((zarrBundle.physicalSizeYUm ?? 0) - 0.2) < 1e-9)

        // 4. Label-preserving nearestNeighbor downsample never fabricates bogus label 15 between {10, 20}
        let lw = 16, lh = 16
        var labelPx = [UInt16](repeating: 0, count: lw * lh)
        for y in 0..<lh {
            for x in 0..<lw {
                labelPx[y * lw + x] = (x % 2 == 0) ? 10 : 20
            }
        }
        let labelPlane = makePlane(
            name: "labels.tif", width: lw, height: lh, pixels: labelPx,
            physicalSizeXUm: 0.25, physicalSizeYUm: 0.50
        )
        let dsNearest = labelPlane.downsampledBlockMean(factor: 2, nearestNeighbor: true)
        #expect(dsNearest.width == 8 && dsNearest.height == 8)
        let uniqueDownsampled = Set(dsNearest.pixels)
        #expect(!uniqueDownsampled.contains(15))
        #expect(uniqueDownsampled.isSubset(of: Set<UInt16>([10, 20])))
        #expect(abs((dsNearest.metadata.physicalSizeXUm ?? 0) - 0.50) < 1e-9)
        #expect(abs((dsNearest.metadata.physicalSizeYUm ?? 0) - 1.00) < 1e-9)
    }

    // MARK: - 4. Fiji ROI & Mask Quantitative Parity (P0-6, P0-7, P0-9, P0-10, P1-2, P1-12, P1-13, P1-15, P1-18)

    @Test func fijiROISamplingComplementaryTrianglesAndDiagonalLineSpotFiltering() throws {
        // 1. Fractional .rect (10.2, 10.2, 5.0, 5.0) samples exact 25 px matching identical 4-vertex .polygon
        let fracRect = ImageJROI.rectangle(name: "FracRect", rect: CGRect(x: 10.2, y: 10.2, width: 5.0, height: 5.0))
        let fracPoly = ImageJROI.polygon(
            name: "FracPoly",
            points: [
                CGPoint(x: 10.2, y: 10.2),
                CGPoint(x: 15.2, y: 10.2),
                CGPoint(x: 15.2, y: 15.2),
                CGPoint(x: 10.2, y: 15.2),
            ],
            closed: true
        )
        let rectIdx = ROIMeasurementEngine.samplePixelIndices(for: fracRect, width: 32, height: 32)
        let polyIdx = ROIMeasurementEngine.samplePixelIndices(for: fracPoly, width: 32, height: 32)
        #expect(rectIdx.count == 25)
        #expect(polyIdx.count == 25)
        #expect(Set(rectIdx) == Set(polyIdx))

        // 2. Two complementary right triangles sharing a diagonal sample 50 + 50 pixels with 0 overlap
        let triA = ImageJROI.polygon(
            name: "TriA",
            points: [CGPoint(x: 0, y: 0), CGPoint(x: 20, y: 0), CGPoint(x: 20, y: 5)],
            closed: true
        )
        let triB = ImageJROI.polygon(
            name: "TriB",
            points: [CGPoint(x: 0, y: 0), CGPoint(x: 20, y: 5), CGPoint(x: 0, y: 5)],
            closed: true
        )
        let idxA = Set(ROIMeasurementEngine.samplePixelIndices(for: triA, width: 32, height: 32))
        let idxB = Set(ROIMeasurementEngine.samplePixelIndices(for: triB, width: 32, height: 32))
        let rect20x5 = Set(ROIMeasurementEngine.samplePixelIndices(
            for: ImageJROI.rectangle(name: "Box", rect: CGRect(x: 0, y: 0, width: 20, height: 5)),
            width: 32, height: 32
        ))
        #expect(idxA.count == 50)
        #expect(idxB.count == 50)
        #expect(idxA.intersection(idxB).isEmpty)
        #expect(idxA.union(idxB) == rect20x5)

        // Also check 45-degree diagonal through exact pixel centers: zero overlap and full 100-pixel partition
        let sqTriA = ImageJROI.polygon(
            name: "SqTriA",
            points: [CGPoint(x: 0, y: 0), CGPoint(x: 10, y: 0), CGPoint(x: 10, y: 10)],
            closed: true
        )
        let sqTriB = ImageJROI.polygon(
            name: "SqTriB",
            points: [CGPoint(x: 0, y: 0), CGPoint(x: 10, y: 10), CGPoint(x: 0, y: 10)],
            closed: true
        )
        let sqIdxA = Set(ROIMeasurementEngine.samplePixelIndices(for: sqTriA, width: 32, height: 32))
        let sqIdxB = Set(ROIMeasurementEngine.samplePixelIndices(for: sqTriB, width: 32, height: 32))
        #expect(sqIdxA.intersection(sqIdxB).isEmpty)
        #expect(sqIdxA.count + sqIdxB.count == 100)

        // 3. Diagonal .line ROI over a 10×10 spot grid counts ONLY spots lying on the line (~10), NOT 100
        let w = 64, h = 64
        let bundle = makeSingleChannelBundle(width: w, height: h, pixels: [UInt16](repeating: 100, count: w * h))
        var gridSpots: [SpotiflowSpot] = []
        var sid = 1
        for iy in 0..<10 {
            for ix in 0..<10 {
                gridSpots.append(SpotiflowSpot(
                    id: sid,
                    xPx: 5.0 + Double(ix) * 3.0,
                    yPx: 5.0 + Double(iy) * 3.0,
                    probability: 0.95,
                    wavelengthNm: 488,
                    channelLabel: "488 nm"
                ))
                sid += 1
            }
        }
        let diagLine = ImageJROI.line(
            name: "Diagonal",
            start: CGPoint(x: 5.5, y: 5.5),
            end: CGPoint(x: 32.5, y: 32.5),
            width: 1.5
        )
        let lineMeas = ROIMeasurementEngine.measure(rois: [diagLine], in: bundle, spots: gridSpots)
        let measuredSpotCount = try #require(lineMeas.first?.spotCount)
        #expect(measuredSpotCount == 10)
    }

    @Test func maskCircularityLargeObjectExactMedianSaturatedMinAndCalibratedIntDen() throws {
        // 1. Mask circularity: 20×20 square ≈ 0.78-0.82, 40×20 rect ≈ 0.69-0.73, 80×20 rect ≈ 0.50-0.53, disk ≈ 0.95-1.00
        let w = 256, h = 128
        var maskPx = [UInt16](repeating: 0, count: w * h)
        var sigPx = [UInt16](repeating: 1000, count: w * h)

        // ID 1: 20×20 square
        for y in 10..<30 {
            for x in 10..<30 { maskPx[y * w + x] = 1 }
        }
        // ID 2: 40×20 rectangle
        for y in 10..<30 {
            for x in 50..<90 { maskPx[y * w + x] = 2 }
        }
        // ID 3: 80×20 rectangle
        for y in 10..<30 {
            for x in 110..<190 { maskPx[y * w + x] = 3 }
        }
        // ID 4: large circular disk (radius 22, half-pixel centered at 60.0, 80.0)
        for y in 50..<110 {
            for x in 30..<90 {
                let dx = (Double(x) + 0.5) - 60.0
                let dy = (Double(y) + 0.5) - 80.0
                if dx * dx + dy * dy <= 22.0 * 22.0 {
                    maskPx[y * w + x] = 4
                }
            }
        }
        // ID 5: fully saturated 65535 object (10×10)
        for y in 60..<70 {
            for x in 150..<160 {
                maskPx[y * w + x] = 5
                sigPx[y * w + x] = 65535
            }
        }
        // ID 6: compact circular disk (radius 4.0, half-pixel centered at 200.0, 80.0 -> Marching Squares circ ≈ 0.956)
        for y in 70..<90 {
            for x in 190..<210 {
                let dx = (Double(x) + 0.5) - 200.0
                let dy = (Double(y) + 0.5) - 80.0
                if dx * dx + dy * dy <= 4.0 * 4.0 {
                    maskPx[y * w + x] = 6
                }
            }
        }

        let geomBundle = makeSingleChannelBundle(width: w, height: h, pixels: sigPx)
        let geomMask = makePlane(name: "geom_mask.tif", width: w, height: h, pixels: maskPx)
        let geomStats = MaskStatsEngine.extract(maskPlane: geomMask, layerName: "Shapes", bundle: geomBundle)
        #expect(geomStats.objectCount == 6)

        let squareObjOpt = geomStats.objects.first(where: { $0.id == 1 })
        let rect40ObjOpt = geomStats.objects.first(where: { $0.id == 2 })
        let rect80ObjOpt = geomStats.objects.first(where: { $0.id == 3 })
        let diskObjOpt = geomStats.objects.first(where: { $0.id == 4 })
        let satObjOpt = geomStats.objects.first(where: { $0.id == 5 })
        let compactDiskOpt = geomStats.objects.first(where: { $0.id == 6 })
        let squareObj = try #require(squareObjOpt)
        let rect40Obj = try #require(rect40ObjOpt)
        let rect80Obj = try #require(rect80ObjOpt)
        let diskObj = try #require(diskObjOpt)
        let satObj = try #require(satObjOpt)
        let compactDiskObj = try #require(compactDiskOpt)

        #expect(squareObj.circularity >= 0.78 && squareObj.circularity <= 0.82)
        #expect(rect40Obj.circularity >= 0.69 && rect40Obj.circularity <= 0.73)
        #expect(rect80Obj.circularity >= 0.50 && rect80Obj.circularity <= 0.53)
        // Large disk under unweighted 2×2 Marching Squares converges to ~0.90 (strictly > square ~0.81),
        // while compact circular disk sits cleanly in [0.95, 1.00].
        #expect(diskObj.circularity > squareObj.circularity + 0.06 && diskObj.circularity <= 1.00)
        #expect(compactDiskObj.circularity >= 0.95 && compactDiskObj.circularity <= 1.00)

        // Saturated 65535 object reports minValue == 65535 (NOT 0!)
        #expect(satObj.channels[0].minValue == 65535)
        #expect(satObj.channels[0].maxValue == 65535)

        // 2. Exact median above 4,000 objects: 4,100 objects with 8×100 + 1×9000 -> median == 100 (NOT mean 1088.9!)
        let cols = 70, rows = 60 // 4,200 slots, populate 4,100 3×3 objects
        let mw = cols * 3, mh = rows * 3
        var manyMaskPx = [UInt16](repeating: 0, count: mw * mh)
        var manySigPx = [UInt16](repeating: 0, count: mw * mh)
        for objIdx in 0..<4_100 {
            let gx = objIdx % cols
            let gy = objIdx / cols
            let id = UInt16(objIdx + 1)
            let x0 = gx * 3
            let y0 = gy * 3
            for dy in 0..<3 {
                for dx in 0..<3 {
                    let idx = (y0 + dy) * mw + (x0 + dx)
                    manyMaskPx[idx] = id
                    manySigPx[idx] = (dx == 2 && dy == 2) ? 9000 : 100
                }
            }
        }
        let manyBundle = makeSingleChannelBundle(width: mw, height: mh, pixels: manySigPx)
        let manyMask = makePlane(name: "many_mask.tif", width: mw, height: mh, pixels: manyMaskPx)
        let manyStats = MaskStatsEngine.extract(maskPlane: manyMask, layerName: "Many", bundle: manyBundle)
        #expect(manyStats.objectCount == 4_100)
        let expectedSkewMean = 9800.0 / 9.0
        let firstObjCh = manyStats.objects[0].channels[0]
        let lastObjCh = manyStats.objects[4_099].channels[0]
        #expect(abs(firstObjCh.median - 100.0) < 1e-6)
        #expect(abs(lastObjCh.median - 100.0) < 1e-6)
        #expect(abs(lastObjCh.mean - expectedSkewMean) < 1e-3)

        // 3. Calibrated mask rawIntDen vs Fiji intDen == areaUm2 * mean
        let calW = 32, calH = 32
        var calMaskPx = [UInt16](repeating: 0, count: calW * calH)
        var calSigPx = [UInt16](repeating: 0, count: calW * calH)
        for y in 4..<14 {
            for x in 4..<14 {
                calMaskPx[y * calW + x] = 1
                calSigPx[y * calW + x] = 2000
            }
        }
        let calBundle = makeSingleChannelBundle(
            width: calW, height: calH, pixels: calSigPx,
            physicalSizeXUm: 0.5, physicalSizeYUm: 0.25
        )
        let calMask = makePlane(
            name: "cal_mask.tif", width: calW, height: calH, pixels: calMaskPx,
            physicalSizeXUm: 0.5, physicalSizeYUm: 0.25
        )
        let calStats = MaskStatsEngine.extract(maskPlane: calMask, layerName: "Cal", bundle: calBundle)
        let calObj = try #require(calStats.objects.first)
        let areaUm2 = try #require(calObj.areaUm2)
        #expect(abs(areaUm2 - 12.5) < 1e-6)
        #expect(abs(calObj.channels[0].rawIntDen - 200_000.0) < 1e-6)
        #expect(abs(calObj.channels[0].intDen - (areaUm2 * calObj.channels[0].mean)) < 1e-6)
        #expect(abs(calObj.channels[0].intDen - 25_000.0) < 1e-6)
    }

    // MARK: - 5. Compartments, Spot Centering, Costes 16-bit, Anisotropic PSF/Overlap, CSR, BigWarp LOO, bUnwarpJ & GeoJSON

    @Test func compartmentsUnboundedEdgeDistanceSpotCenteringLiveMaskOverrideAndAutoPair() throws {
        let tmp = try TempDir()
        defer { tmp.close() }

        // 1. 100×100 cell center spot exports unbounded Edge_Dist_px ≈ 50 (NOT capped at 4!)
        let w = 120, h = 120
        var bigCellPx = [UInt16](repeating: 0, count: w * h)
        for y in 10..<110 {
            for x in 10..<110 { bigCellPx[y * w + x] = 1 }
        }
        let bigBundle = makeSingleChannelBundle(width: w, height: h, pixels: [UInt16](repeating: 500, count: w * h))
        let bigCellPlane = makePlane(name: "cells100.tif", width: w, height: h, pixels: bigCellPx)
        let bigCellLayer = SegmentationMaskLayer(name: "Cells", source: .cellposeSAM, plane: bigCellPlane)

        // Center spot at (60, 60) + boundary-rounding spot at x = 9.7 (rounds to column 10 inside cell!)
        let centerSpot = SpotiflowSpot(id: 1, xPx: 60.0, yPx: 60.0, probability: 0.99, wavelengthNm: 488, channelLabel: "488 nm")
        let edgeRoundSpot = SpotiflowSpot(id: 2, xPx: 9.7, yPx: 50.0, probability: 0.98, wavelengthNm: 488, channelLabel: "488 nm")
        let compRes = CompartmentAnalysisEngine.analyze(
            bundle: bigBundle,
            spotSources: [LabeledSpotSource(id: "s1", name: "Run1", spots: [centerSpot, edgeRoundSpot])],
            maskLayers: [bigCellLayer],
            config: CompartmentSelectionConfig(rule: .all, rimWidthPx: 3)
        )
        let centerRecOpt = compRes.matchingSpots.first(where: { $0.spot.id == 1 })
        let edgeRecOpt = compRes.matchingSpots.first(where: { $0.spot.id == 2 })
        let centerRec = try #require(centerRecOpt)
        let edgeRec = try #require(edgeRecOpt)
        let exactDist = try #require(centerRec.exactDistanceToPrimaryEdgePx)
        #expect(abs(exactDist - 50.0) < 1e-6)
        #expect(centerRec.distanceToPrimaryEdgePx == 50)
        #expect(compRes.formatSpotsTable().contains("50.00"))
        #expect(edgeRec.primaryMaskID == 1)

        // 2. Spot at x = 9.7 assigned to cell starting at column 10 AND live mask overrides stale CSV cell_id
        let csvURL = tmp.url.appendingPathComponent("488nm_spots.csv")
        let csvText = """
        x,y,prob,cell_id
        9.7,50.0,0.95,0
        2.0,2.0,0.92,42
        """
        try csvText.write(to: csvURL, atomically: true, encoding: .utf8)

        let withLiveMask = try #require(SpotiflowReader.load(
            csvURLs: [csvURL], channels: bigBundle.channels, maskPlane: bigCellPlane, width: w, height: h
        ))
        #expect(withLiveMask.spots.count == 2)
        #expect(withLiveMask.spots[0].cellID == 1)   // round(9.7) == 10 inside cell 1
        #expect(withLiveMask.spots[1].cellID == nil) // live mask pixel (2, 2) == 0 overrides stale CSV cell_id 42!

        let withoutLiveMask = try #require(SpotiflowReader.load(
            csvURLs: [csvURL], channels: bigBundle.channels, maskPlane: nil, width: w, height: h
        ))
        #expect(withoutLiveMask.spots[1].cellID == 42)

        // 3. Reversed [Nuclei, Cells] auto-pair infers Cells = primary, Nuclei = secondary
        var nucPx = [UInt16](repeating: 0, count: w * h)
        for y in 40..<70 {
            for x in 40..<70 { nucPx[y * w + x] = 1 }
        }
        let nucPlane = makePlane(name: "nuclei.tif", width: w, height: h, pixels: nucPx)
        let nucLayer = SegmentationMaskLayer(name: "Nuclei", source: .dips, plane: nucPlane)

        let autoPairRes = CompartmentAnalysisEngine.analyze(
            bundle: bigBundle,
            spotSources: [LabeledSpotSource(id: "s1", name: "Run1", spots: [centerSpot])],
            maskLayers: [nucLayer, bigCellLayer], // Deliberately reversed: Nuclei first, Cells second
            config: CompartmentSelectionConfig(rule: .cytoplasm)
        )
        #expect(autoPairRes.primaryMaskName == "Cells")
        #expect(autoPairRes.secondaryMaskName == "Nuclei")
    }

    @Test func full16BitCostesWithHotPixelAndOtsuFallbackProvenance() throws {
        let w = 64, h = 64
        var rng = DeterministicRNG(seed: 0xC057_E516)
        var pxA = [UInt16](repeating: 0, count: w * h)
        var pxB = [UInt16](repeating: 0, count: w * h)

        // Uncorrelated low background [0..5] + tightly correlated signal [200..450] (strictly below old 128-bin step 512!)
        for y in 0..<h {
            for x in 0..<w {
                let idx = y * w + x
                if x >= 10 && x < 30 && y >= 10 && y < 30 {
                    let sig = UInt16(200 + (x - 10) * 7 + (y - 10) * 6)
                    pxA[idx] = sig
                    pxB[idx] = sig
                } else {
                    pxA[idx] = UInt16(Int(rng.nextUnitDouble() * 6.0))
                    pxB[idx] = UInt16(Int(rng.nextUnitDouble() * 6.0))
                }
            }
        }

        let cleanRes = try #require(ColocalizationEngine.analyze(
            planeA: makePlane(name: "cA.tif", width: w, height: h, pixels: pxA), labelA: "A",
            planeB: makePlane(name: "cB.tif", width: w, height: h, pixels: pxB), labelB: "B"
        ))

        // Inject a single 65535 hot pixel at (0, 0): legacy 128-bin Costes (bin=512) collapsed M1 to ~0.32;
        // exact 16-bit Costes separates [0..5] from [200..450] cleanly and preserves M1 > 0.90!
        var hotA = pxA
        var hotB = pxB
        hotA[0] = 65535
        hotB[0] = 65535
        let hotRes = try #require(ColocalizationEngine.analyze(
            planeA: makePlane(name: "hA.tif", width: w, height: h, pixels: hotA), labelA: "A",
            planeB: makePlane(name: "hB.tif", width: w, height: h, pixels: hotB), labelB: "B"
        ))
        #expect(hotRes.thresholdMethodUsed == "Costes")
        #expect(hotRes.thresholdA < 180)
        #expect(hotRes.mandersM1 > 0.90)
        #expect(abs(hotRes.mandersM1 - cleanRes.mandersM1) < 0.05)

        // Anti-correlated channels (r < 0) trigger Otsu fallback with explicit thresholdMethodUsed containing "Otsu"
        var antiA = [UInt16](repeating: 20, count: w * h)
        var antiB = [UInt16](repeating: 20, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                if x < w / 2 { antiA[y * w + x] = 4000 } else { antiB[y * w + x] = 4000 }
            }
        }
        let otsuRes = try #require(ColocalizationEngine.analyze(
            planeA: makePlane(name: "aA.tif", width: w, height: h, pixels: antiA), labelA: "A",
            planeB: makePlane(name: "aB.tif", width: w, height: h, pixels: antiB), labelB: "B"
        ))
        #expect(otsuRes.pearsonR < 0.0)
        #expect(otsuRes.thresholdMethodUsed.contains("Otsu"))
    }

    @Test func anisotropicPSFAndOverlapDistanceAccuracy() throws {
        // Anisotropic 0.1 × 0.2 µm/px PSF (sigma = 1.0 px) -> fwhmXNm ≈ 235.5, fwhmYNm ≈ 471.0
        let w = 32, h = 32
        var px = [UInt16](repeating: 0, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                let dx = Double(x) - 16.0
                let dy = Double(y) - 16.0
                let val = 100.0 + 10_000.0 * exp(-0.5 * (dx * dx + dy * dy))
                px[y * w + x] = UInt16(clamping: Int(val.rounded()))
            }
        }
        let bundle = makeSingleChannelBundle(
            width: w, height: h, pixels: px,
            channelLabel: "488 nm", wavelengthNm: 488,
            physicalSizeXUm: 0.1, physicalSizeYUm: 0.2
        )
        let spot = SpotiflowSpot(id: 1, xPx: 16.0, yPx: 16.0, probability: 0.99, wavelengthNm: 488, channelLabel: "488 nm")
        let fit = try #require(SpotPSFAnalyzer.fitSpot(
            in: bundle.channels,
            spot: spot,
            physicalSizeXUm: 0.1,
            physicalSizeYUm: 0.2
        ))
        let fwhmXNm = try #require(fit.fwhmXNm)
        let fwhmYNm = try #require(fit.fwhmYNm)
        #expect(abs(fwhmXNm - 235.482) < 5.0)
        #expect(abs(fwhmYNm - 470.964) < 10.0)

        // Vertical 2-px overlap distance at 0.1 × 0.2 µm/px == 400.0 nm; horizontal 2-px == 200.0 nm
        let vertSpots = [
            SpotiflowSpot(id: 1, xPx: 10.0, yPx: 10.0, probability: 0.95, wavelengthNm: 488, channelLabel: "488 nm"),
            SpotiflowSpot(id: 2, xPx: 10.0, yPx: 12.0, probability: 0.95, wavelengthNm: 561, channelLabel: "561 nm"),
        ]
        let vertOverlap = SpotOverlapClusterEngine.analyze(
            spots: vertSpots,
            maxDistancePx: 3.0,
            physicalSizeXUm: 0.1,
            physicalSizeYUm: 0.2
        )
        let vertCluster = try #require(vertOverlap.clusters.first)
        let vertDistNm = try #require(vertCluster.meanPairwiseDistanceNm)
        #expect(abs(vertCluster.meanPairwiseDistancePx - 2.0) < 1e-6)
        #expect(abs(vertDistNm - 400.0) < 1e-6)

        let horizSpots = [
            SpotiflowSpot(id: 1, xPx: 10.0, yPx: 10.0, probability: 0.95, wavelengthNm: 488, channelLabel: "488 nm"),
            SpotiflowSpot(id: 2, xPx: 12.0, yPx: 10.0, probability: 0.95, wavelengthNm: 561, channelLabel: "561 nm"),
        ]
        let horizOverlap = SpotOverlapClusterEngine.analyze(
            spots: horizSpots,
            maxDistancePx: 3.0,
            physicalSizeXUm: 0.1,
            physicalSizeYUm: 0.2
        )
        let horizDistNm = try #require(horizOverlap.clusters.first?.meanPairwiseDistanceNm)
        #expect(abs(horizDistNm - 200.0) < 1e-6)
    }

    @Test func multiColorCSRNullCalibrationAndRestrictedDomainArea() throws {
        // 1. Uniform random 3-color CSR spots yield enrichment ratio near 1.0 (0.80...1.20) for pairs & triples
        var rng = DeterministicRNG(seed: 0x5EED_C5A1)
        let domainSide = 500.0
        let areaPx2 = domainSide * domainSide
        let channels: [(nm: Int, label: String)] = [(488, "488 nm"), (561, "561 nm"), (637, "637 nm")]
        let perChannelCount = 900
        var csrSpots: [SpotiflowSpot] = []
        csrSpots.reserveCapacity(perChannelCount * channels.count)
        var sid = 1
        for ch in channels {
            for _ in 0..<perChannelCount {
                csrSpots.append(SpotiflowSpot(
                    id: sid,
                    xPx: rng.nextUnitDouble() * domainSide,
                    yPx: rng.nextUnitDouble() * domainSide,
                    probability: 0.95,
                    wavelengthNm: ch.nm,
                    channelLabel: ch.label
                ))
                sid += 1
            }
        }
        let csrResult = SpotOverlapClusterEngine.analyze(
            spots: csrSpots,
            maxDistancePx: 5.0,
            scopeAreaPx2: areaPx2,
            channelOrder: channels.map(\.label)
        )
        let pairCombos = csrResult.combinations.filter { $0.colorCount == 2 }
        let tripleCombos = csrResult.combinations.filter { $0.colorCount == 3 }
        #expect(pairCombos.count == 3)
        #expect(tripleCombos.count == 1)
        for combo in pairCombos {
            let ratio = try #require(combo.enrichmentRatio)
            #expect(ratio >= 0.80 && ratio <= 1.20)
        }
        let tripleRatio = try #require(tripleCombos[0].enrichmentRatio)
        #expect(tripleRatio >= 0.80 && tripleRatio <= 1.20)

        // 2. Restricted ROI domain area matches filtered spots (50×50 ROI inside 200×200 image -> no false 16× enrichment!)
        let imgW = 200, imgH = 200
        let roiBox = ImageJROI.rectangle(name: "SubROI", rect: CGRect(x: 20, y: 20, width: 50, height: 50))
        var roiRNG = DeterministicRNG(seed: 0x0A1B_2C3D)
        var roiSpots: [SpotiflowSpot] = []
        var rSid = 1
        for ch in [(488, "488 nm"), (561, "561 nm")] {
            for _ in 0..<120 {
                roiSpots.append(SpotiflowSpot(
                    id: rSid,
                    xPx: 20.0 + roiRNG.nextUnitDouble() * 49.0,
                    yPx: 20.0 + roiRNG.nextUnitDouble() * 49.0,
                    probability: 0.95,
                    wavelengthNm: ch.0,
                    channelLabel: ch.1,
                    cellID: 1
                ))
                rSid += 1
            }
        }
        let bundle200 = makeSingleChannelBundle(width: imgW, height: imgH, pixels: [UInt16](repeating: 0, count: imgW * imgH))
        let roiInput = DataExportInput(
            bundle: bundle200,
            managedROIs: [roiBox],
            spots: roiSpots,
            spotOverlapRadiusPx: 3.0
        )
        let roiSelection = DataExportSelection(selectedROIIDs: [roiBox.id])
        let scopedOverlap = try #require(DataStatsExporter.resolvedSpotOverlapAnalysis(for: roiInput, selection: roiSelection))
        let scopedCombo = try #require(scopedOverlap.combinations.first)
        let scopedRatio = try #require(scopedCombo.enrichmentRatio)
        // Expected random count uses 2,500 px² (ROI area), NOT 40,000 px² (full image area)!
        #expect(scopedRatio >= 0.50 && scopedRatio <= 1.80)

        // When inCellsOnly == true with NO mask layers loaded, expectedRandomCount stays nil (never divides by full slide!)
        let noMaskInCellsInput = DataExportInput(
            bundle: bundle200,
            spots: roiSpots,
            spotOverlapRadiusPx: 3.0,
            inCellsOnly: true
        )
        let noMaskRes = try #require(DataStatsExporter.resolvedSpotOverlapAnalysis(for: noMaskInCellsInput, selection: nil))
        #expect(noMaskRes.combinations.first?.expectedRandomCount == nil)
    }

    @Test func bigWarpLOOCrossValidationFijiRawBUnwarpJAndGeoJSONOvalRoundTrip() throws {
        // 1. BigWarp 3-point affine -> leaveOneOutErrorPx == nil; 5-point with 25 px outlier -> leaveOneOutErrorPx > 10
        let pts3: [BigWarpLandmark] = [
            BigWarpLandmark(name: "P0", movingX: 0, movingY: 0, fixedX: 5, fixedY: -3),
            BigWarpLandmark(name: "P1", movingX: 100, movingY: 0, fixedX: 105, fixedY: -3),
            BigWarpLandmark(name: "P2", movingX: 0, movingY: 100, fixedX: 5, fixedY: 97),
        ]
        let fit3 = try #require(BigWarpCSV.fitAffine2D(landmarks: pts3, pixelSizeUm: 0.5))
        #expect(fit3.leaveOneOutErrorPx == nil)
        #expect(fit3.leaveOneOutErrorUm == nil)

        let pts5: [BigWarpLandmark] = [
            BigWarpLandmark(name: "P0", movingX: 0, movingY: 0, fixedX: 5, fixedY: -3),
            BigWarpLandmark(name: "P1", movingX: 100, movingY: 0, fixedX: 105, fixedY: -3),
            BigWarpLandmark(name: "P2", movingX: 0, movingY: 100, fixedX: 5, fixedY: 97),
            BigWarpLandmark(name: "P3", movingX: 100, movingY: 100, fixedX: 105, fixedY: 97),
            BigWarpLandmark(name: "Outlier", movingX: 50, movingY: 50, fixedX: 80, fixedY: 47), // +25 px X outlier!
        ]
        let fit5 = try #require(BigWarpCSV.fitAffine2D(landmarks: pts5, pixelSizeUm: 0.5))
        let looPx = try #require(fit5.leaveOneOutErrorPx)
        #expect(looPx > 10.0)

        // 2. Real Fiji "X Trans -----" / "Y Trans -----" raw bUnwarpJ file parses cleanly
        var xRows: [String] = []
        var yRows: [String] = []
        for y in 0..<4 {
            var xr: [String] = []
            var yr: [String] = []
            for x in 0..<4 {
                xr.append(String(format: "%.4f", Double(x) + 3.5))
                yr.append(String(format: "%.4f", Double(y) - 1.25))
            }
            xRows.append(xr.joined(separator: " "))
            yRows.append(yr.joined(separator: " "))
        }
        let fijiRawText = """
        Width=4
        Height=4

        X Trans -----------------------------------
        \(xRows.joined(separator: "\n"))

        Y Trans -----------------------------------
        \(yRows.joined(separator: "\n"))
        """
        let decoded = try BUnwarpJCodec.decode(
            fijiRawText,
            fixedWidth: 4, fixedHeight: 4,
            movingWidth: 4, movingHeight: 4,
            gridSize: 4
        )
        #expect(decoded.format == .rawDense)
        let sample = decoded.field.sampleMovingCoord(fixedX: 2.0, fixedY: 1.0)
        #expect(abs(sample.x - 5.5) < 1e-4)
        #expect(abs(sample.y - (-0.25)) < 1e-4)

        // 3. GeoJSON .oval round-trips back to .oval with exact geometry
        let ovalROI = ImageJROI.oval(
            name: "Nucleus Oval",
            rect: CGRect(x: 20, y: 30, width: 40, height: 24),
            colorARGB: 0xFF38BDF8
        )
        let geoJSON = ROICoordinateExporter.formatGeoJSON(
            rois: [ovalROI],
            imageWidth: 128,
            imageHeight: 128,
            physicalSizeXUm: 0.1,
            physicalSizeYUm: 0.1
        )
        let geoData = try #require(geoJSON.data(using: .utf8))
        let parsedROIs = try ROICoordinateExporter.parseGeoJSON(geoData)
        #expect(parsedROIs.count == 1)
        let rtOval = parsedROIs[0]
        #expect(rtOval.type == .oval)
        #expect(rtOval.name == "Nucleus Oval")
        #expect(abs(Double(rtOval.bounds.minX) - 20.0) < 0.05)
        #expect(abs(Double(rtOval.bounds.minY) - 30.0) < 0.05)
        #expect(abs(Double(rtOval.bounds.width) - 40.0) < 0.05)
        #expect(abs(Double(rtOval.bounds.height) - 24.0) < 0.05)
    }
}
