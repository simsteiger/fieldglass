import CoreGraphics
import Foundation
import Testing
@testable import FieldglassCore

@Suite("Calibration, Hyperstack & Spot Curation")
struct CalibrationHyperstackAndSpotTests {

    // MARK: - 1. ROICoordinateExporter GeoJSON Round-Trip & QuPath Classification Fallback

    @Test func roiCoordinateExporterGeoJSONRoundTripAndQuPathFallback() throws {
        let polyPts: [CGPoint] = [
            CGPoint(x: 10.25, y: 20.5),
            CGPoint(x: 42.75, y: 18.0),
            CGPoint(x: 50.0, y: 60.25),
            CGPoint(x: 15.5, y: 55.75),
        ]
        var poly = ImageJROI.polygon(name: "Nucleus A", points: polyPts, closed: true, colorARGB: 0xFF34D399)
        poly.isFlagged = true
        poly.isVisible = true

        var rect = ImageJROI.rectangle(name: "Crop Box", rect: CGRect(x: 100, y: 120, width: 80, height: 45), colorARGB: 0xFF38BDF8)
        rect.isFlagged = false
        rect.isVisible = false

        var line = ImageJROI.line(name: "Profile 1", start: CGPoint(x: 5.5, y: 12.25), end: CGPoint(x: 88.75, y: 44.5), colorARGB: 0xFFFACC15)
        line.isFlagged = true
        line.isVisible = true

        var pt = ImageJROI.multiPoint(name: "Landmark Pt", points: [CGPoint(x: 64.125, y: 92.875)], colorARGB: 0xFFF472B6)
        pt.isFlagged = false
        pt.isVisible = true

        let inputROIs = [poly, rect, line, pt]
        let geoJSON = ROICoordinateExporter.formatGeoJSON(
            rois: inputROIs,
            imageWidth: 512,
            imageHeight: 512,
            physicalSizeXUm: 0.108,
            physicalSizeYUm: 0.108
        )
        let data = try #require(geoJSON.data(using: .utf8))
        #expect(ROICoordinateExporter.looksLikeGeoJSON(data))

        let roundTripped = try ROICoordinateExporter.parseGeoJSON(data)
        #expect(roundTripped.count == 4)

        // Polygon
        let rtPoly = roundTripped[0]
        #expect(rtPoly.name == "Nucleus A")
        #expect(rtPoly.type == .polygon)
        #expect(rtPoly.strokeColorARGB == 0xFF34D399)
        #expect(rtPoly.isFlagged == true)
        #expect(rtPoly.isVisible == true)
        #expect(rtPoly.points.count == polyPts.count)
        for (a, b) in zip(rtPoly.points, polyPts) {
            #expect(abs(Double(a.x - b.x)) < 0.002)
            #expect(abs(Double(a.y - b.y)) < 0.002)
        }

        // Rectangle
        let rtRect = roundTripped[1]
        #expect(rtRect.name == "Crop Box")
        #expect(rtRect.type == .rect)
        #expect(rtRect.strokeColorARGB == 0xFF38BDF8)
        #expect(rtRect.isFlagged == false)
        #expect(rtRect.isVisible == false)
        #expect(abs(Double(rtRect.bounds.minX) - 100.0) < 0.002)
        #expect(abs(Double(rtRect.bounds.minY) - 120.0) < 0.002)
        #expect(abs(Double(rtRect.bounds.width) - 80.0) < 0.002)
        #expect(abs(Double(rtRect.bounds.height) - 45.0) < 0.002)

        // Line
        let rtLine = roundTripped[2]
        #expect(rtLine.name == "Profile 1")
        #expect(rtLine.type == .line)
        #expect(rtLine.strokeColorARGB == 0xFFFACC15)
        #expect(rtLine.isFlagged == true)
        #expect(rtLine.isVisible == true)
        let lStart = try #require(rtLine.lineStart)
        let lEnd = try #require(rtLine.lineEnd)
        #expect(abs(Double(lStart.x) - 5.5) < 0.002)
        #expect(abs(Double(lStart.y) - 12.25) < 0.002)
        #expect(abs(Double(lEnd.x) - 88.75) < 0.002)
        #expect(abs(Double(lEnd.y) - 44.5) < 0.002)

        // Point
        let rtPt = roundTripped[3]
        #expect(rtPt.name == "Landmark Pt")
        #expect(rtPt.type == .point)
        #expect(rtPt.strokeColorARGB == 0xFFF472B6)
        #expect(rtPt.isFlagged == false)
        #expect(rtPt.isVisible == true)
        #expect(rtPt.points.count == 1)
        #expect(abs(Double(rtPt.points[0].x) - 64.125) < 0.002)
        #expect(abs(Double(rtPt.points[0].y) - 92.875) < 0.002)

        // QuPath-style classification.name + classification.color fallback
        let qupathJSON = """
        {
          "type": "FeatureCollection",
          "features": [
            {
              "type": "Feature",
              "geometry": {
                "type": "Polygon",
                "coordinates": [[[10, 10], [40, 10], [40, 30], [10, 30], [10, 10]]]
              },
              "properties": {
                "objectType": "annotation",
                "classification": {
                  "name": "Tumor Region",
                  "color": [255, 128, 32]
                }
              }
            }
          ]
        }
        """
        let qupathData = try #require(qupathJSON.data(using: .utf8))
        let qupathROIs = try ROICoordinateExporter.parseGeoJSON(qupathData)
        #expect(qupathROIs.count == 1)
        #expect(qupathROIs[0].name == "Tumor Region")
        #expect(qupathROIs[0].type == .polygon)
        #expect(qupathROIs[0].strokeColorARGB == 0xFFFF8020)
        #expect(qupathROIs[0].points.count == 4)
    }

    // MARK: - 2. ZProjectionEngine Substack zRange & Clamping

    @Test func zProjectionEngineSubstackRangeExcludesOutliersAndClamps() {
        let w = 4
        let h = 4
        let n = w * h

        // Slices 0 and 3 hold extreme bright outliers; slices 1...2 hold clean focal signal.
        let s0 = [UInt16](repeating: 60_000, count: n)
        var s1 = [UInt16](repeating: 1_000, count: n); s1[5] = 1_200
        var s2 = [UInt16](repeating: 3_000, count: n); s2[5] = 2_800
        let s3 = [UInt16](repeating: 55_000, count: n)
        let stack4 = [s0, s1, s2, s3]

        let maxP = ZProjectionEngine.project(slices: stack4, width: w, height: h, kind: .max, zRange: 1...2)
        #expect(maxP[0] == 3_000)
        #expect(maxP[5] == 2_800)

        let meanP = ZProjectionEngine.project(slices: stack4, width: w, height: h, kind: .mean, zRange: 1...2)
        #expect(meanP[0] == 2_000)
        #expect(meanP[5] == 2_000)

        let sumP = ZProjectionEngine.project(slices: stack4, width: w, height: h, kind: .sum, zRange: 1...2)
        #expect(sumP[0] == 4_000)
        #expect(sumP[5] == 4_000)

        let medP = ZProjectionEngine.project(slices: stack4, width: w, height: h, kind: .median, zRange: 1...2)
        #expect(medP[0] == 2_000)
        #expect(medP[5] == 2_000)

        let stdP = ZProjectionEngine.project(slices: stack4, width: w, height: h, kind: .stdDev, zRange: 1...2)
        #expect(stdP[0] == 1_414)
        #expect(stdP[5] == 1_131)

        // Odd-count median substack: slices 1...3 of 5-slice stack with [60000, 100, 500, 900, 55000] -> exact 500
        let stack5 = [
            [UInt16](repeating: 60_000, count: n),
            [UInt16](repeating: 100, count: n),
            [UInt16](repeating: 500, count: n),
            [UInt16](repeating: 900, count: n),
            [UInt16](repeating: 55_000, count: n),
        ]
        let oddMed = ZProjectionEngine.project(slices: stack5, width: w, height: h, kind: .median, zRange: 1...3)
        #expect(oddMed[0] == 500)

        // Out-of-bounds ranges clamp safely without crashing
        let clampedLow = ZProjectionEngine.project(slices: stack4, width: w, height: h, kind: .max, zRange: -5...0)
        #expect(clampedLow[0] == 60_000)

        let clampedHigh = ZProjectionEngine.project(slices: stack4, width: w, height: h, kind: .mean, zRange: 2...99)
        #expect(clampedHigh[0] == 29_000) // mean(3000, 55000) = 29000

        let clampedBeyond = ZProjectionEngine.project(slices: stack4, width: w, height: h, kind: .max, zRange: 10...20)
        #expect(clampedBeyond[0] == 55_000) // clamps cleanly to final slice 3
    }

    // MARK: - 3. Subpixel 3×3 Quadratic Peak Refiner

    @Test func subpixelPeakRefinerRecoversSyntheticGaussianToSubpixelAccuracy() throws {
        let w = 32
        let h = 32
        let trueX = 12.35
        let trueY = 14.70
        let sigma = 1.4
        let bg = 500.0
        let amp = 25_000.0

        var pixels = [UInt16](repeating: 0, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                let dx = Double(x) - trueX
                let dy = Double(y) - trueY
                let val = bg + amp * exp(-(dx * dx + dy * dy) / (2.0 * sigma * sigma))
                pixels[y * w + x] = UInt16(clamping: Int(val.rounded()))
            }
        }

        let meta = TIFFMetadata(
            width: w, height: h, bitsPerSample: 16, samplesPerPixel: 1,
            compression: 1, photometricInterpretation: 1, isBigEndian: false,
            ifdOffset: 0, imageDescription: nil
        )
        let plane = TIFFPlane(url: URL(fileURLWithPath: "/tmp/synth_psf.tif"), metadata: meta, pixels: pixels)

        let refined = try #require(SubpixelPeakRefiner.refinePeak(in: plane, nearX: 10.6, nearY: 16.2, searchRadiusPx: 4))
        #expect(refined.peakX == 12)
        #expect(refined.peakY == 15)
        #expect(abs(refined.x - trueX) < 0.15)
        #expect(abs(refined.y - trueY) < 0.15)
        #expect(hypot(refined.x - trueX, refined.y - trueY) < 0.15)
        #expect(refined.peakIntensity > 20_000)

        // Boundary corner safety & flat plane safety (no NaN / out-of-bounds)
        var cornerPixels = [UInt16](repeating: 100, count: w * h)
        cornerPixels[0] = 5_000
        let cornerPlane = TIFFPlane(url: URL(fileURLWithPath: "/tmp/corner.tif"), metadata: meta, pixels: cornerPixels)
        let cornerHit = try #require(SubpixelPeakRefiner.refinePeak(in: cornerPlane, nearX: 1.0, nearY: 1.0, searchRadiusPx: 3))
        #expect(cornerHit.x == 0.0 && cornerHit.y == 0.0 && cornerHit.peakIntensity == 5_000)

        let flatPlane = TIFFPlane(url: URL(fileURLWithPath: "/tmp/flat.tif"), metadata: meta, pixels: [UInt16](repeating: 250, count: w * h))
        let flatHit = try #require(SubpixelPeakRefiner.refinePeak(in: flatPlane, nearX: 8.0, nearY: 9.0, searchRadiusPx: 3))
        #expect(flatHit.x.isFinite && flatHit.y.isFinite && flatHit.peakIntensity == 250)
    }

    // MARK: - 4. Calibration Override & ProjectSession Backward-Compatible Persistence

    @Test func physicalCalibrationOverrideAndProjectSessionPersistence() throws {
        let meta = TIFFMetadata(
            width: 16, height: 16, bitsPerSample: 16, samplesPerPixel: 1,
            compression: 1, photometricInterpretation: 1, isBigEndian: false,
            ifdOffset: 0, imageDescription: nil
        )
        let url = URL(fileURLWithPath: "/tmp/uncal.tif")
        let plane = TIFFPlane(url: url, metadata: meta, pixels: [UInt16](repeating: 100, count: 256))
        let ch = LoadedChannel(
            index: 0, label: "488 nm", wavelengthNm: 488, plane: plane,
            stats: HistogramMath.computeStats(pixels: plane.pixels),
            rawSiblingURL: nil, rawPlane: nil,
            display: ChannelDisplaySettings(blackPoint: 0, whitePoint: 1000, tint: .green)
        )
        let bundle = ChannelBundle(
            title: "uncal.tif",
            sourceDirectory: url.deletingLastPathComponent(),
            width: 16,
            height: 16,
            channels: [ch],
            physicalSizeXUm: nil,
            physicalSizeYUm: nil,
            stackDimensions: StackDimensions(sizeC: 1, sizeZ: 8, sizeT: 1, currentZ: 0, currentT: 0, spacingZUm: nil, isMIP: false),
            sourceURLs: [url]
        )
        #expect(!bundle.hasValidCalibration)

        let calibrated = bundle.withPhysicalCalibration(xyUm: 0.121, zSpacingUm: 0.35)
        #expect(calibrated.hasValidCalibration)
        #expect(calibrated.physicalSizeXUm == 0.121)
        #expect(calibrated.physicalSizeYUm == 0.121)
        #expect(calibrated.stackDimensions?.spacingZUm == 0.35)

        let cleared = calibrated.withPhysicalCalibration(xyUm: nil, zSpacingUm: nil)
        #expect(!cleared.hasValidCalibration)
        #expect(cleared.stackDimensions?.spacingZUm == nil)

        // Legacy ProjectSession JSON without calibration/curation keys decodes cleanly
        let legacyJSON = """
        {
          "schemaVersion": 3,
          "savedAt": "2026-01-01T00:00:00Z",
          "primaryPaths": ["/tmp/uncal.tif"],
          "managedROIs": [],
          "bigWarpLandmarks": []
        }
        """
        let legacyDecoded = try JSONDecoder().decode(FieldglassProjectSession.self, from: Data(legacyJSON.utf8))
        #expect(legacyDecoded.manualCalibrationXYUm == nil)
        #expect(legacyDecoded.manualCalibrationZUm == nil)
        #expect(legacyDecoded.excludedSpotIDsByRunID == nil)
        #expect(legacyDecoded.manualAddedSpotsByRunID == nil)

        // Full round-trip with calibration override & spot curation
        let manualSpot = SpotiflowSpot(
            id: 42, xPx: 12.34, yPx: 14.56, zPx: 2.0,
            probability: 1.0, wavelengthNm: 561, channelLabel: "561 nm", cellID: 7, peakIntensity: 18_420
        )
        let session = FieldglassProjectSession(
            primaryPaths: ["/tmp/uncal.tif"],
            manualCalibrationXYUm: 0.121,
            manualCalibrationZUm: 0.35,
            excludedSpotIDsByRunID: ["run-1": [3, 9]],
            manualAddedSpotsByRunID: ["run-1": [manualSpot]]
        )
        let encoded = try JSONEncoder().encode(session)
        let decoded = try JSONDecoder().decode(FieldglassProjectSession.self, from: encoded)
        #expect(decoded.manualCalibrationXYUm == 0.121)
        #expect(decoded.manualCalibrationZUm == 0.35)
        #expect(decoded.excludedSpotIDsByRunID?["run-1"] == [3, 9])
        #expect(decoded.manualAddedSpotsByRunID?["run-1"] == [manualSpot])
    }

    // MARK: - 5. OME-Zarr End-to-End Multi-Mode Substack Z-Projection

    @Test func omeZarrChannelLoaderSupportsSubstackZProjection() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fg-zarr-substack-\(UUID().uuidString)", isDirectory: true)
        let zarrURL = dir.appendingPathComponent("stack.ome.zarr", isDirectory: true)
        let lvl0 = zarrURL.appendingPathComponent("0", isDirectory: true)
        try FileManager.default.createDirectory(at: lvl0, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        try Data("{\"zarr_format\": 2}".utf8).write(to: zarrURL.appendingPathComponent(".zgroup"))
        let zattrs = """
        {
          "multiscales": [{
            "version": "0.4",
            "axes": [
              {"name": "c", "type": "channel"},
              {"name": "z", "type": "space", "unit": "micrometer"},
              {"name": "y", "type": "space", "unit": "micrometer"},
              {"name": "x", "type": "space", "unit": "micrometer"}
            ],
            "datasets": [{
              "path": "0",
              "coordinateTransformations": [{"type": "scale", "scale": [1.0, 0.5, 0.25, 0.25]}]
            }]
          }],
          "omero": {
            "channels": [
              {"label": "GFP", "color": "22C55E"}
            ]
          }
        }
        """
        try Data(zattrs.utf8).write(to: zarrURL.appendingPathComponent(".zattrs"))
        let zarray = """
        {"zarr_format":2,"shape":[1,4,8,8],"chunks":[1,1,8,8],"dtype":"<u2","compressor":null,"fill_value":0,"order":"C","dimension_separator":"."}
        """
        try Data(zarray.utf8).write(to: lvl0.appendingPathComponent(".zarray"))

        let sliceValues: [UInt16] = [50_000, 1_000, 3_000, 45_000]
        for z in 0..<4 {
            var chunk = Data()
            var val = sliceValues[z].littleEndian
            for _ in 0..<(8 * 8) {
                chunk.append(Data(bytes: &val, count: 2))
            }
            try chunk.write(to: lvl0.appendingPathComponent("0.\(z).0.0"))
        }

        let base = try ChannelLoader.load(urls: [zarrURL])
        #expect(base.fileFormat == "OME-Zarr")
        #expect(base.stackDimensions?.sizeZ == 4)

        let fullMax = try ChannelLoader.loadSlice(of: base, zIndex: 0, tIndex: 0, mip: true, projectionKind: .max)
        #expect(fullMax.stackDimensions?.isMIP == true)
        #expect(fullMax.stackDimensions?.zProjectionRange == nil)
        #expect(fullMax.channels[0].plane.sample(x: 0, y: 0) == 50_000)

        let slabMax = try ChannelLoader.loadSlice(of: base, zIndex: 0, tIndex: 0, mip: true, projectionKind: .max, zRange: 1...2)
        #expect(slabMax.stackDimensions?.isMIP == true)
        #expect(slabMax.stackDimensions?.zProjectionRange == 1...2)
        #expect(slabMax.channels[0].plane.sample(x: 0, y: 0) == 3_000)

        let slabMean = try ChannelLoader.loadSlice(of: base, zIndex: 0, tIndex: 0, mip: true, projectionKind: .mean, zRange: 1...2)
        #expect(slabMean.channels[0].plane.sample(x: 0, y: 0) == 2_000)

        let slabMed = try ChannelLoader.loadSlice(of: base, zIndex: 0, tIndex: 0, mip: true, projectionKind: .median, zRange: 1...2)
        #expect(slabMed.channels[0].plane.sample(x: 0, y: 0) == 2_000)
    }
}
