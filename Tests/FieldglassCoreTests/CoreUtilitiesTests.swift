import CoreGraphics
import Foundation
import Testing
@testable import FieldglassCore

@Suite("CoreUtilities")
struct CoreUtilitiesTests {

    @Test func colorHexParserRoundTripAndValidation() {
        #expect(ColorHexParser.parseARGB("#ff22aa") == 0xFFFF22AA)
        #expect(ColorHexParser.parseARGB("  0x80112233  ") == 0x80112233)
        #expect(ColorHexParser.parseARGB("00ff88") == 0xFF00FF88)
        #expect(ColorHexParser.parseARGB("#12345") == nil)
        #expect(ColorHexParser.parseARGB("#GGGGGG") == nil)
        #expect(ColorHexParser.parseARGB("") == nil)

        #expect(ColorHexParser.formatRGBHex(0x80112233) == "#112233")
        #expect(ColorHexParser.formatARGBHex(0x80112233) == "#80112233")
    }

    @Test func filenameSlugifierSanitizesTraversalsAndEnsuresCaseInsensitiveUniqueness() {
        #expect(FilenameSlugifier.slug(from: "../Cell Bodies (488 nm)!", fallback: "layer") == "Cell_Bodies_488_nm")
        #expect(FilenameSlugifier.slug(from: "   ...   ", fallback: "mask") == "mask")

        var used = Set<String>()
        let s1 = FilenameSlugifier.uniqueSlug(from: "Nuclei", fallback: "layer", used: &used)
        let s2 = FilenameSlugifier.uniqueSlug(from: "nuclei", fallback: "layer", used: &used)
        let s3 = FilenameSlugifier.uniqueSlug(from: "NUCLEI", fallback: "layer", used: &used)
        #expect(s1 == "Nuclei")
        #expect(s2 == "nuclei_2")
        #expect(s3 == "NUCLEI_3")
    }

    @Test func maskPlane32BitExclusionsBoundingRectAndMerge() throws {
        let dummyURL = URL(fileURLWithPath: "/tmp/mask32_test.tif")
        var baseLabels = [UInt32](repeating: 0, count: 16 * 16)
        for y in 2..<6 {
            for x in 3..<7 { baseLabels[y * 16 + x] = 70_001 }
        }
        for y in 10..<13 {
            for x in 10..<14 { baseLabels[y * 16 + x] = 70_002 }
        }
        let base = MaskPlane(url: dummyURL, width: 16, height: 16, labels: baseLabels, sourceFormat: "tiff-uint32")

        // Exclusions
        let excluded = base.applyingExclusions([70_001])
        #expect(excluded.label(x: 4, y: 4) == 0)
        #expect(excluded.label(x: 11, y: 11) == 70_002)
        #expect(excluded.uniqueCellCount == 1)
        #expect(excluded.maxLabelID == 70_002)

        // Bounding rect with clamped padding
        let rectOpt = base.boundingRect(of: 70_001, padPx: 2)
        let rect = try #require(rectOpt)
        #expect(rect == CGRect(x: 1, y: 0, width: 8, height: 8))
        #expect(base.boundingRect(of: 0) == nil)
        #expect(base.boundingRect(of: 99_999) == nil)

        // Collision-free 32-bit merge (incoming positive pixels overwrite with offset = base.maxLabelID)
        var incLabels = [UInt32](repeating: 0, count: 16 * 16)
        incLabels[0 * 16 + 0] = 1
        incLabels[3 * 16 + 4] = 2 // overlaps 70_001 at (4,3)
        let incoming = MaskPlane(url: dummyURL, width: 16, height: 16, labels: incLabels, sourceFormat: "tiff-uint32")
        let merged = try base.merged(with: incoming)
        #expect(merged.labelOffset == 70_002)
        #expect(merged.addedObjectCount == 2)
        #expect(merged.plane.label(x: 0, y: 0) == 70_003)
        #expect(merged.plane.label(x: 4, y: 3) == 70_004)
        #expect(merged.plane.label(x: 3, y: 2) == 70_001)
        #expect(merged.plane.label(x: 11, y: 11) == 70_002)

        // Dimension mismatch & UInt32.max overflow guards
        let wrongSize = MaskPlane(url: dummyURL, width: 8, height: 8, labels: [UInt32](repeating: 1, count: 64), sourceFormat: "tiff-uint32")
        var sawDimError = false
        do {
            _ = try base.merged(with: wrongSize)
        } catch MaskMergeError.dimensionMismatch {
            sawDimError = true
        }
        #expect(sawDimError)

        let maxPlane = MaskPlane(url: dummyURL, width: 2, height: 2, labels: [UInt32.max, 0, 0, 0], sourceFormat: "tiff-uint32")
        let onePlane = MaskPlane(url: dummyURL, width: 2, height: 2, labels: [0, 1, 0, 0], sourceFormat: "tiff-uint32")
        var sawOverflowError = false
        do {
            _ = try maxPlane.merged(with: onePlane)
        } catch MaskMergeError.labelOverflow {
            sawOverflowError = true
        }
        #expect(sawOverflowError)
    }

    @Test func analysisRevisionKeyEqualityReflectsAnyAxisChange() {
        let a = AnalysisRevisionKey(imagePixelGeneration: 1, maskLayerVersion: 2, roiGeometryRevision: 3, spotRevision: 4, showRaw: false)
        var b = a
        #expect(a == b)
        b.maskLayerVersion = 3
        #expect(a != b)
        b = a
        b.showRaw = true
        #expect(a != b)
    }
}
