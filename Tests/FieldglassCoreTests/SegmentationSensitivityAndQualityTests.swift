import Foundation
import Testing
@testable import FieldglassCore

@Suite("Segmentation Sensitivity & Scientific Quality Auditor")
struct SegmentationSensitivityAndQualityTests {

    private func makeMask(width: Int, height: Int, labels: [UInt32], name: String = "mask.tif") -> MaskPlane {
        MaskPlane(
            url: URL(fileURLWithPath: "/tmp/\(name)"),
            width: width,
            height: height,
            labels: labels,
            sourceFormat: "tiff32"
        )
    }

    private func paintRect(_ labels: inout [UInt32], width: Int, xs: ClosedRange<Int>, ys: ClosedRange<Int>, id: UInt32) {
        for y in ys {
            for x in xs {
                labels[y * width + x] = id
            }
        }
    }

    @Test("SegmentationSensitivityEngine detects matched, split, merged, unmatched, exact boundary shift, spot reassignment, and class changes")
    func segmentationSensitivityFullMatrix() throws {
        let w = 80, h = 60
        var labelsA = [UInt32](repeating: 0, count: w * h)
        var labelsB = [UInt32](repeating: 0, count: w * h)

        // Cell A #1 (10x10 at x=4..13, y=4..13) -> matched to B #101 shifted right by +2 px (x=6..15, y=4..13).
        paintRect(&labelsA, width: w, xs: 4...13, ys: 4...13, id: 1)
        paintRect(&labelsB, width: w, xs: 6...15, ys: 4...13, id: 101)

        // Cell A #2 (12x10 at x=24..35, y=4..13) -> SPLIT in B into #201 (x=24..29) and #202 (x=30..35).
        paintRect(&labelsA, width: w, xs: 24...35, ys: 4...13, id: 2)
        paintRect(&labelsB, width: w, xs: 24...29, ys: 4...13, id: 201)
        paintRect(&labelsB, width: w, xs: 30...35, ys: 4...13, id: 202)

        // Cells A #3 & #4 (x=44..49 & x=50..55, y=4..13) -> MERGED in B into single cell #301 (x=44..55).
        paintRect(&labelsA, width: w, xs: 44...49, ys: 4...13, id: 3)
        paintRect(&labelsA, width: w, xs: 50...55, ys: 4...13, id: 4)
        paintRect(&labelsB, width: w, xs: 44...55, ys: 4...13, id: 301)

        // Cell A #5 (x=4..11, y=30..37) -> ONLY IN A (unmatched in B).
        paintRect(&labelsA, width: w, xs: 4...11, ys: 30...37, id: 5)

        // Cell B #401 (x=62..69, y=30..37) -> ONLY IN B (unmatched in A).
        paintRect(&labelsB, width: w, xs: 62...69, ys: 30...37, id: 401)

        // Spots:
        //  - Spot 1 inside Cell A #1 & B #101 overlap (x=8, y=8) -> UNCHANGED (canonical ID 1 == 1)
        //  - Spot 2 inside Cell A #1 only (x=4, y=8, outside shifted B #101) -> LOST (1 -> 0)
        //  - Spot 3 inside Cell A #2's right half (x=33, y=8) -> SWAPPED (split half #202 gets new canonical ID != 2!)
        //  - Spot 4 inside B #401 only (x=65, y=33) -> GAINED (0 -> new B ID)
        let spots: [SpotiflowSpot] = [
            SpotiflowSpot(id: 1, xPx: 8.0, yPx: 8.0, probability: 0.95, channelLabel: "637 nm"),
            SpotiflowSpot(id: 2, xPx: 4.0, yPx: 8.0, probability: 0.92, channelLabel: "637 nm"),
            SpotiflowSpot(id: 3, xPx: 33.0, yPx: 8.0, probability: 0.90, channelLabel: "637 nm"),
            SpotiflowSpot(id: 4, xPx: 65.0, yPx: 33.0, probability: 0.88, channelLabel: "637 nm"),
        ]

        // Classes: matched Cell A #1 is Class 1 in A and Class 2 in B -> 1 changed class!
        let classesA: [UInt32: Int] = [1: 1]
        let classesB: [UInt32: Int] = [101: 2]

        let report = SegmentationSensitivityEngine.compare(
            maskA: makeMask(width: w, height: h, labels: labelsA, name: "a.tif"),
            maskB: makeMask(width: w, height: h, labels: labelsB, name: "b.tif"),
            layerAName: "DIPS",
            layerBName: "CellposeSAM",
            spots: spots,
            classesA: classesA,
            classesB: classesB,
            physicalSizeXUm: 0.25,
            physicalSizeYUm: 0.25,
            minIoU: 0.15
        )

        #expect(report.totalCellsA == 5)
        #expect(report.totalCellsB == 5)
        #expect(report.matchedCount == 1)
        #expect(report.matchedIDsA == [1])
        #expect(report.splitCount == 1)
        #expect(report.splitIDsA == [2])
        #expect(report.mergedCount == 2)
        #expect(report.mergedIDsA == [3, 4])
        #expect(report.unmatchedACount == 1)
        #expect(report.unmatchedIDsA == [5])
        #expect(report.unmatchedBCount == 1)
        #expect(report.unmatchedIDsB == [401])
        #expect(report.matchedCount + report.splitCount + report.mergedCount + report.unmatchedACount == report.totalCellsA)
        #expect(abs((report.matchedPercentA + report.splitPercentA + report.mergedPercentA + report.unmatchedPercentA) - 100.0) < 1e-9)

        // Boundary displacement for matched Cell #1 (shifted +2 px horizontally, 0.25 um/px) must be positive & <= 2 px!
        let row1 = try #require(report.rows.first(where: { $0.id == 1 }))
        let dispPx = try #require(row1.boundaryDisplacementPx)
        let dispUm = try #require(row1.boundaryDisplacementUm)
        #expect(dispPx > 0.1 && dispPx <= 2.0)
        #expect(abs(dispUm - dispPx * 0.25) < 1e-4)

        // Spot reassignment: 4 spots assigned in either mask; Spot 1 stable, Spots 2/3/4 reassigned!
        #expect(report.assignedSpotCount == 4)
        #expect(report.reassignedSpotCount == 3)
        #expect(report.lostSpotCount == 1)
        #expect(report.gainedSpotCount == 1)
        #expect(report.swappedCellSpotCount == 1)
        #expect(report.spotAffectedCellIDsA.contains(1))
        #expect(report.spotAffectedCellIDsA.contains(2))

        // Class stability: 1/1 matched labeled cell changed class (100%)
        #expect(report.comparedClassCount == 1)
        #expect(report.changedClassCount == 1)
        #expect(report.changedClassCellIDsA == [1])

        // Formatted TSV includes calibration, spots, and class columns
        let tsv = SegmentationSensitivityEngine.formatTable(report, classNames: [1: "Resting", 2: "Mitotic"])
        #expect(tsv.contains("Boundary_Disp_um"))
        #expect(tsv.contains("Reassigned_Spots"))
        #expect(tsv.contains("Class_Changed"))
        #expect(tsv.contains("Resting\tMitotic\t1"))
    }

    @Test("ScientificQualityAuditor flags every real scientific caveat and stays empty on clean calibrated data")
    func scientificQualityAuditorFlagsAndCleanState() {
        let clean = ScientificQualityAuditor.audit(ScientificQualityAuditInput())
        #expect(clean.isEmpty)

        let dirty = ScientificQualityAuditor.audit(ScientificQualityAuditInput(
            hasValidCalibration: false,
            overviewDownsampleFactor: 2,
            originalWidth: 20_000,
            originalHeight: 20_000,
            saturatedChannels: [("488 nm", 1.25)],
            legacyUnverifiedMaskNames: ["Legacy Nuclei"],
            partialOverlapPartnerROICount: 2,
            zeroOverlapPartnerROICount: 1,
            registrationMedianResidualPx: 4.2,
            isDepthColorProjectionActive: true,
            isEnhancePreviewActive: true,
            isMaskStatsStale: true,
            unassignedBatchFOVCount: 3
        ))
        let ids = Set(dirty.map(\.id))
        #expect(ids.contains("depth-color-projection"))
        #expect(ids.contains("legacy-unverified-labels"))
        #expect(ids.contains("downsampled-overview"))
        #expect(ids.contains("channel-saturation"))
        #expect(ids.contains("partner-roi-overlap"))
        #expect(ids.contains("registration-residual"))
        #expect(ids.contains("stale-mask-stats"))
        #expect(ids.contains("missing-calibration"))
        #expect(ids.contains("enhance-preview-active"))
        #expect(ids.contains("batch-unassigned-fovs"))

        let prov = MeasurementProvenanceSummary(
            kindBadge: "CELL",
            title: "Cell #42",
            subtitle: "Nuclei · FOV1.tif",
            rows: [
                .init(label: "Calibration", value: "0.1200 µm/px"),
                .init(label: "Classification", value: "Mitotic · Manual ground truth"),
            ]
        )
        let text = prov.formattedClipboardReport
        #expect(text.contains("[CELL] Cell #42"))
        #expect(text.contains("Calibration: 0.1200 µm/px"))
        #expect(text.contains("Classification: Mitotic · Manual ground truth"))
    }

    @Test("Exclusive topology partition sums strictly to totalCellsA and stays pairwise disjoint")
    func exclusiveTopologyPartitionSumsToTotalCellsA() {
        let w = 64, h = 48
        var labelsA = [UInt32](repeating: 0, count: w * h)
        var labelsB = [UInt32](repeating: 0, count: w * h)

        // Cell 1: clean 1:1 match
        paintRect(&labelsA, width: w, xs: 2...11, ys: 2...11, id: 1)
        paintRect(&labelsB, width: w, xs: 2...11, ys: 2...11, id: 10)

        // Cell 2: split into B #20 and #21
        paintRect(&labelsA, width: w, xs: 16...27, ys: 2...11, id: 2)
        paintRect(&labelsB, width: w, xs: 16...21, ys: 2...11, id: 20)
        paintRect(&labelsB, width: w, xs: 22...27, ys: 2...11, id: 21)

        // Cells 3 & 4: merged into B #30
        paintRect(&labelsA, width: w, xs: 32...37, ys: 2...11, id: 3)
        paintRect(&labelsA, width: w, xs: 38...43, ys: 2...11, id: 4)
        paintRect(&labelsB, width: w, xs: 32...43, ys: 2...11, id: 30)

        // Cell 5: only in A
        paintRect(&labelsA, width: w, xs: 2...11, ys: 24...33, id: 5)

        // Complex Cell 6 & 7: Cell 6 overlaps B #60 & #61 (split), while B #61 also overlaps Cell 7 (merge)
        paintRect(&labelsA, width: w, xs: 20...31, ys: 24...33, id: 6)
        paintRect(&labelsA, width: w, xs: 32...37, ys: 24...33, id: 7)
        paintRect(&labelsB, width: w, xs: 20...25, ys: 24...33, id: 60)
        paintRect(&labelsB, width: w, xs: 26...37, ys: 24...33, id: 61)

        let report = SegmentationSensitivityEngine.compare(
            maskA: makeMask(width: w, height: h, labels: labelsA, name: "partA.tif"),
            maskB: makeMask(width: w, height: h, labels: labelsB, name: "partB.tif"),
            layerAName: "Mask A",
            layerBName: "Mask B"
        )

        #expect(report.totalCellsA == 7)
        #expect(report.matchedCount + report.splitCount + report.mergedCount + report.unmatchedACount == report.totalCellsA)
        #expect(abs((report.matchedPercentA + report.splitPercentA + report.mergedPercentA + report.unmatchedPercentA) - 100.0) < 1e-9)

        // Pairwise disjointness & exact alignment with `report.rows`
        #expect(report.matchedIDsA.isDisjoint(with: report.splitIDsA))
        #expect(report.matchedIDsA.isDisjoint(with: report.mergedIDsA))
        #expect(report.matchedIDsA.isDisjoint(with: report.unmatchedIDsA))
        #expect(report.splitIDsA.isDisjoint(with: report.mergedIDsA))
        #expect(report.splitIDsA.isDisjoint(with: report.unmatchedIDsA))
        #expect(report.mergedIDsA.isDisjoint(with: report.unmatchedIDsA))

        #expect(report.matchedIDsA == Set(report.rows.filter { $0.status == .matched }.map(\.id)))
        #expect(report.splitIDsA == Set(report.rows.filter { $0.status == .split }.map(\.id)))
        #expect(report.mergedIDsA == Set(report.rows.filter { $0.status == .merged }.map(\.id)))
        #expect(report.unmatchedIDsA == Set(report.rows.filter { $0.status == .onlyInA }.map(\.id)))
    }

    @Test("Huge finite spot coordinates do not crash SegmentationSensitivityEngine or MaskStatsEngine")
    func hugeFiniteSpotCoordinateDoesNotCrash() throws {
        let w = 24, h = 24
        var labelsA = [UInt32](repeating: 0, count: w * h)
        var labelsB = [UInt32](repeating: 0, count: w * h)
        paintRect(&labelsA, width: w, xs: 4...12, ys: 4...12, id: 1)
        paintRect(&labelsB, width: w, xs: 4...12, ys: 4...12, id: 1)

        let extremeSpots: [SpotiflowSpot] = [
            SpotiflowSpot(id: 1, xPx: 8.0, yPx: 8.0, probability: 0.95, channelLabel: "488 nm"),
            SpotiflowSpot(id: 2, xPx: 1e30, yPx: 8.0, probability: 0.95, channelLabel: "488 nm"),
            SpotiflowSpot(id: 3, xPx: 8.0, yPx: -1e30, probability: 0.95, channelLabel: "488 nm"),
            SpotiflowSpot(id: 4, xPx: Double.greatestFiniteMagnitude, yPx: Double.greatestFiniteMagnitude, probability: 0.95, channelLabel: "488 nm"),
            SpotiflowSpot(id: 5, xPx: Double(w) - 0.5, yPx: 8.0, probability: 0.95, channelLabel: "488 nm"),
            SpotiflowSpot(id: 6, xPx: .nan, yPx: .infinity, probability: 0.95, channelLabel: "488 nm"),
        ]

        let report = SegmentationSensitivityEngine.compare(
            maskA: makeMask(width: w, height: h, labels: labelsA, name: "a.tif"),
            maskB: makeMask(width: w, height: h, labels: labelsB, name: "b.tif"),
            layerAName: "A",
            layerBName: "B",
            spots: extremeSpots
        )
        #expect(report.totalSpotsEvaluated == 1)
        #expect(report.assignedSpotCount == 1)
        #expect(report.reassignedSpotCount == 0)

        // Verify MaskStatsEngine.extract also guards against finite huge spot coordinates
        let tmpURL = URL(fileURLWithPath: "/tmp/fieldglass_huge_spot_test.tif")
        let imgMeta = TIFFMetadata(width: w, height: h, bitsPerSample: 16, samplesPerPixel: 1, compression: 1, photometricInterpretation: 1, isBigEndian: false, ifdOffset: 0, imageDescription: nil)
        let imgPixels = [UInt16](repeating: 500, count: w * h)
        let imgPlane = TIFFPlane(url: tmpURL, metadata: imgMeta, pixels: imgPixels)
        let ch = LoadedChannel(
            id: UUID(), index: 0, label: "488 nm", wavelengthNm: 488,
            plane: imgPlane, stats: HistogramMath.computeStats(pixels: imgPixels),
            rawSiblingURL: nil, rawPlane: nil,
            display: ChannelDisplaySettings(blackPoint: 0, whitePoint: 1000, gamma: 1.0, tint: .green, lut: .tint, isVisible: true)
        )
        let bundle = ChannelBundle(title: "HugeSpotTest", sourceDirectory: tmpURL.deletingLastPathComponent(), width: w, height: h, channels: [ch])
        let mask16 = TIFFPlane(url: tmpURL, metadata: imgMeta, pixels: labelsA.map { UInt16($0) })
        let stats = MaskStatsEngine.extract(maskPlane: mask16, layerName: "Cells", bundle: bundle, spots: extremeSpots)
        let cell1 = try #require(stats.objects.first(where: { $0.id == 1 }))
        #expect(cell1.spotCount == 1)
    }

    @Test("Filtered formatTable exports only the provided rows in exact order with comparison metadata")
    func filteredAndOrderedFormatTableExport() throws {
        let w = 40, h = 20
        var labelsA = [UInt32](repeating: 0, count: w * h)
        var labelsB = [UInt32](repeating: 0, count: w * h)

        paintRect(&labelsA, width: w, xs: 2...7, ys: 2...9, id: 1)
        paintRect(&labelsB, width: w, xs: 2...7, ys: 2...9, id: 1)
        paintRect(&labelsA, width: w, xs: 12...19, ys: 2...9, id: 2)
        paintRect(&labelsB, width: w, xs: 12...15, ys: 2...9, id: 20)
        paintRect(&labelsB, width: w, xs: 16...19, ys: 2...9, id: 21)
        paintRect(&labelsA, width: w, xs: 24...29, ys: 2...9, id: 3)

        let report = SegmentationSensitivityEngine.compare(
            maskA: makeMask(width: w, height: h, labels: labelsA, name: "a.tif"),
            maskB: makeMask(width: w, height: h, labels: labelsB, name: "b.tif"),
            layerAName: "DIPS Nuclei",
            layerBName: "CellposeSAM",
            minIoU: 0.30
        )

        // Export only rows #3 and #2 in reverse order (3 before 2), excluding matched row #1
        let row3 = try #require(report.rows.first(where: { $0.id == 3 }))
        let row2 = try #require(report.rows.first(where: { $0.id == 2 }))
        let orderedSubset = [row3, row2]
        let csv = SegmentationSensitivityEngine.formatTable(
            report,
            delimiter: ",",
            rowsOverride: orderedSubset,
            activeFilterLabel: "Discrepant"
        )
        let lines = csv.split(separator: "\n").map(String.init)
        #expect(lines.count == 3)
        #expect(lines[0].contains("Layer_A,Layer_B,Min_IoU,Filter"))
        #expect(lines[1].hasPrefix("3,Only in A,"))
        #expect(lines[1].hasSuffix(",DIPS Nuclei,CellposeSAM,0.30,Discrepant"))
        #expect(lines[2].hasPrefix("2,Split,"))
        #expect(lines[2].hasSuffix(",DIPS Nuclei,CellposeSAM,0.30,Discrepant"))
    }

    @Test("RGB8 standard color images do not trigger fluorescence sensor saturation warning")
    func rgb8ImageSuppressesFluorescenceSaturationWarning() throws {
        let rgbWarnings = ScientificQualityAuditor.audit(ScientificQualityAuditInput(
            isStandardRGB: true,
            saturatedChannels: [("Red", 18.5), ("Green", 18.5), ("Blue", 18.5)]
        ))
        #expect(!rgbWarnings.contains(where: { $0.id == "channel-saturation" }))

        let fluorWarnings = ScientificQualityAuditor.audit(ScientificQualityAuditInput(
            isStandardRGB: false,
            saturatedChannels: [("488 nm", 2.4)]
        ))
        let sat = try #require(fluorWarnings.first(where: { $0.id == "channel-saturation" }))
        #expect(sat.detail.contains("stored maximum"))
        #expect(!sat.detail.contains("sensor ceiling"))
    }

    @Test("SegmentationSensitivityEngine aborts early when cancellation predicate is signaled")
    func cancellationAbortsEarly() {
        let w = 32, h = 32
        var labelsA = [UInt32](repeating: 0, count: w * h)
        paintRect(&labelsA, width: w, xs: 4...12, ys: 4...12, id: 1)
        let mask = makeMask(width: w, height: h, labels: labelsA, name: "cancel.tif")

        let aborted = SegmentationSensitivityEngine.compare(
            maskA: mask,
            maskB: mask,
            layerAName: "A",
            layerBName: "B",
            shouldCancel: { true }
        )
        #expect(aborted.rows.isEmpty)
        #expect(aborted.totalCellsA == 0)
    }

    @Test("P95 boundary displacement accurately captures rigid +4 px shift on a 10x10 rectangle")
    func boundaryDisplacementP95CapturesRigidShift() throws {
        let w = 40, h = 30
        var labelsA = [UInt32](repeating: 0, count: w * h)
        var labelsB = [UInt32](repeating: 0, count: w * h)

        // 10x10 rectangle in Mask A shifted rigidly +4 px right in Mask B (6x10 overlap -> IoU = 60/140 ≈ 0.43)
        paintRect(&labelsA, width: w, xs: 4...13, ys: 6...15, id: 1)
        paintRect(&labelsB, width: w, xs: 8...17, ys: 6...15, id: 101)

        let report = SegmentationSensitivityEngine.compare(
            maskA: makeMask(width: w, height: h, labels: labelsA, name: "shiftA.tif"),
            maskB: makeMask(width: w, height: h, labels: labelsB, name: "shiftB.tif"),
            layerAName: "Mask A",
            layerBName: "Mask B",
            physicalSizeXUm: 0.25,
            physicalSizeYUm: 0.25,
            minIoU: 0.15
        )

        #expect(report.matchedCount == 1)
        #expect(report.restrictedBoundsApplied == false)

        let row1 = try #require(report.rows.first(where: { $0.id == 1 }))
        let meanPx = try #require(row1.boundaryDisplacementPx)
        let p95Px = try #require(row1.boundaryDisplacementP95Px)
        let p95Um = try #require(row1.boundaryDisplacementP95Um)
        let reportP95Px = try #require(report.medianBoundaryDisplacementP95Px)
        let reportP95Um = try #require(report.medianBoundaryDisplacementP95Um)

        #expect(p95Px > meanPx)
        #expect(abs(meanPx - 2.0) <= 0.5)
        #expect(abs(p95Px - 4.0) <= 0.5)
        #expect(abs(p95Um - p95Px * 0.25) < 1e-4)
        #expect(abs(reportP95Px - p95Px) < 1e-6)
        #expect(abs(reportP95Um - p95Um) < 1e-6)

        let tsv = SegmentationSensitivityEngine.formatTable(report)
        #expect(tsv.contains("Boundary_P95_px"))
        #expect(tsv.contains("Boundary_P95_um"))
        #expect(tsv.contains("4.000"))
        #expect(tsv.contains("1.0000"))
    }

    @Test("restrictToActiveBoundsOfB scopes full-image Mask A to ROI-scoped Mask B and eliminates out-of-ROI A-only inflation")
    func restrictToActiveBoundsOfBDropsOutOfROIAOnlyCells() {
        let w = 80, h = 40
        var labelsA = [UInt32](repeating: 0, count: w * h)
        var labelsB = [UInt32](repeating: 0, count: w * h)

        // Full-image Mask A with 3 cells: #1 (left), #2 (center ROI), #3 (right)
        paintRect(&labelsA, width: w, xs: 4...13, ys: 6...15, id: 1)
        paintRect(&labelsA, width: w, xs: 34...43, ys: 14...23, id: 2)
        paintRect(&labelsA, width: w, xs: 64...73, ys: 24...33, id: 3)

        // ROI-scoped Mask B with 1 cell matching #2
        paintRect(&labelsB, width: w, xs: 34...43, ys: 14...23, id: 102)

        let maskA = makeMask(width: w, height: h, labels: labelsA, name: "fullA.tif")
        let maskB = makeMask(width: w, height: h, labels: labelsB, name: "roiB.tif")

        let unrestricted = SegmentationSensitivityEngine.compare(
            maskA: maskA,
            maskB: maskB,
            layerAName: "Full A",
            layerBName: "ROI B",
            restrictToActiveBoundsOfB: false
        )
        #expect(unrestricted.restrictedBoundsApplied == false)
        #expect(unrestricted.totalCellsA == 3)
        #expect(unrestricted.matchedCount == 1)
        #expect(unrestricted.unmatchedACount == 2)
        #expect(unrestricted.unmatchedIDsA == [1, 3])

        let restricted = SegmentationSensitivityEngine.compare(
            maskA: maskA,
            maskB: maskB,
            layerAName: "Full A",
            layerBName: "ROI B",
            restrictToActiveBoundsOfB: true
        )
        #expect(restricted.restrictedBoundsApplied == true)
        #expect(restricted.totalCellsA == 1)
        #expect(restricted.matchedCount == 1)
        #expect(restricted.matchedIDsA == [2])
        #expect(restricted.unmatchedACount == 0)
        #expect(restricted.unmatchedIDsA.isEmpty)
        #expect(restricted.rows.count == 1)

        let explicitRect = SegmentationSensitivityEngine.compare(
            maskA: maskA,
            maskB: maskB,
            layerAName: "Full A",
            layerBName: "ROI B",
            restrictRect: (minX: 30, minY: 10, maxX: 50, maxY: 28)
        )
        #expect(explicitRect.restrictedBoundsApplied == true)
        #expect(explicitRect.totalCellsA == 1)
        #expect(explicitRect.matchedCount == 1)
        #expect(explicitRect.unmatchedACount == 0)
    }
}
