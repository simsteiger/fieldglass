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
}
