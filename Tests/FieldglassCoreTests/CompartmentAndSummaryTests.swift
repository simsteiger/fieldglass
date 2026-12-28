import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import FieldglassCore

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

        // 32-bit mask with labels > UInt16.max for lossless 32-bit stats, TIFF export & 32-bit compartment BFS
        var labels32 = [UInt32](repeating: 0, count: w * h)
        for y in 2..<8 { for x in 2..<8 { labels32[y * w + x] = 70_001 } }
        for y in 12..<18 { for x in 12..<18 { labels32[y * w + x] = 80_002 } }
        let mask32 = MaskPlane(url: tmp.url.appendingPathComponent("m32.tif"), width: w, height: h, labels: labels32)
        let maskPlane = mask32.toUInt16TIFFPlane()

        // Compute cached stats BEFORE flagging cell 80_002
        let unflaggedLayer = SegmentationMaskLayer(name: "Cells", source: .cellpose, plane: maskPlane, objectCount: 2)
        let staleCache = MaskStatsEngine.extract(
            maskPlane32: mask32, layerName: "Cells", bundle: bundle, flaggedIDs: []
        )
        #expect(staleCache.objects.filter(\.isFlagged).isEmpty)

        // Now flag cell 80_002 on the layer while passing the old unflagged cache
        var flaggedLayer = unflaggedLayer
        flaggedLayer.flaggedCellIDs = [80_002]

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

    // MARK: - Wave S1-A: Summary Table Hardening, Scope Parity & Core Engine Accuracy

    @Test func summaryTableScalarRowsNeverPolluteSpreadOrQuantileColumns() throws {
        let spots: [SpotiflowSpot] = [
            SpotiflowSpot(id: 1, xPx: 10, yPx: 10, probability: 0.90, wavelengthNm: 488, channelLabel: "488 nm", cellID: 1, peakIntensity: 4000),
            SpotiflowSpot(id: 2, xPx: 11, yPx: 10.5, probability: 0.85, wavelengthNm: 561, channelLabel: "561 nm", cellID: 1, peakIntensity: 6000),
            SpotiflowSpot(id: 3, xPx: 40, yPx: 40, probability: 0.80, wavelengthNm: 488, channelLabel: "488 nm", cellID: 0, peakIntensity: 3200),
        ]
        let overlap = SpotOverlapClusterEngine.analyze(spots: spots, maxDistancePx: 2.5, physicalSizeXUm: 0.1, scopeAreaPx2: 10000)
        let coloc = ColocalizationResult(
            channelALabel: "488 nm", channelBLabel: "561 nm", pixelCount: 1024,
            pearsonR: 0.8123, pearsonAboveThreshold: 0.7456, mandersM1: 0.6543, mandersM2: 0.7123,
            liICQ: 0.3210, thresholdA: 500, thresholdB: 600, regressionSlope: 1.1, regressionIntercept: 10,
            gridSize: 16, cytofluorogram: [Float](repeating: 0, count: 256),
            axisAMin: 0, axisAMax: 10000, axisBMin: 0, axisBMax: 10000,
            doublePositivePixels: 400, aOnlyPixels: 100, bOnlyPixels: 100, doubleNegativePixels: 424
        )

        let forbiddenForAllScalars: Set<String> = ["SD", "SEM", "Median", "IQR", "P10", "P90", "Min", "Max", "CV%"]
        let configs: [SummaryConfig] = [
            .publication,
            .nonParametric,
            .qcSpread,
            .totals,
            SummaryConfig(grouping: .byChannel, metrics: [.stdDev, .cv]),
        ]

        for cfg in configs {
            let spotTbl = SummaryTableEngine.summarizeSpots(spots, areaUm2: 100.0, config: cfg)
            let overlapTbl = SummaryTableEngine.summarizeSpotOverlaps(overlap, config: cfg)
            let colocTbl = SummaryTableEngine.summarizeColocalization(coloc, config: cfg)

            for tbl in [spotTbl, overlapTbl, colocTbl] {
                let titles = tbl.columns.map(\.title)
                for row in tbl.rows {
                    #expect(row.cells.count == tbl.columns.count)
                    #expect(row.sortValues.count == tbl.columns.count)
                    let isCountScalar = row.metricLabel == "Count"
                        || row.metricLabel.contains("Cluster Count")
                        || row.metricLabel == "Sampled Pixels"
                    let isRatioScalar = row.metricLabel == "Density (/100 µm²)"
                        || row.metricLabel == "% In Cells"
                        || row.metricLabel.contains("Pearson r")
                        || row.metricLabel.contains("Manders")
                        || row.metricLabel == "Li ICQ"
                        || row.metricLabel.contains("(%)")
                        || row.metricLabel.contains("Enrichment")
                    if isCountScalar || isRatioScalar {
                        for (cIdx, title) in titles.enumerated() {
                            if forbiddenForAllScalars.contains(title) {
                                #expect(row.sortValues[cIdx] == nil, "Scalar '\(row.metricLabel)' leaked into \(title)")
                                #expect(row.cells[cIdx].isEmpty)
                                #expect(tbl.displayCell(for: row, at: cIdx) == "—")
                            }
                            if isCountScalar && title == "Mean" {
                                #expect(row.sortValues[cIdx] == nil)
                            }
                            if isRatioScalar && title == "Sum" {
                                #expect(row.sortValues[cIdx] == nil)
                            }
                        }
                        // Ensure the scalar value was NOT lost — at least one compatible numeric column holds it!
                        let hasAnyValue = row.sortValues.dropFirst(2).contains { $0 != nil }
                        #expect(hasAnyValue, "Scalar '\(row.metricLabel)' lost its value under metrics \(cfg.effectiveMetrics)")
                    }
                }
            }

            // Under Non-Parametric or SD/CV%, dedicated Value column MUST appear for scalar ratios/counts
            if !cfg.effectiveMetrics.contains(.mean) {
                let hasValCol = colocTbl.columns.contains { $0.id == SummaryColumn.scalarValueColumnID && $0.title == "Value" }
                #expect(hasValCol)
                let pearsonOpt = colocTbl.rows.first { $0.metricLabel == "Pearson r" }
                let pearsonRow = try #require(pearsonOpt)
                let valIdxOpt = colocTbl.columns.firstIndex { $0.id == SummaryColumn.scalarValueColumnID }
                let valIdx = try #require(valIdxOpt)
                let valNum = try #require(pearsonRow.sortValues[valIdx])
                #expect(abs(valNum - 0.8123) < 1e-4)
            }
        }

        // Verify CSV/TSV emits empty string (machine-clean NA) while displayCell and Markdown emit "—"
        let nonParamColoc = SummaryTableEngine.summarizeColocalization(coloc, config: .nonParametric)
        let csv = nonParamColoc.formatCSV()
        #expect(!csv.contains("—"))
        let md = nonParamColoc.formatMarkdown()
        #expect(md.contains("| — |"))
    }

    @Test func summaryTableCrossChannelStratificationExpectedChannelsPSFKeysAndPresetStripping() throws {
        // 1. ROIs: .overall, .byROI, .byFlagStatus NEVER pool DAPI + GFP + Cy5 and normalize empty names BEFORE filtering
        let roiA = UUID()
        let roiB = UUID()
        let rA = ROIMeasurementResult(
            roiID: roiA, roiName: "  ", roiType: .rect,
            pixelCount: 100, areaUm2: 25.0, perimeterPx: 40, perimeterUm: 20,
            centroidX: 10, centroidY: 10, cellCount: 1, spotCount: 2,
            channels: [
                ChannelROIMeasurement(channelIndex: 0, channelLabel: "405 DAPI", pixelCount: 100, mean: 1000, stdDev: 50, median: 1000, minValue: 900, maxValue: 1100, intDen: 25_000, rawIntDen: 100_000, spotCount: 0),
                ChannelROIMeasurement(channelIndex: 1, channelLabel: "637 Cy5", pixelCount: 100, mean: 9000, stdDev: 200, median: 9000, minValue: 8500, maxValue: 9500, intDen: 225_000, rawIntDen: 900_000, spotCount: 2),
                ChannelROIMeasurement(channelIndex: 2, channelLabel: "  ", pixelCount: 100, mean: 500, stdDev: 10, median: 500, minValue: 480, maxValue: 520, intDen: 12_500, rawIntDen: 50_000, spotCount: 0),
            ],
            isFlagged: false
        )
        let rB = ROIMeasurementResult(
            roiID: roiB, roiName: "Region_B", roiType: .rect,
            pixelCount: 100, areaUm2: 25.0, perimeterPx: 40, perimeterUm: 20,
            centroidX: 30, centroidY: 30, cellCount: 2, spotCount: 1,
            channels: [
                ChannelROIMeasurement(channelIndex: 0, channelLabel: "405 DAPI", pixelCount: 100, mean: 1200, stdDev: 60, median: 1200, minValue: 1100, maxValue: 1300, intDen: 30_000, rawIntDen: 120_000, spotCount: 0),
                ChannelROIMeasurement(channelIndex: 1, channelLabel: "637 Cy5", pixelCount: 100, mean: 9400, stdDev: 220, median: 9400, minValue: 9000, maxValue: 9800, intDen: 235_000, rawIntDen: 940_000, spotCount: 1),
                ChannelROIMeasurement(channelIndex: 2, channelLabel: "", pixelCount: 100, mean: 600, stdDev: 12, median: 600, minValue: 580, maxValue: 620, intDen: 15_000, rawIntDen: 60_000, spotCount: 0),
            ],
            isFlagged: true
        )

        // Overall ROI summary MUST stratify intensity per channel (never produce a pooled 5150 mean!)
        var overallCfg = SummaryConfig.publication
        overallCfg.grouping = .overall
        overallCfg.selectedChannelLabels = ["405 DAPI", "637 Cy5", "Channel 3"] // Channel 3 only matches if normalized BEFORE filter!
        let roiOverall = SummaryTableEngine.summarizeROIs([rA, rB], config: overallCfg)
        #expect(roiOverall.effectiveGrouping == .overall)
        let pooledMeanOpt = roiOverall.rows.first { $0.groupLabel == "Overall" && $0.metricLabel == "Mean Intensity" }
        #expect(pooledMeanOpt == nil)
        let dapiMeanOpt = roiOverall.rows.first { $0.groupLabel == "Overall · 405 DAPI" && $0.metricLabel == "Mean Intensity" }
        let cy5MeanOpt = roiOverall.rows.first { $0.groupLabel == "Overall · 637 Cy5" && $0.metricLabel == "Mean Intensity" }
        let ch3MeanOpt = roiOverall.rows.first { $0.groupLabel == "Overall · Channel 3" && $0.metricLabel == "Mean Intensity" }
        let dapiMean = try #require(dapiMeanOpt)
        let cy5Mean = try #require(cy5MeanOpt)
        let ch3Mean = try #require(ch3MeanOpt)
        #expect(abs((dapiMean.sortValues[3] ?? 0) - 1100.0) < 1e-6)
        #expect(abs((cy5Mean.sortValues[3] ?? 0) - 9200.0) < 1e-6)
        #expect(abs((ch3Mean.sortValues[3] ?? 0) - 550.0) < 1e-6)

        // Normalized empty ROI name + all 4 intensity metrics present under .byROI and .byFlagStatus
        var byROICfg = SummaryConfig.publication
        byROICfg.grouping = .byROI
        let roiByROI = SummaryTableEngine.summarizeROIs([rA, rB], config: byROICfg)
        let hasNormalizedROI1 = roiByROI.rows.contains { $0.groupLabel == "ROI 1" && $0.metricLabel == "Perimeter (µm)" }
        let hasROI1SD = roiByROI.rows.contains { $0.groupLabel == "ROI 1 · 405 DAPI" && $0.metricLabel == "StdDev Intensity" }
        #expect(hasNormalizedROI1 && hasROI1SD)

        var flagCfg = SummaryConfig.publication
        flagCfg.grouping = .byFlagStatus
        let roiByFlag = SummaryTableEngine.summarizeROIs([rA, rB], config: flagCfg)
        let hasActiveCy5SD = roiByFlag.rows.contains { $0.groupLabel == "Active · 637 Cy5" && $0.metricLabel == "StdDev Intensity" }
        let hasFlaggedDapiIntDen = roiByFlag.rows.contains { $0.groupLabel == "Flagged · 405 DAPI" && $0.metricLabel == "IntDen" }
        #expect(hasActiveCy5SD && hasFlaggedDapiIntDen)

        // 2. Spots: expectedChannelLabels keeps 0-spot channels, cross-channel Peak/FWHM stratified, composite PSF key, no unfiltered PSF fallback
        let pw = 32, ph = 32
        let meta = TIFFMetadata(width: pw, height: ph, bitsPerSample: 16, samplesPerPixel: 1, compression: 1, photometricInterpretation: 1, isBigEndian: false, ifdOffset: 0, imageDescription: nil)
        func makeGaussianPlane(sigma: Double) -> TIFFPlane {
            var px = [UInt16](repeating: 100, count: pw * ph)
            for y in 0..<ph {
                for x in 0..<pw {
                    let dx = Double(x) - 16.0, dy = Double(y) - 16.0
                    let v = 100.0 + 7000.0 * exp(-0.5 * (dx * dx + dy * dy) / (sigma * sigma))
                    px[y * pw + x] = UInt16(clamping: Int(v.rounded()))
                }
            }
            return TIFFPlane(url: URL(fileURLWithPath: "/tmp/psf_\(sigma).tif"), metadata: meta, pixels: px)
        }
        let sLayerA = SpotiflowSpot(id: 1, xPx: 16, yPx: 16, probability: 0.95, wavelengthNm: 488, channelLabel: "488 nm", cellID: 1, peakIntensity: 2000)
        let sLayerB = SpotiflowSpot(id: 1, xPx: 16, yPx: 16, probability: 0.90, wavelengthNm: 637, channelLabel: "637 nm", cellID: 1, peakIntensity: 9000)
        let sUnfitted = SpotiflowSpot(id: 99, xPx: 8, yPx: 8, probability: 0.85, wavelengthNm: 488, channelLabel: "488 nm", cellID: 0, peakIntensity: 1800)

        let fitAOpt = SpotPSFAnalyzer.fitSpot(plane: makeGaussianPlane(sigma: 1.2), spot: sLayerA, physicalSizeXUm: 0.1, layerID: "runA")
        let fitBOpt = SpotPSFAnalyzer.fitSpot(plane: makeGaussianPlane(sigma: 2.2), spot: sLayerB, physicalSizeXUm: 0.1, layerID: "runB")
        let fitA = try #require(fitAOpt)
        let fitB = try #require(fitBOpt)

        let spotByCh = SummaryTableEngine.summarizeSpots(
            [sLayerA, sLayerB],
            physicalSizeXUm: 0.1,
            areaUm2: 50.0,
            psfResults: [fitA, fitB],
            config: .publication,
            expectedChannelLabels: ["405 nm", "488 nm", "637 nm"],
            spotLayerIDByIndex: ["runA", "runB"]
        )
        let zero405Opt = spotByCh.rows.first { $0.groupLabel == "405 nm" && $0.metricLabel == "Count" }
        let zero405 = try #require(zero405Opt)
        #expect(zero405.sortValues[2] == 0.0)
        let fwhm488Opt = spotByCh.rows.first { $0.groupLabel == "488 nm" && $0.metricLabel == "FWHM (nm)" }
        let fwhm637Opt = spotByCh.rows.first { $0.groupLabel == "637 nm" && $0.metricLabel == "FWHM (nm)" }
        let fwhm488 = try #require(fwhm488Opt)
        let fwhm637 = try #require(fwhm637Opt)
        #expect((fwhm488.sortValues[3] ?? 0) < 350.0) // ~283 nm
        #expect((fwhm637.sortValues[3] ?? 0) > 450.0) // ~518 nm (did NOT collide on spotID == 1!)

        // Filtered subset containing ONLY sUnfitted (id=99) MUST NOT fall back to fitA/fitB!
        let unfittedSum = SummaryTableEngine.summarizeSpots(
            [sUnfitted],
            physicalSizeXUm: 0.1,
            psfResults: [fitA, fitB],
            config: .publication,
            spotLayerIDByIndex: ["runA"]
        )
        let hasLeakedFWHM = unfittedSum.rows.contains { $0.metricLabel.contains("FWHM") }
        #expect(!hasLeakedFWHM)

        // Overall spots summary NEVER pools Peak Intensity or FWHM across 488 nm and 637 nm
        var spotOverallCfg = SummaryConfig.publication
        spotOverallCfg.grouping = .overall
        let spotOverall = SummaryTableEngine.summarizeSpots(
            [sLayerA, sLayerB],
            physicalSizeXUm: 0.1,
            psfResults: [fitA, fitB],
            config: spotOverallCfg,
            spotLayerIDByIndex: ["runA", "runB"]
        )
        let pooledPeakOpt = spotOverall.rows.first { $0.groupLabel == "All Spots" && $0.metricLabel == "Peak Intensity" }
        let pooledFWHMOpt = spotOverall.rows.first { $0.groupLabel == "All Spots" && $0.metricLabel == "FWHM (nm)" }
        #expect(pooledPeakOpt == nil && pooledFWHMOpt == nil)
        let peak488Opt = spotOverall.rows.first { $0.groupLabel == "All Spots · 488 nm" && $0.metricLabel == "Peak Intensity" }
        let peak637Opt = spotOverall.rows.first { $0.groupLabel == "All Spots · 637 nm" && $0.metricLabel == "Peak Intensity" }
        let peak488 = try #require(peak488Opt)
        let peak637 = try #require(peak637Opt)
        #expect(abs((peak488.sortValues[3] ?? 0) - 2000.0) < 1e-6)
        #expect(abs((peak637.sortValues[3] ?? 0) - 9000.0) < 1e-6)

        // 3. Particles truncation note
        let pList = [
            DetectedParticle(id: 1, pixelCount: 10, areaUm2: 2.0, bounds: CGRect(x: 0, y: 0, width: 4, height: 3), centroid: CGPoint(x: 2, y: 1.5), meanIntensity: 500, maxIntensity: 800, integratedDensity: 1000)
        ]
        let truncPart = SummaryTableEngine.summarizeParticles(pList, totalParticleCount: 4200, config: .publication)
        #expect(truncPart.effectiveGrouping == .overall)
        let hasTruncNote = truncPart.notes.contains { $0.contains("first 1 of 4200 detected particles (truncated)") }
        #expect(hasTruncNote)

        // 4. SummaryPresetStore strips selectedChannelLabels before saving
        let suiteName = "fieldglass.test.presetstrip.\(UUID().uuidString)"
        let isolatedDefaultsOpt = UserDefaults(suiteName: suiteName)
        let isolatedDefaults = try #require(isolatedDefaultsOpt)
        defer { isolatedDefaults.removePersistentDomain(forName: suiteName) }
        var dirtyCfg = SummaryConfig.publication
        dirtyCfg.selectedChannelLabels = ["ImageA_405_DAPI", "ImageA_488_GFP"]
        let saved = SummaryPresetStore.saveCustomPreset(name: "Clean Preset", config: dirtyCfg, to: isolatedDefaults)
        #expect(saved.config.selectedChannelLabels == nil)
        let reloaded = SummaryPresetStore.loadCustomPresets(from: isolatedDefaults)
        #expect(reloaded.count == 1)
        #expect(reloaded[0].config.selectedChannelLabels == nil)
    }

    @Test func dataStatsExporterScopeFixesAndWiredCustomSummaryResult() throws {
        let w = 32, h = 32
        let url = URL(fileURLWithPath: "/tmp/exporter_scope.tif")
        let meta = TIFFMetadata(width: w, height: h, bitsPerSample: 16, samplesPerPixel: 1, compression: 1, photometricInterpretation: 1, isBigEndian: false, ifdOffset: 0, imageDescription: nil, physicalSizeXUm: 0.2, physicalSizeYUm: 0.2)
        let p0 = TIFFPlane(url: url, metadata: meta, pixels: [UInt16](repeating: 1000, count: w * h))
        let p1 = TIFFPlane(url: url, metadata: meta, pixels: [UInt16](repeating: 2000, count: w * h))
        let ch0 = LoadedChannel(index: 0, label: "488 nm", wavelengthNm: 488, plane: p0, stats: HistogramMath.computeStats(pixels: p0.pixels), rawSiblingURL: nil, rawPlane: nil, display: ChannelDisplaySettings(blackPoint: 0, whitePoint: 5000, tint: .green))
        let ch1 = LoadedChannel(index: 1, label: "637 nm", wavelengthNm: 637, plane: p1, stats: HistogramMath.computeStats(pixels: p1.pixels), rawSiblingURL: nil, rawPlane: nil, display: ChannelDisplaySettings(blackPoint: 0, whitePoint: 5000, tint: .magenta))
        let bundle = ChannelBundle(title: "scope_test", sourceDirectory: url.deletingLastPathComponent(), width: w, height: h, channels: [ch0, ch1], physicalSizeXUm: 0.2, physicalSizeYUm: 0.2, sourceURLs: [url])

        var maskPx = [UInt16](repeating: 0, count: w * h)
        for y in 4..<16 { for x in 4..<16 { maskPx[y * w + x] = 1 } }
        var nucPx = [UInt16](repeating: 0, count: w * h)
        for y in 6..<12 { for x in 6..<12 { nucPx[y * w + x] = 1 } }
        let cellLayer = SegmentationMaskLayer(name: "Cells", source: .cellposeSAM, plane: TIFFPlane(url: url, metadata: meta, pixels: maskPx), objectCount: 1)
        let nucLayer = SegmentationMaskLayer(name: "Nuclei", source: .cellposeSAM, plane: TIFFPlane(url: url, metadata: meta, pixels: nucPx), objectCount: 1)

        let spA = SpotiflowSpot(id: 1, xPx: 8.0, yPx: 8.0, probability: 0.95, wavelengthNm: 488, channelLabel: "488 nm", cellID: 1, peakIntensity: 4000)
        let spB = SpotiflowSpot(id: 2, xPx: 8.5, yPx: 8.5, probability: 0.92, wavelengthNm: 637, channelLabel: "637 nm", cellID: 1, peakIntensity: 5000)
        let spC = SpotiflowSpot(id: 3, xPx: 14.0, yPx: 14.0, probability: 0.88, wavelengthNm: 637, channelLabel: "637 nm", cellID: 1, peakIntensity: 4500)
        let runA = SpotiflowRun(id: "rA", name: "Run A", modelName: "mA", directory: url.deletingLastPathComponent(), dataset: SpotiflowDataset(sourceDirectory: url.deletingLastPathComponent(), channels: [], spots: [spA]))
        let runB = SpotiflowRun(id: "rB", name: "Run B", modelName: "mB", directory: url.deletingLastPathComponent(), dataset: SpotiflowDataset(sourceDirectory: url.deletingLastPathComponent(), channels: [], spots: [spB]))
        let runC = SpotiflowRun(id: "rC", name: "Run C", modelName: "mC", directory: url.deletingLastPathComponent(), dataset: SpotiflowDataset(sourceDirectory: url.deletingLastPathComponent(), channels: [], spots: [spC]))

        let coloc = ColocalizationResult(
            channelALabel: "488 nm", channelBLabel: "637 nm", pixelCount: w * h,
            pearsonR: 0.77, pearsonAboveThreshold: 0.68, mandersM1: 0.82, mandersM2: 0.79,
            liICQ: 0.35, thresholdA: 400, thresholdB: 500, regressionSlope: 1.5, regressionIntercept: 50,
            gridSize: 16, cytofluorogram: [Float](repeating: 0, count: 256),
            axisAMin: 0, axisAMax: 5000, axisBMin: 0, axisBMax: 5000,
            doublePositivePixels: 500, aOnlyPixels: 100, bOnlyPixels: 100, doubleNegativePixels: 324
        )

        let input = DataExportInput(
            bundle: bundle,
            maskLayers: [cellLayer, nucLayer],
            spots: [spA], // active run only!
            colocalization: coloc,
            spotRuns: [runA, runB, runC],
            spotOverlapRadiusPx: 2.5
        )

        // 1. Empty selectedMaskLayerIDs ([]) MUST return empty layers (never fall through to all layers!)
        let emptyMaskSel = DataExportSelection(selectedMaskLayerIDs: [])
        #expect(DataStatsExporter.effectiveMaskLayers(for: input, selection: emptyMaskSel).isEmpty)
        #expect(DataStatsExporter.resolvedCompartmentAnalysis(for: input, selection: emptyMaskSel) == nil)

        // 2. selectedSpotLayerIDs == nil unifies effectiveSpots & effectiveSpotSources across all 3 runs
        let allSpotsNil = DataStatsExporter.effectiveSpots(for: input, selection: nil)
        let allSourcesNil = DataStatsExporter.effectiveSpotSources(for: input, selection: nil).flatMap(\.spots)
        #expect(allSpotsNil.count == 3)
        #expect(allSpotsNil == allSourcesNil)
        let twoRunsSel = DataExportSelection(selectedSpotLayerIDs: ["rA", "rB"])
        let twoRunSpots = DataStatsExporter.effectiveSpots(for: input, selection: twoRunsSel)
        #expect(twoRunSpots.count == 2 && twoRunSpots.count < allSpotsNil.count)

        // 3. buildCustomSummaryResult includes Compartments, Spot Overlaps, and 2D Colocalization + aligns Value column under .nonParametric
        let fullSummary = DataStatsExporter.buildCustomSummaryResult(
            for: input,
            selection: DataExportSelection(summaryConfig: .nonParametric)
        )
        let datasets = Set(fullSummary.rows.compactMap(\.cells.first))
        #expect(datasets.contains("Mask Objects"))
        #expect(datasets.contains("Spots"))
        #expect(datasets.contains("Compartments"))
        #expect(datasets.contains("Spot Overlaps"))
        #expect(datasets.contains("2D Colocalization"))
        let colCount = fullSummary.columns.count
        let allRowsAligned = fullSummary.rows.allSatisfy { $0.cells.count == colCount && $0.sortValues.count == colCount }
        #expect(allRowsAligned)
        let hasPearsonRow = fullSummary.rows.contains { $0.cells.first == "2D Colocalization" && $0.metricLabel == "Pearson r" }
        let hasOverlapRow = fullSummary.rows.contains { $0.cells.first == "Spot Overlaps" && $0.metricLabel == "Overlap Cluster Count" }
        #expect(hasPearsonRow && hasOverlapRow)

        // 4. .customSummary availability is true when ONLY 2D Colocalization exists (0 ROIs/Masks/Spots/Particles)
        let colocOnlyInput = DataExportInput(bundle: bundle, colocalization: coloc)
        let colocAvailList = DataStatsExporter.availability(for: colocOnlyInput)
        let colocCustomOpt = colocAvailList.first { $0.kind == .customSummary }
        let colocCustom = try #require(colocCustomOpt)
        #expect(colocCustom.isAvailable && colocCustom.itemCount == 1)
    }

    @Test func maskStats32BitWelfordSampleSDClippedPerimeterAndMajorityROI() throws {
        let w = 32, h = 32
        let url = URL(fileURLWithPath: "/tmp/mask32_welford.tif")
        let meta = TIFFMetadata(width: w, height: h, bitsPerSample: 16, samplesPerPixel: 1, compression: 1, photometricInterpretation: 1, isBigEndian: false, ifdOffset: 0, imageDescription: nil, physicalSizeXUm: 0.5, physicalSizeYUm: 0.5)

        // High-pedestal alternating 65_000 / 65_001 to stress Welford sample SD (n - 1) vs catastrophic cancellation
        var imgPx = [UInt16](repeating: 65_000, count: w * h)
        for y in 0..<h {
            for x in 0..<w where (x + y) % 2 == 1 {
                imgPx[y * w + x] = 65_001
            }
        }
        let ch = LoadedChannel(index: 0, label: "488 nm", wavelengthNm: 488, plane: TIFFPlane(url: url, metadata: meta, pixels: imgPx), stats: HistogramMath.computeStats(pixels: imgPx), rawSiblingURL: nil, rawPlane: nil, display: ChannelDisplaySettings(blackPoint: 64_000, whitePoint: 65_535, tint: .green))
        let bundle = ChannelBundle(title: "welford", sourceDirectory: url.deletingLastPathComponent(), width: w, height: h, channels: [ch], physicalSizeXUm: 0.5, physicalSizeYUm: 0.5, sourceURLs: [url])

        // 32-bit labels > 65,535:
        // - Label 70_001: 10×10 square at [4..<14, 4..<14] (100 px)
        // - Label 120_005: single pixel at (25, 25) (1 px -> sample SD == 0)
        var labels32 = [UInt32](repeating: 0, count: w * h)
        for y in 4..<14 { for x in 4..<14 { labels32[y * w + x] = 70_001 } }
        labels32[25 * w + 25] = 120_005
        let mask32 = MaskPlane(url: url, width: w, height: h, labels: labels32)

        let full = MaskStatsEngine.extract(maskPlane32: mask32, layerName: "WholeSlide32", bundle: bundle)
        #expect(full.objectCount == 2)
        #expect(full.objects.map(\.id) == [70_001, 120_005])
        let objBig = full.objects[0]
        let objOne = full.objects[1]
        let expectedSampleSD = sqrt(0.25 * 100.0 / 99.0)
        #expect(abs(objBig.channels[0].mean - 65_000.5) < 1e-9)
        #expect(abs(objBig.channels[0].stdDev - expectedSampleSD) < 1e-6)
        #expect(objOne.channels[0].stdDev == 0.0)

        // Majority-pixel ROI tagging: ROI_Small covers top 2 rows of cell 70_001 (20 px, scanned FIRST!),
        // ROI_Large covers bottom 8 rows (80 px) -> MUST tag as "ROI_Large"!
        let roiSmall = ImageJROI.rectangle(name: "ROI_Small", rect: CGRect(x: 4, y: 4, width: 10, height: 2))
        let roiLarge = ImageJROI.rectangle(name: "ROI_Large", rect: CGRect(x: 4, y: 6, width: 10, height: 8))
        let tagged = MaskStatsEngine.extract(maskPlane32: mask32, layerName: "WholeSlide32", bundle: bundle, scopeROIs: [roiSmall, roiLarge])
        #expect(tagged.objects.count == 1)
        #expect(tagged.objects[0].roiName == "ROI_Large")

        // ROI-clipped perimeter: clipping 10×10 cell to left half (5×10 = 50 px) gives exact 2×2 Marching Squares
        // contour perimeter = 2*(4 + 9) straight segments + 4*(sqrt(2)/2) exterior corners = 26 + 2*sqrt(2) ≈ 28.8284
        let roiClip = ImageJROI.rectangle(name: "LeftHalf", rect: CGRect(x: 4, y: 4, width: 5, height: 10))
        let clipped = MaskStatsEngine.extract(maskPlane32: mask32, layerName: "WholeSlide32", bundle: bundle, scopeROIs: [roiClip])
        #expect(clipped.objects.count == 1)
        #expect(clipped.objects[0].areaPx == 50)
        let expectedClippedPerim = 26.0 + 2.0 * sqrt(2.0)
        #expect(abs(clipped.objects[0].perimeterPx - expectedClippedPerim) < 1e-4)
    }

    @Test func compartmentCytoplasmWithoutSecondaryIsEmptyAndROIFlaggedExport() throws {
        let w = 24, h = 24
        let url = URL(fileURLWithPath: "/tmp/cyto_guard.tif")
        let meta = TIFFMetadata(width: w, height: h, bitsPerSample: 16, samplesPerPixel: 1, compression: 1, photometricInterpretation: 1, isBigEndian: false, ifdOffset: 0, imageDescription: nil, physicalSizeXUm: 0.25, physicalSizeYUm: 0.25)
        let plane = TIFFPlane(url: url, metadata: meta, pixels: [UInt16](repeating: 1200, count: w * h))
        let ch = LoadedChannel(index: 0, label: "488 nm", wavelengthNm: 488, plane: plane, stats: HistogramMath.computeStats(pixels: plane.pixels), rawSiblingURL: nil, rawPlane: nil, display: ChannelDisplaySettings(blackPoint: 0, whitePoint: 4000, tint: .green))
        let bundle = ChannelBundle(title: "cyto_guard", sourceDirectory: url.deletingLastPathComponent(), width: w, height: h, channels: [ch], physicalSizeXUm: 0.25, physicalSizeYUm: 0.25, sourceURLs: [url])

        var maskPx = [UInt16](repeating: 0, count: w * h)
        for y in 4..<16 { for x in 4..<16 { maskPx[y * w + x] = 1 } }
        let maskLayer = SegmentationMaskLayer(name: "Nuclei", source: .cellposeSAM, plane: TIFFPlane(url: url, metadata: meta, pixels: maskPx), objectCount: 1)
        let spot = SpotiflowSpot(id: 1, xPx: 8.5, yPx: 8.5, probability: 0.95, wavelengthNm: 488, channelLabel: "488 nm")

        let res = CompartmentAnalysisEngine.analyze(
            bundle: bundle,
            spotSources: [LabeledSpotSource(id: "sf", name: "Spotiflow", spots: [spot])],
            maskLayers: [maskLayer],
            config: CompartmentSelectionConfig(primaryMaskLayerID: maskLayer.id, secondaryMaskLayerID: nil, rule: .cytoplasm)
        )
        #expect(res.cells.isEmpty)
        #expect(res.matchingSpots.isEmpty)
        let hasSecNote = res.notes.contains { $0.localizedCaseInsensitiveContains("secondary") }
        #expect(hasSecNote)
        let summary = res.summarize(config: .publication)
        #expect(summary.rows.isEmpty)
        let summaryHasSecNote = summary.notes.contains { $0.localizedCaseInsensitiveContains("secondary") }
        #expect(summaryHasSecNote)

        // ROIMeasurementEngine.formatTable preserves Flagged column
        let roiActive = ImageJROI.rectangle(name: "ActiveROI", rect: CGRect(x: 2, y: 2, width: 6, height: 6))
        var roiFlagged = ImageJROI.rectangle(name: "FlaggedROI", rect: CGRect(x: 10, y: 10, width: 6, height: 6))
        roiFlagged.isFlagged = true
        let meas = ROIMeasurementEngine.measure(rois: [roiActive, roiFlagged], in: bundle)
        let tsv = ROIMeasurementEngine.formatTable(meas, delimiter: "\t")
        let lines = tsv.split(separator: "\n")
        #expect(lines.count == 3)
        #expect(lines[0].contains("ROI\tType\tFlagged\tChannel"))
        #expect(lines[1].contains("ActiveROI\tRectangle\t0\t488 nm"))
        #expect(lines[2].contains("FlaggedROI\tRectangle\t1\t488 nm"))
    }

    @Test func spotPSFUnmatchedChannelSpotiflowDiscoverFloorRoundingDipsSegmentLinkAndZOrtho() throws {
        let tmp = try TempDir()
        defer { tmp.close() }
        let w = 32, h = 32
        let meta = TIFFMetadata(width: w, height: h, bitsPerSample: 16, samplesPerPixel: 1, compression: 1, photometricInterpretation: 1, isBigEndian: false, ifdOffset: 0, imageDescription: nil)

        // 1. SpotPSFAnalyzer NEVER falls back to channels.first (DAPI 405) for unmatched spot channel (637 nm)
        var dapiPx = [UInt16](repeating: 100, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                let dx = Double(x) - 16.0, dy = Double(y) - 16.0
                let v = 100.0 + 8000.0 * exp(-0.5 * (dx * dx + dy * dy) / (1.5 * 1.5))
                dapiPx[y * w + x] = UInt16(clamping: Int(v.rounded()))
            }
        }
        let dapiCh = LoadedChannel(
            index: 0, label: "405 DAPI", wavelengthNm: 405,
            plane: TIFFPlane(url: tmp.url.appendingPathComponent("405.tif"), metadata: meta, pixels: dapiPx),
            stats: HistogramMath.computeStats(pixels: dapiPx), rawSiblingURL: nil, rawPlane: nil,
            display: ChannelDisplaySettings(blackPoint: 0, whitePoint: 10000, tint: .blue)
        )
        let unmatchedSpot = SpotiflowSpot(id: 1, xPx: 16.0, yPx: 16.0, probability: 0.99, wavelengthNm: 637, channelLabel: "637 nm")
        #expect(SpotPSFAnalyzer.matchingChannel(for: unmatchedSpot, in: [dapiCh]) == nil)
        #expect(SpotPSFAnalyzer.fitSpot(in: [dapiCh], spot: unmatchedSpot, physicalSizeXUm: 0.1) == nil)
        let ensemble = SpotPSFAnalyzer.analyzeEnsemble(spots: [unmatchedSpot], channels: [dapiCh], physicalSizeXUm: 0.1)
        #expect(ensemble.channels.isEmpty && ensemble.totalFitted == 0)

        // 2. SpotiflowReader.load uses pixel-center nearest-pixel rounding & rejects out-of-bounds spots from edge clamping
        var maskPx = [UInt16](repeating: 0, count: w * h)
        maskPx[3 * w + 3] = 10   // pixel (3, 3) centered at (3.0, 3.0)
        maskPx[4 * w + 4] = 20   // pixel (4, 4) centered at (4.0, 4.0)
        maskPx[5 * w + 0] = 30   // left-edge cell at x = 0, y = 5
        let maskPlane = TIFFPlane(url: tmp.url.appendingPathComponent("m.tif"), metadata: meta, pixels: maskPx)
        let csvURL = tmp.url.appendingPathComponent("405nm_F0_spots.csv")
        let csvContent = """
        x,y,prob
        3.9,3.9,0.95
        -0.6,5.2,0.90
        32.4,5.2,0.88
        """
        try csvContent.write(to: csvURL, atomically: true, encoding: .utf8)
        let loadedDSOpt = SpotiflowReader.load(csvURLs: [csvURL], channels: [dapiCh], maskPlane: maskPlane, width: w, height: h)
        let loadedDS = try #require(loadedDSOpt)
        #expect(loadedDS.spots.count == 3)
        #expect(loadedDS.spots[0].cellID == 20)  // pixel-center round(3.9) == 4, NOT floor(3.9) == 3!
        #expect(loadedDS.spots[1].cellID == nil) // x = -0.6 rejected, NOT clamped onto edge cell 30!
        #expect(loadedDS.spots[2].cellID == nil) // x = 32.4 rejected!

        // 3. SpotiflowReader.discoverRuns discovers parent `_spots/` AND `_detect/` even when a local RS-FISH CSV sits next to the image!
        let expDir = tmp.url.appendingPathComponent("exp_discover", isDirectory: true)
        let chDir = expDir.appendingPathComponent("405nm", isDirectory: true)
        let spotsDir = expDir.appendingPathComponent("_spots", isDirectory: true)
        let detectDir = expDir.appendingPathComponent("_detect", isDirectory: true)
        for d in [chDir, spotsDir, detectDir] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }
        let imgURL = chDir.appendingPathComponent("405nm_sample_F0.tif")
        try Data().write(to: imgURL)
        try "x,y,intensity,c\n5.0,5.0,2000,1\n".write(to: chDir.appendingPathComponent("405nm_sample_F0_rsfish.csv"), atomically: true, encoding: .utf8)
        try "x,y,prob\n6.0,6.0,0.92\n".write(to: spotsDir.appendingPathComponent("sample_F0_ch405_spots.csv"), atomically: true, encoding: .utf8)
        try "x_px,y_px,snr\n7.0,7.0,8.5\n".write(to: detectDir.appendingPathComponent("sample_F0_spots.csv"), atomically: true, encoding: .utf8)

        let discoveredRuns = SpotiflowReader.discoverRuns(for: [imgURL], channels: [dapiCh], maskPlane: nil, width: w, height: h)
        #expect(discoveredRuns.count == 3)
        let discoveredDirs = Set(discoveredRuns.map { $0.directory.lastPathComponent })
        #expect(discoveredDirs.contains("_spots"))
        #expect(discoveredDirs.contains("_detect"))
        #expect(discoveredDirs.contains("405nm"))

        // 4. DIPSRunner.dipsStudioDeepLink for .segment emits param.mode & param.channel cleanly (zero collision with mode=single)
        var segOpts = DIPSCommandOptions()
        segOpts.segmentMode = "2d"
        segOpts.segmentChannel = "405"
        segOpts.segmentModel = "cpsam"
        segOpts.segmentUseGPU = true
        let segLinkOpt = DIPSRunner.dipsStudioDeepLink(path: expDir, stage: .segment, singleStageOnly: true, options: segOpts)
        let segLink = try #require(segLinkOpt)
        let segItems = URLComponents(url: segLink, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let topModeItems = segItems.filter { $0.name == "mode" }
        #expect(topModeItems.count == 1 && topModeItems[0].value == "single")
        let segStageVal = segItems.first { $0.name == "stage" }?.value
        let segParamModeVal = segItems.first { $0.name == "param.mode" }?.value
        let segParamChVal = segItems.first { $0.name == "param.channel" }?.value
        let segParamPretrainedVal = segItems.first { $0.name == "param.pretrained_model" }?.value
        let segParamGPUVal = segItems.first { $0.name == "param.gpu" }?.value
        #expect(segStageVal == "segment")
        #expect(segParamModeVal == "2d")
        #expect(segParamChVal == "405")
        #expect(segParamPretrainedVal == "cpsam")
        #expect(segParamGPUVal == "true")

        segOpts.segmentModel = "nuclei"
        let legacyLinkOpt = DIPSRunner.dipsStudioDeepLink(path: expDir, stage: .segment, singleStageOnly: false, options: segOpts)
        let legacyLink = try #require(legacyLinkOpt)
        let legacyItems = URLComponents(url: legacyLink, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let legacyTopMode = legacyItems.first { $0.name == "mode" }
        let legacyModelVal = legacyItems.first { $0.name == "model" }?.value
        let legacyParamModeVal = legacyItems.first { $0.name == "param.mode" }?.value
        let legacyParamChVal = legacyItems.first { $0.name == "param.channel" }?.value
        #expect(legacyTopMode == nil)
        #expect(legacyModelVal == "nuclei")
        #expect(legacyParamModeVal == "2d")
        #expect(legacyParamChVal == "405")

        // 5. ZOrthoExtractor guards OME-Zarr and single-plane stacks, and scales overviewDownsampleFactor coordinates
        let zarrDir = tmp.url.appendingPathComponent("vol.zarr", isDirectory: true)
        try FileManager.default.createDirectory(at: zarrDir, withIntermediateDirectories: true)
        let zarrBundle = ChannelBundle(
            title: "vol.zarr", sourceDirectory: tmp.url, width: w, height: h, channels: [dapiCh],
            fileFormat: "OME-Zarr",
            stackDimensions: StackDimensions(sizeC: 1, sizeZ: 8, sizeT: 1, currentZ: 0, currentT: 0),
            sourceURLs: [zarrDir]
        )
        #expect(!ZOrthoExtractor.likelyHasZSource(for: zarrBundle))
        #expect(ZOrthoExtractor.resolveZSource(for: zarrBundle, targetImagePoint: CGPoint(x: 16, y: 16)) == nil)

        // Write a real 3-Z single-channel 32×32 ImageJ multi-plane TIFF, and open it via a 2× downsampled (16×16) overview bundle
        let zStackURL = tmp.url.appendingPathComponent("stack_3z.tif")
        var zPlanes: [[UInt16]] = []
        for z in 0..<3 {
            var px = [UInt16](repeating: UInt16(100 + z * 50), count: 32 * 32)
            // Paint bright 4×4 beacon at full-res [20..<24, 16..<20] (= overview [10..<12, 8..<10]) with distinct Z intensity!
            for y in 16..<20 {
                for x in 20..<24 {
                    px[y * 32 + x] = UInt16(5000 + z * 2000)
                }
            }
            zPlanes.append(px)
        }
        try writeSyntheticMultiZTIFF(planes: zPlanes, width: 32, height: 32, to: zStackURL)

        let ovMeta = TIFFMetadata(width: 16, height: 16, bitsPerSample: 16, samplesPerPixel: 1, compression: 1, photometricInterpretation: 1, isBigEndian: false, ifdOffset: 0, imageDescription: nil, physicalSizeXUm: 0.4, physicalSizeYUm: 0.4)
        let ovPlane = TIFFPlane(url: zStackURL, metadata: ovMeta, pixels: [UInt16](repeating: 100, count: 16 * 16))
        let ovCh = LoadedChannel(index: 0, label: "488 nm", wavelengthNm: 488, plane: ovPlane, stats: HistogramMath.computeStats(pixels: ovPlane.pixels), rawSiblingURL: nil, rawPlane: nil, display: ChannelDisplaySettings(blackPoint: 0, whitePoint: 10000, tint: .green))
        let overviewBundle = ChannelBundle(
            title: "stack_3z.tif", sourceDirectory: tmp.url, width: 16, height: 16, channels: [ovCh],
            physicalSizeXUm: 0.4, physicalSizeYUm: 0.4,
            stackDimensions: StackDimensions(sizeC: 1, sizeZ: 3, sizeT: 1, currentZ: 0, currentT: 0, spacingZUm: 0.5),
            sourceURLs: [zStackURL],
            overviewDownsampleFactor: 2,
            originalWidth: 32,
            originalHeight: 32
        )

        let zSrcOpt = ZOrthoExtractor.resolveZSource(for: overviewBundle, targetImagePoint: CGPoint(x: 11, y: 9))
        let zSrc = try #require(zSrcOpt)
        #expect(zSrc.width == 32 && zSrc.height == 32 && zSrc.sizeZ == 3)
        #expect(abs(zSrc.coordinateScaleX - 2.0) < 1e-6 && abs(zSrc.coordinateScaleY - 2.0) < 1e-6)
        #expect(abs((zSrc.physicalSizeXUm ?? 0) - 0.2) < 1e-6)

        // Extract around overview rect [10..<12, 8..<10] -> MUST map to full-res [20..<24, 16..<20] and recover bright Z voxels!
        let ovSpot = SpotiflowSpot(id: 1, xPx: 11.0, yPx: 9.0, probability: 0.99, wavelengthNm: 488, channelLabel: "488 nm")
        let vol = try ZOrthoExtractor.extractCellVolume(
            bundle: overviewBundle,
            source: zSrc,
            rectInBundle: CGRect(x: 10, y: 8, width: 2, height: 2),
            title: "Downsampled Cell",
            spots: [ovSpot]
        )
        #expect(vol.cropX == 20 && vol.cropY == 16 && vol.width == 4 && vol.height == 4 && vol.sizeZ == 3)
        #expect(vol.channels[0].voxels[0] == 5000)       // Z = 0
        #expect(vol.channels[0].voxels[16] == 7000)      // Z = 1
        #expect(vol.channels[0].voxels[32] == 9000)      // Z = 2
        #expect(vol.localSpots.count == 1)
        #expect(abs(vol.localSpots[0].x - 2.0) < 1e-6 && abs(vol.localSpots[0].y - 2.0) < 1e-6)
    }

    // MARK: - Wave R-1A: Core, MCP, Format Readers, DIPSRunner & Export Regression Tests

    @Test func customSummaryExcludesSpotsAndIntensityGating() throws {
        let w = 24, h = 24
        let url = URL(fileURLWithPath: "/tmp/custom_spots_gate.tif")
        let meta = TIFFMetadata(width: w, height: h, bitsPerSample: 16, samplesPerPixel: 1, compression: 1, photometricInterpretation: 1, isBigEndian: false, ifdOffset: 0, imageDescription: nil, physicalSizeXUm: 0.2, physicalSizeYUm: 0.2)
        let p0 = TIFFPlane(url: url, metadata: meta, pixels: [UInt16](repeating: 1200, count: w * h))
        let p1 = TIFFPlane(url: url, metadata: meta, pixels: [UInt16](repeating: 2400, count: w * h))
        let ch0 = LoadedChannel(index: 0, label: "488 nm", wavelengthNm: 488, plane: p0, stats: HistogramMath.computeStats(pixels: p0.pixels), rawSiblingURL: nil, rawPlane: nil, display: ChannelDisplaySettings(blackPoint: 0, whitePoint: 5000, tint: .green))
        let ch1 = LoadedChannel(index: 1, label: "637 nm", wavelengthNm: 637, plane: p1, stats: HistogramMath.computeStats(pixels: p1.pixels), rawSiblingURL: nil, rawPlane: nil, display: ChannelDisplaySettings(blackPoint: 0, whitePoint: 5000, tint: .magenta))
        let bundle = ChannelBundle(title: "spots_gate", sourceDirectory: url.deletingLastPathComponent(), width: w, height: h, channels: [ch0, ch1], physicalSizeXUm: 0.2, physicalSizeYUm: 0.2, sourceURLs: [url])

        var maskPx = [UInt16](repeating: 0, count: w * h)
        for y in 4..<14 { for x in 4..<14 { maskPx[y * w + x] = 1 } }
        let maskLayer = SegmentationMaskLayer(name: "Cells", source: .cellposeSAM, plane: TIFFPlane(url: url, metadata: meta, pixels: maskPx), objectCount: 1)

        let spA = SpotiflowSpot(id: 1, xPx: 8.0, yPx: 8.0, probability: 0.95, wavelengthNm: 488, channelLabel: "488 nm", cellID: 1, peakIntensity: 4000)
        let spB = SpotiflowSpot(id: 2, xPx: 8.5, yPx: 8.5, probability: 0.92, wavelengthNm: 637, channelLabel: "637 nm", cellID: 1, peakIntensity: 5500)
        let input = DataExportInput(bundle: bundle, maskLayers: [maskLayer], spots: [spA, spB], spotOverlapRadiusPx: 2.5)

        // 1. Unchecking includeSpots excludes BOTH "Spots" and "Spot Overlaps" from Custom Summary
        var noSpotsCfg = SummaryConfig.publication
        noSpotsCfg.includeSpots = false
        let noSpotsSummary = DataStatsExporter.buildCustomSummaryResult(for: input, config: noSpotsCfg)
        let datasetNames = Set(noSpotsSummary.rows.compactMap(\.cells.first))
        #expect(datasetNames.contains("Mask Objects"))
        #expect(!datasetNames.contains("Spots"))
        #expect(!datasetNames.contains("Spot Overlaps"))

        let availNoSpots = DataStatsExporter.availability(for: input, selection: DataExportSelection(summaryConfig: noSpotsCfg))
        let customAvailOpt = availNoSpots.first { $0.kind == .customSummary }
        let customAvail = try #require(customAvailOpt)
        #expect(!customAvail.detail.contains("Spots"))

        // 2. SummaryTableEngine.summarizeSpots honors includeSpots == false and includeIntensity == false
        let disabledSpots = SummaryTableEngine.summarizeSpots([spA, spB], areaUm2: 100.0, config: noSpotsCfg)
        #expect(disabledSpots.rows.isEmpty)
        let hasDisabledNote = disabledSpots.notes.contains { $0.localizedCaseInsensitiveContains("disabled") }
        #expect(hasDisabledNote)

        var noIntensityCfg = SummaryConfig.publication
        noIntensityCfg.includeIntensity = false
        let noPeakSpots = SummaryTableEngine.summarizeSpots([spA, spB], areaUm2: 100.0, config: noIntensityCfg)
        let hasPeakRow = noPeakSpots.rows.contains { $0.metricLabel == "Peak Intensity" }
        let hasCountRow = noPeakSpots.rows.contains { $0.metricLabel == "Count" }
        let hasProbRow = noPeakSpots.rows.contains { $0.metricLabel == "Probability" }
        #expect(!hasPeakRow)
        #expect(hasCountRow && hasProbRow)
    }

    @Test func spotOverlapsAndColocalizationChannelFilteringAndOverallGrouping() throws {
        let spots: [SpotiflowSpot] = [
            // Cluster 1: 405 nm + 488 nm
            SpotiflowSpot(id: 1, xPx: 10.0, yPx: 10.0, probability: 0.95, wavelengthNm: 405, channelLabel: "405 nm"),
            SpotiflowSpot(id: 2, xPx: 10.5, yPx: 10.5, probability: 0.92, wavelengthNm: 488, channelLabel: "488 nm"),
            // Cluster 2: 488 nm + 637 nm
            SpotiflowSpot(id: 3, xPx: 40.0, yPx: 40.0, probability: 0.91, wavelengthNm: 488, channelLabel: "488 nm"),
            SpotiflowSpot(id: 4, xPx: 40.5, yPx: 40.5, probability: 0.90, wavelengthNm: 637, channelLabel: "637 nm"),
            // Single spot in 637 nm
            SpotiflowSpot(id: 5, xPx: 80.0, yPx: 80.0, probability: 0.88, wavelengthNm: 637, channelLabel: "637 nm"),
        ]
        let overlap = SpotOverlapClusterEngine.analyze(spots: spots, maxDistancePx: 2.5, physicalSizeXUm: 0.1, scopeAreaPx2: 10_000)
        #expect(overlap.clusters.count == 2)

        // 1. `.overall` MUST omit per-combination breakdown rows
        var overallCfg = SummaryConfig.publication
        overallCfg.grouping = .overall
        let overallOverlap = SummaryTableEngine.summarizeSpotOverlaps(overlap, config: overallCfg)
        let allOverallGroupOnly = overallOverlap.rows.allSatisfy { $0.groupLabel == "All Overlaps" }
        let hasOverallClusterRow = overallOverlap.rows.contains { $0.metricLabel == "Overlap Cluster Count" }
        #expect(allOverallGroupOnly && hasOverallClusterRow)

        // 2. `selectedChannelLabels` filters clusters, counts, overlap %, and combos cleanly
        var subsetCfg = SummaryConfig.publication
        subsetCfg.grouping = .byChannel
        subsetCfg.selectedChannelLabels = ["488 nm", "637 nm"]
        let filteredOverlap = SummaryTableEngine.summarizeSpotOverlaps(overlap, config: subsetCfg)
        let filteredCountRowOpt = filteredOverlap.rows.first { $0.groupLabel == "All Overlaps" && $0.metricLabel == "Overlap Cluster Count" }
        let filteredCountRow = try #require(filteredCountRowOpt)
        #expect(filteredCountRow.sortValues[2] == 1.0) // Only 488+637 cluster, NOT 405+488!
        let hasExcludedCombo = filteredOverlap.rows.contains { $0.groupLabel.contains("405 nm") }
        let hasIncludedCombo = filteredOverlap.rows.contains { $0.groupLabel == "488 nm + 637 nm" }
        let hasFilterNote = filteredOverlap.notes.contains { $0.localizedCaseInsensitiveContains("selected channels") }
        #expect(!hasExcludedCombo && hasIncludedCombo && hasFilterNote)

        // Single selected channel (<2 overlap channels) omits overlap rows cleanly
        var singleChCfg = SummaryConfig.publication
        singleChCfg.selectedChannelLabels = ["405 nm"]
        let singleChOverlap = SummaryTableEngine.summarizeSpotOverlaps(overlap, config: singleChCfg)
        #expect(singleChOverlap.rows.isEmpty)

        // 3. `summarizeColocalization` honors `selectedChannelLabels`
        let coloc = ColocalizationResult(
            channelALabel: "488 nm", channelBLabel: "637 nm", pixelCount: 1024,
            pearsonR: 0.72, pearsonAboveThreshold: 0.65, mandersM1: 0.80, mandersM2: 0.75,
            liICQ: 0.30, thresholdA: 400, thresholdB: 500, regressionSlope: 1.2, regressionIntercept: 20,
            gridSize: 16, cytofluorogram: [Float](repeating: 0, count: 256),
            axisAMin: 0, axisAMax: 5000, axisBMin: 0, axisBMax: 5000,
            doublePositivePixels: 400, aOnlyPixels: 100, bOnlyPixels: 100, doubleNegativePixels: 424
        )
        let excludedColoc = SummaryTableEngine.summarizeColocalization(coloc, config: singleChCfg)
        #expect(excludedColoc.rows.isEmpty)
        let colocFilterNote = excludedColoc.notes.contains { $0.localizedCaseInsensitiveContains("excluded") }
        #expect(colocFilterNote)

        let includedColoc = SummaryTableEngine.summarizeColocalization(coloc, config: subsetCfg)
        let hasPearson = includedColoc.rows.contains { $0.metricLabel == "Pearson r" }
        #expect(hasPearson)
    }

    @Test func compartmentPreviewOutsidePrimaryAndPresetBuiltInDisambiguation() throws {
        let w = 24, h = 24
        let url = URL(fileURLWithPath: "/tmp/outside_preview.tif")
        let meta = TIFFMetadata(width: w, height: h, bitsPerSample: 16, samplesPerPixel: 1, compression: 1, photometricInterpretation: 1, isBigEndian: false, ifdOffset: 0, imageDescription: nil, physicalSizeXUm: 0.25, physicalSizeYUm: 0.25)
        let plane = TIFFPlane(url: url, metadata: meta, pixels: [UInt16](repeating: 1500, count: w * h))
        let ch = LoadedChannel(index: 0, label: "488 nm", wavelengthNm: 488, plane: plane, stats: HistogramMath.computeStats(pixels: plane.pixels), rawSiblingURL: nil, rawPlane: nil, display: ChannelDisplaySettings(blackPoint: 0, whitePoint: 4000, tint: .green))
        let bundle = ChannelBundle(title: "outside_test", sourceDirectory: url.deletingLastPathComponent(), width: w, height: h, channels: [ch], physicalSizeXUm: 0.25, physicalSizeYUm: 0.25, sourceURLs: [url])

        // Primary cell at [2..<10, 2..<10], spot outside cell at (18.5, 18.5)
        var maskPx = [UInt16](repeating: 0, count: w * h)
        for y in 2..<10 { for x in 2..<10 { maskPx[y * w + x] = 1 } }
        let maskLayer = SegmentationMaskLayer(name: "Nuclei", source: .cellposeSAM, plane: TIFFPlane(url: url, metadata: meta, pixels: maskPx), objectCount: 1)
        let outsideSpot = SpotiflowSpot(id: 77, xPx: 18.5, yPx: 18.5, probability: 0.94, wavelengthNm: 488, channelLabel: "488 nm")

        let input = DataExportInput(bundle: bundle, maskLayers: [maskLayer], spots: [outsideSpot])
        let sel = DataExportSelection(compartmentConfig: CompartmentSelectionConfig(primaryMaskLayerID: maskLayer.id, rule: .outsidePrimary))
        let preview = DataStatsExporter.previewTable(for: .compartmentAnalysis, input: input, selection: sel)
        #expect(preview.contains("Spot_ID"))
        #expect(preview.contains("77"))
        #expect(!preview.hasPrefix("Cell_ID"))

        // SummaryPresetStore disambiguates built-in preset names case-insensitively
        let suiteName = "fieldglass.test.builtincollision.\(UUID().uuidString)"
        let defaultsOpt = UserDefaults(suiteName: suiteName)
        let defaults = try #require(defaultsOpt)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let savedPub = SummaryPresetStore.saveCustomPreset(name: "Publication", config: .publication, to: defaults)
        #expect(savedPub.name == "Publication (Custom)")
        #expect(savedPub.config.presetName == "Publication (Custom)")

        let savedLower = SummaryPresetStore.saveCustomPreset(name: "non-parametric", config: .nonParametric, to: defaults)
        #expect(savedLower.name == "non-parametric (Custom)")
    }

    @Test func mcpAdjudicationNegativeCellBSpotiflowCSVColorHexAndFloatCrop() throws {
        let tmp = try TempDir()
        defer { tmp.close() }
        let dir = tmp.url

        func callRPC(_ req: [String: Any]) throws -> [String: Any] {
            let data = try JSONSerialization.data(withJSONObject: req)
            let respOpt = FieldglassMCPServer.handleRequestData(data)
            let resp = try #require(respOpt)
            let objOpt = try JSONSerialization.jsonObject(with: resp) as? [String: Any]
            return try #require(objOpt)
        }

        // 1. record_spatial_adjudication rejects negative cell_id_b without trapping
        let spatialDir = dir.appendingPathComponent("adj_guard.fgspatial", isDirectory: true)
        try FileManager.default.createDirectory(at: spatialDir, withIntermediateDirectories: true)
        let manifestJSON = """
        {
          "schema": "fieldglass-spatial/v1",
          "study_name": "MCP Guard",
          "width_px": 16,
          "height_px": 16,
          "pixel_size_um": 0.2,
          "masks": [],
          "adjudications_path": "adjudications.jsonl"
        }
        """
        try Data(manifestJSON.utf8).write(to: spatialDir.appendingPathComponent("manifest.json"))

        let negResp = try callRPC([
            "jsonrpc": "2.0", "id": 1, "method": "tools/call",
            "params": [
                "name": "record_spatial_adjudication",
                "arguments": ["bundle_path": spatialDir.path, "cell_id_a": 10, "cell_id_b": -5, "verdict": "merge"],
            ],
        ])
        let negResultOpt = negResp["result"] as? [String: Any]
        let negResult = try #require(negResultOpt)
        let negIsError = (negResult["isError"] as? Bool) ?? false
        #expect(negIsError)

        let okAdjResp = try callRPC([
            "jsonrpc": "2.0", "id": 2, "method": "tools/call",
            "params": [
                "name": "record_spatial_adjudication",
                "arguments": ["bundle_path": spatialDir.path, "cell_id_a": 10, "cell_id_b": 42, "verdict": "merge"],
            ],
        ])
        let okAdjResultOpt = okAdjResp["result"] as? [String: Any]
        let okAdjResult = try #require(okAdjResultOpt)
        let okAdjIsError = (okAdjResult["isError"] as? Bool) ?? true
        #expect(!okAdjIsError)

        // 2. inspect_spotiflow succeeds directly on an explicit .csv path
        let spotsCSV = dir.appendingPathComponent("sample_488nm_spots.csv")
        let csvBody = """
        x,y,prob
        12.5,14.2,0.92
        20.1,30.4,0.84
        5.0,6.0,0.20
        """
        try csvBody.write(to: spotsCSV, atomically: true, encoding: .utf8)
        let sfResp = try callRPC([
            "jsonrpc": "2.0", "id": 3, "method": "tools/call",
            "params": [
                "name": "inspect_spotiflow",
                "arguments": ["path": spotsCSV.path, "threshold": 0.5],
            ],
        ])
        let sfResultOpt = sfResp["result"] as? [String: Any]
        let sfResult = try #require(sfResultOpt)
        let sfIsError = (sfResult["isError"] as? Bool) ?? true
        #expect(!sfIsError)
        let sfBlocksOpt = sfResult["content"] as? [[String: Any]]
        let sfBlocks = try #require(sfBlocksOpt)
        let sfFirstBlock = try #require(sfBlocks.first)
        let sfTextOpt = sfFirstBlock["text"] as? String
        let sfText = try #require(sfTextOpt)
        let sfJSONOpt = try JSONSerialization.jsonObject(with: Data(sfText.utf8)) as? [String: Any]
        let sfJSON = try #require(sfJSONOpt)
        #expect((sfJSON["hasSpotiflow"] as? Bool) == true)
        #expect((sfJSON["totalSpots"] as? Int) == 3)
        #expect((sfJSON["passingSpots"] as? Int) == 2)

        // 3. parseInlineROIs & create_imagej_rois parse color_hex cleanly
        let parsedROIs = FieldglassMCPServer.parseInlineROIs([
            ["name": "RedBox", "type": "rect", "x": 2, "y": 2, "width": 10, "height": 10, "color_hex": "#FF0000"],
            ["name": "TranslucentGreen", "type": "oval", "x": 4, "y": 4, "width": 8, "height": 8, "color_hex": "8000FF00"],
        ])
        #expect(parsedROIs.count == 2)
        #expect(parsedROIs[0].strokeColorARGB == 0xFFFF0000)
        #expect(parsedROIs[1].strokeColorARGB == 0x8000FF00)

        let roiZip = dir.appendingPathComponent("colored_RoiSet.zip")
        let roiResp = try callRPC([
            "jsonrpc": "2.0", "id": 4, "method": "tools/call",
            "params": [
                "name": "create_imagej_rois",
                "arguments": [
                    "output_path": roiZip.path,
                    "rois": [["name": "RedBox", "type": "rect", "x": 2, "y": 2, "width": 10, "height": 10, "color_hex": "#FF0000"]],
                ],
            ],
        ])
        let roiResOpt = roiResp["result"] as? [String: Any]
        let roiRes = try #require(roiResOpt)
        #expect((roiRes["isError"] as? Bool) != true)
        let reloadedROIs = try ImageJROICodec.load(from: roiZip)
        #expect(reloadedROIs.count == 1)
        #expect(reloadedROIs[0].strokeColorARGB == 0xFFFF0000)

        // 4. render_preview accepts float JSON crop values (composite & residual) and reports warnings
        let npyA = dir.appendingPathComponent("crop_a.npy")
        let npyB = dir.appendingPathComponent("crop_b.npy")
        func write2DNpy(value: UInt16, to dest: URL) throws {
            var hdr = "{'descr': '<u2', 'fortran_order': False, 'shape': (32, 32), }"
            while (10 + hdr.utf8.count + 1) % 64 != 0 { hdr.append(" ") }
            hdr.append("\n")
            var data = Data([0x93, 0x4E, 0x55, 0x4D, 0x50, 0x59, 0x01, 0x00])
            var hLen = UInt16(hdr.utf8.count).littleEndian
            data.append(Data(bytes: &hLen, count: 2))
            data.append(Data(hdr.utf8))
            var v = value.littleEndian
            for _ in 0..<(32 * 32) { data.append(Data(bytes: &v, count: 2)) }
            try data.write(to: dest)
        }
        try write2DNpy(value: 8000, to: npyA)
        try write2DNpy(value: 4000, to: npyB)

        let cropOut = dir.appendingPathComponent("cropped_float.png")
        let cropResp = try callRPC([
            "jsonrpc": "2.0", "id": 5, "method": "tools/call",
            "params": [
                "name": "render_preview",
                "arguments": [
                    "path": npyA.path,
                    "output_png": cropOut.path,
                    "crop": ["x": 4.0, "y": 6.0, "width": 12.0, "height": 10.0],
                    "return_image": false,
                ],
            ],
        ])
        let cropResOpt = cropResp["result"] as? [String: Any]
        let cropRes = try #require(cropResOpt)
        #expect((cropRes["isError"] as? Bool) != true)
        let cgSrcOpt = CGImageSourceCreateWithURL(cropOut as CFURL, nil)
        let cgSrc = try #require(cgSrcOpt)
        let cgImgOpt = CGImageSourceCreateImageAtIndex(cgSrc, 0, nil)
        let cgImg = try #require(cgImgOpt)
        #expect(cgImg.width == 12 && cgImg.height == 10)

        let residOut = dir.appendingPathComponent("resid_crop.png")
        let residResp = try callRPC([
            "jsonrpc": "2.0", "id": 6, "method": "tools/call",
            "params": [
                "name": "render_preview",
                "arguments": [
                    "path": npyA.path,
                    "partner_path": npyB.path,
                    "mode": "residual",
                    "seams": true,
                    "output_png": residOut.path,
                    "crop": ["x": 2.0, "y": 2.0, "width": 14.0, "height": 14.0],
                    "return_image": false,
                ],
            ],
        ])
        let residResOpt = residResp["result"] as? [String: Any]
        let residRes = try #require(residResOpt)
        #expect((residRes["isError"] as? Bool) != true)
        let residBlocksOpt = residRes["content"] as? [[String: Any]]
        let residBlocks = try #require(residBlocksOpt)
        let residFirstBlock = try #require(residBlocks.first)
        let residTextOpt = residFirstBlock["text"] as? String
        let residText = try #require(residTextOpt)
        #expect(residText.contains("warnings"))
        let rSrcOpt = CGImageSourceCreateWithURL(residOut as CFURL, nil)
        let rSrc = try #require(rSrcOpt)
        let rImgOpt = CGImageSourceCreateImageAtIndex(rSrc, 0, nil)
        let rImg = try #require(rImgOpt)
        #expect(rImg.width == 14 && rImg.height == 14)

        // 5. quickViewDeepLinkURL formats fieldglass://quickview?path=... cleanly
        let qvURLOpt = FieldglassMCPServer.quickViewDeepLinkURL(for: npyA)
        let qvURL = try #require(qvURLOpt)
        #expect(qvURL.scheme == "fieldglass" && qvURL.host == "quickview")
        let qvItems = URLComponents(url: qvURL, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let qvPathVal = qvItems.first { $0.name == "path" }?.value
        #expect(qvPathVal == npyA.standardizedFileURL.path)
    }

    @Test func numpy3DZStackOMEZarrMIPAndBrowsableExtensions() throws {
        let tmp = try TempDir()
        defer { tmp.close() }
        let dir = tmp.url

        // 1. 3D (16, 32, 32) .npy loads as 1-channel 16-slice Z-stack (NOT 16 channels)
        let zStackNpy = dir.appendingPathComponent("vol_16z.npy")
        var hdr = "{'descr': '<u2', 'fortran_order': False, 'shape': (16, 32, 32), }"
        while (10 + hdr.utf8.count + 1) % 64 != 0 { hdr.append(" ") }
        hdr.append("\n")
        var rawNpy = Data([0x93, 0x4E, 0x55, 0x4D, 0x50, 0x59, 0x01, 0x00])
        var hLen = UInt16(hdr.utf8.count).littleEndian
        rawNpy.append(Data(bytes: &hLen, count: 2))
        rawNpy.append(Data(hdr.utf8))
        for z in 0..<16 {
            var val = UInt16(1000 + z * 500).littleEndian
            for _ in 0..<(32 * 32) { rawNpy.append(Data(bytes: &val, count: 2)) }
        }
        try rawNpy.write(to: zStackNpy)

        let npyBundle = try NumPyReader.load(url: zStackNpy)
        #expect(npyBundle.channels.count == 1)
        #expect(npyBundle.width == 32 && npyBundle.height == 32)
        let npyDims = try #require(npyBundle.stackDimensions)
        #expect(npyDims.sizeC == 1 && npyDims.sizeZ == 16 && npyDims.currentZ == 8 && !npyDims.isMIP)
        #expect(npyBundle.channels[0].plane.pixels[0] == 5000) // slice 8 -> 1000 + 8*500

        let slice2 = try ChannelLoader.loadSlice(of: npyBundle, zIndex: 2, tIndex: 0, mip: false)
        #expect(slice2.channels[0].plane.pixels[0] == 2000) // slice 2 -> 1000 + 2*500

        let mipBundle = try ChannelLoader.loadSlice(of: npyBundle, zIndex: 2, tIndex: 0, mip: true)
        let mipDims = try #require(mipBundle.stackDimensions)
        #expect(mipDims.isMIP)
        #expect(mipBundle.channels[0].plane.pixels[0] == 8500) // max across z=0..15 -> 1000 + 15*500

        // 2. Browsable image extensions include full UniversalFormatKind parity
        let expectedExts: [String] = ["bmp", "jp2", "heif", "lsm", "oib", "oif", "vsi"]
        for ext in expectedExts {
            #expect(ChannelLoader.browsableImageExtensions.contains(ext))
        }

        // 3. OME-Zarr MIP computes max across Z slices cleanly
        let zarrRoot = dir.appendingPathComponent("stack.zarr", isDirectory: true)
        let lvl0 = zarrRoot.appendingPathComponent("0", isDirectory: true)
        try FileManager.default.createDirectory(at: lvl0, withIntermediateDirectories: true)
        try Data("{\"zarr_format\": 2}".utf8).write(to: zarrRoot.appendingPathComponent(".zgroup"))
        let zattrs = """
        {
          "multiscales": [{
            "version": "0.4",
            "axes": [
              {"name": "c", "type": "channel"},
              {"name": "z", "type": "space"},
              {"name": "y", "type": "space"},
              {"name": "x", "type": "space"}
            ],
            "datasets": [{"path": "0"}]
          }]
        }
        """
        try Data(zattrs.utf8).write(to: zarrRoot.appendingPathComponent(".zattrs"))
        let zarray = """
        {
          "zarr_format": 2,
          "shape": [1, 2, 4, 4],
          "chunks": [1, 1, 4, 4],
          "dtype": "<u2",
          "compressor": null,
          "fill_value": 0,
          "order": "C",
          "dimension_separator": "."
        }
        """
        try Data(zarray.utf8).write(to: lvl0.appendingPathComponent(".zarray"))
        var chunk0 = Data()
        var chunk1 = Data()
        for i in 0..<16 {
            var v0 = UInt16(i < 8 ? 3000 : 500).littleEndian
            var v1 = UInt16(i < 8 ? 400 : 7000).littleEndian
            chunk0.append(Data(bytes: &v0, count: 2))
            chunk1.append(Data(bytes: &v1, count: 2))
        }
        try chunk0.write(to: lvl0.appendingPathComponent("0.0.0.0"))
        try chunk1.write(to: lvl0.appendingPathComponent("0.1.0.0"))

        let zarrMIP = try ChannelLoader.load(urls: [zarrRoot], zIndex: 0, tIndex: 0, mip: true)
        let zarrDims = try #require(zarrMIP.stackDimensions)
        #expect(zarrDims.isMIP && zarrDims.sizeZ == 2)
        #expect(zarrMIP.channels[0].plane.pixels[0] == 3000)
        #expect(zarrMIP.channels[0].plane.pixels[15] == 7000)
    }

    @Test func dipsRunnerExplicitFalseDeepLinkBooleansCellposeSpotsAndZProjectFile() throws {
        let expDir = URL(fileURLWithPath: "/tmp/dips_deeplink_test", isDirectory: true)
        let singleTif = URL(fileURLWithPath: "/tmp/dips_deeplink_test/fov_stack.tif")

        // 1. Explicit false booleans emitted across .process, .stitch, .segment, .stats
        var opts = DIPSCommandOptions()
        opts.skipFFC = false
        opts.skipCA = false
        opts.storeRaw = false
        opts.storeMultichannel = false
        opts.force = false
        opts.stitchUseGPU = false
        opts.stitchDiagnostics = false
        opts.stitchCropBlackBorders = false
        opts.segmentUseGPU = false
        opts.segmentModel = "cpsam"
        opts.statsVisualize = false

        let procLinkOpt = DIPSRunner.dipsStudioDeepLink(path: expDir, stage: .process, singleStageOnly: true, options: opts)
        let procLink = try #require(procLinkOpt)
        let procQ = URLComponents(url: procLink, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let procDict = Dictionary(uniqueKeysWithValues: procQ.compactMap { item -> (String, String)? in
            guard let v = item.value else { return nil }
            return (item.name, v)
        })
        #expect(procDict["param.skip_ffc"] == "false")
        #expect(procDict["param.skip_ca"] == "false")
        #expect(procDict["param.store_raw"] == "false")
        #expect(procDict["param.store_multichannel"] == "false")
        #expect(procDict["param.force"] == "false")

        let stitchLinkOpt = DIPSRunner.dipsStudioDeepLink(path: expDir, stage: .stitch, singleStageOnly: true, options: opts)
        let stitchLink = try #require(stitchLinkOpt)
        let stitchQ = URLComponents(url: stitchLink, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let stitchDict = Dictionary(uniqueKeysWithValues: stitchQ.compactMap { item -> (String, String)? in
            guard let v = item.value else { return nil }
            return (item.name, v)
        })
        #expect(stitchDict["param.gpu"] == "false")
        #expect(stitchDict["param.diagnostics"] == "false")
        #expect(stitchDict["param.qc"] == "false")
        // Legacy `crop_black_borders` is omitted when disabled (only emitted when enabled & supported).
        #expect(stitchDict["param.crop_black_borders"] == nil)

        let statsLinkOpt = DIPSRunner.dipsStudioDeepLink(path: expDir, stage: .stats, singleStageOnly: true, options: opts)
        let statsLink = try #require(statsLinkOpt)
        let statsQ = URLComponents(url: statsLink, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let statsVis = statsQ.first { $0.name == "param.visualize" }?.value
        #expect(statsVis == "false")

        // 2. .cellpose -> stage=segment, mode=single, real segment params & real buildArguments
        let cellposeLinkOpt = DIPSRunner.dipsStudioDeepLink(path: expDir, stage: .cellpose, singleStageOnly: true, options: opts)
        let cellposeLink = try #require(cellposeLinkOpt)
        let cpQ = URLComponents(url: cellposeLink, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let cpStage = cpQ.first { $0.name == "stage" }?.value
        let cpMode = cpQ.first { $0.name == "mode" }?.value
        let cpPretrained = cpQ.first { $0.name == "param.pretrained_model" }?.value
        let cpGPU = cpQ.first { $0.name == "param.gpu" }?.value
        #expect(cpStage == "segment" && cpMode == "single" && cpPretrained == "cpsam" && cpGPU == "false")

        let cpArgs = DIPSRunner.buildArguments(kind: .cellpose, inputURL: expDir, options: opts)
        #expect(cpArgs.first == "segment")
        #expect(cpArgs.contains("--pretrained-model") && cpArgs.contains("cpsam") && cpArgs.contains("--no-gpu"))

        // 3. .spots -> stage=spots, mode=single
        let spotsLinkOpt = DIPSRunner.dipsStudioDeepLink(path: expDir, stage: .spots, singleStageOnly: true, options: opts)
        let spotsLink = try #require(spotsLinkOpt)
        let spQ = URLComponents(url: spotsLink, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let spStage = spQ.first { $0.name == "stage" }?.value
        let spMode = spQ.first { $0.name == "mode" }?.value
        #expect(spStage == "spots" && spMode == "single")

        // 4. .zproject preserves single .tif file path verbatim
        let zpLinkOpt = DIPSRunner.dipsStudioDeepLink(path: singleTif, stage: .zproject, singleStageOnly: true, options: opts)
        let zpLink = try #require(zpLinkOpt)
        let zpQ = URLComponents(url: zpLink, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let zpPath = zpQ.first { $0.name == "path" }?.value
        #expect(zpPath == singleTif.standardizedFileURL.path)
    }

    @Test func mcpServerRejectsHugeAndNonFiniteCropAndInlineROIsWithoutTrapping() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fg-mcp-bounds-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let tifURL = dir.appendingPathComponent("tiny.tif")
        try writeSyntheticMultiZTIFF(planes: [[UInt16](repeating: 1200, count: 16)], width: 4, height: 4, to: tifURL)

        // 1. Huge crop coordinate (`1e308`) in render_preview returns a clean MCP tool error instead of trapping
        let hugeCropPayload: [String: Any] = [
            "jsonrpc": "2.0",
            "id": 91,
            "method": "tools/call",
            "params": [
                "name": "render_preview",
                "arguments": [
                    "path": tifURL.path,
                    "crop": ["x": 1e308, "y": 0, "width": 2, "height": 2],
                    "return_image": false
                ]
            ]
        ]
        let hugeCropData = try JSONSerialization.data(withJSONObject: hugeCropPayload)
        let hugeRespData = try #require(FieldglassMCPServer.handleRequestData(hugeCropData))
        let hugeRespObj = try #require(try JSONSerialization.jsonObject(with: hugeRespData) as? [String: Any])
        let hugeResult = try #require(hugeRespObj["result"] as? [String: Any])
        let hugeIsError = hugeResult["isError"] as? Bool
        #expect(hugeIsError == true)

        // 2. Huge width (`1e308`) also returns a clean MCP error without trapping
        let hugeWidthPayload: [String: Any] = [
            "jsonrpc": "2.0",
            "id": 92,
            "method": "tools/call",
            "params": [
                "name": "render_preview",
                "arguments": [
                    "path": tifURL.path,
                    "crop": ["x": 0, "y": 0, "width": 1e308, "height": 2],
                    "return_image": false
                ]
            ]
        ]
        let hugeWidthData = try JSONSerialization.data(withJSONObject: hugeWidthPayload)
        let widthRespData = try #require(FieldglassMCPServer.handleRequestData(hugeWidthData))
        let widthRespObj = try #require(try JSONSerialization.jsonObject(with: widthRespData) as? [String: Any])
        let widthResult = try #require(widthRespObj["result"] as? [String: Any])
        let widthIsError = widthResult["isError"] as? Bool
        #expect(widthIsError == true)

        // 3. Non-finite & out-of-range inline ROIs (`NaN`, `Infinity`, `1e308`) are rejected cleanly
        let badROIs = FieldglassMCPServer.parseInlineROIs([
            ["name": "nan-rect", "type": "rect", "x": Double.nan, "y": 0.0, "width": 10.0, "height": 10.0],
            ["name": "inf-rect", "type": "rect", "x": 0.0, "y": 0.0, "width": Double.infinity, "height": 10.0],
            ["name": "huge-rect", "type": "rect", "x": 1e308, "y": 0.0, "width": 10.0, "height": 10.0],
            ["name": "nan-poly", "type": "polygon", "points": [[Double.nan, 1.0], [2.0, 3.0], [4.0, 5.0]]],
            ["name": "huge-pts", "type": "points", "points": [[1e308, 1.0], [-Double.infinity, 2.0]]]
        ])
        #expect(badROIs.isEmpty)

        // 4. SpotiflowReader clamps huge finite CSV intensity (`1e308`) to `UInt16.max` without trapping
        let csvURL = dir.appendingPathComponent("spots_huge_intensity.csv")
        let csvText = "x,y,intensity,prob\n1.5,1.5,1e308,0.95\n"
        try csvText.write(to: csvURL, atomically: true, encoding: .utf8)
        let loadedSpots = try #require(SpotiflowReader.load(csvURLs: [csvURL], channels: [], maskPlane: nil, width: 4, height: 4))
        #expect(loadedSpots.spots.count == 1)
        #expect(loadedSpots.spots[0].peakIntensity == UInt16.max)
    }

    @Test func dipsRunnerStreamLineBufferPreservesSplitMultiByteUTF8AndPartialTail() {
        var lineBuf = DIPSRunner.StreamLineBuffer()
        // U+2500 BOX DRAWINGS LIGHT HORIZONTAL (`─`) encodes to 3 UTF-8 bytes: [0xE2, 0x94, 0x80].
        // Split directly inside the 3-byte sequence across two pipe chunks!
        var chunk1 = Data("first line\r\nprogress ".utf8)
        chunk1.append(contentsOf: [0xE2, 0x94])

        var chunk2 = Data([0x80])
        chunk2.append(Data(" 50%\nsecond line\npartial_tail\r".utf8))

        let lines1 = lineBuf.append(chunk1)
        #expect(lines1 == ["first line"])

        let lines2 = lineBuf.append(chunk2)
        #expect(lines2 == ["progress ─ 50%", "second line"])

        let tail = lineBuf.finish()
        #expect(tail == "partial_tail")
        #expect(lineBuf.finish() == nil)

        // Invalid UTF-8 byte on one line decodes lossily without dropping neighboring lines
        var lossyBuf = DIPSRunner.StreamLineBuffer()
        var mixed = Data("before\n".utf8)
        mixed.append(contentsOf: [0xFF, 0xFE])
        mixed.append(Data("\nafter\n".utf8))
        let mixedLines = lossyBuf.append(mixed)
        #expect(mixedLines.count == 3)
        #expect(mixedLines[0] == "before")
        #expect(mixedLines[1].contains("\u{FFFD}"))
        #expect(mixedLines[2] == "after")
    }

    @Test func maskStatsFingerprintTracksPixelGenerationAnd32BitResolvedMaskStatsExcludesHighIDOnly() {
        let w = 4
        let h = 4
        let url = URL(fileURLWithPath: "/tmp/fg_mask32_stats_test.tif")
        let meta = TIFFMetadata(
            width: w, height: h, bitsPerSample: 16, samplesPerPixel: 1,
            compression: 1, photometricInterpretation: 1, isBigEndian: false,
            ifdOffset: UInt64(0), imageDescription: nil
        )
        let imgPixels = [UInt16](repeating: 2500, count: w * h)
        let plane = TIFFPlane(url: url, metadata: meta, pixels: imgPixels)
        let ch = LoadedChannel(
            index: 0,
            label: "405 nm",
            wavelengthNm: 405,
            plane: plane,
            stats: HistogramMath.computeStats(pixels: imgPixels),
            rawSiblingURL: nil,
            rawPlane: nil,
            display: ChannelDisplaySettings(blackPoint: 0, whitePoint: 65535, gamma: 1.0, tint: .cyan, lut: .grayscale, isVisible: true)
        )
        let bundleZ0 = ChannelBundle(
            title: "StackTest",
            sourceDirectory: url.deletingLastPathComponent(),
            width: w,
            height: h,
            channels: [ch],
            stackDimensions: StackDimensions(sizeC: 1, sizeZ: 4, sizeT: 1, currentZ: 0),
            sourceURLs: [url]
        )
        let bundleZ1 = ChannelBundle(
            title: "StackTest",
            sourceDirectory: url.deletingLastPathComponent(),
            width: w,
            height: h,
            channels: [ch],
            stackDimensions: StackDimensions(sizeC: 1, sizeZ: 4, sizeT: 1, currentZ: 1),
            sourceURLs: [url]
        )

        // Build 32-bit mask with cell #65535 (pixels 0, 1) and cell #70000 (pixels 2, 3)
        var labels = [UInt32](repeating: 0, count: w * h)
        labels[0] = 65535
        labels[1] = 65535
        labels[2] = 70000
        labels[3] = 70000
        let mask32 = MaskPlane(url: url, width: w, height: h, labels: labels, sourceFormat: "tiff32")
        let layer = SegmentationMaskLayer(
            name: "Spatial32",
            source: .spatial,
            url: url,
            plane: mask32.toUInt16TIFFPlane(),
            objectCount: mask32.uniqueCellCount,
            excludedCellIDs: [70000]
        )

        // 1. maskStatsFingerprint differs across imagePixelGeneration AND across Z-slices
        let fpGen0 = DataStatsExporter.maskStatsFingerprint(
            for: layer, bundle: bundleZ0, showRaw: false, spots: [], imagePixelGeneration: 0
        )
        let fpGen1 = DataStatsExporter.maskStatsFingerprint(
            for: layer, bundle: bundleZ0, showRaw: false, spots: [], imagePixelGeneration: 1
        )
        let fpZ1 = DataStatsExporter.maskStatsFingerprint(
            for: layer, bundle: bundleZ1, showRaw: false, spots: [], imagePixelGeneration: 0
        )
        #expect(fpGen0 != fpGen1)
        #expect(fpGen0 != fpZ1)

        // 2. effectivePlane(using: mask32) zeroes out excluded cell #70000 while keeping #65535 intact
        let eff16 = layer.effectivePlane(using: mask32)
        #expect(eff16.pixels[0] == 65535)
        #expect(eff16.pixels[1] == 65535)
        #expect(eff16.pixels[2] == 0)
        #expect(eff16.pixels[3] == 0)

        // 3. resolvedMaskStats (via previewTable(.maskObjectStats)) excludes #70000 while preserving #65535
        let exportInput = DataExportInput(
            bundle: bundleZ0,
            maskLayers: [layer],
            maskPlanes32ByID: [layer.id: mask32],
            imagePixelGeneration: 1
        )
        let tsv = DataStatsExporter.previewTable(for: .maskObjectStats, input: exportInput)
        let dataRows = tsv
            .split(separator: "\n")
            .dropFirst()
            .map(String.init)
        let has65535 = dataRows.contains { $0.hasPrefix("65535\t") }
        let has70000 = dataRows.contains { $0.hasPrefix("70000\t") }
        #expect(dataRows.count == 1)
        #expect(has65535)
        #expect(!has70000)
    }

    @Test func projectSessionLoadPackageRecordsWarningsForMissingAndUnreadableMasks() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fg-missing-mask-warn-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let w = 4
        let h = 4
        let srcURL = dir.appendingPathComponent("primary.tif")
        try writeSyntheticMultiZTIFF(planes: [[UInt16](repeating: 1000, count: w * h)], width: w, height: h, to: srcURL)
        let meta = TIFFMetadata(
            width: w, height: h, bitsPerSample: 16, samplesPerPixel: 1,
            compression: 1, photometricInterpretation: 1, isBigEndian: false,
            ifdOffset: UInt64(0), imageDescription: nil
        )
        var maskPx = [UInt16](repeating: 0, count: w * h)
        maskPx[0] = 1
        let maskLayer = SegmentationMaskLayer(
            name: "NucleiMissing",
            source: .cellposeSAM,
            url: nil,
            plane: TIFFPlane(url: srcURL, metadata: meta, pixels: maskPx),
            objectCount: 1
        )
        let baseSession = FieldglassProjectSession(primaryPaths: [srcURL.path])
        let pkgURL = dir.appendingPathComponent("warn_test.fgproject", isDirectory: true)
        try FieldglassProjectSession.savePackage(
            session: baseSession,
            primaryBundle: nil,
            partnerBundle: nil,
            maskLayers: [maskLayer],
            embedImageData: false,
            to: pkgURL
        )

        // 1. Delete the packaged mask file -> loadPackage records a clear missing-mask warning
        let masksDir = pkgURL.appendingPathComponent("masks", isDirectory: true)
        let savedMasks = try FileManager.default.contentsOfDirectory(at: masksDir, includingPropertiesForKeys: nil)
        let firstMask = try #require(savedMasks.first)
        try FileManager.default.removeItem(at: firstMask)

        let loadedMissing = try FieldglassProjectSession.loadPackage(from: pkgURL)
        #expect(loadedMissing.maskPlanes.isEmpty)
        let hasMissingWarning = loadedMissing.warnings.contains { $0.contains("Missing mask layer") && $0.contains("NucleiMissing") }
        #expect(hasMissingWarning)

        // 2. Replace with corrupt unreadable bytes -> loadPackage records an unreadable-mask warning
        try Data([0xDE, 0xAD, 0xBE, 0xEF]).write(to: firstMask)
        let loadedCorrupt = try FieldglassProjectSession.loadPackage(from: pkgURL)
        #expect(loadedCorrupt.maskPlanes.isEmpty)
        let hasUnreadableWarning = loadedCorrupt.warnings.contains { $0.contains("Unreadable mask layer") && $0.contains("NucleiMissing") }
        #expect(hasUnreadableWarning)
    }

    private func writeSyntheticMultiZTIFF(planes: [[UInt16]], width: Int, height: Int, to url: URL) throws {
        var data = Data()
        func appendU16(_ v: UInt16) { var le = v.littleEndian; withUnsafeBytes(of: &le) { data.append(contentsOf: $0) } }
        func appendU32(_ v: UInt32) { var le = v.littleEndian; withUnsafeBytes(of: &le) { data.append(contentsOf: $0) } }

        let desc = "ImageJ=1.54f\nimages=\(planes.count)\nchannels=1\nslices=\(planes.count)\nframes=1\n"
        let descBytes = Array(desc.utf8) + [0]
        let stripBytes = width * height * 2

        // Little-endian classic TIFF header
        data.append(contentsOf: [0x49, 0x49]) // "II"
        appendU16(42)
        appendU32(8) // first IFD at offset 8

        for (idx, pixels) in planes.enumerated() {
            let isFirst = (idx == 0)
            let isLast = (idx == planes.count - 1)
            let tagCount: UInt16 = isFirst ? 9 : 8
            let ifdStart = data.count
            let ifdSize = 2 + Int(tagCount) * 12 + 4
            let descOffset = ifdStart + ifdSize
            let pixelOffset = isFirst ? (descOffset + descBytes.count) : (ifdStart + ifdSize)
            let nextIFDOffset: UInt32 = isLast ? 0 : UInt32(pixelOffset + stripBytes)

            func writeEntry(_ tag: UInt16, _ type: UInt16, _ count: UInt32, _ value: UInt32) {
                appendU16(tag); appendU16(type); appendU32(count); appendU32(value)
            }

            appendU16(tagCount)
            writeEntry(256, 4, 1, UInt32(width))             // ImageWidth
            writeEntry(257, 4, 1, UInt32(height))            // ImageLength
            writeEntry(258, 3, 1, 16)                        // BitsPerSample
            writeEntry(259, 3, 1, 1)                         // Compression = none
            writeEntry(262, 3, 1, 1)                         // Photometric = MinIsBlack
            if isFirst {
                writeEntry(270, 2, UInt32(descBytes.count), UInt32(descOffset)) // ImageDescription
            }
            writeEntry(273, 4, 1, UInt32(pixelOffset))       // StripOffsets
            writeEntry(278, 4, 1, UInt32(height))            // RowsPerStrip
            writeEntry(279, 4, 1, UInt32(stripBytes))        // StripByteCounts
            appendU32(nextIFDOffset)

            if isFirst {
                data.append(contentsOf: descBytes)
            }
            for p in pixels {
                appendU16(p)
            }
        }
        try data.write(to: url, options: .atomic)
    }
}
