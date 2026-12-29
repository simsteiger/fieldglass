import Foundation
import Testing
@testable import FieldglassCore

@Suite("BatchQCReplicateHierarchy")
struct BatchQCReplicateTests {

    private func makeChannel(mean: Double, label: String = "GFP 488 nm", wavelengthNm: Int = 488) -> BatchFOVChannelMetrics {
        BatchFOVChannelMetrics(
            channelIndex: 0,
            channelLabel: label,
            wavelengthNm: wavelengthNm,
            mean: mean,
            median: mean,
            p99: mean * 1.5,
            stdDev: 5.0,
            saturatedPercent: 0.0,
            backgroundMode: 10.0,
            estimatedSNR: 12.0,
            focusSharpness: 100.0,
            correctedMean: max(0.0, mean - 10.0)
        )
    }

    private func makeNestedReplicateRecords(
        controlRepMeans: [Double],
        treatedRepMeans: [Double],
        fovsPerReplicate: Int
    ) -> (folderURL: URL, records: [BatchFOVRecord]) {
        let dir = URL(fileURLWithPath: "/tmp/batch_qc_replicate_test", isDirectory: true)
        var records: [BatchFOVRecord] = []

        for (repIdx, repVal) in controlRepMeans.enumerated() {
            let repTag = "Rep\(repIdx + 1)"
            for fovIdx in 0..<fovsPerReplicate {
                let url = dir.appendingPathComponent("Control_\(repTag)_fov\(String(format: "%02d", fovIdx + 1)).tif")
                records.append(BatchFOVRecord(
                    url: url,
                    condition: "Control",
                    replicate: repTag,
                    widthPx: 128,
                    heightPx: 128,
                    physicalSizeXUm: 0.1,
                    channels: [makeChannel(mean: repVal)],
                    overallFocusSharpness: 100.0,
                    maxSaturatedPercent: 0.0,
                    qualityFlag: "OK"
                ))
            }
        }

        for (repIdx, repVal) in treatedRepMeans.enumerated() {
            let repTag = "Rep\(repIdx + 1)"
            for fovIdx in 0..<fovsPerReplicate {
                let url = dir.appendingPathComponent("Treated_\(repTag)_fov\(String(format: "%02d", fovIdx + 1)).tif")
                records.append(BatchFOVRecord(
                    url: url,
                    condition: "Treated",
                    replicate: repTag,
                    widthPx: 128,
                    heightPx: 128,
                    physicalSizeXUm: 0.1,
                    channels: [makeChannel(mean: repVal)],
                    overallFocusSharpness: 100.0,
                    maxSaturatedPercent: 0.0,
                    qualityFlag: "OK"
                ))
            }
        }

        return (dir, records)
    }

    @Test func pseudoreplicationEliminationMatchesExactThreeReplicateWelch() throws {
        // 3 biological replicates per condition, imaged at 10 FOVs each (30 FOVs/group):
        // True biological replicate Welch's t-test: t = sqrt(1.5), df = 4, p ≈ 0.28786 (not significant).
        // Naive FOV-level pseudoreplicated Welch's t-test: df = 58, p ≈ 0.0000187 (false positive!).
        let controlReps = [100.0, 120.0, 140.0]
        let treatedReps = [120.0, 140.0, 160.0]
        let (_, records) = makeNestedReplicateRecords(
            controlRepMeans: controlReps,
            treatedRepMeans: treatedReps,
            fovsPerReplicate: 10
        )

        let expectedRef = try #require(BatchQCEngine.welchTTest(groupA: controlReps, groupB: treatedReps))
        #expect(expectedRef.pValue > 0.25 && expectedRef.pValue < 0.35)

        // 1. Exploratory FOV mode reproduces the pseudoreplication trap AND emits an explicit warning.
        let fovSummary = BatchQCEngine.summarizeByCondition(
            records: records,
            channelIndex: 0,
            metric: .mean,
            statUnit: .fov
        )
        let fovTest = try #require(fovSummary.tests.first)
        #expect(fovTest.statisticalUnit == .fov)
        #expect(fovTest.nA == 30)
        #expect(fovTest.nB == 30)
        #expect(fovTest.fovCountA == 30)
        #expect(fovTest.fovCountB == 30)
        let fovWelchP = try #require(fovTest.welchPValue)
        #expect(fovWelchP < 0.001)
        let fovWarning = try #require(fovTest.pseudoreplicationWarning)
        #expect(fovWarning.contains("Pseudoreplication risk"))
        #expect(fovWarning.contains("60 FOVs"))
        #expect(fovWarning.contains("6 replicates"))

        // 2. Explicit Biological Replicate (SuperPlot) mode eliminates pseudoreplication.
        let repSummary = BatchQCEngine.summarizeByCondition(
            records: records,
            channelIndex: 0,
            metric: .mean,
            statUnit: .biologicalReplicate
        )
        #expect(repSummary.groups.count == 2)
        let ctrlGroup = try #require(repSummary.groups.first(where: { $0.condition == "Control" }))
        let treatGroup = try #require(repSummary.groups.first(where: { $0.condition == "Treated" }))
        #expect(ctrlGroup.statisticalUnit == .biologicalReplicate)
        #expect(ctrlGroup.n == 3)
        #expect(ctrlGroup.fovCount == 30)
        #expect(ctrlGroup.replicateMeans.count == 3)
        #expect(ctrlGroup.values == controlReps)
        #expect(treatGroup.n == 3)
        #expect(treatGroup.fovCount == 30)
        #expect(treatGroup.values == treatedReps)

        let repTest = try #require(repSummary.tests.first)
        #expect(repTest.statisticalUnit == .biologicalReplicate)
        #expect(repTest.nA == 3)
        #expect(repTest.nB == 3)
        #expect(repTest.fovCountA == 30)
        #expect(repTest.fovCountB == 30)
        let repWelchP = try #require(repTest.welchPValue)
        #expect(repWelchP > 0.05)
        #expect(abs(repWelchP - expectedRef.pValue) < 1e-12)
        #expect(repTest.pseudoreplicationWarning == nil)

        // 3. Default `statUnit: nil` auto-detects biological replicates and matches explicit replicate mode!
        let autoSummary = BatchQCEngine.summarizeByCondition(
            records: records,
            channelIndex: 0,
            metric: .mean
        )
        let autoTest = try #require(autoSummary.tests.first)
        #expect(autoTest.statisticalUnit == .biologicalReplicate)
        #expect(autoTest.nA == 3)
        #expect(autoTest.nB == 3)
        #expect(autoTest.fovCountA == 30)
        #expect(autoTest.fovCountB == 30)
        let autoWelchP = try #require(autoTest.welchPValue)
        #expect(abs(autoWelchP - expectedRef.pValue) < 1e-12)
        #expect(autoTest.pseudoreplicationWarning == nil)
    }

    @Test func insufficientReplicatesGuardAndTriageCodableBackwardCompatibility() throws {
        let dir = URL(fileURLWithPath: "/tmp/batch_qc_no_rep_test", isDirectory: true)
        let noRepRecords: [BatchFOVRecord] = [
            BatchFOVRecord(
                url: dir.appendingPathComponent("ctrl_fov01.tif"),
                condition: "Control",
                widthPx: 64, heightPx: 64, physicalSizeXUm: 0.1,
                channels: [makeChannel(mean: 100)],
                overallFocusSharpness: 100, maxSaturatedPercent: 0, qualityFlag: "OK"
            ),
            BatchFOVRecord(
                url: dir.appendingPathComponent("ctrl_fov02.tif"),
                condition: "Control",
                widthPx: 64, heightPx: 64, physicalSizeXUm: 0.1,
                channels: [makeChannel(mean: 110)],
                overallFocusSharpness: 100, maxSaturatedPercent: 0, qualityFlag: "OK"
            ),
            BatchFOVRecord(
                url: dir.appendingPathComponent("treat_fov01.tif"),
                condition: "Treated",
                widthPx: 64, heightPx: 64, physicalSizeXUm: 0.1,
                channels: [makeChannel(mean: 200)],
                overallFocusSharpness: 100, maxSaturatedPercent: 0, qualityFlag: "OK"
            ),
            BatchFOVRecord(
                url: dir.appendingPathComponent("treat_fov02.tif"),
                condition: "Treated",
                widthPx: 64, heightPx: 64, physicalSizeXUm: 0.1,
                channels: [makeChannel(mean: 210)],
                overallFocusSharpness: 100, maxSaturatedPercent: 0, qualityFlag: "OK"
            )
        ]

        // Default `statUnit: nil` stays backward-compatible at FOV level when no replicates exist.
        let autoSummary = BatchQCEngine.summarizeByCondition(records: noRepRecords, channelIndex: 0, metric: .mean)
        let autoTest = try #require(autoSummary.tests.first)
        #expect(autoTest.statisticalUnit == .fov)
        #expect(autoTest.nA == 2 && autoTest.nB == 2)
        #expect(autoTest.welchPValue != nil)
        #expect(autoTest.pseudoreplicationWarning == "FOV-level (exploratory): no biological replicates assigned.")

        // Forcing `.biologicalReplicate` without >= 2 replicates suppresses p-values and returns a clear warning.
        let strictSummary = BatchQCEngine.summarizeByCondition(
            records: noRepRecords,
            channelIndex: 0,
            metric: .mean,
            statUnit: .biologicalReplicate
        )
        let strictTest = try #require(strictSummary.tests.first)
        #expect(strictTest.statisticalUnit == .biologicalReplicate)
        #expect(strictTest.welchT == nil)
        #expect(strictTest.welchPValue == nil)
        #expect(strictTest.mannWhitneyPValue == nil)
        let strictWarning = try #require(strictTest.pseudoreplicationWarning)
        #expect(strictWarning.contains("Need ≥2 biological replicates per condition"))

        // Backward-compatible Codable & isEmpty behavior on FOVTriageEntry.
        let legacyJSON = Data(#"{"flag":"picked","rating":4,"condition":"Control"}"#.utf8)
        let decodedLegacy = try JSONDecoder().decode(FOVTriageEntry.self, from: legacyJSON)
        #expect(decodedLegacy.flag == .picked)
        #expect(decodedLegacy.rating == 4)
        #expect(decodedLegacy.condition == "Control")
        #expect(decodedLegacy.replicate == nil)

        var repOnly = FOVTriageEntry()
        #expect(repOnly.isEmpty)
        repOnly.replicate = "Exp1 · A01"
        #expect(!repOnly.isEmpty)
        let encoded = try JSONEncoder().encode(repOnly)
        let roundTripped = try JSONDecoder().decode(FOVTriageEntry.self, from: encoded)
        #expect(roundTripped.replicate == "Exp1 · A01")
    }

    @Test func inferReplicateExtractsCanonicalTagsAndIgnoresFOVTokens() {
        let root = URL(fileURLWithPath: "/tmp/microscopy_study", isDirectory: true)

        // Nested parent directories + filename stem
        #expect(
            FolderTriageStore.inferReplicate(
                for: root.appendingPathComponent("Exp1/WellA01/fov01.tif"),
                relativeTo: root
            ) == "Exp1 · A01"
        )
        #expect(
            FolderTriageStore.inferReplicate(
                for: root.appendingPathComponent("Exp1/Well_A01/fov01.tif"),
                relativeTo: root
            ) == "Exp1 · A01"
        )
        #expect(
            FolderTriageStore.inferReplicate(
                for: root.appendingPathComponent("Experiment_2/Control_Rep03_fov02.tif"),
                relativeTo: root
            ) == "Exp2 · Rep3"
        )
        #expect(
            FolderTriageStore.inferReplicate(
                for: root.appendingPathComponent("Plate2/Control_B04_pos01.tif"),
                relativeTo: root
            ) == "Plate2 · B04"
        )

        // Filename-only tokens
        #expect(FolderTriageStore.inferReplicate(for: root.appendingPathComponent("Control_Exp1_fov01.tif")) == "Exp1")
        #expect(FolderTriageStore.inferReplicate(for: root.appendingPathComponent("Control_Rep2_fov01.tif")) == "Rep2")
        #expect(FolderTriageStore.inferReplicate(for: root.appendingPathComponent("Control_BR3_fov01.tif")) == "BR3")
        #expect(FolderTriageStore.inferReplicate(for: root.appendingPathComponent("Control_biol_rep4_fov01.tif")) == "Rep4")
        #expect(FolderTriageStore.inferReplicate(for: root.appendingPathComponent("Control_biol-rep-05_fov01.tif")) == "Rep5")
        #expect(FolderTriageStore.inferReplicate(for: root.appendingPathComponent("Control_replicate_2_fov01.tif")) == "Rep2")
        #expect(FolderTriageStore.inferReplicate(for: root.appendingPathComponent("Control_batch01_fov01.tif")) == "Batch1")
        #expect(FolderTriageStore.inferReplicate(for: root.appendingPathComponent("Control_Well_A01_fov01.tif")) == "Well A01")
        #expect(FolderTriageStore.inferReplicate(for: root.appendingPathComponent("Control_well-b4_fov01.tif")) == "Well B04")
        #expect(FolderTriageStore.inferReplicate(for: root.appendingPathComponent("Control_B04_fov01.tif")) == "Well B04")
        #expect(FolderTriageStore.inferReplicate(for: root.appendingPathComponent("Control_C12_fov01.tif")) == "Well C12")

        // Pure FOV / position / channel / date tokens must NEVER be inferred as biological replicates
        #expect(FolderTriageStore.inferReplicate(for: root.appendingPathComponent("ctrl_fov01.tif"), relativeTo: root) == nil)
        #expect(FolderTriageStore.inferReplicate(for: root.appendingPathComponent("pos02.tif"), relativeTo: root) == nil)
        #expect(FolderTriageStore.inferReplicate(for: root.appendingPathComponent("WT_site3_tile04_xy01_s01.tif"), relativeTo: root) == nil)
        #expect(FolderTriageStore.inferReplicate(for: root.appendingPathComponent("Control_c01_z05_t001_f02.tif"), relativeTo: root) == nil)
        #expect(FolderTriageStore.inferReplicate(for: root.appendingPathComponent("prep1_fov01.tif"), relativeTo: root) == nil)
        #expect(FolderTriageStore.inferReplicate(for: root.appendingPathComponent("20250314_Control_exp_20250314_fov01.tif"), relativeTo: root) == nil)
    }

    @Test func csvExportIncludesReplicateStatUnitFOVCountsAndWarningColumns() throws {
        let (dir, records) = makeNestedReplicateRecords(
            controlRepMeans: [100.0, 120.0, 140.0],
            treatedRepMeans: [120.0, 140.0, 160.0],
            fovsPerReplicate: 10
        )
        let result = BatchQCResult(
            folderURL: dir,
            records: records,
            channelLabels: ["GFP 488 nm"],
            failedFiles: []
        )

        // Biological replicate export
        let repCSV = BatchQCEngine.formatCSV(result: result, delimiter: ",", statUnit: .biologicalReplicate)
        let repLines = repCSV.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let fovHeader = try #require(repLines.first)
        #expect(fovHeader.hasPrefix("Filename,Condition,Replicate,Width_px"))
        #expect(repLines.contains(where: { $0.contains("Control_Rep1_fov01.tif,Control,Rep1,") }))

        let pairHeaderIdx = try #require(repLines.firstIndex(where: { $0.hasPrefix("ChannelIndex,ChannelLabel,Metric,StatUnit,") }))
        let pairHeader = repLines[pairHeaderIdx]
        #expect(pairHeader.contains("StatUnit"))
        #expect(pairHeader.contains("FOVs_A,FOVs_B"))
        #expect(pairHeader.hasSuffix("PseudoreplicationWarning"))

        let meanPairRow = try #require(repLines.dropFirst(pairHeaderIdx + 1).first(where: { $0.contains(",Mean Intensity,") }))
        #expect(meanPairRow.contains(",Biological Replicate,Control,Treated,3,3,30,30,"))
        #expect(!meanPairRow.contains("Pseudoreplication risk"))

        // Exploratory FOV export
        let fovCSV = BatchQCEngine.formatCSV(result: result, delimiter: ",", statUnit: .fov)
        let fovLines = fovCSV.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let fovPairHeaderIdx = try #require(fovLines.firstIndex(where: { $0.hasPrefix("ChannelIndex,ChannelLabel,Metric,StatUnit,") }))
        let fovMeanPairRow = try #require(fovLines.dropFirst(fovPairHeaderIdx + 1).first(where: { $0.contains(",Mean Intensity,") }))
        #expect(fovMeanPairRow.contains(",FOV (Exploratory),Control,Treated,30,30,30,30,"))
        #expect(fovMeanPairRow.contains("Pseudoreplication risk: testing across 60 FOVs from 6 replicates"))
    }

    @Test func unassignedFOVNeverCreatesSyntheticBiologicalReplicate() throws {
        // Exact audit Finding #2: 2 known biological replicates per group + 1 unassigned FOV
        // with the exact group mean MUST keep n = 2 and the exact 2-replicate Welch p-value (~0.168),
        // NEVER inflating n -> 3 and collapsing p -> 0.021!
        let dir = URL(fileURLWithPath: "/tmp/fieldglass_unassigned_rep_test", isDirectory: true)
        func makeRec(_ name: String, cond: String, rep: String?, val: Double) -> BatchFOVRecord {
            BatchFOVRecord(
                url: dir.appendingPathComponent(name),
                condition: cond,
                replicate: rep,
                widthPx: 64,
                heightPx: 64,
                physicalSizeXUm: 0.2,
                channels: [
                    BatchFOVChannelMetrics(
                        channelIndex: 0, channelLabel: "488 nm", wavelengthNm: 488,
                        mean: val, median: val, p99: val, stdDev: 0,
                        saturatedPercent: 0, backgroundMode: 0, estimatedSNR: 10,
                        focusSharpness: 100, correctedMean: val
                    )
                ],
                overallFocusSharpness: 100,
                maxSaturatedPercent: 0,
                qualityFlag: "OK"
            )
        }

        let ctrlKnown = [100.0, 120.0] // mean 110
        let trtKnown = [140.0, 160.0]  // mean 150
        let refWelch = try #require(BatchQCEngine.welchTTest(groupA: ctrlKnown, groupB: trtKnown))

        let records: [BatchFOVRecord] = [
            makeRec("c1.tif", cond: "Control", rep: "Rep1", val: 100.0),
            makeRec("c2.tif", cond: "Control", rep: "Rep2", val: 120.0),
            makeRec("c_unassigned.tif", cond: "Control", rep: nil, val: 110.0),
            makeRec("t1.tif", cond: "Treated", rep: "Rep1", val: 140.0),
            makeRec("t2.tif", cond: "Treated", rep: "Rep2", val: 160.0),
            makeRec("t_unassigned.tif", cond: "Treated", rep: nil, val: 150.0),
        ]

        let (groups, tests) = BatchQCEngine.summarizeByCondition(
            records: records,
            channelIndex: 0,
            metric: .mean,
            statUnit: .biologicalReplicate
        )
        #expect(groups.count == 2)
        #expect(groups[0].n == 2)
        #expect(groups[1].n == 2)
        #expect(groups[0].unassignedFOVCount == 1)
        #expect(groups[1].unassignedFOVCount == 1)
        #expect(groups[0].fovCount == 2)
        #expect(groups[1].fovCount == 2)

        let test = try #require(tests.first)
        #expect(test.nA == 2 && test.nB == 2)
        let pVal = try #require(test.welchPValue)
        #expect(abs(pVal - refWelch.pValue) < 1e-12)
        #expect(pVal > 0.05) // Must stay ~0.168, never collapse to 0.021!
        let warn = try #require(test.pseudoreplicationWarning)
        #expect(warn.contains("Excluded 2 FOVs without a replicate label"))
    }

    @Test func wellOnlyAndSharedPlateReplicatesEmitIndependenceWarningWhileDistinctExperimentsDoNot() throws {
        let dir = URL(fileURLWithPath: "/tmp/fieldglass_well_independence_test", isDirectory: true)
        func makeRec(_ name: String, cond: String, rep: String, val: Double) -> BatchFOVRecord {
            BatchFOVRecord(
                url: dir.appendingPathComponent(name),
                condition: cond,
                replicate: rep,
                widthPx: 64, heightPx: 64, physicalSizeXUm: 0.2,
                channels: [makeChannel(mean: val)],
                overallFocusSharpness: 100, maxSaturatedPercent: 0, qualityFlag: "OK"
            )
        }

        // 1. Multiple wells on the SAME plate -> advisory warning about biological independence!
        let samePlateRecords = [
            makeRec("c1.tif", cond: "Control", rep: "Plate1 · A01", val: 100),
            makeRec("c2.tif", cond: "Control", rep: "Plate1 · A02", val: 110),
            makeRec("t1.tif", cond: "Treated", rep: "Plate1 · B01", val: 200),
            makeRec("t2.tif", cond: "Treated", rep: "Plate1 · B02", val: 210),
        ]
        let (_, plateTests) = BatchQCEngine.summarizeByCondition(
            records: samePlateRecords, channelIndex: 0, metric: .mean, statUnit: .biologicalReplicate
        )
        let plateWarn = try #require(plateTests.first?.pseudoreplicationWarning)
        #expect(plateWarn.contains("Well-level replicates detected"))

        // 2. Pure well-only tags (no Exp/Rep prefix) -> advisory warning!
        let wellOnlyRecords = [
            makeRec("c1.tif", cond: "Control", rep: "Well A01", val: 100),
            makeRec("c2.tif", cond: "Control", rep: "Well A02", val: 110),
            makeRec("t1.tif", cond: "Treated", rep: "Well B01", val: 200),
            makeRec("t2.tif", cond: "Treated", rep: "Well B02", val: 210),
        ]
        let (_, wellTests) = BatchQCEngine.summarizeByCondition(
            records: wellOnlyRecords, channelIndex: 0, metric: .mean, statUnit: .biologicalReplicate
        )
        let wellWarn = try #require(wellTests.first?.pseudoreplicationWarning)
        #expect(wellWarn.contains("Well-level replicates detected"))

        // 3. Distinct biological experiments ("Exp1 · A01", "Exp2 · A01") -> NO warning!
        let distinctExpRecords = [
            makeRec("c1.tif", cond: "Control", rep: "Exp1 · A01", val: 100),
            makeRec("c2.tif", cond: "Control", rep: "Exp2 · A01", val: 110),
            makeRec("t1.tif", cond: "Treated", rep: "Exp1 · B01", val: 200),
            makeRec("t2.tif", cond: "Treated", rep: "Exp2 · B01", val: 210),
        ]
        let (_, expTests) = BatchQCEngine.summarizeByCondition(
            records: distinctExpRecords, channelIndex: 0, metric: .mean, statUnit: .biologicalReplicate
        )
        #expect(expTests.first?.pseudoreplicationWarning == nil)
    }
}
