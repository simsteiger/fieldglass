import CoreGraphics
import Foundation
import Testing
@testable import FieldglassCore

@Suite("Interactive Cell Phenotyping & Border Filter Tests")
struct CellPhenotypeAndBorderTests {

    // Deterministic SplitMix64 PRNG matching FieldglassCore's reproducible test style.
    private struct DeterministicRNG {
        private var state: UInt64

        init(seed: UInt64) {
            self.state = seed
        }

        mutating func nextUInt64() -> UInt64 {
            state &+= 0x9E3779B97F4A7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return z ^ (z >> 31)
        }

        mutating func nextInt(upperBound: Int) -> Int {
            guard upperBound > 1 else { return 0 }
            return Int(nextUInt64() % UInt64(upperBound))
        }

        mutating func nextUnitDouble() -> Double {
            Double(nextUInt64() >> 11) * (1.0 / 9007199254740992.0)
        }

        mutating func nextSigned(_ amplitude: Double) -> Double {
            (nextUnitDouble() * 2.0 - 1.0) * amplitude
        }
    }

    private func makeSyntheticCell(
        id: UInt32,
        areaPx: Double,
        circularity: Double,
        aspectRatio: Double,
        mean405: Double,
        std405: Double,
        mean637: Double,
        std637: Double,
        spots637: Int
    ) -> MaskObjectStat {
        let clampedArea = max(10, Int(areaPx.rounded()))
        let areaD = Double(clampedArea)
        let clampedCirc = min(0.99, max(0.05, circularity))
        let clampedAspect = max(1.0, aspectRatio)
        let perimeter = sqrt(4.0 * Double.pi * areaD / clampedCirc)
        let bboxHeight = max(2.0, sqrt(areaD / clampedAspect))
        let bboxWidth = bboxHeight * clampedAspect
        let cx = Double(id % 16) * 40.0 + 20.0
        let cy = Double(id / 16) * 40.0 + 20.0

        let ch405 = MaskObjectChannelStat(
            channelIndex: 0,
            channelLabel: "405 nm",
            mean: mean405,
            stdDev: std405,
            median: mean405 * 0.98,
            minValue: UInt16(clamping: Int(max(0.0, mean405 - 2.0 * std405))),
            maxValue: UInt16(clamping: Int(mean405 + 2.0 * std405)),
            intDen: areaD * mean405,
            rawIntDen: areaD * mean405,
            spotCount: 0
        )
        let ch637 = MaskObjectChannelStat(
            channelIndex: 1,
            channelLabel: "637 nm",
            mean: mean637,
            stdDev: std637,
            median: mean637 * 0.97,
            minValue: UInt16(clamping: Int(max(0.0, mean637 - 2.0 * std637))),
            maxValue: UInt16(clamping: Int(mean637 + 2.0 * std637)),
            intDen: areaD * mean637,
            rawIntDen: areaD * mean637,
            spotCount: spots637
        )

        return MaskObjectStat(
            id: id,
            layerName: "Nuclei",
            roiName: nil,
            areaPx: clampedArea,
            areaUm2: nil,
            centroidX: cx,
            centroidY: cy,
            bbox: CGRect(x: cx - bboxWidth * 0.5, y: cy - bboxHeight * 0.5, width: bboxWidth, height: bboxHeight),
            perimeterPx: perimeter,
            circularity: clampedCirc,
            spotCount: spots637,
            channels: [ch405, ch637]
        )
    }

    private func makeSingleChannelBundle(
        width: Int,
        height: Int,
        pixels: [UInt16],
        label: String = "488 nm",
        wavelengthNm: Int? = 488
    ) -> ChannelBundle {
        let url = URL(fileURLWithPath: "/tmp/fieldglass_border_test_\(width)x\(height).tif")
        let meta = TIFFMetadata(
            width: width,
            height: height,
            bitsPerSample: 16,
            samplesPerPixel: 1,
            compression: 1,
            photometricInterpretation: 1,
            isBigEndian: false,
            ifdOffset: UInt64(0),
            imageDescription: nil
        )
        let plane = TIFFPlane(url: url, metadata: meta, pixels: pixels)
        let channel = LoadedChannel(
            index: 0,
            label: label,
            wavelengthNm: wavelengthNm,
            plane: plane,
            stats: HistogramMath.computeStats(pixels: pixels),
            rawSiblingURL: nil,
            rawPlane: nil,
            display: ChannelDisplaySettings(
                blackPoint: 0,
                whitePoint: 65535,
                tint: .green,
                lut: .grayscale
            )
        )
        return ChannelBundle(
            title: "Synthetic_\(width)x\(height)",
            sourceDirectory: url.deletingLastPathComponent(),
            width: width,
            height: height,
            channels: [channel]
        )
    }

    private func makeMaskPlane(width: Int, height: Int, labels: [UInt16]) -> TIFFPlane {
        let url = URL(fileURLWithPath: "/tmp/fieldglass_border_mask_\(width)x\(height).tif")
        let meta = TIFFMetadata(
            width: width,
            height: height,
            bitsPerSample: 16,
            samplesPerPixel: 1,
            compression: 1,
            photometricInterpretation: 1,
            isBigEndian: false,
            ifdOffset: UInt64(0),
            imageDescription: nil
        )
        return TIFFPlane(url: url, metadata: meta, pixels: labels)
    }

    @Test("Random Forest separates three clear phenotypes from 15 labels and ranks boundary cells uncertain")
    func randomForestPhenotypeClassifierSeparatesThreePopulationsAndRanksBoundaryUncertain() throws {
        var rng = DeterministicRNG(seed: 0xC311500000000042)
        var objects: [MaskObjectStat] = []
        objects.reserveCapacity(122)
        var groundTruth: [UInt32: Int] = [:]

        // Class 1 ("Resting"): 40 cells — large area (~300 px), round (~0.88), moderate 405 nm (~1200), low 637 nm (~300), 1–3 spots
        for i in 1...40 {
            let id = UInt32(i)
            objects.append(makeSyntheticCell(
                id: id,
                areaPx: 300.0 + rng.nextSigned(28.0),
                circularity: 0.88 + rng.nextSigned(0.04),
                aspectRatio: 1.08 + rng.nextSigned(0.07),
                mean405: 1200.0 + rng.nextSigned(110.0),
                std405: 140.0 + rng.nextSigned(20.0),
                mean637: 300.0 + rng.nextSigned(40.0),
                std637: 45.0 + rng.nextSigned(10.0),
                spots637: 1 + rng.nextInt(upperBound: 3)
            ))
            groundTruth[id] = 1
        }

        // Class 2 ("Mitotic"): 40 cells — smaller area (~110 px), high 405 nm (~4800), high 637 nm (~2600), 12–18 spots
        for i in 41...80 {
            let id = UInt32(i)
            objects.append(makeSyntheticCell(
                id: id,
                areaPx: 110.0 + rng.nextSigned(15.0),
                circularity: 0.80 + rng.nextSigned(0.05),
                aspectRatio: 1.12 + rng.nextSigned(0.10),
                mean405: 4800.0 + rng.nextSigned(280.0),
                std405: 560.0 + rng.nextSigned(55.0),
                mean637: 2600.0 + rng.nextSigned(220.0),
                std637: 360.0 + rng.nextSigned(40.0),
                spots637: 12 + rng.nextInt(upperBound: 7)
            ))
            groundTruth[id] = 2
        }

        // Class 3 ("Artifact"): 40 cells — irregular (~0.28), elongated bbox (~3.5), dim 405 nm (~180), 0 spots
        for i in 81...120 {
            let id = UInt32(i)
            objects.append(makeSyntheticCell(
                id: id,
                areaPx: 160.0 + rng.nextSigned(28.0),
                circularity: 0.28 + rng.nextSigned(0.04),
                aspectRatio: 3.50 + rng.nextSigned(0.35),
                mean405: 180.0 + rng.nextSigned(30.0),
                std405: 30.0 + rng.nextSigned(8.0),
                mean637: 120.0 + rng.nextSigned(25.0),
                std637: 24.0 + rng.nextSigned(6.0),
                spots637: 0
            ))
            groundTruth[id] = 3
        }

        // 2 intentionally ambiguous boundary cells halfway between Resting (Class 1) and Mitotic (Class 2)
        let boundaryID1: UInt32 = 121
        let boundaryID2: UInt32 = 122
        objects.append(makeSyntheticCell(
            id: boundaryID1,
            areaPx: 215.0,
            circularity: 0.85,
            aspectRatio: 1.09,
            mean405: 2550.0,
            std405: 290.0,
            mean637: 1850.0,
            std637: 260.0,
            spots637: 10
        ))
        objects.append(makeSyntheticCell(
            id: boundaryID2,
            areaPx: 165.0,
            circularity: 0.82,
            aspectRatio: 1.11,
            mean405: 3450.0,
            std405: 410.0,
            mean637: 1050.0,
            std637: 140.0,
            spots637: 5
        ))

        let summary = MaskStatsSummary(
            layerName: "Nuclei",
            scopeLabel: "Full Image",
            objectCount: objects.count,
            totalAreaPx: objects.reduce(0) { $0 + $1.areaPx },
            totalAreaUm2: nil,
            objects: objects,
            channelLabels: ["405 nm", "637 nm"],
            elapsedMs: 1.0
        )

        // Supply ONLY 15 manual labels (5 per class — realistic 10–20 cell interactive workflow)
        var manualLabels: [UInt32: Int] = [:]
        for k in 1...5 {
            manualLabels[UInt32(k)] = 1
            manualLabels[UInt32(40 + k)] = 2
            manualLabels[UInt32(80 + k)] = 3
        }

        let result = try CellPhenotypeClassifier.trainAndPredict(
            summary: summary,
            manualLabels: manualLabels
        )

        #expect(result.trainingCount == 15)
        #expect(result.trainedClasses == [1, 2, 3])
        #expect(result.predictionsByCellID.count == 107)
        #expect(result.uncertainCellOrder.count == 107)

        // 1. Accuracy on the 105 clear unlabeled cells must be >= 0.95
        let clearUnlabeledIDs = groundTruth.keys.filter { manualLabels[$0] == nil }.sorted()
        #expect(clearUnlabeledIDs.count == 105)
        var correctCount = 0
        var clearUncertainties: [Double] = []
        clearUncertainties.reserveCapacity(clearUnlabeledIDs.count)

        for id in clearUnlabeledIDs {
            let pred = try #require(result.predictionsByCellID[id])
            if pred.predictedClass == groundTruth[id] {
                correctCount += 1
            }
            clearUncertainties.append(pred.uncertainty)
        }
        let clearAccuracy = Double(correctCount) / Double(clearUnlabeledIDs.count)
        #expect(clearAccuracy >= 0.95)

        // 2. Out-of-bag accuracy must be non-nil and >= 0.80
        let oob = try #require(result.oobAccuracy)
        #expect(oob >= 0.80)

        // 3. Top driving features must be non-empty and normalized importances sum to <= 1.001
        #expect(!result.topFeatures.isEmpty)
        let importanceSum = result.topFeatures.reduce(0.0) { $0 + $1.importance }
        #expect(importanceSum > 0.0)
        #expect(importanceSum <= 1.001)

        // 4. Both ambiguous boundary cells have strictly higher uncertainty than the median clear cell
        //    and appear near the front of `uncertainCellOrder` (top 15)
        clearUncertainties.sort()
        let medianClearUncertainty = clearUncertainties[clearUncertainties.count / 2]

        let boundaryPred1 = try #require(result.predictionsByCellID[boundaryID1])
        let boundaryPred2 = try #require(result.predictionsByCellID[boundaryID2])
        #expect(boundaryPred1.uncertainty > medianClearUncertainty)
        #expect(boundaryPred2.uncertainty > medianClearUncertainty)

        let rank1 = try #require(result.uncertainCellOrder.firstIndex(of: boundaryID1))
        let rank2 = try #require(result.uncertainCellOrder.firstIndex(of: boundaryID2))
        #expect(rank1 < 15)
        #expect(rank2 < 15)

        // 5. Determinism: running a second time with identical inputs yields bit-for-bit identical predictions
        let repeatResult = try CellPhenotypeClassifier.trainAndPredict(
            summary: summary,
            manualLabels: manualLabels
        )
        #expect(repeatResult.predictionsByCellID == result.predictionsByCellID)
        #expect(repeatResult.uncertainCellOrder == result.uncertainCellOrder)
        #expect(repeatResult.oobAccuracy == result.oobAccuracy)
        #expect(repeatResult.topFeatures == result.topFeatures)
        #expect(repeatResult.trainingCount == result.trainingCount)
        #expect(repeatResult.trainedClasses == result.trainedClasses)
    }

    @Test("Phenotype classifier validates minimum classes, examples per class, and unlabeled cells")
    func phenotypeClassifierValidatesMinimumTrainingExamples() {
        let objects: [MaskObjectStat] = [
            makeSyntheticCell(id: 1, areaPx: 300, circularity: 0.88, aspectRatio: 1.05, mean405: 1200, std405: 120, mean637: 300, std637: 40, spots637: 2),
            makeSyntheticCell(id: 2, areaPx: 290, circularity: 0.86, aspectRatio: 1.08, mean405: 1250, std405: 130, mean637: 320, std637: 45, spots637: 1),
            makeSyntheticCell(id: 3, areaPx: 110, circularity: 0.81, aspectRatio: 1.12, mean405: 4800, std405: 500, mean637: 2600, std637: 350, spots637: 15),
            makeSyntheticCell(id: 4, areaPx: 115, circularity: 0.79, aspectRatio: 1.10, mean405: 4700, std405: 520, mean637: 2500, std637: 330, spots637: 14),
            makeSyntheticCell(id: 5, areaPx: 305, circularity: 0.89, aspectRatio: 1.04, mean405: 1180, std405: 115, mean637: 290, std637: 38, spots637: 2),
            makeSyntheticCell(id: 6, areaPx: 108, circularity: 0.82, aspectRatio: 1.15, mean405: 4900, std405: 540, mean637: 2650, std637: 370, spots637: 16),
        ]
        let summary = MaskStatsSummary(
            layerName: "Nuclei",
            scopeLabel: "Full Image",
            objectCount: objects.count,
            totalAreaPx: objects.reduce(0) { $0 + $1.areaPx },
            totalAreaUm2: nil,
            objects: objects,
            channelLabels: ["405 nm", "637 nm"],
            elapsedMs: 0.5
        )

        #expect(throws: CellPhenotypeClassifierError.insufficientClasses(found: 0)) {
            _ = try CellPhenotypeClassifier.trainAndPredict(summary: summary, manualLabels: [:])
        }

        #expect(throws: CellPhenotypeClassifierError.insufficientClasses(found: 1)) {
            _ = try CellPhenotypeClassifier.trainAndPredict(summary: summary, manualLabels: [1: 1, 2: 1])
        }

        #expect(throws: CellPhenotypeClassifierError.insufficientExamplesPerClass(classID: 2, count: 1)) {
            _ = try CellPhenotypeClassifier.trainAndPredict(summary: summary, manualLabels: [1: 1, 2: 1, 3: 2])
        }

        #expect(throws: CellPhenotypeClassifierError.noUnlabeledObjects) {
            _ = try CellPhenotypeClassifier.trainAndPredict(
                summary: summary,
                manualLabels: [1: 1, 2: 1, 3: 2, 4: 2, 5: 1, 6: 2]
            )
        }
    }

    @Test("MaskStatsEngine flags all four image borders accurately and emits prediction columns only when predictions exist")
    func maskStatsEngineFlagsBorderTouchingObjectsAndFormatsPredictionColumns() throws {
        let width = 32
        let height = 32
        var imagePixels = [UInt16](repeating: 200, count: width * height)
        var maskLabels = [UInt16](repeating: 0, count: width * height)

        func paintRect(label: UInt16, intensity: UInt16, xs: ClosedRange<Int>, ys: ClosedRange<Int>) {
            for y in ys {
                for x in xs {
                    let idx = y * width + x
                    maskLabels[idx] = label
                    imagePixels[idx] = intensity
                }
            }
        }

        // Cell 1 touching left edge (x == 0)
        paintRect(label: 1, intensity: 1000, xs: 0...2, ys: 12...16)
        // Cell 2 touching top edge (y == 0)
        paintRect(label: 2, intensity: 1200, xs: 13...17, ys: 0...2)
        // Cell 3 touching right edge (x == 31)
        paintRect(label: 3, intensity: 1400, xs: 29...31, ys: 12...16)
        // Cell 4 touching bottom edge (y == 31)
        paintRect(label: 4, intensity: 1600, xs: 13...17, ys: 29...31)
        // Cell 5 strictly interior (12...18, 12...18)
        paintRect(label: 5, intensity: 2000, xs: 12...18, ys: 12...18)

        let bundle = makeSingleChannelBundle(width: width, height: height, pixels: imagePixels)
        let maskPlane = makeMaskPlane(width: width, height: height, labels: maskLabels)

        let plainSummary = MaskStatsEngine.extract(
            maskPlane: maskPlane,
            layerName: "Nuclei",
            bundle: bundle
        )

        #expect(plainSummary.objectCount == 5)
        let byID = Dictionary(uniqueKeysWithValues: plainSummary.objects.map { ($0.id, $0) })
        #expect(byID[1]?.touchesBorder == true)
        #expect(byID[2]?.touchesBorder == true)
        #expect(byID[3]?.touchesBorder == true)
        #expect(byID[4]?.touchesBorder == true)
        #expect(byID[5]?.touchesBorder == false)
        #expect(byID[5]?.areaPx == 49)

        // 1. Plain table (no cell classes, no predictions): omit class_source & class_confidence
        let plainTable = MaskStatsEngine.formatTable(plainSummary)
        let plainHeader = try #require(plainTable.split(separator: "\n").first)
            .split(separator: "\t", omittingEmptySubsequences: false)
            .map(String.init)
        #expect(!plainHeader.contains("cell_class"))
        #expect(!plainHeader.contains("class_source"))
        #expect(!plainHeader.contains("class_confidence"))

        // 2. Manual-only class labels (no predictions): include cell_class, omit class_source & class_confidence
        let manualSummary = MaskStatsEngine.extract(
            maskPlane: maskPlane,
            layerName: "Nuclei",
            bundle: bundle,
            cellClasses: [1: 1, 5: 2],
            counterClassNames: [1: "Resting", 2: "Mitotic"]
        )
        let manualTable = MaskStatsEngine.formatTable(manualSummary)
        let manualHeader = try #require(manualTable.split(separator: "\n").first)
            .split(separator: "\t", omittingEmptySubsequences: false)
            .map(String.init)
        #expect(manualHeader.contains("cell_class"))
        #expect(!manualHeader.contains("class_source"))
        #expect(!manualHeader.contains("class_confidence"))

        // 3. Summary containing predicted objects alongside manual & unclassified objects:
        //    must include class_source and class_confidence with accurate per-row values
        let annotatedObjects: [MaskObjectStat] = plainSummary.objects.map { obj in
            switch obj.id {
            case 1:
                return MaskObjectStat(
                    id: obj.id,
                    layerName: obj.layerName,
                    roiName: obj.roiName,
                    areaPx: obj.areaPx,
                    areaUm2: obj.areaUm2,
                    centroidX: obj.centroidX,
                    centroidY: obj.centroidY,
                    bbox: obj.bbox,
                    perimeterPx: obj.perimeterPx,
                    circularity: obj.circularity,
                    spotCount: obj.spotCount,
                    channels: obj.channels,
                    isFlagged: obj.isFlagged,
                    perimeterUm: obj.perimeterUm,
                    cellClass: "Resting",
                    touchesBorder: obj.touchesBorder,
                    isPredictedClass: false,
                    cellClassConfidence: nil
                )
            case 5:
                return MaskObjectStat(
                    id: obj.id,
                    layerName: obj.layerName,
                    roiName: obj.roiName,
                    areaPx: obj.areaPx,
                    areaUm2: obj.areaUm2,
                    centroidX: obj.centroidX,
                    centroidY: obj.centroidY,
                    bbox: obj.bbox,
                    perimeterPx: obj.perimeterPx,
                    circularity: obj.circularity,
                    spotCount: obj.spotCount,
                    channels: obj.channels,
                    isFlagged: obj.isFlagged,
                    perimeterUm: obj.perimeterUm,
                    cellClass: "Mitotic",
                    touchesBorder: obj.touchesBorder,
                    isPredictedClass: true,
                    cellClassConfidence: 0.920
                )
            default:
                return obj
            }
        }
        let predictedSummary = MaskStatsSummary(
            layerName: plainSummary.layerName,
            scopeLabel: plainSummary.scopeLabel,
            objectCount: annotatedObjects.count,
            totalAreaPx: plainSummary.totalAreaPx,
            totalAreaUm2: plainSummary.totalAreaUm2,
            objects: annotatedObjects,
            channelLabels: plainSummary.channelLabels,
            elapsedMs: plainSummary.elapsedMs
        )

        let predictedTable = MaskStatsEngine.formatTable(predictedSummary)
        let lines = predictedTable.split(separator: "\n", omittingEmptySubsequences: true)
        #expect(lines.count == 6)

        let predHeader = lines[0].split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
        let classCol = try #require(predHeader.firstIndex(of: "cell_class"))
        let sourceCol = try #require(predHeader.firstIndex(of: "class_source"))
        let confCol = try #require(predHeader.firstIndex(of: "class_confidence"))

        var rowsByID: [String: [String]] = [:]
        for line in lines.dropFirst() {
            let cols = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            #expect(cols.count == predHeader.count)
            rowsByID[cols[0]] = cols
        }

        let row1 = try #require(rowsByID["1"])
        #expect(row1[classCol] == "Resting")
        #expect(row1[sourceCol] == "manual")
        #expect(row1[confCol] == "1.000")

        let row2 = try #require(rowsByID["2"])
        #expect(row2[classCol] == "")
        #expect(row2[sourceCol] == "")
        #expect(row2[confCol] == "")

        let row5 = try #require(rowsByID["5"])
        #expect(row5[classCol] == "Mitotic")
        #expect(row5[sourceCol] == "predicted")
        #expect(row5[confCol] == "0.920")
    }

    @Test("MaskStatsEngine detects cells touching ROI boundaries and detached stitch 0-pad wedges")
    func maskStatsDetectsROIAndStitchZeroPadBorders() {
        let w = 40, h = 40
        // Camera baseline 250 everywhere EXCEPT a 1-px stitch 0-pad strip on the left (40/1600 = 2.5% < 5%).
        var imgPixels = [UInt16](repeating: 250, count: w * h)
        for y in 0..<h {
            imgPixels[y * w + 0] = 0
        }
        // Cell 1 sits at x=1..<6 (minX=1, NOT x=0, yet directly touches stitch 0-pad at x=0!)
        // Cell 2 is cut by an interior ROI box (10..<30, 10..<30) at x=10
        // Cell 3 sits cleanly inside both image and ROI at (18..<24, 18..<24)
        var maskPixels = [UInt16](repeating: 0, count: w * h)
        for y in 15..<21 {
            for x in 1..<6 { maskPixels[y * w + x] = 1 }
        }
        for y in 15..<21 {
            for x in 9..<14 { maskPixels[y * w + x] = 2 }
        }
        for y in 18..<24 {
            for x in 18..<24 { maskPixels[y * w + x] = 3 }
        }

        let tmpURL = URL(fileURLWithPath: "/tmp/fieldglass_stitch_border_test.tif")
        let imgMeta = TIFFMetadata(width: w, height: h, bitsPerSample: 16, samplesPerPixel: 1, compression: 1, photometricInterpretation: 1, isBigEndian: false, ifdOffset: 0, imageDescription: nil)
        let imgPlane = TIFFPlane(url: tmpURL, metadata: imgMeta, pixels: imgPixels)
        let ch = LoadedChannel(
            id: UUID(), index: 0, label: "488 nm", wavelengthNm: 488,
            plane: imgPlane, stats: HistogramMath.computeStats(pixels: imgPixels),
            rawSiblingURL: nil, rawPlane: nil,
            display: ChannelDisplaySettings(blackPoint: 0, whitePoint: 1000, gamma: 1.0, tint: .green, lut: .tint, isVisible: true)
        )
        #expect(ch.stats.minValue == 0 && ch.stats.median > 32)
        let bundle = ChannelBundle(title: "StitchPadTest", sourceDirectory: tmpURL.deletingLastPathComponent(), width: w, height: h, channels: [ch])
        let maskPlane = TIFFPlane(url: tmpURL, metadata: imgMeta, pixels: maskPixels)

        // 1. Full image: Cell 1 touches stitch 0-pad -> touchesBorder == true; Cells 2 & 3 -> false.
        let fullSummary = MaskStatsEngine.extract(maskPlane: maskPlane, layerName: "Nuclei", bundle: bundle)
        let fullByID = Dictionary(uniqueKeysWithValues: fullSummary.objects.map { ($0.id, $0) })
        #expect(fullByID[1]?.touchesBorder == true)
        #expect(fullByID[2]?.touchesBorder == false)
        #expect(fullByID[3]?.touchesBorder == false)

        // 2. Scoped to ROI (10..<30, 10..<30): Cell 2 touches ROI left border -> touchesBorder == true; Cell 3 -> false.
        let roi = ImageJROI.rectangle(name: "ROI-1", rect: CGRect(x: 10, y: 10, width: 20, height: 20))
        let roiSummary = MaskStatsEngine.extract(maskPlane: maskPlane, layerName: "Nuclei", bundle: bundle, scopeROIs: [roi], scopeLabel: "ROI-1")
        let roiByID = Dictionary(uniqueKeysWithValues: roiSummary.objects.map { ($0.id, $0) })
        #expect(roiByID[2]?.touchesBorder == true)
        #expect(roiByID[3]?.touchesBorder == false)
    }

    @Test("Saved project records and DataStatsExporter preserve manual vs predicted label provenance and confidences")
    func savedProjectAndDataStatsPreserveManualVsPredictedProvenance() throws {
        let width = 40
        let height = 20
        var imagePixels = [UInt16](repeating: 250, count: width * height)
        var maskLabels = [UInt16](repeating: 0, count: width * height)

        // Paint 10 interior 3x3 objects (IDs 1...10) cleanly inside the 40x20 image.
        for idx in 0..<10 {
            let label = UInt16(idx + 1)
            let col = idx % 5
            let row = idx / 5
            let x0 = 2 + col * 7
            let y0 = 2 + row * 9
            let intensity = UInt16(1000 + idx * 200)
            for y in y0..<(y0 + 3) {
                for x in x0..<(x0 + 3) {
                    let p = y * width + x
                    maskLabels[p] = label
                    imagePixels[p] = intensity
                }
            }
        }

        let bundle = makeSingleChannelBundle(width: width, height: height, pixels: imagePixels)
        let maskPlane = makeMaskPlane(width: width, height: height, labels: maskLabels)

        let classNames: [Int: String] = [1: "Resting", 2: "Mitotic", 3: "Artifact"]
        let cellClasses: [UInt32: Int] = [
            1: 1, 2: 1, 3: 2, 4: 2,          // 4 manual labels
            5: 1, 6: 2, 7: 3, 8: 1, 9: 2, 10: 3 // 6 predicted labels
        ]
        let predictedIDs: Set<UInt32> = [5, 6, 7, 8, 9, 10]
        let predictedConfidences: [UInt32: Double] = [
            5: 0.912,
            6: 0.875,
            7: 0.734,
            8: 0.961,
            9: 0.642,
            10: 0.805
        ]

        let layer = SegmentationMaskLayer(
            name: "Nuclei",
            source: .cellposeSAM,
            plane: maskPlane,
            objectCount: 10,
            cellClasses: cellClasses,
            predictedCellIDs: predictedIDs,
            predictedCellConfidences: predictedConfidences
        )

        // 1. Verify manualCellClasses contains strictly 1...4 and NEVER 5...10.
        #expect(layer.manualCellClasses.count == 4)
        #expect(Set(layer.manualCellClasses.keys) == Set<UInt32>([1, 2, 3, 4]))
        #expect(layer.manualCellClasses == [1: 1, 2: 1, 3: 2, 4: 2])
        for predID in UInt32(5)...UInt32(10) {
            #expect(layer.manualCellClasses[predID] == nil)
        }

        // 2. Encode & decode SavedMaskLayerRecord (JSON round-trip matching .fgproject persistence).
        let record = SavedMaskLayerRecord(
            name: layer.name,
            source: layer.source,
            relativePath: "masks/01_nuclei_mask.tif",
            objectCount: layer.objectCount,
            isVisible: layer.isVisible,
            colorARGB: layer.colorARGB,
            layerID: layer.id,
            cellClasses: layer.cellClasses,
            predictedCellIDs: layer.predictedCellIDs.sorted(),
            predictedCellConfidences: layer.predictedCellConfidences
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let encodedData = try encoder.encode(record)
        let decoded = try JSONDecoder().decode(SavedMaskLayerRecord.self, from: encodedData)

        #expect(decoded == record)
        #expect(decoded.cellClasses == cellClasses)
        #expect(decoded.predictedCellIDs == [5, 6, 7, 8, 9, 10])
        #expect(decoded.predictedCellConfidences == predictedConfidences)

        // Reconstruct reloaded layer after Save -> Quit -> Reopen and confirm 4 remain manual & 6 remain predicted.
        let reloadedLayer = SegmentationMaskLayer(
            id: decoded.layerID ?? UUID(),
            name: decoded.name,
            source: decoded.source,
            plane: maskPlane,
            objectCount: decoded.objectCount,
            isVisible: decoded.isVisible,
            colorARGB: decoded.colorARGB,
            cellClasses: decoded.cellClasses ?? [:],
            predictedCellIDs: Set(decoded.predictedCellIDs ?? []),
            predictedCellConfidences: decoded.predictedCellConfidences ?? [:]
        )
        #expect(reloadedLayer.manualCellClasses.count == 4)
        #expect(Set(reloadedLayer.manualCellClasses.keys) == Set<UInt32>([1, 2, 3, 4]))
        #expect(reloadedLayer.predictedCellIDs == predictedIDs)
        #expect(reloadedLayer.predictedCellConfidences == predictedConfidences)

        // 3. Verify legacy SavedMaskLayerRecord JSON without predictedCellIDs decodes cleanly with nil.
        let legacyJSON = #"""
        {
          "name": "LegacyNuclei",
          "source": "DIPS",
          "objectCount": 4,
          "isVisible": true,
          "colorARGB": 4281652121,
          "cellClasses": { "1": 1, "2": 2 }
        }
        """#
        let legacyDecoded = try JSONDecoder().decode(SavedMaskLayerRecord.self, from: Data(legacyJSON.utf8))
        #expect(legacyDecoded.name == "LegacyNuclei")
        #expect(legacyDecoded.cellClasses == [1: 1, 2: 2])
        #expect(legacyDecoded.predictedCellIDs == nil)
        #expect(legacyDecoded.predictedCellConfidences == nil)

        // 4. Verify MaskStatsEngine.extract preserves provenance and exact stored confidences.
        let summary = MaskStatsEngine.extract(
            maskPlane: reloadedLayer.plane,
            layerName: reloadedLayer.name,
            bundle: bundle,
            cellClasses: reloadedLayer.cellClasses,
            counterClassNames: classNames,
            predictedCellIDs: reloadedLayer.predictedCellIDs,
            predictedCellConfidences: reloadedLayer.predictedCellConfidences
        )
        #expect(summary.objectCount == 10)
        let byID = Dictionary(uniqueKeysWithValues: summary.objects.map { ($0.id, $0) })
        for id in UInt32(1)...UInt32(4) {
            let obj = try #require(byID[id])
            #expect(obj.isPredictedClass == false)
            #expect(obj.cellClassConfidence == nil)
            #expect(obj.cellClass == classNames[cellClasses[id]!])
        }
        for id in UInt32(5)...UInt32(10) {
            let obj = try #require(byID[id])
            #expect(obj.isPredictedClass == true)
            #expect(obj.cellClassConfidence == predictedConfidences[id])
            #expect(obj.cellClass == classNames[cellClasses[id]!])
        }

        // 5. Verify DataStatsExporter.formatDataset(.maskObjectStats, ...) emits exact class_source & class_confidence.
        let exportInput = DataExportInput(
            bundle: bundle,
            maskLayers: [reloadedLayer],
            counterClassNames: classNames
        )
        let exportSelection = DataExportSelection(includedKinds: [.maskObjectStats])
        let csv = try #require(DataStatsExporter.formatDataset(
            kind: .maskObjectStats,
            input: exportInput,
            selection: exportSelection,
            delimiter: ","
        ))
        let lines = csv.split(separator: "\n", omittingEmptySubsequences: true)
        #expect(lines.count == 11)
        let header = lines[0].split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        let idCol = try #require(header.firstIndex(of: "Object_ID"))
        let classCol = try #require(header.firstIndex(of: "cell_class"))
        let sourceCol = try #require(header.firstIndex(of: "class_source"))
        let confCol = try #require(header.firstIndex(of: "class_confidence"))

        var rowsByID: [UInt32: [String]] = [:]
        for line in lines.dropFirst() {
            let cols = line.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
            #expect(cols.count == header.count)
            let objID = try #require(UInt32(cols[idCol]))
            rowsByID[objID] = cols
        }
        #expect(rowsByID.count == 10)

        for id in UInt32(1)...UInt32(4) {
            let cols = try #require(rowsByID[id])
            #expect(cols[classCol] == classNames[cellClasses[id]!])
            #expect(cols[sourceCol] == "manual")
            #expect(cols[confCol] == "1.000")
        }
        for id in UInt32(5)...UInt32(10) {
            let cols = try #require(rowsByID[id])
            #expect(cols[classCol] == classNames[cellClasses[id]!])
            #expect(cols[sourceCol] == "predicted")
            #expect(cols[confCol] == String(format: "%.3f", predictedConfidences[id]!))
        }
    }

    @Test("Trained cell phenotype model saves/loads .fgclassifier.json, generalizes to reordered-channel FOV, and guards incompatible features")
    func trainedCellPhenotypeModelSavesLoadsAndAppliesToNewFOVWithIncompatibleGuard() throws {
        // Helper to build cells with identical morphology across classes so the model relies primarily
        // on fluorescence channels (405 nm, 637 nm) and spot counts — exercising channel-order remapping
        // on unseen FOVs and strict incompatibleFeatures rejection when those channels are absent.
        func makeFluorescenceCell(
            id: UInt32,
            rng: inout DeterministicRNG,
            mean405: Double,
            std405: Double,
            mean637: Double,
            std637: Double,
            spots637: Int,
            swapChannelOrder: Bool = false,
            label405: String = "405 nm",
            label637: String = "637 nm"
        ) -> MaskObjectStat {
            let areaPx = max(20, Int((220.0 + rng.nextSigned(25.0)).rounded()))
            let areaD = Double(areaPx)
            let circ = min(0.98, max(0.5, 0.85 + rng.nextSigned(0.04)))
            let aspect = max(1.0, 1.12 + rng.nextSigned(0.08))
            let perimeter = sqrt(4.0 * Double.pi * areaD / circ)
            let bboxH = max(2.0, sqrt(areaD / aspect))
            let bboxW = bboxH * aspect
            let cx = Double(id % 20) * 32.0 + 16.0
            let cy = Double(id / 20) * 32.0 + 16.0

            let ch405 = MaskObjectChannelStat(
                channelIndex: swapChannelOrder ? 1 : 0,
                channelLabel: label405,
                mean: mean405,
                stdDev: std405,
                median: mean405 * 0.98,
                minValue: UInt16(clamping: Int(max(0.0, mean405 - 2.0 * std405))),
                maxValue: UInt16(clamping: Int(mean405 + 2.0 * std405)),
                intDen: areaD * mean405,
                rawIntDen: areaD * mean405,
                spotCount: 0
            )
            let ch637 = MaskObjectChannelStat(
                channelIndex: swapChannelOrder ? 0 : 1,
                channelLabel: label637,
                mean: mean637,
                stdDev: std637,
                median: mean637 * 0.97,
                minValue: UInt16(clamping: Int(max(0.0, mean637 - 2.0 * std637))),
                maxValue: UInt16(clamping: Int(mean637 + 2.0 * std637)),
                intDen: areaD * mean637,
                rawIntDen: areaD * mean637,
                spotCount: spots637
            )
            let channels = swapChannelOrder ? [ch637, ch405] : [ch405, ch637]

            return MaskObjectStat(
                id: id,
                layerName: "Nuclei",
                roiName: nil,
                areaPx: areaPx,
                areaUm2: nil,
                centroidX: cx,
                centroidY: cy,
                bbox: CGRect(x: cx - bboxW * 0.5, y: cy - bboxH * 0.5, width: bboxW, height: bboxH),
                perimeterPx: perimeter,
                circularity: circ,
                spotCount: spots637,
                channels: channels
            )
        }

        // 1. Build training FOV summary (60 cells, 20 per class) and train with 24 manual labels (8/class).
        var trainRNG = DeterministicRNG(seed: 0x1A2B3C4D5E6F0001)
        var trainObjects: [MaskObjectStat] = []
        var manualLabels: [UInt32: Int] = [:]
        for i in 1...20 {
            let id = UInt32(i)
            trainObjects.append(makeFluorescenceCell(
                id: id, rng: &trainRNG,
                mean405: 900.0 + trainRNG.nextSigned(80.0), std405: 100.0 + trainRNG.nextSigned(15.0),
                mean637: 280.0 + trainRNG.nextSigned(35.0), std637: 40.0 + trainRNG.nextSigned(8.0),
                spots637: 1 + trainRNG.nextInt(upperBound: 2)
            ))
            if i <= 8 { manualLabels[id] = 1 }
        }
        for i in 21...40 {
            let id = UInt32(i)
            trainObjects.append(makeFluorescenceCell(
                id: id, rng: &trainRNG,
                mean405: 4600.0 + trainRNG.nextSigned(250.0), std405: 520.0 + trainRNG.nextSigned(45.0),
                mean637: 2900.0 + trainRNG.nextSigned(200.0), std637: 360.0 + trainRNG.nextSigned(35.0),
                spots637: 12 + trainRNG.nextInt(upperBound: 6)
            ))
            if i <= 28 { manualLabels[id] = 2 }
        }
        for i in 41...60 {
            let id = UInt32(i)
            trainObjects.append(makeFluorescenceCell(
                id: id, rng: &trainRNG,
                mean405: 180.0 + trainRNG.nextSigned(25.0), std405: 25.0 + trainRNG.nextSigned(6.0),
                mean637: 5800.0 + trainRNG.nextSigned(300.0), std637: 640.0 + trainRNG.nextSigned(50.0),
                spots637: 0
            ))
            if i <= 48 { manualLabels[id] = 3 }
        }

        let trainSummary = MaskStatsSummary(
            layerName: "Nuclei",
            scopeLabel: "FOV-1",
            objectCount: trainObjects.count,
            totalAreaPx: trainObjects.reduce(0) { $0 + $1.areaPx },
            totalAreaUm2: nil,
            objects: trainObjects,
            channelLabels: ["405 nm", "637 nm"],
            elapsedMs: 1.0
        )

        let expectedClassNames: [Int: String] = [1: "Resting", 2: "Mitotic", 3: "Artifact"]
        let model = try CellPhenotypeClassifier.train(
            summary: trainSummary,
            manualLabels: manualLabels,
            classNames: expectedClassNames
        )

        // 2. Save to a temp .fgclassifier.json file and reload cleanly.
        let modelURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("fieldglass_phenotype_test_\(UUID().uuidString).fgclassifier.json")
        defer { try? FileManager.default.removeItem(at: modelURL) }

        try model.save(to: modelURL)
        let loaded = try TrainedCellPhenotypeModel.load(from: modelURL)

        #expect(loaded == model)
        #expect(loaded.classNames == expectedClassNames)

        // 3. Apply loaded model to a brand-new unseen FOV with swapped channel order, renamed labels, and new IDs.
        var unseenRNG = DeterministicRNG(seed: 0x9F8E7D6C5B4A0002)
        var unseenObjects: [MaskObjectStat] = []
        var unseenTruth: [UInt32: Int] = [:]
        for i in 0..<30 {
            let id = UInt32(1001 + i)
            unseenObjects.append(makeFluorescenceCell(
                id: id, rng: &unseenRNG,
                mean405: 900.0 + unseenRNG.nextSigned(90.0), std405: 100.0 + unseenRNG.nextSigned(18.0),
                mean637: 280.0 + unseenRNG.nextSigned(40.0), std637: 40.0 + unseenRNG.nextSigned(10.0),
                spots637: 1 + unseenRNG.nextInt(upperBound: 2),
                swapChannelOrder: true, label405: "DAPI 405nm", label637: "Cy5 637nm"
            ))
            unseenTruth[id] = 1
        }
        for i in 0..<30 {
            let id = UInt32(2001 + i)
            unseenObjects.append(makeFluorescenceCell(
                id: id, rng: &unseenRNG,
                mean405: 4600.0 + unseenRNG.nextSigned(280.0), std405: 520.0 + unseenRNG.nextSigned(50.0),
                mean637: 2900.0 + unseenRNG.nextSigned(220.0), std637: 360.0 + unseenRNG.nextSigned(40.0),
                spots637: 12 + unseenRNG.nextInt(upperBound: 6),
                swapChannelOrder: true, label405: "DAPI 405nm", label637: "Cy5 637nm"
            ))
            unseenTruth[id] = 2
        }
        for i in 0..<30 {
            let id = UInt32(3001 + i)
            unseenObjects.append(makeFluorescenceCell(
                id: id, rng: &unseenRNG,
                mean405: 180.0 + unseenRNG.nextSigned(30.0), std405: 25.0 + unseenRNG.nextSigned(8.0),
                mean637: 5800.0 + unseenRNG.nextSigned(320.0), std637: 640.0 + unseenRNG.nextSigned(55.0),
                spots637: 0,
                swapChannelOrder: true, label405: "DAPI 405nm", label637: "Cy5 637nm"
            ))
            unseenTruth[id] = 3
        }

        let unseenFOVSummary = MaskStatsSummary(
            layerName: "Nuclei",
            scopeLabel: "FOV-2",
            objectCount: unseenObjects.count,
            totalAreaPx: unseenObjects.reduce(0) { $0 + $1.areaPx },
            totalAreaUm2: nil,
            objects: unseenObjects,
            channelLabels: ["Cy5 637nm", "DAPI 405nm"],
            elapsedMs: 1.0
        )

        let unseenResult = try CellPhenotypeClassifier.predict(using: loaded, summary: unseenFOVSummary)
        #expect(unseenResult.predictionsByCellID.count == unseenObjects.count)
        var correct = 0
        for (id, truth) in unseenTruth {
            let pred = try #require(unseenResult.predictionsByCellID[id])
            if pred.predictedClass == truth {
                correct += 1
            }
        }
        let unseenAccuracy = Double(correct) / Double(unseenTruth.count)
        #expect(unseenAccuracy >= 0.95)

        // 4. Apply loaded model to an incompatible summary lacking the trained fluorescence channels & spots ->
        //    must throw CellPhenotypeClassifierError.incompatibleFeatures cleanly.
        let incompatibleObjects: [MaskObjectStat] = (1...6).map { idx in
            let ch561 = MaskObjectChannelStat(
                channelIndex: 0,
                channelLabel: "561 nm",
                mean: 1500.0,
                stdDev: 120.0,
                median: 1480.0,
                minValue: 1200,
                maxValue: 1800,
                intDen: 220.0 * 1500.0,
                rawIntDen: 220.0 * 1500.0,
                spotCount: nil
            )
            return MaskObjectStat(
                id: UInt32(idx),
                layerName: "Nuclei",
                roiName: nil,
                areaPx: 220,
                areaUm2: nil,
                centroidX: Double(idx) * 20.0,
                centroidY: 20.0,
                bbox: CGRect(x: Double(idx) * 20.0 - 7.0, y: 13.0, width: 15.0, height: 15.0),
                perimeterPx: 54.0,
                circularity: 0.86,
                spotCount: nil,
                channels: [ch561]
            )
        }
        let incompatibleSummary = MaskStatsSummary(
            layerName: "Nuclei",
            scopeLabel: "FOV-Incompatible",
            objectCount: incompatibleObjects.count,
            totalAreaPx: incompatibleObjects.reduce(0) { $0 + $1.areaPx },
            totalAreaUm2: nil,
            objects: incompatibleObjects,
            channelLabels: ["561 nm"],
            elapsedMs: 0.5
        )

        do {
            _ = try CellPhenotypeClassifier.predict(using: loaded, summary: incompatibleSummary)
            Issue.record("Expected CellPhenotypeClassifierError.incompatibleFeatures when trained channels are absent")
        } catch let error as CellPhenotypeClassifierError {
            if case .incompatibleFeatures(let missingFeatures) = error {
                #expect(!missingFeatures.isEmpty)
            } else {
                Issue.record("Expected .incompatibleFeatures, got \(error)")
            }
        }

        // 5. Audit ed958f4 High #2: Requiring 100% of decision-tree split features & blocking unrelated markers
        //    at the same wavelength (e.g. CD38 488 nm must NEVER match Ki67 488 nm, and missing CD38 Mean must fail
        //    even when morphology + DAPI match).
        func makeNamedMarkerCell(
            id: UInt32,
            dapi: Double,
            markerVal: Double,
            markerLabel: String,
            includeMarkerChannel: Bool = true
        ) -> MaskObjectStat {
            let areaPx = 220
            let chDAPI = MaskObjectChannelStat(
                channelIndex: 0, channelLabel: "DAPI (405 nm)",
                mean: dapi, stdDev: 50, median: dapi,
                minValue: 200, maxValue: UInt16(clamping: Int(dapi + 200)),
                intDen: Double(areaPx) * dapi, rawIntDen: Double(areaPx) * dapi, spotCount: nil
            )
            var channels = [chDAPI]
            if includeMarkerChannel {
                channels.append(MaskObjectChannelStat(
                    channelIndex: 1, channelLabel: markerLabel,
                    mean: markerVal, stdDev: 60, median: markerVal,
                    minValue: 100, maxValue: UInt16(clamping: Int(markerVal + 200)),
                    intDen: Double(areaPx) * markerVal, rawIntDen: Double(areaPx) * markerVal, spotCount: nil
                ))
            }
            return MaskObjectStat(
                id: id, layerName: "Nuclei", roiName: nil, areaPx: areaPx, areaUm2: nil,
                centroidX: Double(id) * 20, centroidY: 20,
                bbox: CGRect(x: Double(id) * 20 - 7, y: 13, width: 15, height: 15),
                perimeterPx: 54, circularity: 0.86, spotCount: nil, channels: channels
            )
        }

        let cd38Cells: [MaskObjectStat] = (1...20).map { i in
            makeNamedMarkerCell(
                id: UInt32(i),
                dapi: 1000,
                markerVal: i <= 10 ? 250 : 4500,
                markerLabel: "CD38 (488 nm)"
            )
        }
        let cd38Summary = MaskStatsSummary(
            layerName: "Nuclei", scopeLabel: "Train",
            objectCount: cd38Cells.count, totalAreaPx: cd38Cells.count * 220, totalAreaUm2: nil,
            objects: cd38Cells, channelLabels: ["DAPI (405 nm)", "CD38 (488 nm)"], elapsedMs: 1.0
        )
        let cd38Labels: [UInt32: Int] = [1: 1, 2: 1, 3: 1, 4: 1, 11: 2, 12: 2, 13: 2, 14: 2]
        let cd38Model = try CellPhenotypeClassifier.train(
            summary: cd38Summary,
            manualLabels: cd38Labels,
            classNames: [1: "CD38-", 2: "CD38+"]
        )

        // (a) Missing CD38 channel (DAPI + all morphology still match!) MUST fail with incompatibleFeatures.
        let dapiOnlyCells = (1...6).map { i in
            makeNamedMarkerCell(id: UInt32(i), dapi: 1000, markerVal: 0, markerLabel: "", includeMarkerChannel: false)
        }
        let dapiOnlySummary = MaskStatsSummary(
            layerName: "Nuclei", scopeLabel: "DAPI-only",
            objectCount: dapiOnlyCells.count, totalAreaPx: dapiOnlyCells.count * 220, totalAreaUm2: nil,
            objects: dapiOnlyCells, channelLabels: ["DAPI (405 nm)"], elapsedMs: 0.5
        )
        let dapiOnlyReport = CellPhenotypeClassifier.inspectCompatibility(using: cd38Model, summary: dapiOnlySummary)
        #expect(!dapiOnlyReport.isCompatible)
        #expect(dapiOnlyReport.missingRequiredFeatures.contains { $0.contains("CD38") })
        #expect(throws: CellPhenotypeClassifierError.self) {
            _ = try CellPhenotypeClassifier.predict(using: cd38Model, summary: dapiOnlySummary)
        }

        // (b) Different biological marker at the SAME 488 nm wavelength (Ki67 vs CD38) MUST be rejected!
        let ki67Cells = (1...6).map { i in
            makeNamedMarkerCell(id: UInt32(i), dapi: 1000, markerVal: 3000, markerLabel: "Ki67 (488 nm)")
        }
        let ki67Summary = MaskStatsSummary(
            layerName: "Nuclei", scopeLabel: "Ki67-488",
            objectCount: ki67Cells.count, totalAreaPx: ki67Cells.count * 220, totalAreaUm2: nil,
            objects: ki67Cells, channelLabels: ["DAPI (405 nm)", "Ki67 (488 nm)"], elapsedMs: 0.5
        )
        let ki67Report = CellPhenotypeClassifier.inspectCompatibility(using: cd38Model, summary: ki67Summary)
        #expect(!ki67Report.isCompatible)
        #expect(!ki67Report.markerMismatchDetails.isEmpty)
        #expect(throws: CellPhenotypeClassifierError.self) {
            _ = try CellPhenotypeClassifier.predict(using: cd38Model, summary: ki67Summary)
        }

        // (c) Generic wavelength ("405 nm") -> named ("DAPI 405nm") is flagged for UI confirmation & blocked when allowWavelengthFallback == false.
        let genericReport = CellPhenotypeClassifier.inspectCompatibility(using: loaded, summary: unseenFOVSummary, allowWavelengthFallback: true)
        #expect(genericReport.isCompatible)
        #expect(!genericReport.wavelengthFallbackChannels.isEmpty)
        #expect(throws: CellPhenotypeClassifierError.self) {
            _ = try CellPhenotypeClassifier.predict(using: loaded, summary: unseenFOVSummary, allowWavelengthFallback: false)
        }

        // (d) Audit ed958f4 High #3: Class-name conflict detection catches biological mismatch while ignoring defaults.
        let conflicts = CellPhenotypeClassifier.detectClassNameConflicts(
            model: cd38Model,
            localClassNames: [1: "Mitotic", 2: "Negative"],
            defaultClassNames: [1: "Positive", 2: "Negative"]
        )
        #expect(conflicts.count == 1)
        #expect(conflicts[0].classID == 1)
        #expect(conflicts[0].localName == "Mitotic")
        #expect(conflicts[0].modelName == "CD38-")
    }

    @Test("Audit ed958f4 Medium #5 & #6: Isolated interior zero dead pixels never flag border, and legacy project records flag unverified provenance")
    func isolatedInteriorZeroPixelNotBorderAndLegacyRecordFlagsUnverifiedProvenance() throws {
        // 1. 48x48 image with camera offset 250, an outer-edge 0-pad wedge at x=0..4, AND an isolated interior 0 dead pixel
        //    touching healthy interior Cell #2 (24..30, 24..30). Cell #1 touches the exterior 0-pad wedge (x=5..10);
        //    Cell #2 touches ONLY the interior isolated 0 pixel and MUST stay touchesBorder == false!
        let w = 48, h = 48
        var img = [UInt16](repeating: 250, count: w * h)
        for y in 0..<h {
            for x in 0..<5 { img[y * w + x] = 0 }
        }
        // Isolated interior dead pixel immediately adjacent to Cell #2!
        img[26 * w + 23] = 0
        img[26 * w + 26] = 0

        var labels = [UInt16](repeating: 0, count: w * h)
        for y in 18...24 {
            for x in 5...10 { labels[y * w + x] = 1; img[y * w + x] = 1800 }
        }
        for y in 24...30 {
            for x in 24...30 {
                labels[y * w + x] = 2
                if !(x == 26 && y == 26) { img[y * w + x] = 2000 }
            }
        }
        let bundle = makeSingleChannelBundle(width: w, height: h, pixels: img)
        let maskPlane = makeMaskPlane(width: w, height: h, labels: labels)
        let summary = MaskStatsEngine.extract(maskPlane: maskPlane, layerName: "Nuclei", bundle: bundle)
        let byID = Dictionary(uniqueKeysWithValues: summary.objects.map { ($0.id, $0) })
        #expect(byID[1]?.touchesBorder == true)
        #expect(byID[2]?.touchesBorder == false)

        // 2. Legacy SavedMaskLayerRecord JSON (saved before labelProvenanceVersion/predictedCellIDs existed)
        //    must flag hasUnverifiedLegacyCellClasses == true; provenance-stamped record must be false.
        let legacyJSON = Data("""
        {
          "name": "Nuclei",
          "source": "DIPS",
          "objectCount": 10,
          "isVisible": true,
          "colorARGB": 4281652121,
          "cellClasses": {"1": 1, "2": 2}
        }
        """.utf8)
        let decodedLegacy = try JSONDecoder().decode(SavedMaskLayerRecord.self, from: legacyJSON)
        #expect(decodedLegacy.hasUnverifiedLegacyCellClasses == true)

        let stampedRecord = SavedMaskLayerRecord(
            name: "Nuclei",
            source: .dips,
            objectCount: 10,
            cellClasses: [1: 1, 2: 2],
            labelProvenanceVersion: SavedMaskLayerRecord.currentLabelProvenanceVersion
        )
        let stampedData = try JSONEncoder().encode(stampedRecord)
        let decodedStamped = try JSONDecoder().decode(SavedMaskLayerRecord.self, from: stampedData)
        #expect(decodedStamped.hasUnverifiedLegacyCellClasses == false)
    }
}
