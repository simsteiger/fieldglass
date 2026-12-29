import CoreGraphics
import Foundation
import Testing
@testable import FieldglassCore

@Suite("Multi-FOV Figure Composer Crops & ROIs")
struct MultiFOVFigureCropTests {

    // MARK: - Helpers

    private static func makeCalibratedQuadrantTIFF(
        width: Int = 64,
        height: Int = 64,
        topLeftValue: UInt16,
        bottomRightValue: UInt16,
        otherValue: UInt16 = 4_000,
        physicalSizeUm: Double = 0.2,
        channelName: String = "488nm"
    ) -> Data {
        var samples = [UInt16](repeating: otherValue, count: width * height)
        let halfW = width / 2
        let halfH = height / 2
        for y in 0..<height {
            for x in 0..<width {
                if x < halfW && y < halfH {
                    samples[y * width + x] = topLeftValue
                } else if x >= halfW && y >= halfH {
                    samples[y * width + x] = bottomRightValue
                }
            }
        }
        let omeXML = """
        <?xml version="1.0"?><OME xmlns="http://www.openmicroscopy.org/Schemas/OME/2016-06">\
        <Image><Pixels DimensionOrder="XYZCT" SizeC="1" SizeZ="1" SizeT="1" \
        PhysicalSizeX="\(physicalSizeUm)" PhysicalSizeXUnit="um" \
        PhysicalSizeY="\(physicalSizeUm)" PhysicalSizeYUnit="um">\
        <Channel Name="\(channelName)"/></Pixels></Image></OME>
        """
        return TIFFBytes.grayscale(
            width: width,
            height: height,
            samples: samples,
            description: omeXML
        ).data
    }

    private static func rasterizeRGBA(_ img: CGImage) -> [UInt8] {
        var rgba = [UInt8](repeating: 0, count: img.width * img.height * 4)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: &rgba,
                width: img.width,
                height: img.height,
                bitsPerComponent: 8,
                bytesPerRow: img.width * 4,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
              ) else {
            return rgba
        }
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: img.width, height: img.height))
        return rgba
    }

    private static func centerGreenByte(_ img: CGImage) -> UInt8 {
        let rgba = rasterizeRGBA(img)
        guard img.width > 0, img.height > 0 else { return 0 }
        let idx = ((img.height / 2) * img.width + (img.width / 2)) * 4
        return rgba[idx + 1]
    }

    private static func differingPixelCount(
        _ a: CGImage,
        _ b: CGImage,
        xRange: Range<Int>,
        yRange: Range<Int>,
        threshold: Int = 8
    ) -> Int {
        guard a.width == b.width, a.height == b.height else { return -1 }
        let pa = rasterizeRGBA(a)
        let pb = rasterizeRGBA(b)
        let loX = max(0, xRange.lowerBound)
        let hiX = min(a.width, xRange.upperBound)
        let loY = max(0, yRange.lowerBound)
        let hiY = min(a.height, yRange.upperBound)
        var diffs = 0
        for y in loY..<hiY {
            for x in loX..<hiX {
                let off = (y * a.width + x) * 4
                let dr = abs(Int(pa[off]) - Int(pb[off]))
                let dg = abs(Int(pa[off + 1]) - Int(pb[off + 1]))
                let db = abs(Int(pa[off + 2]) - Int(pb[off + 2]))
                if max(dr, max(dg, db)) >= threshold {
                    diffs += 1
                }
            }
        }
        return diffs
    }

    private static func pdfPageCount(_ data: Data) -> Int {
        guard let provider = CGDataProvider(data: data as CFData),
              let doc = CGPDFDocument(provider) else {
            return 0
        }
        return doc.numberOfPages
    }

    // MARK: - 1. Cropped Panel Regions, Calibration Preservation, PNG & Vector PDF

    @Test func croppedPanelProducesDistinctRegionPixelsPreservesCalibrationAndRendersPNGAndPDF() async throws {
        let tmp = try TempDir()
        defer { tmp.close() }
        MultiFOVFigureEngine.clearDecodedFOVCache()
        defer { MultiFOVFigureEngine.clearDecodedFOVCache() }

        let tiffData = Self.makeCalibratedQuadrantTIFF(
            width: 64,
            height: 64,
            topLeftValue: 60_000,
            bottomRightValue: 400,
            otherValue: 12_000,
            physicalSizeUm: 0.2,
            channelName: "488nm"
        )
        let url = try tmp.write(tiffData, "quad_488nm.tif")

        // Verify source calibration and cropBundle calibration preservation directly
        let loadedBundle = try ChannelLoader.load(urls: [url])
        #expect(loadedBundle.hasValidCalibration)
        #expect(abs((loadedBundle.physicalSizeXUm ?? 0) - 0.2) < 1e-6)

        let brightCrop = ExportCropRect(x: 0, y: 0, width: 32, height: 32)
        let darkCrop = ExportCropRect(x: 32, y: 32, width: 32, height: 32)
        let croppedBundle = HeadlessExporter.cropBundle(loadedBundle, to: brightCrop, recomputeStats: false)
        #expect(croppedBundle.width == 32 && croppedBundle.height == 32)
        #expect(croppedBundle.hasValidCalibration)
        #expect(abs((croppedBundle.physicalSizeXUm ?? 0) - 0.2) < 1e-6)

        let recipe = DisplayRecipe(
            channels: [
                DisplayRecipeChannel(
                    index: 0,
                    wavelengthNm: 488,
                    label: "488nm",
                    blackPoint: 0,
                    whitePoint: 65_535,
                    gamma: 1.0,
                    tint: .green,
                    lut: .tint,
                    isVisible: true
                )
            ]
        )

        let brightItem = MultiFOVPanelItem(
            url: url,
            title: "Bright ROI",
            panelLetter: "A",
            cropRect: brightCrop,
            cropLabel: "ROI-Bright"
        )
        let darkItem = MultiFOVPanelItem(
            url: url,
            title: "Dark ROI",
            panelLetter: "B",
            cropRect: darkCrop,
            cropLabel: "ROI-Dark"
        )

        var minimalCfg = MultiFOVFigureConfig()
        minimalCfg.layout = .horizontalStrip
        minimalCfg.tileEdgePx = 128
        minimalCfg.showPanelLetters = false
        minimalCfg.showTitles = false
        minimalCfg.showChannelLegend = false
        minimalCfg.showScaleBar = false
        minimalCfg.lockContrast = true

        let brightImg = try await MultiFOVFigureEngine.renderFigureCGImage(
            items: [brightItem],
            referenceRecipe: recipe,
            config: minimalCfg
        )
        let darkImg = try await MultiFOVFigureEngine.renderFigureCGImage(
            items: [darkItem],
            referenceRecipe: recipe,
            config: minimalCfg
        )

        // Bright top-left quadrant (~60,000 / 65,535 -> >200 green) vs dark bottom-right (~400 / 65,535 -> <25 green)
        #expect(Self.centerGreenByte(brightImg) > 200)
        #expect(Self.centerGreenByte(darkImg) < 25)

        // Full publication strip with scale bars, titles, legend, and both PNG + Vector PDF output
        var pubCfg = MultiFOVFigureConfig()
        pubCfg.layout = .horizontalStrip
        pubCfg.theme = .white
        pubCfg.tileEdgePx = 192
        pubCfg.dpi = 300
        pubCfg.showPanelLetters = true
        pubCfg.showTitles = true
        pubCfg.showChannelLegend = true
        pubCfg.showScaleBar = true
        pubCfg.lockContrast = true

        let stripPNG = try await MultiFOVFigureEngine.renderFigureCGImage(
            items: [brightItem, darkItem],
            referenceRecipe: recipe,
            config: pubCfg
        )
        #expect(stripPNG.width > 384 && stripPNG.height > 192)

        let stripPDF = try await MultiFOVFigureEngine.renderFigurePDFData(
            items: [brightItem, darkItem],
            referenceRecipe: recipe,
            config: pubCfg
        )
        #expect(stripPDF.prefix(5) == Data("%PDF-".utf8))
        #expect(stripPDF.count > 1_000)
        #expect(Self.pdfPageCount(stripPDF) == 1)
    }

    // MARK: - 2. Same-Image Multi-ROI Overview Callout Boxes & Mixed-Scale Bars

    @Test func sameImageMultiROIFigureRendersCalloutBoxesAndMixedScaleBarsAcrossLayouts() async throws {
        let tmp = try TempDir()
        defer { tmp.close() }
        MultiFOVFigureEngine.clearDecodedFOVCache()
        defer { MultiFOVFigureEngine.clearDecodedFOVCache() }

        let ch488Data = Self.makeCalibratedQuadrantTIFF(
            width: 64,
            height: 64,
            topLeftValue: 60_000,
            bottomRightValue: 300,
            otherValue: 4_000,
            physicalSizeUm: 0.25,
            channelName: "488nm"
        )
        let ch561Data = Self.makeCalibratedQuadrantTIFF(
            width: 64,
            height: 64,
            topLeftValue: 300,
            bottomRightValue: 58_000,
            otherValue: 4_000,
            physicalSizeUm: 0.25,
            channelName: "561nm"
        )
        let url488 = try tmp.write(ch488Data, "fov_488nm.tif")
        let url561 = try tmp.write(ch561Data, "fov_561nm.tif")
        let sources = [url488, url561]

        let recipe = DisplayRecipe(
            channels: [
                DisplayRecipeChannel(
                    index: 0,
                    wavelengthNm: 488,
                    label: "488nm",
                    blackPoint: 0,
                    whitePoint: 65_535,
                    gamma: 1.0,
                    tint: .green,
                    lut: .tint,
                    isVisible: true
                ),
                DisplayRecipeChannel(
                    index: 1,
                    wavelengthNm: 561,
                    label: "561nm",
                    blackPoint: 0,
                    whitePoint: 65_535,
                    gamma: 1.0,
                    tint: .magenta,
                    lut: .tint,
                    isVisible: true
                )
            ]
        )

        let overviewPanel = MultiFOVPanelItem(
            url: url488,
            title: "Overview",
            panelLetter: "A",
            sourceURLs: sources,
            cropRect: nil,
            cropLabel: nil
        )
        let brightROIPanel = MultiFOVPanelItem(
            url: url488,
            title: "Bright ROI",
            panelLetter: "B",
            sourceURLs: sources,
            cropRect: ExportCropRect(x: 4, y: 4, width: 24, height: 24),
            cropLabel: "ROI-1"
        )
        let darkROIPanel = MultiFOVPanelItem(
            url: url488,
            title: "Dark ROI",
            panelLetter: "C",
            sourceURLs: sources,
            cropRect: ExportCropRect(x: 36, y: 36, width: 24, height: 24),
            cropLabel: "ROI-2"
        )
        let items = [overviewPanel, brightROIPanel, darkROIPanel]

        // A. Horizontal Strip: verify overview callout boxes & automatic mixed-scale bars
        var stripWithCalloutsCfg = MultiFOVFigureConfig()
        stripWithCalloutsCfg.layout = .horizontalStrip
        stripWithCalloutsCfg.theme = .dark
        stripWithCalloutsCfg.tileEdgePx = 192
        stripWithCalloutsCfg.showPanelLetters = true
        stripWithCalloutsCfg.showTitles = true
        stripWithCalloutsCfg.showChannelLegend = true
        stripWithCalloutsCfg.showScaleBar = true
        stripWithCalloutsCfg.scaleBarOnAllPanels = false // mixed scales must still draw bars on both overview & crops!
        stripWithCalloutsCfg.showCropCalloutBoxes = true

        var stripNoCalloutsCfg = stripWithCalloutsCfg
        stripNoCalloutsCfg.showCropCalloutBoxes = false

        var stripNoScaleCfg = stripNoCalloutsCfg
        stripNoScaleCfg.showScaleBar = false

        let stripWithCallouts = try await MultiFOVFigureEngine.renderFigureCGImage(
            items: items,
            referenceRecipe: recipe,
            config: stripWithCalloutsCfg
        )
        let stripNoCallouts = try await MultiFOVFigureEngine.renderFigureCGImage(
            items: items,
            referenceRecipe: recipe,
            config: stripNoCalloutsCfg
        )
        let stripNoScale = try await MultiFOVFigureEngine.renderFigureCGImage(
            items: items,
            referenceRecipe: recipe,
            config: stripNoScaleCfg
        )

        #expect(stripWithCallouts.width == stripNoCallouts.width)
        #expect(stripWithCallouts.height == stripNoCallouts.height)

        // Panel A (left third) must show crisp rendered callout boxes + badges when enabled
        let panelAEndX = stripWithCallouts.width / 3
        let calloutDiffs = Self.differingPixelCount(
            stripWithCallouts,
            stripNoCallouts,
            xRange: 0..<panelAEndX,
            yRange: 0..<stripWithCallouts.height
        )
        #expect(calloutDiffs > 40)

        // Mixed-scale integrity: even with scaleBarOnAllPanels == false, BOTH Overview (Panel A, 64px wide)
        // and cropped ROI (Panel C, 24px wide) must draw their own calibrated scale bars!
        let panelAScaleDiffs = Self.differingPixelCount(
            stripNoCallouts,
            stripNoScale,
            xRange: 0..<panelAEndX,
            yRange: 0..<stripNoCallouts.height
        )
        let panelCStartX = (stripNoCallouts.width * 2) / 3
        let panelCScaleDiffs = Self.differingPixelCount(
            stripNoCallouts,
            stripNoScale,
            xRange: panelCStartX..<stripNoCallouts.width,
            yRange: 0..<stripNoCallouts.height
        )
        #expect(panelAScaleDiffs > 20)
        #expect(panelCScaleDiffs > 20)

        let stripPDF = try await MultiFOVFigureEngine.renderFigurePDFData(
            items: items,
            referenceRecipe: recipe,
            config: stripWithCalloutsCfg
        )
        #expect(stripPDF.prefix(5) == Data("%PDF-".utf8))
        #expect(Self.pdfPageCount(stripPDF) == 1)

        // B. Condition × Channels + Merge layout: verify callout boxes on Overview Merge tile + mixed-scale bars + PDF
        var matrixWithCalloutsCfg = stripWithCalloutsCfg
        matrixWithCalloutsCfg.layout = .conditionByChannels
        matrixWithCalloutsCfg.theme = .white

        var matrixNoCalloutsCfg = matrixWithCalloutsCfg
        matrixNoCalloutsCfg.showCropCalloutBoxes = false

        let matrixWithCallouts = try await MultiFOVFigureEngine.renderFigureCGImage(
            items: items,
            referenceRecipe: recipe,
            config: matrixWithCalloutsCfg
        )
        let matrixNoCallouts = try await MultiFOVFigureEngine.renderFigureCGImage(
            items: items,
            referenceRecipe: recipe,
            config: matrixNoCalloutsCfg
        )
        #expect(matrixWithCallouts.width == matrixNoCallouts.width)
        #expect(matrixWithCallouts.height == matrixNoCallouts.height)

        // Merge column sits in the rightmost third of Row A (top half of matrix)
        let mergeStartX = (matrixWithCallouts.width * 2) / 3
        let matrixCalloutDiffs = Self.differingPixelCount(
            matrixWithCallouts,
            matrixNoCallouts,
            xRange: mergeStartX..<matrixWithCallouts.width,
            yRange: 0..<(matrixWithCallouts.height / 2)
        )
        #expect(matrixCalloutDiffs > 40)

        let matrixPDF = try await MultiFOVFigureEngine.renderFigurePDFData(
            items: items,
            referenceRecipe: recipe,
            config: matrixWithCalloutsCfg
        )
        #expect(matrixPDF.prefix(5) == Data("%PDF-".utf8))
        #expect(Self.pdfPageCount(matrixPDF) == 1)
    }
}
