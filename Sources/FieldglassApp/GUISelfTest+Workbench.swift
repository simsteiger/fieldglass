import AppKit
import CoreGraphics
import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import FieldglassCore

// MARK: - Workbench, Undo, Floating Shortcuts, RS-FISH, Compartments, Overlap, Usability & Audit Tests (T21–T32)

extension GUISelfTest {
    static func runWorkbenchTests(
        delegate: AppDelegate,
        win: NSWindow,
        outDir: URL,
        check checkFn: (String, Bool, String) throws -> Void
    ) async throws {
        let fm = FileManager.default

        func check(_ name: String, _ cond: Bool, _ detail: String = "") throws {
            try checkFn(name, cond, detail)
        }

        func pump(_ ms: Int = 180) async {
            try? await Task.sleep(for: .milliseconds(ms))
        }

        func waitUntil(timeoutSec: Double = 10.0, _ predicate: () -> Bool) async -> Bool {
            let deadline = Date().addingTimeInterval(timeoutSec)
            while Date() < deadline {
                if predicate() { return true }
                try? await Task.sleep(for: .milliseconds(25))
            }
            return predicate()
        }

        // ------------------------------------------------------------------
        // TEST 21: Built-In 4-Channel Sample Dataset Showcase
        // ------------------------------------------------------------------
        do {
            delegate.model.openSampleDataset()
            let loadedT21 = await waitUntil(timeoutSec: 15.0) {
                !delegate.model.isLoading
                    && delegate.model.bundle != nil
                    && delegate.model.bundle?.maskPlane != nil
                    && delegate.model.folderTIFFs.count == 2
            }
            let sampleBundle = delegate.model.bundle
            let chCount = sampleBundle?.channels.count ?? 0
            let sampleWidth = sampleBundle?.width ?? 0
            let hasCalib = sampleBundle?.hasValidCalibration ?? false
            let folderCount = delegate.model.folderTIFFs.count
            let t21Ok = loadedT21 && chCount == 4 && sampleWidth == 1024 && hasCalib && folderCount == 2
            try check(
                "T21-sample-dataset",
                t21Ok,
                "ch=\(chCount), w=\(sampleWidth), calib=\(hasCalib), fields=\(folderCount)"
            )
            await pump(220)
            delegate.model.canvas?.reportViewportNow()
            await pump(160)
            saveWindowSnapshot(
                win: win,
                model: delegate.model,
                to: outDir.appendingPathComponent("33_sample_dataset_showcase.png")
            )

            // 21b: Curated Dual-Mask Comparison & Registration Sample Dataset validation
            //      (keeps delegate.model's loaded SampleDataset-v2 intact for T22–T24)
            do {
                let compDir = outDir.appendingPathComponent("_t21b_comparison_sample", isDirectory: true)
                try? fm.removeItem(at: compDir)
                let t0 = CFAbsoluteTimeGetCurrent()
                let compSample = try SampleDatasetGenerator.ensureComparisonSampleDataset(in: compDir)
                let genMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
                let compCached = try SampleDatasetGenerator.ensureComparisonSampleDataset(in: compDir)
                let filesExist = fm.fileExists(atPath: compSample.imageURL.path)
                    && fm.fileExists(atPath: compSample.referenceMaskURL.path)
                    && fm.fileExists(atPath: compSample.competingMaskURL.path)
                    && fm.fileExists(atPath: compSample.spotsCSVURL.path)
                    && fm.fileExists(atPath: compSample.partnerImageURL.path)
                    && compCached == compSample

                let compBundle = try ChannelLoader.load(urls: [compSample.imageURL], includeDIPSContext: false)
                let partnerBundle = try ChannelLoader.load(urls: [compSample.partnerImageURL], includeDIPSContext: false)
                let maskA = try MaskReader.read(url: compSample.referenceMaskURL, expectedWidth: 512, expectedHeight: 512)
                let maskB = try MaskReader.read(url: compSample.competingMaskURL, expectedWidth: 512, expectedHeight: 512)
                let spotRuns = SpotiflowReader.discoverRuns(
                    for: [compSample.imageURL],
                    channels: compBundle.channels,
                    maskPlane: maskA.toUInt16TIFFPlane(),
                    width: compBundle.width,
                    height: compBundle.height
                )
                let discoveredSpots = spotRuns.first?.dataset.spots ?? []
                let segComp = SegmentationSensitivityEngine.compare(
                    maskA: maskA,
                    maskB: maskB,
                    layerAName: "Reference Mask A",
                    layerBName: "Competing Mask B",
                    spots: discoveredSpots,
                    physicalSizeXUm: compBundle.physicalSizeXUm,
                    physicalSizeYUm: compBundle.effectivePhysicalSizeYUm
                )
                let partnerDiffers = (compBundle.channels.first?.plane.pixels != partnerBundle.channels.first?.plane.pixels)
                let compOK = filesExist
                    && compBundle.width == 512 && compBundle.height == 512
                    && compBundle.channels.count == 3
                    && compBundle.hasValidCalibration
                    && abs((compBundle.physicalSizeXUm ?? 0) - 0.12) < 0.001
                    && partnerBundle.width == 512 && partnerBundle.height == 512
                    && partnerBundle.channels.count == 3
                    && partnerDiffers
                    && maskA.uniqueCellCount == 20
                    && maskB.uniqueCellCount == 20
                    && !discoveredSpots.isEmpty
                    && segComp.totalCellsA == 20
                    && segComp.splitCount == 2
                    && segComp.mergedCount == 2
                    && segComp.unmatchedACount == 1
                    && segComp.matchedCount == 15
                    && segComp.reassignedSpotCount > 0
                    && (segComp.medianBoundaryDisplacementPx ?? 0) > 0.5
                try check(
                    "T21b-comparison-sample-dataset",
                    compOK,
                    "genMs=\(String(format: "%.0f", genMs)), ch=\(compBundle.channels.count), maskA=\(maskA.uniqueCellCount), maskB=\(maskB.uniqueCellCount), splits=\(segComp.splitCount), merged=\(segComp.mergedCount), missing=\(segComp.unmatchedACount), matched=\(segComp.matchedCount), spots=\(discoveredSpots.count), spotsReassigned=\(segComp.reassignedSpotCount), medDispPx=\(String(format: "%.2f", segComp.medianBoundaryDisplacementPx ?? 0))"
                )
            }

            // ------------------------------------------------------------------
            // TEST 22: ROI Mask Layer Preservation, Spot Channel Selection & Window Resize Stress Audit
            // ------------------------------------------------------------------
            if let sampleB = delegate.model.bundle {
                // 22a: Adding a new ROI-cropped mask layer MUST preserve the primary mask layer (even if maskLayers was not pre-synced!).
                // Ensure the shared sample-dataset cache has no stale auto-saved sidecars from prior runs before probing.
                let sampleSidecarDir = sampleB.sourceDirectory.appendingPathComponent("_fieldglass_masks", isDirectory: true)
                try? FileManager.default.removeItem(at: sampleSidecarDir)
                defer {
                    try? FileManager.default.removeItem(at: sampleSidecarDir)
                }
                delegate.model.maskLayers = []
                delegate.model.activeMaskLayerID = nil
                var roiMaskPx = [UInt16](repeating: 0, count: sampleB.width * sampleB.height)
                for y in 120..<180 {
                    for x in 120..<180 {
                        roiMaskPx[y * sampleB.width + x] = 1
                    }
                }
                let roiMaskMeta = TIFFMetadata(
                    width: sampleB.width, height: sampleB.height, bitsPerSample: 16, samplesPerPixel: 1,
                    compression: 1, photometricInterpretation: 1, isBigEndian: false,
                    ifdOffset: 0, imageDescription: nil
                )
                let roiMaskPlane = TIFFPlane(url: outDir.appendingPathComponent("t22_roi_mask.tif"), metadata: roiMaskMeta, pixels: roiMaskPx)
                delegate.model.addMaskLayer(
                    plane: roiMaskPlane,
                    name: "CellposeSAM",
                    source: .cellposeSAM,
                    url: roiMaskPlane.url,
                    objectCount: 1,
                    roiScopeLabel: "ROI-1",
                    modelLabel: "cpsam",
                    mode: .addNewLayer
                )
                await pump(100)
                let preservedPrimary = delegate.model.maskLayers.count == 2
                    && delegate.model.activeMaskLayer?.name.contains("ROI-1") == true
                try check("T22-roi-mask-layer-preserves-primary", preservedPrimary,
                          "layers=\(delegate.model.maskLayers.count), active=\(delegate.model.activeMaskLayer?.name ?? "nil")")

                // 22b: Spot detection channel selection picks strictly selected channel (RNA A = ch index 2 / 561 nm).
                delegate.model.ensureSpotDetectionChannelsInitialized()
                delegate.model.spotDetectionChannelIndices = [2]
                delegate.model.spotDetectionChannelsInitialized = true
                delegate.model.runInstantRadialSymmetryLayer(scope: .fullImage, sigma: 1.5, snr: 4.0)
                let deadline = Date().addingTimeInterval(6.0)
                while delegate.model.isRunningInstantSpots && Date() < deadline {
                    await pump(40)
                }
                await pump(100)
                let activeSpotRun = delegate.model.activeSpotiflowRun
                let spotChOK = activeSpotRun != nil
                    && (activeSpotRun?.dataset.channels.count == 1)
                    && (activeSpotRun?.dataset.totalCount ?? 0) > 0
                    && (activeSpotRun?.name.contains("561") == true || activeSpotRun?.name.contains("RNA A") == true)
                try check("T22-spot-detection-channel-selection", spotChOK,
                          "run=\(activeSpotRun?.name ?? "nil"), chs=\(activeSpotRun?.dataset.channels.count ?? 0), spots=\(activeSpotRun?.dataset.totalCount ?? 0)")

                // 22c: Live NSWindow resize stress audit (verifying sizingOptions=[] holds exact bounds at minSize & wide!).
                delegate.model.windowManager = delegate.workbenchWindows
                delegate.model.openSpotManager(tab: .layers)
                await pump(160)
                if let spotsWin = delegate.workbenchWindows.window(for: .spotManager) {
                    let minSz = WorkbenchWindowKind.spotManager.minSize
                    let minFrame = NSRect(origin: spotsWin.frame.origin, size: minSz)
                    spotsWin.setFrame(minFrame, display: true)
                    await pump(120)
                    let heldMin = abs(spotsWin.frame.width - minSz.width) <= 2 && abs(spotsWin.frame.height - minSz.height) <= 2
                    let wideSz = NSSize(width: 1440, height: 820)
                    spotsWin.setFrame(NSRect(origin: spotsWin.frame.origin, size: wideSz), display: true)
                    await pump(120)
                    let heldWide = abs(spotsWin.frame.width - wideSz.width) <= 2 && abs(spotsWin.frame.height - wideSz.height) <= 2
                    try check("T22-window-resize-spots-exact-bounds", heldMin && heldWide,
                              "heldMin=\(heldMin), heldWide=\(heldWide), cur=\(Int(spotsWin.frame.width))x\(Int(spotsWin.frame.height))")
                } else {
                    try check("T22-window-resize-spots-exact-bounds", false, "spotsWin nil")
                }
                delegate.model.closeSubwindow(.spotManager)
                await pump(80)

                // Retina visual audit captures at minSize AND wideSize across Spots, Masks, Runner, Analysis Studio!
                delegate.model.activeSpotsTab = .layers
                await renderSwiftUISheetSnapshot(
                    SpotManagerView(model: delegate.model),
                    size: CGSize(width: 860, height: 560),
                    waitMs: 180,
                    to: outDir.appendingPathComponent("resize_spots_layers_min_860x560.png")
                )
                await renderSwiftUISheetSnapshot(
                    SpotManagerView(model: delegate.model),
                    size: CGSize(width: 1440, height: 820),
                    waitMs: 180,
                    to: outDir.appendingPathComponent("resize_spots_layers_wide_1440x820.png")
                )
                delegate.model.activeSpotsTab = .inspector
                await renderSwiftUISheetSnapshot(
                    SpotManagerView(model: delegate.model),
                    size: CGSize(width: 860, height: 560),
                    waitMs: 220,
                    to: outDir.appendingPathComponent("resize_spots_psf_min_860x560.png")
                )
                delegate.model.activeSpotsTab = .layers
                await renderSwiftUISheetSnapshot(
                    MaskManagerView(model: delegate.model),
                    size: CGSize(width: 860, height: 520),
                    waitMs: 180,
                    to: outDir.appendingPathComponent("resize_masks_min_860x520.png")
                )
                delegate.model.runner.prepare(kind: .spots, bundle: sampleB)
                delegate.model.runner.applyCompareModelsPreset(for: sampleB)
                await renderSwiftUISheetSnapshot(
                    DIPSRunnerSheet(model: delegate.model),
                    size: CGSize(width: 760, height: 580),
                    waitMs: 180,
                    to: outDir.appendingPathComponent("resize_runner_3models_min_760x580.png")
                )
                delegate.model.analysisStudioTab = .colocalization
                await renderSwiftUISheetSnapshot(
                    AnalysisToolsView(model: delegate.model),
                    size: CGSize(width: 860, height: 580),
                    waitMs: 220,
                    to: outDir.appendingPathComponent("resize_analysis_coloc_min_860x580.png")
                )
                try check("T22-resize-audit-snapshots-written",
                          fm.fileExists(atPath: outDir.appendingPathComponent("resize_spots_layers_min_860x560.png").path)
                          && fm.fileExists(atPath: outDir.appendingPathComponent("resize_runner_3models_min_760x580.png").path))

                // ------------------------------------------------------------------
                // TEST 23: Masks Manager Curation (Hide/Restore/Clean) + Cropout Window Integrity
                // ------------------------------------------------------------------
                // Select primary sample mask (index 0) which has >10 cells
                if let primaryMask = delegate.model.maskLayers.first {
                    delegate.model.selectMaskLayer(primaryMask.id)
                    delegate.model.extractActiveMaskStats()
                    await pump(160)
                    let origCount = delegate.model.activeMaskLayer?.activeObjectCount ?? 0
                    let firstCellID: UInt32 = delegate.model.lastMaskStats?.objects.first?.id ?? 1

                    // Hide 1 cell -> syncMaskLayersFromBundle MUST NOT zero raw pixels or double-subtract!
                    delegate.model.toggleExcludeMaskCell(firstCellID)
                    delegate.model.syncMaskLayersFromBundle()
                    await pump(120)
                    let countAfterHide = delegate.model.activeMaskLayer?.activeObjectCount ?? -1
                    let layerCountAfterHide = delegate.model.maskLayers.count

                    // Bake Clean Layer -> original layer MUST keep its excluded cell restorable!
                    delegate.model.bakeCleanMaskLayer()
                    await pump(120)
                    let cleanLayerCount = delegate.model.activeMaskLayer?.activeObjectCount ?? -1
                    delegate.model.selectMaskLayer(primaryMask.id)
                    delegate.model.toggleExcludeMaskCell(firstCellID) // Restore!
                    delegate.model.syncMaskLayersFromBundle()
                    await pump(120)
                    let countAfterRestore = delegate.model.activeMaskLayer?.activeObjectCount ?? -1

                    try check("T23-mask-hide-restore-preserves-raw",
                              origCount > 1 && countAfterHide == origCount - 1 && countAfterRestore == origCount,
                              "orig=\(origCount), afterHide=\(countAfterHide), afterRestore=\(countAfterRestore)")
                    try check("T23-mask-clean-layer-preserves-original",
                              cleanLayerCount == origCount - 1 && delegate.model.maskLayers.count == layerCountAfterHide + 1,
                              "clean=\(cleanLayerCount), layers=\(delegate.model.maskLayers.count)")

                    // Ensure mask stats are settled before capturing streamlined Masks Manager snapshot
                    delegate.model.extractActiveMaskStats()
                    for _ in 0..<30 where delegate.model.isExtractingMaskStats || delegate.model.lastMaskStats == nil {
                        await pump(100)
                    }
                    await renderSwiftUISheetSnapshot(
                        MaskManagerView(model: delegate.model),
                        size: CGSize(width: 1120, height: 680),
                        waitMs: 220,
                        to: outDir.appendingPathComponent("34_masks_manager_redesigned.png")
                    )

                    // Test 23d: Interactive Segmentation Sensitivity Comparison across primary & clean-baked layers
                    if delegate.model.maskLayers.count >= 2, let cleanLayer = delegate.model.maskLayers.last {
                        let layerA = primaryMask
                        let layerB = cleanLayer
                        let maskA = delegate.model.rawMask32Plane(for: layerA)
                            ?? MaskPlane(url: layerA.url ?? layerA.plane.url, width: layerA.plane.width, height: layerA.plane.height, labels: layerA.plane.pixels.map(UInt32.init), sourceFormat: "tiff16")
                        let maskB = delegate.model.rawMask32Plane(for: layerB)
                            ?? MaskPlane(url: layerB.url ?? layerB.plane.url, width: layerB.plane.width, height: layerB.plane.height, labels: layerB.plane.pixels.map(UInt32.init), sourceFormat: "tiff16")
                        let segReport = SegmentationSensitivityEngine.compare(
                            maskA: maskA,
                            maskB: maskB,
                            layerAName: layerA.name,
                            layerBName: layerB.name,
                            excludedIDsA: layerA.excludedCellIDs,
                            excludedIDsB: layerB.excludedCellIDs,
                            spots: delegate.model.effectiveSpotiflow != nil ? delegate.model.filteredSpotiflowSpots(ignoringImageSync: true) : nil,
                            classesA: layerA.cellClasses,
                            classesB: layerB.cellClasses,
                            physicalSizeXUm: sampleB.physicalSizeXUm,
                            physicalSizeYUm: sampleB.effectivePhysicalSizeYUm
                        )
                        let compareURL = outDir.appendingPathComponent("34b_segmentation_compare.png")
                        let compareMinURL = outDir.appendingPathComponent("34c_masks_compare_min_860x520.png")
                        await renderSwiftUISheetSnapshot(
                            MaskManagerView(model: delegate.model, initialCompareMode: true),
                            size: CGSize(width: 1120, height: 680),
                            waitMs: 2800,
                            to: compareURL
                        )
                        await renderSwiftUISheetSnapshot(
                            MaskManagerView(model: delegate.model, initialCompareMode: true),
                            size: CGSize(width: 860, height: 520),
                            waitMs: 2800,
                            to: compareMinURL
                        )
                        try check(
                            "T23d-segmentation-sensitivity-compare-live",
                            segReport.totalCellsA == origCount
                                && segReport.matchedCount == origCount - 1
                                && segReport.unmatchedACount == 1
                                && fm.fileExists(atPath: compareURL.path)
                                && fm.fileExists(atPath: compareMinURL.path),
                            "cellsA=\(segReport.totalCellsA), matched=\(segReport.matchedCount), unmatchedA=\(segReport.unmatchedACount), spotsReassigned=\(segReport.reassignedSpotCount), ms=\(String(format: "%.0f", segReport.elapsedMs))"
                        )
                    }
                }

                // Test 23c: Open an ROI in a new cropped workspace window -> verify fresh stats, no full-frame ROI hijack, no phantom mask duplicate!
                let cropROI = ImageJROI.rectangle(name: "Region-A", rect: CGRect(x: 100, y: 100, width: 220, height: 220))
                delegate.model.managedROIs = [cropROI]
                delegate.model.selectedROIID = cropROI.id
                var capturedCroppedModel: AppModel?
                let origOpenHandler = delegate.model.onOpenBundleInNewWindow
                delegate.model.onOpenBundleInNewWindow = { bCrop, mCrop, rCrop, sCrop, tCrop, dState in
                    let subModel = AppModel()
                    subModel.installCroppedWorkspace(
                        bundle: bCrop, maskLayers: mCrop, rois: rCrop, spotRuns: sCrop,
                        title: tCrop, displayState: dState
                    )
                    capturedCroppedModel = subModel
                }
                delegate.model.openCropInNewWindow(cropROI.bounds, title: cropROI.name)
                delegate.model.onOpenBundleInNewWindow = origOpenHandler
                await pump(180)
                if let cm = capturedCroppedModel, let cb = cm.bundle {
                    cm.syncMaskLayersFromBundle()
                    let cropMaskCount = cm.maskLayers.count
                    let noFullFrameROI = !cm.managedROIs.contains(where: { $0.name == "Region-A" })
                    let noAutoSelectedROI = (cm.selectedROIID == nil && cm.selectedROIIDs.isEmpty)
                    let statsRecomputed = cb.channels[0].stats.totalPixels == 220 * 220
                    try check("T23-cropout-integrity-and-fresh-stats",
                              cb.width == 220 && cb.height == 220 && cm.isUnsavedCropWorkspace
                              && noFullFrameROI && noAutoSelectedROI && statsRecomputed && cropMaskCount <= delegate.model.maskLayers.count,
                              "dim=\(cb.width)x\(cb.height), unsaved=\(cm.isUnsavedCropWorkspace), noFullROI=\(noFullFrameROI), noSel=\(noAutoSelectedROI), statsPx=\(cb.channels[0].stats.totalPixels), masks=\(cropMaskCount)")
                } else {
                    try check("T23-cropout-integrity-and-fresh-stats", false, "cropped workspace model nil")
                }

                // ------------------------------------------------------------------
                // TEST 24: Spot PSF Size Visualizer (FWHM + Gaussian Fit) & Image Info Popover
                // ------------------------------------------------------------------
                if let spotRun = delegate.model.activeSpotiflowRun, !spotRun.dataset.spots.isEmpty {
                    let psfEnsemble = SpotPSFAnalyzer.analyzeEnsemble(
                        spots: spotRun.dataset.spots,
                        channels: sampleB.channels,
                        physicalSizeXUm: sampleB.physicalSizeXUm,
                        maxSpotsPerChannel: 120,
                        halfRadiusPx: 7
                    )
                    try check(
                        "T24-spot-psf-analyzer-ensemble",
                        psfEnsemble.totalReliable > 0
                            && psfEnsemble.overallMedianFWHMPx > 0.5
                            && psfEnsemble.overallMedianFWHMPx < 15.0
                            && psfEnsemble.overallMedianFWHMNm != nil,
                        "fitted=\(psfEnsemble.totalReliable), medFWHM=\(String(format: "%.2f", psfEnsemble.overallMedianFWHMPx))px (\(String(format: "%.0f", psfEnsemble.overallMedianFWHMNm ?? 0))nm)"
                    )

                    delegate.model.selectedSpotID = spotRun.dataset.spots.first?.id
                    delegate.model.selectedSpotRunID = spotRun.id
                    delegate.model.spotInvestigationScope = .fullImage
                    let psfURL = outDir.appendingPathComponent("35_spots_psf_size_visualizer.png")
                    await renderSwiftUISheetSnapshot(
                        SpotiflowInvestigatorView(model: delegate.model, embedded: false, initialTab: .psfSize),
                        size: CGSize(width: 1120, height: 680),
                        waitMs: 4500,
                        to: psfURL
                    )
                    try check("T24-spots-psf-size-visualizer-snapshot", fm.fileExists(atPath: psfURL.path))
                } else {
                    try check("T24-spot-psf-analyzer-ensemble", false, "no active spot run on sample dataset")
                }

                // Verify Universal Measurement Provenance Inspector follows last-selected object WITHOUT clearing competing selections!
                let prevSelectedCell32 = delegate.model.selectedCellID32
                let prevSelectedROIID = delegate.model.selectedROIID
                let prevSelectedSpotID = delegate.model.selectedSpotID
                if let firstObjID = delegate.model.lastMaskStats?.objects.first?.id {
                    delegate.model.setSelectedCell(id32: firstObjID)
                }
                let cellProv = delegate.model.currentSelectionProvenance()
                // Select ROI while cell is still selected -> Provenance must switch immediately to ROI
                delegate.model.selectedROIID = nil
                delegate.model.selectedROIID = prevSelectedROIID
                let roiProv = delegate.model.currentSelectionProvenance()
                // Select Spot while cell & ROI are still selected -> Provenance must switch immediately to SPOT
                delegate.model.selectedSpotID = nil
                delegate.model.selectedSpotID = prevSelectedSpotID
                let spotProv = delegate.model.currentSelectionProvenance()
                // Switch back to Cell for the popover screenshot
                if let firstObjID = delegate.model.lastMaskStats?.objects.first?.id {
                    delegate.model.setSelectedCell(id32: firstObjID)
                }
                let warningsNow = delegate.model.currentScientificQualityWarnings()
                try check(
                    "T24b-measurement-provenance-and-quality-auditor",
                    spotProv?.kindBadge == "SPOT" && !(spotProv?.formattedClipboardReport.isEmpty ?? true)
                        && roiProv?.kindBadge == "ROI" && !(roiProv?.formattedClipboardReport.isEmpty ?? true)
                        && cellProv?.kindBadge == "CELL" && !(cellProv?.formattedClipboardReport.isEmpty ?? true),
                    "cell=\(cellProv?.kindBadge ?? "nil"), roi=\(roiProv?.kindBadge ?? "nil"), spot=\(spotProv?.kindBadge ?? "nil"), warnings=\(warningsNow.count)"
                )

                delegate.model.showProvenancePopover = true
                let infoURL = outDir.appendingPathComponent("36_image_info_popover.png")
                await renderSwiftUISheetSnapshot(
                    DIPSInfoPopoverView(model: delegate.model, bundle: sampleB, info: sampleB.dipsInfo),
                    size: CGSize(width: 420, height: 480),
                    waitMs: 140,
                    to: infoURL
                )
                let infoPopoverOK = delegate.model.showProvenancePopover && fm.fileExists(atPath: infoURL.path)
                delegate.model.showProvenancePopover = false
                delegate.model.setSelectedCell(id32: prevSelectedCell32)
                try check("T24-image-info-popover-snapshot", infoPopoverOK)
            }
        }

        // ------------------------------------------------------------------
        // TEST 25: Full-Stack Native Undo / Redo (⌘Z / ⇧⌘Z) Across ROIs, Masks,
        //          Channel Display, Speculative Crop-Box No-Op, and Spot Layer Visibility
        // ------------------------------------------------------------------
        do {
            delegate.model.clearAllManagedROIs()
            delegate.model.clearUndoHistory()
            delegate.model.syncMaskLayersFromBundle()
            await pump(80)

            // 25a: ROI add & delete exact Undo/Redo round-trip
            let roiBeforeAdd = delegate.model.managedROIs.count
            let t25ROI = ImageJROI.rectangle(name: "UndoCheckROI", rect: CGRect(x: 40, y: 40, width: 80, height: 80))
            delegate.model.addManagedROI(t25ROI)
            let roiAfterAdd = delegate.model.managedROIs.count
            delegate.model.performUndo()
            let roiAfterUndoAdd = delegate.model.managedROIs.count
            delegate.model.performRedo()
            let roiAfterRedoAdd = delegate.model.managedROIs.count
            delegate.model.removeManagedROI(t25ROI.id)
            let roiAfterDel = delegate.model.managedROIs.count
            delegate.model.performUndo()
            let roiAfterUndoDel = delegate.model.managedROIs.count
            let roiRestoredName = delegate.model.managedROIs.first(where: { $0.id == t25ROI.id })?.name
            delegate.model.performRedo() // clean up ROI
            try check(
                "T25-undo-redo-roi-add-delete",
                roiAfterAdd == roiBeforeAdd + 1
                    && roiAfterUndoAdd == roiBeforeAdd
                    && roiAfterRedoAdd == roiBeforeAdd + 1
                    && roiAfterDel == roiBeforeAdd
                    && roiAfterUndoDel == roiBeforeAdd + 1
                    && roiRestoredName == "UndoCheckROI",
                "add=\(roiAfterAdd), undoAdd=\(roiAfterUndoAdd), redoAdd=\(roiAfterRedoAdd), undoDel=\(roiAfterUndoDel)"
            )

            // 25b: Mask flag / hide / layer add Undo/Redo round-trip
            if let activeMask = delegate.model.activeMaskLayer, let b = delegate.model.bundle {
                let probeCell: UInt32 = 1
                let wasFlagged = activeMask.flaggedCellIDs.contains(probeCell)
                delegate.model.toggleFlagMaskCell(probeCell)
                let flaggedNow = delegate.model.activeMaskLayer?.flaggedCellIDs.contains(probeCell) ?? false
                delegate.model.performUndo()
                let flaggedAfterUndo = delegate.model.activeMaskLayer?.flaggedCellIDs.contains(probeCell) ?? false
                delegate.model.performRedo()
                let flaggedAfterRedo = delegate.model.activeMaskLayer?.flaggedCellIDs.contains(probeCell) ?? false
                delegate.model.performUndo() // restore flag

                let wasExcluded = delegate.model.activeMaskLayer?.excludedCellIDs.contains(probeCell) ?? false
                delegate.model.toggleExcludeMaskCell(probeCell)
                let excludedNow = delegate.model.activeMaskLayer?.excludedCellIDs.contains(probeCell) ?? false
                delegate.model.performUndo()
                let excludedAfterUndo = delegate.model.activeMaskLayer?.excludedCellIDs.contains(probeCell) ?? false
                delegate.model.performRedo()
                let excludedAfterRedo = delegate.model.activeMaskLayer?.excludedCellIDs.contains(probeCell) ?? false
                delegate.model.performUndo() // restore visibility

                let maskCount0 = delegate.model.maskLayers.count
                var extraPx = [UInt16](repeating: 0, count: b.width * b.height)
                for y in 20..<60 {
                    for x in 20..<60 { extraPx[y * b.width + x] = 1 }
                }
                let extraMeta = TIFFMetadata(
                    width: b.width, height: b.height, bitsPerSample: 16, samplesPerPixel: 1,
                    compression: 1, photometricInterpretation: 1, isBigEndian: false,
                    ifdOffset: 0, imageDescription: nil
                )
                let extraPlane = TIFFPlane(url: outDir.appendingPathComponent("t25_mask.tif"), metadata: extraMeta, pixels: extraPx)
                delegate.model.addMaskLayer(
                    plane: extraPlane, name: "SyntheticExtraMask", source: .imported,
                    url: nil, objectCount: 1, mode: .addNewLayer
                )
                let maskCountAfterAdd = delegate.model.maskLayers.count
                delegate.model.performUndo()
                let maskCountAfterUndo = delegate.model.maskLayers.count
                delegate.model.performRedo()
                let maskCountAfterRedo = delegate.model.maskLayers.count
                delegate.model.performUndo()

                try check(
                    "T25-undo-redo-mask-flag-hide-layer",
                    flaggedNow == !wasFlagged && flaggedAfterUndo == wasFlagged && flaggedAfterRedo == !wasFlagged
                        && excludedNow == !wasExcluded && excludedAfterUndo == wasExcluded && excludedAfterRedo == !wasExcluded
                        && maskCountAfterAdd == maskCount0 + 1
                        && maskCountAfterUndo == maskCount0
                        && maskCountAfterRedo == maskCount0 + 1,
                    "flagOK=\(flaggedAfterUndo == wasFlagged), hideOK=\(excludedAfterUndo == wasExcluded), layers=\(maskCount0)->\(maskCountAfterAdd)->\(maskCountAfterUndo)"
                )
            }

            // 25c: Channel window & gamma Undo/Redo round-trip
            if let ch0 = delegate.model.bundle?.channels.first {
                let origBlack = ch0.display.blackPoint
                let origWhite = ch0.display.whitePoint
                let origGamma = ch0.display.gamma
                let newBlack: UInt16 = (origBlack == 333) ? 444 : 333
                let newWhite: UInt16 = (origWhite == 12345) ? 13456 : 12345
                let newGamma: Float = abs(origGamma - 1.45) < 0.05 ? 0.75 : 1.45

                delegate.model.setWindow(0, black: newBlack, white: newWhite)
                let winChanged = delegate.model.bundle?.channels[0].display.blackPoint == newBlack
                    && delegate.model.bundle?.channels[0].display.whitePoint == newWhite
                delegate.model.performUndo()
                let winUndone = delegate.model.bundle?.channels[0].display.blackPoint == origBlack
                    && delegate.model.bundle?.channels[0].display.whitePoint == origWhite
                delegate.model.performRedo()
                let winRedone = delegate.model.bundle?.channels[0].display.blackPoint == newBlack
                    && delegate.model.bundle?.channels[0].display.whitePoint == newWhite
                delegate.model.performUndo()

                delegate.model.setGamma(0, newGamma)
                let gamChanged = abs((delegate.model.bundle?.channels[0].display.gamma ?? 0) - newGamma) < 0.01
                delegate.model.performUndo()
                let gamUndone = abs((delegate.model.bundle?.channels[0].display.gamma ?? 0) - origGamma) < 0.01
                delegate.model.performRedo()
                let gamRedone = abs((delegate.model.bundle?.channels[0].display.gamma ?? 0) - newGamma) < 0.01
                delegate.model.performUndo()

                try check(
                    "T25-undo-redo-channel-window-gamma",
                    winChanged && winUndone && winRedone && gamChanged && gamUndone && gamRedone,
                    "win=\(winUndone)/\(winRedone), gamma=\(gamUndone)/\(gamRedone)"
                )
            }

            // 25d: Speculative crop-box stray click (< minROISizePx) MUST pop no-op undo entry!
            let undoNameBeforeCrop = delegate.model.undoActionName
            let canUndoBeforeCrop = delegate.model.canUndo
            delegate.model.spotROIMode = true
            let strayPt = CGPoint(x: 120, y: 120)
            delegate.model.spotROIBegin(device: strayPt)
            delegate.model.spotROIEnd(device: strayPt)
            let noOpPopped = (delegate.model.spotROIRect == nil)
                && (delegate.model.canUndo == canUndoBeforeCrop)
                && (delegate.model.undoActionName == undoNameBeforeCrop)
            try check(
                "T25-undo-speculative-crop-noop",
                noOpPopped,
                "before=\(undoNameBeforeCrop ?? "nil"), after=\(delegate.model.undoActionName ?? "nil")"
            )

            // 25e: Spot layer visibility Undo/Redo round-trip
            if let spotRunID = delegate.model.activeSpotiflowRun?.id {
                let vis0 = delegate.model.isSpotLayerVisible(spotRunID)
                delegate.model.toggleSpotLayerVisibility(spotRunID)
                let vis1 = delegate.model.isSpotLayerVisible(spotRunID)
                delegate.model.performUndo()
                let visUndo = delegate.model.isSpotLayerVisible(spotRunID)
                delegate.model.performRedo()
                let visRedo = delegate.model.isSpotLayerVisible(spotRunID)
                delegate.model.performUndo()
                try check(
                    "T25-undo-redo-spot-layer-visibility",
                    vis1 == !vis0 && visUndo == vis0 && visRedo == !vis0,
                    "vis0=\(vis0), toggled=\(vis1), undo=\(visUndo), redo=\(visRedo)"
                )
            }
        }

        // ------------------------------------------------------------------
        // TEST 26: Floating Workbench Keyboard Routing (ROIManager, MaskManager,
        //          SpotManager, AnalysisStudio, ExportStudio) + Text-Field Focus Safety
        // ------------------------------------------------------------------
        do {
            delegate.model.windowManager = delegate.workbenchWindows
            delegate.model.clearAllManagedROIs()
            delegate.model.clearUndoHistory()

            let workbenches: [(sheet: ActiveWorkbenchSheet, kind: WorkbenchWindowKind)] = [
                (.roiManager, .roiManager),
                (.maskManager, .maskManager),
                (.spotManager, .spotManager),
                (.analysisStudio, .analysisStudio),
                (.exportStudio(.full), .exportStudio),
            ]

            func makeKeyDown(windowNumber: Int, chars: String, keyCode: UInt16, mods: NSEvent.ModifierFlags = []) -> NSEvent? {
                NSEvent.keyEvent(
                    with: .keyDown,
                    location: .zero,
                    modifierFlags: mods,
                    timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: windowNumber,
                    context: nil,
                    characters: chars,
                    charactersIgnoringModifiers: chars,
                    isARepeat: false,
                    keyCode: keyCode
                )
            }

            var openedCount = 0
            var undoCmdPassed = 0
            var canvasKeyChecked = 0
            var textExclusionPassed = 0
            var failedCanvasKinds: [String] = []

            for entry in workbenches {
                delegate.model.presentSheet(entry.sheet)
                await pump(100)
                guard let wbWin = delegate.workbenchWindows.window(for: entry.kind),
                      delegate.workbenchWindows.kind(for: wbWin) == entry.kind else {
                    continue
                }
                openedCount += 1

                // Verify ⌘Z / ⇧⌘Z keyboard events route cleanly through the real AppDelegate key router
                // while each floating workbench window is the active key window!
                let probeROI = ImageJROI.rectangle(name: "KeyRoute_\(entry.kind.rawValue)", rect: CGRect(x: 30, y: 30, width: 60, height: 60))
                let roiCountBefore = delegate.model.managedROIs.count
                delegate.model.addManagedROI(probeROI)
                var cmdZConsumed = false
                var shiftCmdZConsumed = false
                if let cmdZ = makeKeyDown(windowNumber: wbWin.windowNumber, chars: "z", keyCode: 6, mods: [.command]) {
                    cmdZConsumed = (delegate.handleLocalKeyDownEvent(cmdZ, keyWindowOverride: wbWin) == nil)
                }
                let afterCmdZ = delegate.model.managedROIs.count
                if let shiftCmdZ = makeKeyDown(windowNumber: wbWin.windowNumber, chars: "Z", keyCode: 6, mods: [.command, .shift]) {
                    shiftCmdZConsumed = (delegate.handleLocalKeyDownEvent(shiftCmdZ, keyWindowOverride: wbWin) == nil)
                }
                let afterShiftCmdZ = delegate.model.managedROIs.count
                if cmdZConsumed && shiftCmdZConsumed && afterCmdZ == roiCountBefore && afterShiftCmdZ == roiCountBefore + 1 {
                    undoCmdPassed += 1
                }
                delegate.model.removeManagedROI(probeROI.id)

                // Verify BOTH:
                // (a) plain canvas shortcut ("b" toggles scale bar) routes cleanly from every floating workbench, AND
                // (b) focusing an NSTextView inside the floating workbench safely blocks plain-key canvas shortcuts!
                let scaleBefore = delegate.model.showScaleBar
                if let bEvt = makeKeyDown(windowNumber: wbWin.windowNumber, chars: "b", keyCode: 11) {
                    _ = delegate.handleLocalKeyDownEvent(bEvt, keyWindowOverride: wbWin)
                }
                if delegate.model.showScaleBar == !scaleBefore {
                    canvasKeyChecked += 1
                    if let bEvt2 = makeKeyDown(windowNumber: wbWin.windowNumber, chars: "b", keyCode: 11) {
                        _ = delegate.handleLocalKeyDownEvent(bEvt2, keyWindowOverride: wbWin)
                    }
                } else {
                    let frName = wbWin.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
                    failedCanvasKinds.append("\(entry.kind.rawValue)(fr=\(frName))")
                }

                // Attach temporary NSTextView as first responder to verify text-focus safety exclusion
                let tv = NSTextView(frame: NSRect(x: 0, y: 0, width: 100, height: 24))
                wbWin.contentView?.addSubview(tv)
                let becameFR = wbWin.makeFirstResponder(tv)
                let scaleWhileEditing = delegate.model.showScaleBar
                var bPassedThrough = false
                if becameFR, let bBlocked = makeKeyDown(windowNumber: wbWin.windowNumber, chars: "b", keyCode: 11) {
                    bPassedThrough = (delegate.handleLocalKeyDownEvent(bBlocked, keyWindowOverride: wbWin) != nil)
                }
                if becameFR && bPassedThrough && delegate.model.showScaleBar == scaleWhileEditing {
                    textExclusionPassed += 1
                }
                wbWin.makeFirstResponder(nil)
                tv.removeFromSuperview()

                delegate.model.closeSubwindow(entry.kind)
                await pump(60)
            }

            try check(
                "T26-floating-window-shortcuts",
                openedCount == 5 && undoCmdPassed == 5 && canvasKeyChecked == 5 && textExclusionPassed == 5,
                "opened=\(openedCount)/5, cmdZ=\(undoCmdPassed)/5, canvasKey=\(canvasKeyChecked)/5, textSafe=\(textExclusionPassed)/5\(failedCanvasKinds.isEmpty ? "" : ", failedCanvas=\(failedCanvasKinds.joined(separator: ","))")"
            )
        }

        // ------------------------------------------------------------------
        // TEST 27: Synthetic Multi-Channel Per-Channel ROI & Mask Spot Counts (DAPI == 0!)
        //          + ROI-Offset RS-FISH CSV Import + Auto-Unhide + Channel Sync State
        // ------------------------------------------------------------------
        do {
            let t27Dir = outDir.appendingPathComponent("t27_spots_sync", isDirectory: true)
            try? fm.removeItem(at: t27Dir)
            try fm.createDirectory(at: t27Dir, withIntermediateDirectories: true)

            let sw = 256, sh = 256
            let t27Tiff = t27Dir.appendingPathComponent("synthetic_3ch_dapi_gfp_farred.tif")
            var ch0 = [UInt16](repeating: 180, count: sw * sh) // 405 nm (DAPI — 0 spots!)
            var ch1 = [UInt16](repeating: 150, count: sw * sh) // 488 nm (GFP)
            var ch2 = [UInt16](repeating: 150, count: sw * sh) // 637 nm (Far-Red)

            func stampGaussian(_ buf: inout [UInt16], cx: Int, cy: Int, amp: Double, sigma: Double = 1.6) {
                let r = 6
                for dy in -r...r {
                    let py = cy + dy
                    guard py >= 0, py < sh else { continue }
                    for dx in -r...r {
                        let px = cx + dx
                        guard px >= 0, px < sw else { continue }
                        let v = amp * exp(-Double(dx * dx + dy * dy) / (2.0 * sigma * sigma))
                        buf[py * sw + px] = UInt16(min(65535, Int(buf[py * sw + px]) + Int(v)))
                    }
                }
            }

            // Bright DAPI nuclei regions inside Cell #1 (ROI-Alpha) and Cell #2 (ROI-Beta)
            for y in 36..<96 { for x in 36..<96 { ch0[y * sw + x] = 18_000 } }
            for y in 156..<216 { for x in 156..<216 { ch0[y * sw + x] = 18_000 } }

            // Spots in 488 nm: 3 inside ROI-Alpha/Cell#1, 2 inside ROI-Beta/Cell#2
            let pts488: [(Double, Double)] = [(50, 50), (68, 62), (82, 78), (170, 170), (196, 192)]
            // Spots in 637 nm: 2 inside ROI-Alpha/Cell#1, 0 inside ROI-Beta/Cell#2
            let pts637: [(Double, Double)] = [(54, 54), (76, 72)]
            for (x, y) in pts488 { stampGaussian(&ch1, cx: Int(x), cy: Int(y), amp: 32_000) }
            for (x, y) in pts637 { stampGaussian(&ch2, cx: Int(x), cy: Int(y), amp: 35_000) }

            let t27Specs: [(label: String, nm: Int, tint: ChannelTint, px: [UInt16])] = [
                ("405 nm", 405, .blue, ch0),
                ("488 nm", 488, .green, ch1),
                ("637 nm", 637, .magenta, ch2),
            ]
            var t27Channels: [LoadedChannel] = []
            for (idx, spec) in t27Specs.enumerated() {
                let meta = TIFFMetadata(
                    width: sw, height: sh, bitsPerSample: 16, samplesPerPixel: 1,
                    compression: 1, photometricInterpretation: 1, isBigEndian: false,
                    ifdOffset: 0, imageDescription: nil, pageIndex: idx, totalPages: 3,
                    channelName: spec.label, physicalSizeXUm: 0.20, physicalSizeYUm: 0.20,
                    fileFormat: "ImageJ"
                )
                let plane = TIFFPlane(url: t27Tiff, metadata: meta, pixels: spec.px)
                t27Channels.append(LoadedChannel(
                    index: idx, label: spec.label, wavelengthNm: spec.nm,
                    plane: plane, stats: HistogramMath.computeStats(pixels: spec.px),
                    rawSiblingURL: nil, rawPlane: nil,
                    display: ChannelDisplaySettings(blackPoint: 100, whitePoint: 28_000, gamma: 1.0, tint: spec.tint, lut: .tint, isVisible: true)
                ))
            }
            let t27Bundle = ChannelBundle(
                title: "synthetic_t27_fov", sourceDirectory: t27Dir,
                width: sw, height: sh, channels: t27Channels,
                physicalSizeXUm: 0.20, physicalSizeYUm: 0.20,
                fileFormat: "ImageJ", sourceURLs: [t27Tiff]
            )
            try HeadlessExporter.writeRaw16BitTIFF(bundle: t27Bundle, to: t27Tiff, showRaw: false, preserveAllChannels: true)

            delegate.model.reload(urls: [t27Tiff])
            let t27Loaded = await waitUntil { !delegate.model.isLoading && delegate.model.bundle?.channels.count == 3 }
            try check("T27-synthetic-3ch-loaded", t27Loaded)
            await pump(100)

            // Attach 2-cell segmentation mask matching ROI-Alpha (Cell #1) & ROI-Beta (Cell #2)
            var maskPx = [UInt16](repeating: 0, count: sw * sh)
            for y in 36..<96 { for x in 36..<96 { maskPx[y * sw + x] = 1 } }
            for y in 156..<216 { for x in 156..<216 { maskPx[y * sw + x] = 2 } }
            let maskMeta = TIFFMetadata(
                width: sw, height: sh, bitsPerSample: 16, samplesPerPixel: 1,
                compression: 1, photometricInterpretation: 1, isBigEndian: false,
                ifdOffset: 0, imageDescription: nil, physicalSizeXUm: 0.20, physicalSizeYUm: 0.20
            )
            let maskPlane = TIFFPlane(url: t27Dir.appendingPathComponent("t27_mask.tif"), metadata: maskMeta, pixels: maskPx)
            delegate.model.addMaskLayer(
                plane: maskPlane, name: "SyntheticCells", source: .imported,
                url: maskPlane.url, objectCount: 2, mode: .replaceActive
            )

            let roiAlpha = ImageJROI.rectangle(name: "ROI-Alpha", rect: CGRect(x: 20, y: 20, width: 96, height: 96))
            let roiBeta = ImageJROI.rectangle(name: "ROI-Beta", rect: CGRect(x: 140, y: 140, width: 96, height: 96))
            delegate.model.clearAllManagedROIs()
            delegate.model.addManagedROI(roiAlpha)
            delegate.model.addManagedROI(roiBeta)

            // 27a: ROI-offset RS-FISH CSV import + auto-unhide hidden 637 nm channel + sync behavior
            let rsCSV = t27Dir.appendingPathComponent("synthetic_637nm_roi_rsfish_spots.csv")
            // Local crop coords relative to cropOffset (20, 20): (34, 34) -> (54, 54), (56, 52) -> (76, 72),
            // plus an out-of-ROI decoy at local (115, 115) -> (135, 135) outside ROI-Alpha [20..116]!
            let rsCSVText = """
            x,y,t,c,intensity
            34.0,34.0,1,1,32000
            56.0,52.0,1,1,34000
            115.0,115.0,1,1,29000
            """
            try Data(rsCSVText.utf8).write(to: rsCSV)

            // Hide 637 nm (ch index 2) while spotSyncWithImageChannels is ON before importing RS-FISH CSV!
            delegate.model.spotSyncWithImageChannels = true
            delegate.model.toggleVisibility(2)
            try check("T27-ch637-hidden-before-rsfish", delegate.model.bundle?.channels[2].display.isVisible == false)

            delegate.model.loadSpotiflowCSV(
                from: [rsCSV],
                preferredName: "RS-FISH · 637 nm · ROI-Alpha",
                cropOffset: CGPoint(x: 20, y: 20),
                scopeROIs: [roiAlpha]
            )
            let rsImported = await waitUntil(timeoutSec: 5.0) {
                delegate.model.activeSpotiflowRun?.name == "RS-FISH · 637 nm · ROI-Alpha"
            }
            let importedSpots = delegate.model.activeSpotiflowRun?.dataset.spots ?? []
            let offsetOK = importedSpots.count == 2
                && importedSpots.contains(where: { abs($0.xPx - 54.0) < 0.2 && abs($0.yPx - 54.0) < 0.2 })
                && importedSpots.contains(where: { abs($0.xPx - 76.0) < 0.2 && abs($0.yPx - 72.0) < 0.2 })
            let autoUnhidOK = (delegate.model.bundle?.channels[2].display.isVisible == true)
                && (delegate.model.filteredSpotiflowSpots().count == 2)

            // Verify spotSyncWithImageChannels hides 637 nm spots when ch2 turns off, and unsync reveals them!
            delegate.model.toggleVisibility(2)
            let hiddenWhenSynced = delegate.model.filteredSpotiflowSpots().count == 0
            delegate.model.toggleSpotSyncWithImageChannels()
            let visibleWhenUnsynced = (!delegate.model.spotSyncWithImageChannels)
                && (delegate.model.filteredSpotiflowSpots().count == 2)
            delegate.model.toggleVisibility(2) // turn ch2 back on
            delegate.model.toggleSpotSyncWithImageChannels() // restore sync ON

            try check(
                "T27-rsfish-roi-offset-auto-unhide-and-sync",
                rsImported && offsetOK && autoUnhidOK && hiddenWhenSynced && visibleWhenUnsynced,
                "imported=\(importedSpots.count), offsetOK=\(offsetOK), autoUnhid=\(autoUnhidOK), syncHide=\(hiddenWhenSynced), unsyncShow=\(visibleWhenUnsynced)"
            )

            // 27b: Install 2-spot-channel dataset (488 nm + 637 nm; DAPI 405 nm has ZERO spots!)
            //      Verify per-channel ROI & Mask spot counts (DAPI == 0, NEVER ROI-total!)
            var multiSpots: [SpotiflowSpot] = []
            var sid = 1
            for (x, y) in pts488 {
                let cid: UInt32 = x < 120 ? 1 : 2
                multiSpots.append(SpotiflowSpot(
                    id: sid, xPx: x, yPx: y, zPx: nil, probability: 0.94,
                    wavelengthNm: 488, channelLabel: "488 nm", cellID: cid, peakIntensity: 32_000
                ))
                sid += 1
            }
            for (x, y) in pts637 {
                multiSpots.append(SpotiflowSpot(
                    id: sid, xPx: x, yPx: y, zPx: nil, probability: 0.92,
                    wavelengthNm: 637, channelLabel: "637 nm", cellID: 1, peakIntensity: 35_000
                ))
                sid += 1
            }
            let ds27 = SpotiflowDataset(
                sourceDirectory: t27Dir,
                channels: [
                    SpotiflowChannelSummary(id: "nm-488", wavelengthNm: 488, label: "488 nm", csvURL: t27Dir, heatmapURL: nil, totalSpots: 5, medianProbability: 0.94, meanProbability: 0.94, spotsInCells: 5, spotsOutsideCells: 0),
                    SpotiflowChannelSummary(id: "nm-637", wavelengthNm: 637, label: "637 nm", csvURL: t27Dir, heatmapURL: nil, totalSpots: 2, medianProbability: 0.92, meanProbability: 0.92, spotsInCells: 2, spotsOutsideCells: 0),
                ],
                spots: multiSpots,
                defaultThreshold: 0.5,
                modelName: "Spotiflow"
            )
            let run27 = SpotiflowRun(id: "t27-2ch-spots", name: "Synthetic 2-Channel Spots", modelName: "Spotiflow", directory: t27Dir, dataset: ds27)
            delegate.model.customSpotiflowRuns = [run27]
            delegate.model.activeSpotiflowRunID = run27.id
            delegate.model.spotProbThreshold = 0.5
            delegate.model.invalidateSpotCaches()

            delegate.model.measureManagedROIs()
            delegate.model.extractActiveMaskStats(scope: .fullImage)
            let maskStats27Done = await waitUntil(timeoutSec: 5.0) {
                !delegate.model.isExtractingMaskStats && delegate.model.lastMaskStats != nil
            }

            let mAlpha = delegate.model.roiMeasurements.first(where: { $0.roiName == "ROI-Alpha" })
            let mBeta = delegate.model.roiMeasurements.first(where: { $0.roiName == "ROI-Beta" })
            let alphaDapi = mAlpha?.channels.first(where: { $0.channelLabel == "405 nm" })?.spotCount
            let alpha488 = mAlpha?.channels.first(where: { $0.channelLabel == "488 nm" })?.spotCount
            let alpha637 = mAlpha?.channels.first(where: { $0.channelLabel == "637 nm" })?.spotCount
            let betaDapi = mBeta?.channels.first(where: { $0.channelLabel == "405 nm" })?.spotCount
            let beta488 = mBeta?.channels.first(where: { $0.channelLabel == "488 nm" })?.spotCount
            let beta637 = mBeta?.channels.first(where: { $0.channelLabel == "637 nm" })?.spotCount

            let c1Stat = delegate.model.lastMaskStats?.objects.first(where: { $0.id == 1 })
            let c2Stat = delegate.model.lastMaskStats?.objects.first(where: { $0.id == 2 })
            let c1Dapi = c1Stat?.channels.first(where: { $0.channelLabel == "405 nm" })?.spotCount
            let c1_488 = c1Stat?.channels.first(where: { $0.channelLabel == "488 nm" })?.spotCount
            let c1_637 = c1Stat?.channels.first(where: { $0.channelLabel == "637 nm" })?.spotCount
            let c2Dapi = c2Stat?.channels.first(where: { $0.channelLabel == "405 nm" })?.spotCount
            let c2_488 = c2Stat?.channels.first(where: { $0.channelLabel == "488 nm" })?.spotCount
            let c2_637 = c2Stat?.channels.first(where: { $0.channelLabel == "637 nm" })?.spotCount

            try check(
                "T27-per-channel-roi-and-mask-spot-counts-dapi-zero",
                maskStats27Done
                    && mAlpha?.spotCount == 5 && alphaDapi == 0 && alpha488 == 3 && alpha637 == 2
                    && mBeta?.spotCount == 2 && betaDapi == 0 && beta488 == 2 && beta637 == 0
                    && c1Stat?.spotCount == 5 && c1Dapi == 0 && c1_488 == 3 && c1_637 == 2
                    && c2Stat?.spotCount == 2 && c2Dapi == 0 && c2_488 == 2 && c2_637 == 0,
                "ROI-A=(dapi:\(alphaDapi ?? -1),488:\(alpha488 ?? -1),637:\(alpha637 ?? -1)), Cell1=(dapi:\(c1Dapi ?? -1),488:\(c1_488 ?? -1),637:\(c1_637 ?? -1))"
            )
        }

        // ------------------------------------------------------------------
        // TEST 28: Dual-Mask Compartments (Nuclei, Cytoplasm A-B, Rim),
        //          3-Color & 2-Color Spot Overlap Finder + CSR, SummaryTableEngine Parity,
        //          and Retina Snapshots (37, 38, 39)
        // ------------------------------------------------------------------
        do {
            let t28Dir = outDir.appendingPathComponent("t28_compartments_overlap", isDirectory: true)
            try? fm.removeItem(at: t28Dir)
            try fm.createDirectory(at: t28Dir, withIntermediateDirectories: true)

            let sw = 256, sh = 256
            let calUm = 0.15
            let t28Tiff = t28Dir.appendingPathComponent("synthetic_4ch_compartments.tif")
            var p405 = [UInt16](repeating: 180, count: sw * sh)
            var p488 = [UInt16](repeating: 160, count: sw * sh)
            var p561 = [UInt16](repeating: 160, count: sw * sh)
            var p637 = [UInt16](repeating: 160, count: sw * sh)

            // Mask A (Cell_Body): 2 circular cells (Cell #1 @ (76,76) r=44, Cell #2 @ (180,180) r=44)
            // Mask B (Nuclei):    2 circular nuclei (Nuc #1 @ (76,76) r=18, Nuc #2 @ (180,180) r=18)
            var cellMaskPx = [UInt16](repeating: 0, count: sw * sh)
            var nucMaskPx = [UInt16](repeating: 0, count: sw * sh)
            let cellCenters: [(id: UInt16, cx: Int, cy: Int)] = [(1, 76, 76), (2, 180, 180)]
            for y in 0..<sh {
                for x in 0..<sw {
                    for c in cellCenters {
                        let d2 = (x - c.cx) * (x - c.cx) + (y - c.cy) * (y - c.cy)
                        if d2 <= 44 * 44 { cellMaskPx[y * sw + x] = c.id }
                        if d2 <= 18 * 18 {
                            nucMaskPx[y * sw + x] = c.id
                            p405[y * sw + x] = 24_000
                        }
                    }
                }
            }

            func stampSpot(_ buf: inout [UInt16], x: Double, y: Double, amp: Double) {
                let cx = Int(x.rounded()), cy = Int(y.rounded())
                for dy in -5...5 {
                    let py = cy + dy
                    guard py >= 0, py < sh else { continue }
                    for dx in -5...5 {
                        let px = cx + dx
                        guard px >= 0, px < sw else { continue }
                        let d2 = Double(dx * dx + dy * dy)
                        let v = amp * exp(-d2 / (2.0 * 1.5 * 1.5))
                        buf[py * sw + px] = UInt16(min(65535, Int(buf[py * sw + px]) + Int(v)))
                    }
                }
            }

            // Exact 3-color & 2-color clusters:
            // 1) 3-color cluster #1 inside Cell #1 Nucleus: (70, 72)
            // 2) 3-color cluster #2 inside Cell #1 Nucleus: (82, 80)
            // 3) 2-color (488+637) cluster in Cell #1 Rim (at x=118, y=76 -> 2 px from r=44 boundary at 120!)
            // 4) 2-color (488+637) cluster in Cell #1 Cytoplasm interior (at x=102, y=76 -> dist 26 from center, outside r=18 nucleus, 18 px from outer rim!)
            // 5) 2-color (561+637) cluster in Cell #2 Cytoplasm interior (at x=204, y=180)
            // 6) Singleton 488 inside Cell #2 Nucleus (180, 180)
            // 7) Singleton 561 outside cells (20, 224)
            struct SpotSeed { let x: Double; let y: Double; let nm: Int; let label: String; let prob: Double; let cellID: UInt32? }
            let seeds: [SpotSeed] = [
                // 3-color #1 (Nucleus of Cell #1)
                SpotSeed(x: 70.0, y: 72.0, nm: 488, label: "488 nm", prob: 0.96, cellID: 1),
                SpotSeed(x: 70.6, y: 72.3, nm: 561, label: "561 nm", prob: 0.94, cellID: 1),
                SpotSeed(x: 70.3, y: 71.5, nm: 637, label: "637 nm", prob: 0.95, cellID: 1),
                // 3-color #2 (Nucleus of Cell #1)
                SpotSeed(x: 82.0, y: 80.0, nm: 488, label: "488 nm", prob: 0.93, cellID: 1),
                SpotSeed(x: 82.5, y: 80.4, nm: 561, label: "561 nm", prob: 0.91, cellID: 1),
                SpotSeed(x: 81.7, y: 80.6, nm: 637, label: "637 nm", prob: 0.92, cellID: 1),
                // 2-color (488+637) in Cell #1 Rim
                SpotSeed(x: 118.0, y: 76.0, nm: 488, label: "488 nm", prob: 0.89, cellID: 1),
                SpotSeed(x: 118.4, y: 76.5, nm: 637, label: "637 nm", prob: 0.88, cellID: 1),
                // 2-color (488+637) in Cell #1 Cytoplasm interior
                SpotSeed(x: 102.0, y: 76.0, nm: 488, label: "488 nm", prob: 0.90, cellID: 1),
                SpotSeed(x: 102.6, y: 76.2, nm: 637, label: "637 nm", prob: 0.87, cellID: 1),
                // 2-color (561+637) in Cell #2 Cytoplasm interior
                SpotSeed(x: 204.0, y: 180.0, nm: 561, label: "561 nm", prob: 0.91, cellID: 2),
                SpotSeed(x: 204.5, y: 180.4, nm: 637, label: "637 nm", prob: 0.90, cellID: 2),
                // Singletons
                SpotSeed(x: 180.0, y: 180.0, nm: 488, label: "488 nm", prob: 0.86, cellID: 2),
                SpotSeed(x: 20.0, y: 224.0, nm: 561, label: "561 nm", prob: 0.84, cellID: nil),
            ]
            for s in seeds {
                switch s.nm {
                case 488: stampSpot(&p488, x: s.x, y: s.y, amp: 34_000)
                case 561: stampSpot(&p561, x: s.x, y: s.y, amp: 32_000)
                case 637: stampSpot(&p637, x: s.x, y: s.y, amp: 36_000)
                default: break
                }
            }

            let t28ChDefs: [(String, Int, ChannelTint, [UInt16])] = [
                ("405 nm", 405, .blue, p405),
                ("488 nm", 488, .green, p488),
                ("561 nm", 561, .orange, p561),
                ("637 nm", 637, .magenta, p637),
            ]
            var t28Channels: [LoadedChannel] = []
            for (idx, def) in t28ChDefs.enumerated() {
                let meta = TIFFMetadata(
                    width: sw, height: sh, bitsPerSample: 16, samplesPerPixel: 1,
                    compression: 1, photometricInterpretation: 1, isBigEndian: false,
                    ifdOffset: 0, imageDescription: nil, pageIndex: idx, totalPages: 4,
                    channelName: def.0, physicalSizeXUm: calUm, physicalSizeYUm: calUm,
                    fileFormat: "ImageJ"
                )
                let pl = TIFFPlane(url: t28Tiff, metadata: meta, pixels: def.3)
                t28Channels.append(LoadedChannel(
                    index: idx, label: def.0, wavelengthNm: def.1,
                    plane: pl, stats: HistogramMath.computeStats(pixels: def.3),
                    rawSiblingURL: nil, rawPlane: nil,
                    display: ChannelDisplaySettings(blackPoint: 100, whitePoint: 30_000, gamma: 1.0, tint: def.2, lut: .tint, isVisible: true)
                ))
            }
            let t28Bundle = ChannelBundle(
                title: "synthetic_t28_multicompartment", sourceDirectory: t28Dir,
                width: sw, height: sh, channels: t28Channels,
                physicalSizeXUm: calUm, physicalSizeYUm: calUm,
                fileFormat: "ImageJ", sourceURLs: [t28Tiff]
            )
            try HeadlessExporter.writeRaw16BitTIFF(bundle: t28Bundle, to: t28Tiff, showRaw: false, preserveAllChannels: true)

            delegate.model.reload(urls: [t28Tiff])
            let t28Loaded = await waitUntil { !delegate.model.isLoading && delegate.model.bundle?.channels.count == 4 }
            try check("T28-synthetic-4ch-loaded", t28Loaded)
            await pump(100)

            let maskMeta28 = TIFFMetadata(
                width: sw, height: sh, bitsPerSample: 16, samplesPerPixel: 1,
                compression: 1, photometricInterpretation: 1, isBigEndian: false,
                ifdOffset: 0, imageDescription: nil, physicalSizeXUm: calUm, physicalSizeYUm: calUm
            )
            let cellMaskPlane = TIFFPlane(url: t28Dir.appendingPathComponent("cell_body_mask.tif"), metadata: maskMeta28, pixels: cellMaskPx)
            let nucMaskPlane = TIFFPlane(url: t28Dir.appendingPathComponent("nuclei_mask.tif"), metadata: maskMeta28, pixels: nucMaskPx)
            let layerCells = SegmentationMaskLayer(name: "Cell_Body", source: .cellposeSAM, url: cellMaskPlane.url, plane: cellMaskPlane, objectCount: 2, colorARGB: 0xFF34D399)
            let layerNuclei = SegmentationMaskLayer(name: "Nuclei", source: .dips, url: nucMaskPlane.url, plane: nucMaskPlane, objectCount: 2, colorARGB: 0xFF38BDF8)

            delegate.model.addMaskLayer(plane: cellMaskPlane, name: "Cell_Body", source: .cellposeSAM, url: cellMaskPlane.url, objectCount: 2, mode: .replaceActive)
            delegate.model.addMaskLayer(plane: nucMaskPlane, name: "Nuclei", source: .dips, url: nucMaskPlane.url, objectCount: 2, mode: .addNewLayer)
            if let cellLayerID = delegate.model.maskLayers.first(where: { $0.name == "Cell_Body" })?.id {
                delegate.model.selectMaskLayer(cellLayerID)
            }

            let t28Spots: [SpotiflowSpot] = seeds.enumerated().map { idx, s in
                SpotiflowSpot(
                    id: idx + 1, xPx: s.x, yPx: s.y, zPx: nil, probability: s.prob,
                    wavelengthNm: s.nm, channelLabel: s.label, cellID: s.cellID, peakIntensity: 34_000
                )
            }
            let chSums28: [SpotiflowChannelSummary] = [
                (488, "488 nm"), (561, "561 nm"), (637, "637 nm"),
            ].map { nm, lbl in
                let sub = t28Spots.filter { $0.wavelengthNm == nm }
                let inC = sub.filter(\.isInsideCell).count
                return SpotiflowChannelSummary(
                    id: "nm-\(nm)", wavelengthNm: nm, label: lbl, csvURL: t28Dir, heatmapURL: nil,
                    totalSpots: sub.count, medianProbability: 0.91, meanProbability: 0.91,
                    spotsInCells: inC, spotsOutsideCells: sub.count - inC
                )
            }
            let ds28 = SpotiflowDataset(
                sourceDirectory: t28Dir, channels: chSums28, spots: t28Spots,
                defaultThreshold: 0.5, modelName: "Spotiflow"
            )
            let run28 = SpotiflowRun(id: "t28-3color-spots", name: "3-Color Spots", modelName: "Spotiflow", directory: t28Dir, dataset: ds28)
            delegate.model.customSpotiflowRuns = [run28]
            delegate.model.activeSpotiflowRunID = run28.id
            delegate.model.spotProbThreshold = 0.5
            delegate.model.showSpotiflowOverlay = true
            delegate.model.invalidateSpotCaches()

            // 28a: Verify CompartmentAnalysisEngine (Inside Nuclei A∩B, Cytoplasm A−B, Rim)
            let spotSrc = [LabeledSpotSource(id: run28.id, name: run28.name, spots: t28Spots)]
            let compNuclei = CompartmentAnalysisEngine.analyze(
                bundle: t28Bundle, spotSources: spotSrc, maskLayers: [layerCells, layerNuclei],
                config: CompartmentSelectionConfig(primaryMaskLayerID: layerCells.id, secondaryMaskLayerID: layerNuclei.id, rule: .both, rimWidthPx: 4)
            )
            let compCyto = CompartmentAnalysisEngine.analyze(
                bundle: t28Bundle, spotSources: spotSrc, maskLayers: [layerCells, layerNuclei],
                config: CompartmentSelectionConfig(primaryMaskLayerID: layerCells.id, secondaryMaskLayerID: layerNuclei.id, rule: .cytoplasm, rimWidthPx: 4)
            )
            let compRim = CompartmentAnalysisEngine.analyze(
                bundle: t28Bundle, spotSources: spotSrc, maskLayers: [layerCells, layerNuclei],
                config: CompartmentSelectionConfig(primaryMaskLayerID: layerCells.id, secondaryMaskLayerID: layerNuclei.id, rule: .primaryRim, rimWidthPx: 4)
            )
            let cell1Rec = compNuclei.cells.first(where: { $0.id == 1 })
            let cell2Rec = compNuclei.cells.first(where: { $0.id == 2 })
            try check(
                "T28-compartment-nuclei-cytoplasm-rim",
                compNuclei.matchingSpots.count == 7
                    && compCyto.matchingSpots.count == 6
                    && compRim.matchingSpots.count == 2
                    && cell1Rec?.inSecondarySpots == 6 && cell1Rec?.cytoplasmSpots == 4 && cell1Rec?.rimSpots == 2
                    && cell2Rec?.inSecondarySpots == 1 && cell2Rec?.cytoplasmSpots == 2,
                "nuc=\(compNuclei.matchingSpots.count), cyto=\(compCyto.matchingSpots.count), rim=\(compRim.matchingSpots.count)"
            )

            // 28b: Verify SpotOverlapClusterEngine (3-color, 2-color, combination counts & CSR enrichment)
            let overlap28 = SpotOverlapClusterEngine.analyze(
                spots: t28Spots,
                maxDistancePx: 2.5,
                physicalSizeXUm: calUm,
                scopeAreaPx2: Double(sw * sh),
                channelOrder: ["488 nm", "561 nm", "637 nm"]
            )
            let triClusters = overlap28.clusters(matchingColorCount: 3)
            let biClusters = overlap28.clusters(matchingColorCount: 2)
            let triCombo = overlap28.combinations.first(where: { $0.colorCount == 3 })
            let c488_637 = overlap28.combinations.first(where: { $0.shortSignature == "488 + 637" })
            let c561_637 = overlap28.combinations.first(where: { $0.shortSignature == "561 + 637" })
            try check(
                "T28-multicolor-overlap-and-csr",
                overlap28.clusters.count == 5
                    && triClusters.count == 2
                    && biClusters.count == 3
                    && triCombo?.clusterCount == 2
                    && (triCombo?.enrichmentRatio ?? 0) > 10.0
                    && c488_637?.clusterCount == 2
                    && c561_637?.clusterCount == 1,
                "total=\(overlap28.clusters.count), 3c=\(triClusters.count), 2c=\(biClusters.count), 3cCSR=\(String(format: "%.1fx", triCombo?.enrichmentRatio ?? 0))"
            )

            // 28c: Verify SummaryTableEngine parity (ROIs deduplicated, Spots, Compartments)
            delegate.model.clearAllManagedROIs()
            delegate.model.addManagedROI(ImageJROI.rectangle(name: "Field-A", rect: CGRect(x: 24, y: 24, width: 104, height: 104)))
            delegate.model.addManagedROI(ImageJROI.rectangle(name: "Field-B", rect: CGRect(x: 128, y: 128, width: 104, height: 104)))
            delegate.model.measureManagedROIs()

            let roiSum = SummaryTableEngine.summarizeROIs(delegate.model.roiMeasurements, config: .publication)
            let roiAreaRow = roiSum.rows.first(where: { $0.metricLabel == "Area (µm²)" })
            let roiDedupN = roiAreaRow?.sortValues.dropFirst(2).first.flatMap { $0 }

            let spotSum = SummaryTableEngine.summarizeSpots(t28Spots, physicalSizeXUm: calUm, areaUm2: Double(sw * sh) * calUm * calUm, config: SummaryConfig(grouping: .overall, metrics: [.count, .mean, .stdDev]))
            let probStatsExpected = SummaryTableEngine.computeStats(t28Spots.map(\.probability))
            let spotProbRow = spotSum.rows.first(where: { $0.metricLabel == "Probability" })
            let spotProbMean: Double? = spotProbRow.flatMap { $0.sortValues.count > 3 ? $0.sortValues[3] : nil }

            let compSum = compNuclei.summarize(config: SummaryConfig(grouping: .overall, metrics: [.count, .mean, .stdDev]))
            let compTotalRow = compSum.rows.first(where: { $0.metricLabel == "Total Spots" })
            let compExpected = SummaryTableEngine.computeStats([10.0, 3.0])
            let compMean: Double? = compTotalRow.flatMap { $0.sortValues.count > 3 ? $0.sortValues[3] : nil }

            try check(
                "T28-summary-table-engine-parity",
                roiDedupN == 2.0
                    && spotProbMean != nil && probStatsExpected.mean != nil
                    && abs(spotProbMean! - probStatsExpected.mean!) < 1e-6
                    && compMean != nil && compExpected.mean != nil
                    && abs(compMean! - compExpected.mean!) < 1e-6,
                "roiN=\(roiDedupN ?? -1), spotProbMean=\(String(format: "%.4f", spotProbMean ?? 0)), compCellSpotsMean=\(String(format: "%.2f", compMean ?? 0))"
            )

            // 28d: Capture Retina PNG snapshots (37, 38, 39)
            delegate.model.selectedSpotID = t28Spots.first?.id
            delegate.model.selectedSpotRunID = run28.id
            delegate.model.spotInvestigationScope = .fullImage
            let snap37 = outDir.appendingPathComponent("37_spots_multicolor_overlap.png")
            await renderSwiftUISheetSnapshot(
                SpotiflowInvestigatorView(model: delegate.model, embedded: false, initialTab: .colocalization),
                size: CGSize(width: 1160, height: 740),
                waitMs: 360,
                to: snap37
            )
            let snap38 = outDir.appendingPathComponent("38_export_compartments_table.png")
            await renderSwiftUISheetSnapshot(
                ExportStudioView(model: delegate.model, initialScope: .full, initialMode: .dataStats, initialDataDatasetID: "compartments"),
                size: CGSize(width: 1160, height: 780),
                waitMs: 1200,
                to: snap38
            )
            let snap39 = outDir.appendingPathComponent("39_roi_unified_summary_table.png")
            await renderSwiftUISheetSnapshot(
                ROIManagerView(model: delegate.model, initialSummaryMode: true),
                size: CGSize(width: 1120, height: 680),
                waitMs: 500,
                to: snap39
            )
            try check(
                "T28-retina-snapshots-37-38-39",
                fm.fileExists(atPath: snap37.path)
                    && fm.fileExists(atPath: snap38.path)
                    && fm.fileExists(atPath: snap39.path)
            )
        }

        // ------------------------------------------------------------------
        // TEST 29: Cropout Spot Metadata & Threshold Preservation,
        //          External Partner Surviving Z / MIP Reload, and
        //          WindowSyncManager Mismatched-Dimension Cursor Isolation
        // ------------------------------------------------------------------
        do {
            // 29a: openCropInNewWindow preserves spotRunMeta (custom name, color, visibility) & per-channel thresholds
            if let primaryRun = delegate.model.activeSpotiflowRun {
                let secondRun = SpotiflowRun(
                    id: "t29-hidden-spot-layer",
                    name: "Second Layer",
                    modelName: "RadialSymmetry",
                    directory: primaryRun.directory,
                    dataset: primaryRun.dataset
                )
                delegate.model.customSpotiflowRuns.append(secondRun)
                delegate.model.renameSpotLayer(primaryRun.id, to: "Spots-Custom-Alpha")
                delegate.model.setSpotLayerColor(primaryRun.id, argb: 0xFFF472B6)
                delegate.model.toggleSpotLayerVisibility(secondRun.id) // hide Layer 2
                delegate.model.setSpotChannelThreshold(0.77, for: "488 nm")
                delegate.model.spotSyncWithImageChannels = false

                var croppedModel29: AppModel?
                let savedHandler = delegate.model.onOpenBundleInNewWindow
                delegate.model.onOpenBundleInNewWindow = { bCrop, mCrop, rCrop, sCrop, tCrop, dState in
                    let sub = AppModel()
                    sub.installCroppedWorkspace(
                        bundle: bCrop, maskLayers: mCrop, rois: rCrop, spotRuns: sCrop,
                        title: tCrop, displayState: dState
                    )
                    croppedModel29 = sub
                }
                delegate.model.openCropInNewWindow(CGRect(x: 20, y: 20, width: 160, height: 160), title: "CropMeta")
                delegate.model.onOpenBundleInNewWindow = savedHandler
                await pump(120)

                let cm = croppedModel29
                let r1Crop = cm?.allSpotiflowRuns.first(where: { $0.id == primaryRun.id + "-crop" })
                let r2Crop = cm?.allSpotiflowRuns.first(where: { $0.id == secondRun.id + "-crop" })
                let namePreserved = r1Crop.map { cm?.spotLayerDisplayName($0) == "Spots-Custom-Alpha" } ?? false
                let colorPreserved = r1Crop.map { cm?.spotLayerColorARGB($0) == 0xFFF472B6 } ?? false
                let hiddenPreserved = r2Crop.map { cm?.isSpotLayerVisible($0.id) == false } ?? false
                let threshPreserved = cm.map { abs($0.effectiveSpotThreshold(for: "488 nm") - 0.77) < 0.001 } ?? false
                let syncPreserved = cm?.spotSyncWithImageChannels == false

                try check(
                    "T29-cropout-preserves-spot-meta-and-thresholds",
                    namePreserved && colorPreserved && hiddenPreserved && threshPreserved && syncPreserved,
                    "name=\(namePreserved), color=\(colorPreserved), hidden=\(hiddenPreserved), chThresh=\(threshPreserved), sync=\(syncPreserved)"
                )
            }

            // 29b: External partner survives Z-slice step and MIP toggle
            let t29Dir = outDir.appendingPathComponent("t29_zstack_partner", isDirectory: true)
            try? fm.removeItem(at: t29Dir)
            try fm.createDirectory(at: t29Dir, withIntermediateDirectories: true)
            let zw = 128, zh = 128
            var slices: [[UInt16]] = []
            for z in 0..<3 {
                var pl = [UInt16](repeating: UInt16(300 + z * 200), count: zw * zh)
                for y in 40..<88 {
                    for x in 40..<88 { pl[y * zw + x] = UInt16(6_000 + z * 4_000) }
                }
                slices.append(pl)
            }
            let zStackURL = t29Dir.appendingPathComponent("synthetic_3z.tif")
            let partnerURL = t29Dir.appendingPathComponent("synthetic_partner.tif")
            try writeSyntheticZStack16TIFF(width: zw, height: zh, slices: slices, to: zStackURL)
            try writeSyntheticGrayscale16TIFF(width: zw, height: zh, pixels: slices[1], to: partnerURL)

            delegate.model.reload(urls: [zStackURL])
            let zLoaded = await waitUntil(timeoutSec: 6.0) {
                !delegate.model.isLoading && delegate.model.bundle?.stackDimensions?.sizeZ == 3
            }
            delegate.model.loadExternalPartnerImage(url: partnerURL, label: "SyntheticPartner", defaultMode: .wipe)
            let partnerReady29 = await waitUntil(timeoutSec: 6.0) {
                !delegate.model.isCompareLoading
                    && delegate.model.compareSource == .externalPartner
                    && delegate.model.activeCompare == .wipe
            }
            let z0 = delegate.model.displayZ
            let zDelta = (z0 < 2) ? 1 : -1
            delegate.model.stepZ(zDelta)
            let zStepped = await waitUntil(timeoutSec: 6.0) {
                !delegate.model.isSliceLoading && delegate.model.displayZ == z0 + zDelta
            }
            let partnerSurvivedZ = delegate.model.compareSource == .externalPartner
                && delegate.model.compareBundle != nil
                && delegate.model.activeCompare == .wipe

            delegate.model.toggleMIP()
            let mipDone29 = await waitUntil(timeoutSec: 6.0) {
                !delegate.model.isMIPComputing && delegate.model.isMIP
            }
            let partnerSurvivedMIP = delegate.model.compareSource == .externalPartner
                && delegate.model.compareBundle != nil
                && delegate.model.activeCompare == .wipe
            delegate.model.setCompare(.off)

            try check(
                "T29-external-partner-survives-z-and-mip",
                zLoaded && partnerReady29 && zStepped && partnerSurvivedZ && mipDone29 && partnerSurvivedMIP,
                "zLoaded=\(zLoaded), partnerZ=\(partnerSurvivedZ), partnerMIP=\(partnerSurvivedMIP)"
            )

            // 29c: WindowSyncManager rejects mismatched-dimension cursor broadcasts while delivering to matched dimensions
            func makeSyncTestModel(width: Int, height: Int, tag: String) -> AppModel {
                let meta = TIFFMetadata(
                    width: width, height: height, bitsPerSample: 16, samplesPerPixel: 1,
                    compression: 1, photometricInterpretation: 1, isBigEndian: false,
                    ifdOffset: 0, imageDescription: nil
                )
                let px = [UInt16](repeating: 500, count: width * height)
                let pl = TIFFPlane(url: t29Dir.appendingPathComponent("\(tag).tif"), metadata: meta, pixels: px)
                let ch = LoadedChannel(
                    index: 0, label: "Ch 1", wavelengthNm: nil,
                    plane: pl, stats: HistogramMath.computeStats(pixels: px),
                    rawSiblingURL: nil, rawPlane: nil,
                    display: ChannelDisplaySettings(blackPoint: 0, whitePoint: 4000, gamma: 1.0, tint: .gray, lut: .grayscale, isVisible: true)
                )
                let b = ChannelBundle(
                    title: tag, sourceDirectory: t29Dir,
                    width: width, height: height, channels: [ch],
                    physicalSizeXUm: nil, physicalSizeYUm: nil, fileFormat: "TIFF", sourceURLs: []
                )
                let m = AppModel()
                m.installCroppedWorkspace(bundle: b, maskLayers: [], rois: [], spotRuns: [], title: tag)
                return m
            }

            let mSource = makeSyncTestModel(width: 256, height: 256, tag: "sync_src_256")
            let mMismatch = makeSyncTestModel(width: 128, height: 128, tag: "sync_mismatch_128")
            let mMatch = makeSyncTestModel(width: 256, height: 256, tag: "sync_match_256")

            let syncMgr = WindowSyncManager.shared
            let prevSync = syncMgr.syncEnabled
            syncMgr.register(mSource)
            syncMgr.register(mMismatch)
            syncMgr.register(mMatch)
            syncMgr.setSyncEnabled(true)

            let probeCoord = PixelCoord(x: 84, y: 92)
            syncMgr.broadcastCursor(from: mSource, imageCoord: probeCoord)
            let matchedReceived = (mMatch.remoteSyncedCursor == probeCoord)
            let mismatchedRejected = (mMismatch.remoteSyncedCursor == nil)

            syncMgr.unregister(mSource)
            syncMgr.unregister(mMismatch)
            syncMgr.unregister(mMatch)
            syncMgr.setSyncEnabled(prevSync)

            try check(
                "T29-window-sync-rejects-mismatched-cursor",
                matchedReceived && mismatchedRejected,
                "matched=\(matchedReceived), mismatchedRejected=\(mismatchedRejected)"
            )
        }

    }

    static func runT30UsabilityGraphContracts(
        delegate: AppDelegate,
        win: NSWindow,
        outDir: URL,
        check: (String, Bool, String) throws -> Void
    ) async throws {
        func pump(_ ms: Int = 180) async {
            try? await Task.sleep(for: .milliseconds(ms))
        }
        func waitUntil(_ timeoutSec: Double = 8.0, _ predicate: () -> Bool) async -> Bool {
            let deadline = Date().addingTimeInterval(timeoutSec)
            while Date() < deadline {
                if predicate() { return true }
                try? await Task.sleep(for: .milliseconds(25))
            }
            return predicate()
        }
        let fm = FileManager.default
        let t30Dir = outDir.appendingPathComponent("_t30_usability_contracts", isDirectory: true)
        try? fm.removeItem(at: t30Dir)
        try fm.createDirectory(at: t30Dir, withIntermediateDirectories: true)

        func makeKeyDown(windowNumber: Int, chars: String, keyCode: UInt16, mods: NSEvent.ModifierFlags = []) -> NSEvent? {
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: mods,
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: windowNumber,
                context: nil,
                characters: chars,
                charactersIgnoringModifiers: chars,
                isARepeat: false,
                keyCode: keyCode
            )
        }

        // 30a: Real dips-spatial mask_diff_summary.json & registration.json schema decoding
        let diffJSON = """
        {
          "mask_a": "vendor_cells",
          "mask_b": "confocal_cells",
          "total_transcript_count": 500,
          "reassigned_transcript_count": 65,
          "n_one_to_one": 42,
          "mean_stability": 0.84,
          "splits": [
            {
              "cell_a": 101,
              "cells_b": [201, 202],
              "overlaps_px": [120, 80],
              "x_px": 50.0,
              "y_px": 60.0,
              "transcript_count": 30
            }
          ],
          "merges": [
            {
              "cell_b": 301,
              "cells_a": [102, 103],
              "overlaps_px": [90, 75],
              "x_px": 90.0,
              "y_px": 45.0,
              "transcript_count": 24
            }
          ]
        }
        """
        let regJSON = """
        {
          "registration_method": "affine_tps",
          "median_error_um": 0.48,
          "p95_error_um": 1.12,
          "global_zncc_before": 0.41,
          "global_zncc_after": 0.91,
          "nuclear_correspondence": {
            "n_matched": 88,
            "n_unmatched_fixed": 7,
            "n_ambiguous": 3
          },
          "heldout_landmarks": [
            {
              "id": "H1",
              "fixed_xy_px": [120.0, 240.0],
              "moving_xy_px": [121.5, 239.0],
              "residual_um": 0.42,
              "status": "matched"
            }
          ]
        }
        """
        let decodedDiff = try JSONDecoder().decode(SpatialMaskDiffSummary.self, from: Data(diffJSON.utf8))
        let decodedReg = try JSONDecoder().decode(SpatialRegistrationReport.self, from: Data(regJSON.utf8))
        let diffCountsOK = decodedDiff.matched1to1 == 42 && decodedDiff.splitCount == 1 && decodedDiff.mergeCount == 1
        let diffTranscriptsOK = decodedDiff.totalTranscripts == 500 && decodedDiff.reassignedTranscripts == 65 && !decodedDiff.topFragileCells.isEmpty
        let regNucleiOK = decodedReg.matchedNuclei == 88 && decodedReg.unmatchedNuclei == 7 && decodedReg.ambiguousNuclei == 3
        let firstLandmarkX = decodedReg.heldoutLandmarks.first?.xPx ?? 0
        let znccAfter = decodedReg.znccAfter ?? 0
        let regMetricsOK = decodedReg.heldoutLandmarks.count == 1 && abs(firstLandmarkX - 120.0) < 1e-6 && abs(znccAfter - 0.91) < 1e-6
        let schemaDecodedOK = diffCountsOK && diffTranscriptsOK && regNucleiOK && regMetricsOK

        // 30b: DIPSPipeline.parseStitch crop_box_px: [y0, x0, y1, x1] with output.border_crop: null
        let stitchMeta = """
        {
          "schema_version": 2,
          "canvas": {
            "width_px": 400,
            "height_px": 300,
            "origin_offset_px": [0, 0]
          },
          "output": {
            "border_crop": null,
            "crop_box_px": [24, 40, 224, 340]
          },
          "tiles": {
            "count": 2,
            "grid_dimensions": [2, 1],
            "positions": [
              {
                "id": 0,
                "field_token": "F0",
                "grid_col": 0,
                "grid_row": 0,
                "nominal_px": [0, 0],
                "solved_px": [0, 0],
                "width_px": 200,
                "height_px": 300
              },
              {
                "id": 1,
                "field_token": "F1",
                "grid_col": 1,
                "grid_row": 0,
                "nominal_px": [200, 0],
                "solved_px": [200, 0],
                "width_px": 200,
                "height_px": 300
              }
            ]
          },
          "registration": {
            "strategy": "graph_irls",
            "seams": []
          }
        }
        """
        let stitchMetaURL = t30Dir.appendingPathComponent("stitching_metadata.json")
        try Data(stitchMeta.utf8).write(to: stitchMetaURL)
        let stitchCropOK: Bool
        if let ov = DIPSPipeline.readStitchOverlay(
            fromMetadataURL: stitchMetaURL,
            imageWidth: 300,
            imageHeight: 200,
            includePreStitchSources: false
        ) {
            let originOK = abs(ov.originOffsetX - 40.0) < 1e-6 && abs(ov.originOffsetY - 24.0) < 1e-6
            let sizeOK = abs(ov.mosaicWidthPx - 300.0) < 1e-6 && abs(ov.mosaicHeightPx - 200.0) < 1e-6
            let t0X = ov.tiles.first?.solvedX ?? 0
            let t0Y = ov.tiles.first?.solvedY ?? 0
            let tileOK = abs(t0X - (-40.0)) < 1e-6 && abs(t0Y - (-24.0)) < 1e-6
            stitchCropOK = originOK && sizeOK && tileOK
        } else {
            stitchCropOK = false
        }

        // 30c: .fgproject v4 save & reload preserving excluded mask cells (effectivePlane()),
        //      sharedSummaryConfig, compartmentConfig, and spotOverlapRadiusPx
        let sw = 128, sh = 128
        let imgURL = t30Dir.appendingPathComponent("synthetic_t30_2ch.tif")
        var chA = [UInt16](repeating: 300, count: sw * sh)
        var chB = [UInt16](repeating: 250, count: sw * sh)
        var maskPx = [UInt16](repeating: 0, count: sw * sh)
        for y in 16..<52 {
            for x in 16..<52 {
                maskPx[y * sw + x] = 1
                chA[y * sw + x] = 18_000
                chB[y * sw + x] = 14_000
            }
        }
        for y in 72..<108 {
            for x in 72..<108 {
                maskPx[y * sw + x] = 2
                chA[y * sw + x] = 16_000
                chB[y * sw + x] = 12_000
            }
        }
        try writeSyntheticMultiChannel16TIFF(width: sw, height: sh, channels: [chA, chB], to: imgURL)

        delegate.model.reload(urls: [imgURL])
        let imgLoaded = await waitUntil(6.0) {
            !delegate.model.isLoading && delegate.model.bundle?.channels.count == 2
        }
        await pump(120)

        let maskMeta = TIFFMetadata(
            width: sw, height: sh, bitsPerSample: 16, samplesPerPixel: 1,
            compression: 1, photometricInterpretation: 1, isBigEndian: false,
            ifdOffset: 0, imageDescription: nil
        )
        let maskPlane = TIFFPlane(url: t30Dir.appendingPathComponent("t30_cells_mask.tif"), metadata: maskMeta, pixels: maskPx)
        delegate.model.addMaskLayer(
            plane: maskPlane,
            name: "T30_Cells",
            source: .cellposeSAM,
            url: maskPlane.url,
            objectCount: 2,
            mode: .replaceActive
        )
        delegate.model.toggleExcludeMaskCell(2)
        let maskID = delegate.model.activeMaskLayer?.id
        delegate.model.sharedSummaryConfig = SummaryConfig(
            grouping: .byFlagStatus,
            metrics: [.count, .median, .iqr],
            includeGeometry: true,
            includeSpots: true,
            includeIntensity: false,
            presetName: "T30Summary"
        )
        delegate.model.compartmentConfig = CompartmentSelectionConfig(
            primaryMaskLayerID: maskID,
            secondaryMaskLayerID: nil,
            rule: .primaryRim,
            rimWidthPx: 5,
            restrictToROIs: false
        )
        delegate.model.spotOverlapRadiusPx = 4.0

        let projURL = t30Dir.appendingPathComponent("t30_v4_contract.fgproject")
        var savedSchemaVersion = 0
        if let bundle = delegate.model.bundle, let sess = delegate.model.buildProjectSession() {
            savedSchemaVersion = sess.schemaVersion
            try FieldglassProjectSession.savePackage(
                session: sess,
                primaryBundle: bundle,
                partnerBundle: nil,
                maskLayers: delegate.model.maskLayers,
                spotRuns: [],
                embedImageData: true,
                to: projURL
            )
        }

        // Reset shared state before reloading so restoration is genuinely verified
        delegate.model.sharedSummaryConfig = .publication
        delegate.model.compartmentConfig = CompartmentSelectionConfig()
        delegate.model.spotOverlapRadiusPx = 2.5

        delegate.model.openProjectSession(from: projURL)
        await pump(80)
        let reloaded = await waitUntil(8.0) {
            let radiusMatch = abs(delegate.model.spotOverlapRadiusPx - 4.0) < 1e-6
            let maskMatch = delegate.model.maskLayers.contains(where: { $0.name == "T30_Cells" })
            return !delegate.model.isLoading && delegate.model.bundle != nil && radiusMatch && maskMatch
        }
        await pump(160)

        let restoredMask = delegate.model.maskLayers.first(where: { $0.name == "T30_Cells" }) ?? delegate.model.activeMaskLayer
        let restoredEffPixels = restoredMask?.effectivePlane().pixels ?? []
        let excludedPreserved = (restoredMask?.excludedCellIDs.contains(2) == true)
            && restoredEffPixels.contains(1)
            && !restoredEffPixels.contains(2)
        let summaryRestored = delegate.model.sharedSummaryConfig.grouping == .byFlagStatus
            && delegate.model.sharedSummaryConfig.metrics == [.count, .median, .iqr]
        let compRestored = delegate.model.compartmentConfig.rule == .primaryRim
            && delegate.model.compartmentConfig.clampedRimWidthPx == 5
        let radiusRestored = abs(delegate.model.spotOverlapRadiusPx - 4.0) < 1e-6
        let schemaOK = savedSchemaVersion == FieldglassProjectSession.currentSchemaVersion
        let projectV4OK = imgLoaded && reloaded && schemaOK && excludedPreserved && summaryRestored && compRestored && radiusRestored

        // 30d: Spot layer Undo/Redo (toggleSpotLayerVisibility, removeSpotLayer + ⌘Z / ⇧⌘Z)
        let spots: [SpotiflowSpot] = [
            SpotiflowSpot(id: 1, xPx: 24.0, yPx: 24.0, zPx: nil, probability: 0.94, wavelengthNm: 488, channelLabel: "Ch 1", cellID: 1, peakIntensity: 18_000),
            SpotiflowSpot(id: 2, xPx: 25.0, yPx: 24.5, zPx: nil, probability: 0.92, wavelengthNm: 561, channelLabel: "Ch 2", cellID: 1, peakIntensity: 14_000),
            SpotiflowSpot(id: 3, xPx: 34.0, yPx: 34.0, zPx: nil, probability: 0.89, wavelengthNm: 488, channelLabel: "Ch 1", cellID: 1, peakIntensity: 16_000),
        ]
        let chSums: [SpotiflowChannelSummary] = [
            SpotiflowChannelSummary(id: "c1", wavelengthNm: 488, label: "Ch 1", csvURL: t30Dir, heatmapURL: nil, totalSpots: 2, medianProbability: 0.915, meanProbability: 0.915, spotsInCells: 2, spotsOutsideCells: 0),
            SpotiflowChannelSummary(id: "c2", wavelengthNm: 561, label: "Ch 2", csvURL: t30Dir, heatmapURL: nil, totalSpots: 1, medianProbability: 0.92, meanProbability: 0.92, spotsInCells: 1, spotsOutsideCells: 0),
        ]
        let spotDS = SpotiflowDataset(sourceDirectory: t30Dir, channels: chSums, spots: spots, defaultThreshold: 0.5, modelName: "SyntheticSpot")
        let spotRun = SpotiflowRun(id: "t30-spot-undo-layer", name: "T30 Spots", modelName: "SyntheticSpot", directory: t30Dir, dataset: spotDS)
        delegate.model.customSpotiflowRuns = [spotRun]
        delegate.model.activeSpotiflowRunID = spotRun.id
        delegate.model.showSpotiflowOverlay = true
        delegate.model.invalidateSpotCaches()
        delegate.model.clearUndoHistory()

        let visInitial = delegate.model.isSpotLayerVisible(spotRun.id)
        delegate.model.toggleSpotLayerVisibility(spotRun.id)
        let visAfterToggle = delegate.model.isSpotLayerVisible(spotRun.id)
        if let evt = makeKeyDown(windowNumber: win.windowNumber, chars: "z", keyCode: 6, mods: [.command]) {
            _ = delegate.handleLocalKeyDownEvent(evt, keyWindowOverride: win)
        }
        let visAfterUndo = delegate.model.isSpotLayerVisible(spotRun.id)
        if let evt = makeKeyDown(windowNumber: win.windowNumber, chars: "Z", keyCode: 6, mods: [.command, .shift]) {
            _ = delegate.handleLocalKeyDownEvent(evt, keyWindowOverride: win)
        }
        let visAfterRedo = delegate.model.isSpotLayerVisible(spotRun.id)
        if let evt = makeKeyDown(windowNumber: win.windowNumber, chars: "z", keyCode: 6, mods: [.command]) {
            _ = delegate.handleLocalKeyDownEvent(evt, keyWindowOverride: win)
        }

        delegate.model.removeSpotLayer(spotRun.id)
        let presentAfterRemove = delegate.model.allSpotiflowRuns.contains(where: { $0.id == spotRun.id })
        if let evt = makeKeyDown(windowNumber: win.windowNumber, chars: "z", keyCode: 6, mods: [.command]) {
            _ = delegate.handleLocalKeyDownEvent(evt, keyWindowOverride: win)
        }
        let presentAfterUndoRemove = delegate.model.allSpotiflowRuns.contains(where: { $0.id == spotRun.id })
        if let evt = makeKeyDown(windowNumber: win.windowNumber, chars: "Z", keyCode: 6, mods: [.command, .shift]) {
            _ = delegate.handleLocalKeyDownEvent(evt, keyWindowOverride: win)
        }
        let presentAfterRedoRemove = delegate.model.allSpotiflowRuns.contains(where: { $0.id == spotRun.id })
        if let evt = makeKeyDown(windowNumber: win.windowNumber, chars: "z", keyCode: 6, mods: [.command]) {
            _ = delegate.handleLocalKeyDownEvent(evt, keyWindowOverride: win)
        }
        let visUndoOK = visInitial && !visAfterToggle && visAfterUndo && !visAfterRedo
        let removeUndoOK = !presentAfterRemove && presentAfterUndoRemove && !presentAfterRedoRemove
        let spotUndoRedoOK = visUndoOK && removeUndoOK

        // 30e: .shortcuts window excluded from live canvas key mutation ("b" leaves showScaleBar unchanged)
        delegate.model.windowManager = delegate.workbenchWindows
        delegate.model.openShortcuts()
        await pump(120)
        let shortcutsWin = delegate.workbenchWindows.window(for: .shortcuts)
        let scaleBefore = delegate.model.showScaleBar
        if let swWin = shortcutsWin,
           let bEvt = makeKeyDown(windowNumber: swWin.windowNumber, chars: "b", keyCode: 11) {
            _ = delegate.handleLocalKeyDownEvent(bEvt, keyWindowOverride: swWin)
        }
        let shortcutsIsolatedOK = (shortcutsWin != nil) && (delegate.model.showScaleBar == scaleBefore)
        delegate.model.closeSubwindow(.shortcuts)
        await pump(60)

        // 30f: Shared spotOverlapRadiusPx and compartmentConfig parity across AppModel + ExportDataBridge
        delegate.model.spotMatchRadiusPx = 2.0
        delegate.model.spotOverlapRadiusPx = 6.0
        delegate.model.refreshCompartmentAnalysis(config: delegate.model.compartmentConfig)
        let compDone = await waitUntil(6.0) {
            !delegate.model.isComputingCompartmentAnalysis && delegate.model.cachedCompartmentAnalysis != nil
        }
        let bridgeInput = ExportDataBridge.buildInput(from: delegate.model)
        let bridgeRadiusOK = abs((bridgeInput?.spotOverlapRadiusPx ?? 0) - 6.0) < 1e-6
        let bridgeComp = bridgeInput?.precomputedCompartmentAnalysis
        let bridgeCompOK = bridgeComp != nil
            && bridgeComp?.config.rule == delegate.model.compartmentConfig.rule
            && bridgeComp?.config.clampedRimWidthPx == delegate.model.compartmentConfig.clampedRimWidthPx
        let parityOK = compDone && bridgeRadiusOK && bridgeCompOK

        let allOK = schemaDecodedOK && stitchCropOK && projectV4OK && spotUndoRedoOK && shortcutsIsolatedOK && parityOK
        try check(
            "T30-usability-graph-contracts",
            allOK,
            "schema=\(schemaDecodedOK), stitchCrop=\(stitchCropOK), fgprojV4=\(projectV4OK), spotUndo=\(spotUndoRedoOK), shortcutsSafe=\(shortcutsIsolatedOK), parity=\(parityOK)"
        )
    }

    static func runT31SummaryTablesAndStepFlowcharts(
        delegate: AppDelegate,
        win: NSWindow,
        outDir: URL,
        check: (String, Bool, String) throws -> Void
    ) async throws {
        func pump(_ ms: Int = 180) async {
            try? await Task.sleep(for: .milliseconds(ms))
        }
        func waitUntil(_ timeoutSec: Double = 8.0, _ predicate: () -> Bool) async -> Bool {
            let deadline = Date().addingTimeInterval(timeoutSec)
            while Date() < deadline {
                if predicate() { return true }
                try? await Task.sleep(for: .milliseconds(25))
            }
            return predicate()
        }

        let fm = FileManager.default
        let t31Dir = outDir.appendingPathComponent("_t31_summary_and_flowcharts", isDirectory: true)
        try? fm.removeItem(at: t31Dir)
        try fm.createDirectory(at: t31Dir, withIntermediateDirectories: true)

        // 31a: Built-in 4-channel sample dataset -> promoteMaskCellToROI uses traceMooreBoundary
        //      and produces a true multi-vertex polygon (points.count >= 8, areaUm2 > 1.0)
        let sample = try SampleDatasetGenerator.ensureSampleDataset(
            in: t31Dir.appendingPathComponent("sample_4ch", isDirectory: true)
        )
        delegate.model.open(urls: [sample.firstFieldURL])
        let sampleLoaded = await waitUntil(10.0) {
            !delegate.model.isLoading
                && delegate.model.bundle?.channels.count == 4
                && !delegate.model.maskLayers.isEmpty
        }
        await pump(160)

        var mooreCellID: UInt32 = 1
        var cellSamplePt = CGPoint(x: 128, y: 128)
        if let maskPlane = delegate.model.activeMaskLayer?.plane {
            var counts: [UInt16: Int] = [:]
            var firstPos: [UInt16: (Int, Int)] = [:]
            for y in 0..<maskPlane.height {
                let row = y * maskPlane.width
                for x in 0..<maskPlane.width {
                    let lbl = maskPlane.pixels[row + x]
                    guard lbl > 0 else { continue }
                    counts[lbl, default: 0] += 1
                    if firstPos[lbl] == nil { firstPos[lbl] = (x, y) }
                }
            }
            if let best = counts.filter({ $0.value >= 120 }).sorted(by: { $0.value > $1.value }).first {
                mooreCellID = UInt32(best.key)
                if let pt = firstPos[best.key] {
                    cellSamplePt = CGPoint(x: Double(pt.0), y: Double(pt.1))
                }
            }
        }

        delegate.model.clearAllManagedROIs()
        let promotedROI = delegate.model.promoteMaskCellToROI(cellID: mooreCellID)
        var promotedAreaUm2: Double = 0.0
        if let roi = promotedROI, let b = delegate.model.bundle {
            let measured = ROIMeasurementEngine.measure(
                rois: [roi],
                in: b,
                showRaw: false,
                maskPlane: delegate.model.activeMaskLayer?.effectivePlane()
            )
            promotedAreaUm2 = measured.first?.areaUm2 ?? 0.0
        }
        let mooreOK = sampleLoaded
            && (promotedROI != nil)
            && ((promotedROI?.points.count ?? 0) >= 8)
            && promotedAreaUm2 > 1.0

        // 31b: SummaryTableEngine makeScalarRow under .nonParametric ([.median, .iqr]) and [.stdDev, .cv]
        //      NEVER leaks counts or densities into SD / Median / IQR / CV% columns
        let scalarTestSpots: [SpotiflowSpot] = [
            SpotiflowSpot(id: 1, xPx: 40, yPx: 40, zPx: nil, probability: 0.94, wavelengthNm: 561, channelLabel: "561 nm · RNA A", cellID: 1, peakIntensity: 11_000),
            SpotiflowSpot(id: 2, xPx: 41, yPx: 40.5, zPx: nil, probability: 0.92, wavelengthNm: 637, channelLabel: "637 nm · RNA B", cellID: 1, peakIntensity: 10_500),
            SpotiflowSpot(id: 3, xPx: 80, yPx: 80, zPx: nil, probability: 0.89, wavelengthNm: 561, channelLabel: "561 nm · RNA A", cellID: 2, peakIntensity: 9_800),
            SpotiflowSpot(id: 4, xPx: 81, yPx: 80.2, zPx: nil, probability: 0.91, wavelengthNm: 637, channelLabel: "637 nm · RNA B", cellID: 2, peakIntensity: 9_400),
        ]
        let nonParamSpots = SummaryTableEngine.summarizeSpots(
            scalarTestSpots,
            physicalSizeXUm: 0.12,
            physicalSizeYUm: 0.12,
            areaUm2: 120.0,
            config: SummaryConfig(grouping: .byChannel, metrics: [.median, .iqr])
        )
        let spreadSpots = SummaryTableEngine.summarizeSpots(
            scalarTestSpots,
            physicalSizeXUm: 0.12,
            physicalSizeYUm: 0.12,
            areaUm2: 120.0,
            config: SummaryConfig(grouping: .byChannel, metrics: [.stdDev, .cv])
        )

        func verifyScalarPurity(_ table: SummaryTableResult, forbiddenColumnIDs: [String]) -> Bool {
            guard let valIdx = table.columns.firstIndex(where: { $0.id == SummaryColumn.scalarValueColumnID }) else {
                return false
            }
            let forbiddenIndices = forbiddenColumnIDs.compactMap { cid in
                table.columns.firstIndex(where: { $0.id == cid })
            }
            guard forbiddenIndices.count == forbiddenColumnIDs.count else { return false }
            let scalarRows = table.rows.filter {
                $0.metricLabel == "Count" || $0.metricLabel == "Density (/100 µm²)"
            }
            guard !scalarRows.isEmpty else { return false }
            for row in scalarRows {
                guard valIdx < row.cells.count, !row.cells[valIdx].isEmpty else { return false }
                for fIdx in forbiddenIndices {
                    guard fIdx < row.cells.count, row.cells[fIdx].isEmpty else { return false }
                    if fIdx < row.sortValues.count, row.sortValues[fIdx] != nil { return false }
                }
            }
            return true
        }
        let nonParamPureOK = verifyScalarPurity(nonParamSpots, forbiddenColumnIDs: ["metric_Median", "metric_IQR"])
        let spreadPureOK = verifyScalarPurity(spreadSpots, forbiddenColumnIDs: ["metric_SD", "metric_CV_pct"])
        let scalarPurityOK = nonParamPureOK && spreadPureOK

        // 31c: DataStatsExporter.buildCustomSummaryResult includes Compartments + Multi-Color Spot Overlaps
        //      and selectedMaskLayerIDs == [] yields 0 masks
        let overlapSpots: [SpotiflowSpot] = [
            SpotiflowSpot(id: 101, xPx: cellSamplePt.x, yPx: cellSamplePt.y, zPx: nil, probability: 0.96, wavelengthNm: 561, channelLabel: "561 nm · RNA A", cellID: mooreCellID, peakIntensity: 11_200),
            SpotiflowSpot(id: 102, xPx: cellSamplePt.x + 1.0, yPx: cellSamplePt.y + 0.5, zPx: nil, probability: 0.94, wavelengthNm: 637, channelLabel: "637 nm · RNA B", cellID: mooreCellID, peakIntensity: 10_800),
            SpotiflowSpot(id: 103, xPx: cellSamplePt.x + 18.0, yPx: cellSamplePt.y + 12.0, zPx: nil, probability: 0.91, wavelengthNm: 561, channelLabel: "561 nm · RNA A", cellID: mooreCellID, peakIntensity: 9_900),
            SpotiflowSpot(id: 104, xPx: cellSamplePt.x + 18.6, yPx: cellSamplePt.y + 12.4, zPx: nil, probability: 0.90, wavelengthNm: 637, channelLabel: "637 nm · RNA B", cellID: mooreCellID, peakIntensity: 9_600),
        ]
        let overlapChSums: [SpotiflowChannelSummary] = [
            SpotiflowChannelSummary(id: "561", wavelengthNm: 561, label: "561 nm · RNA A", csvURL: t31Dir, heatmapURL: nil, totalSpots: 2, medianProbability: 0.935, meanProbability: 0.935, spotsInCells: 2, spotsOutsideCells: 0),
            SpotiflowChannelSummary(id: "637", wavelengthNm: 637, label: "637 nm · RNA B", csvURL: t31Dir, heatmapURL: nil, totalSpots: 2, medianProbability: 0.92, meanProbability: 0.92, spotsInCells: 2, spotsOutsideCells: 0),
        ]
        let overlapDS = SpotiflowDataset(sourceDirectory: t31Dir, channels: overlapChSums, spots: overlapSpots, defaultThreshold: 0.5, modelName: "SyntheticOverlap")
        let overlapRun = SpotiflowRun(id: "t31-overlap-run", name: "T31 Overlap Spots", modelName: "SyntheticOverlap", directory: t31Dir, dataset: overlapDS)
        delegate.model.customSpotiflowRuns = [overlapRun]
        delegate.model.activeSpotiflowRunID = overlapRun.id
        delegate.model.showSpotiflowOverlay = true
        delegate.model.spotOverlapRadiusPx = 3.0
        delegate.model.invalidateSpotCaches()

        var customSummaryHasCompAndOverlaps = false
        var emptyMaskSelectionZeroMasks = false
        if let bridgeIn = ExportDataBridge.buildInput(from: delegate.model) {
            let compCfg = CompartmentSelectionConfig(
                primaryMaskLayerID: delegate.model.activeMaskLayer?.id,
                secondaryMaskLayerID: nil,
                rule: .all,
                rimWidthPx: 3,
                restrictToROIs: false
            )
            let fullSel = DataExportSelection(
                summaryConfig: .publication,
                compartmentConfig: compCfg
            )
            let combined = DataStatsExporter.buildCustomSummaryResult(for: bridgeIn, selection: fullSel)
            let datasetNames = Set(combined.rows.compactMap(\.cells.first))
            customSummaryHasCompAndOverlaps = datasetNames.contains("Compartments")
                && datasetNames.contains("Spot Overlaps")
                && datasetNames.contains("Mask Objects")

            let noMasks = DataStatsExporter.buildCustomSummaryResult(
                for: bridgeIn,
                config: .publication,
                selectedMaskLayerIDs: []
            )
            let noMaskDatasets = Set(noMasks.rows.compactMap(\.cells.first))
            emptyMaskSelectionZeroMasks = !noMaskDatasets.contains("Mask Objects")
        }
        let customSummaryOK = customSummaryHasCompAndOverlaps && emptyMaskSelectionZeroMasks

        // 31d: sharedSummaryConfig.selectedChannelLabels & zProjectionMode reset cleanly when opening another image
        delegate.model.sharedSummaryConfig.selectedChannelLabels = Set(["405 nm · DAPI"])
        delegate.model.zProjectionMode = .depthColor
        delegate.model.open(urls: [sample.fieldURLs[1]])
        let field2Loaded = await waitUntil(10.0) {
            !delegate.model.isLoading
                && delegate.model.bundle?.sourceURLs.first?.lastPathComponent == sample.fieldURLs[1].lastPathComponent
        }
        await pump(140)
        let channelFilterResetOK = field2Loaded && (delegate.model.sharedSummaryConfig.selectedChannelLabels == nil)
        let zProjResetOK = field2Loaded && (delegate.model.zProjectionMode == .max)

        // 31e: Linked .fgproject v4 save + reopen produces ZERO duplicate spot layers (exact count & unique IDs)
        let linkedDir = t31Dir.appendingPathComponent("linked_fgproj_spots", isDirectory: true)
        let linkedSpotsDir = linkedDir.appendingPathComponent("_spots", isDirectory: true)
        try fm.createDirectory(at: linkedSpotsDir, withIntermediateDirectories: true)
        let lw = 128, lh = 128
        var lCh0 = [UInt16](repeating: 300, count: lw * lh)
        var lCh1 = [UInt16](repeating: 280, count: lw * lh)
        for dy in -3...3 {
            for dx in -3...3 {
                let r2 = dx * dx + dy * dy
                let v = UInt16(clamping: 18_000 - r2 * 1400)
                lCh0[(48 + dy) * lw + (48 + dx)] = v
                lCh1[(48 + dy) * lw + (49 + dx)] = v
            }
        }
        let linkedImgURL = linkedDir.appendingPathComponent("linked_field_2ch.tif")
        try writeSyntheticMultiChannel16TIFF(width: lw, height: lh, channels: [lCh0, lCh1], to: linkedImgURL)
        let discCSV = """
        y,x,prob
        48.0,48.0,0.95
        64.0,64.0,0.89
        """
        try Data(discCSV.utf8).write(to: linkedSpotsDir.appendingPathComponent("linked_field_2ch_spots.csv"))

        delegate.model.open(urls: [linkedImgURL])
        let linkedLoaded = await waitUntil(8.0) {
            !delegate.model.isLoading
                && !delegate.model.isEnrichingDIPS
                && delegate.model.bundle?.sourceURLs.first?.lastPathComponent == linkedImgURL.lastPathComponent
                && !delegate.model.allSpotiflowRuns.isEmpty
        }
        await pump(120)
        let savedSpotRuns = delegate.model.allSpotiflowRuns
        let savedCount = savedSpotRuns.count
        let savedSpotTuples: [(run: SpotiflowRun, displayName: String, isVisible: Bool, colorARGB: UInt32)] = savedSpotRuns.map { run in
            (
                run: run,
                displayName: delegate.model.spotLayerDisplayName(run),
                isVisible: delegate.model.isSpotLayerVisible(run.id),
                colorARGB: delegate.model.spotLayerColorARGB(run)
            )
        }
        let linkedProjURL = t31Dir.appendingPathComponent("linked_v4_zero_dup.fgproject")
        if let b = delegate.model.bundle, let sess = delegate.model.buildProjectSession() {
            try FieldglassProjectSession.savePackage(
                session: sess,
                primaryBundle: b,
                partnerBundle: nil,
                maskLayers: delegate.model.maskLayers,
                maskPlanes32ByID: delegate.model.resolvedMaskPlanes32ByID(),
                spotRuns: savedSpotTuples,
                embedImageData: false,
                to: linkedProjURL
            )
        }

        delegate.model.openProjectSession(from: linkedProjURL)
        let linkedReopened = await waitUntil(8.0) {
            !delegate.model.isLoading
                && !delegate.model.isEnrichingDIPS
                && delegate.model.bundle != nil
                && delegate.model.allSpotiflowRuns.count >= savedCount
        }
        await pump(220)
        let reopenedRuns = delegate.model.allSpotiflowRuns
        let reopenedUniqueIDs = Set(reopenedRuns.map(\.id))
        let linkedZeroDupOK = linkedLoaded
            && linkedReopened
            && savedCount >= 1
            && reopenedRuns.count == savedCount
            && reopenedUniqueIDs.count == reopenedRuns.count

        let allT31OK = mooreOK && scalarPurityOK && customSummaryOK && channelFilterResetOK && zProjResetOK && linkedZeroDupOK
        try check(
            "T31-summary-tables-and-step-flowcharts",
            allT31OK,
            "moore=\(mooreOK)(pts=\(promotedROI?.points.count ?? 0),area=\(String(format: "%.2f", promotedAreaUm2))), scalarPure=\(scalarPurityOK), customSum=\(customSummaryOK), chReset=\(channelFilterResetOK), zReset=\(zProjResetOK), linkedZeroDup=\(linkedZeroDupOK)(saved=\(savedCount),reopened=\(reopenedRuns.count))"
        )
    }

    static func runT32FullFunctionalAuditRegressions(
        delegate: AppDelegate,
        outDir: URL,
        check: (String, Bool, String) throws -> Void
    ) async throws {
        func pump(_ ms: Int = 140) async {
            try? await Task.sleep(for: .milliseconds(ms))
        }
        func waitUntil(_ timeoutSec: Double = 8.0, _ predicate: () -> Bool) async -> Bool {
            let deadline = Date().addingTimeInterval(timeoutSec)
            while Date() < deadline {
                if predicate() { return true }
                try? await Task.sleep(for: .milliseconds(25))
            }
            return predicate()
        }

        let fm = FileManager.default
        let t32Dir = outDir.appendingPathComponent("_t32_full_audit_regressions", isDirectory: true)
        try? fm.removeItem(at: t32Dir)
        try fm.createDirectory(at: t32Dir, withIntermediateDirectories: true)

        let model = delegate.model
        let w = 128, h = 128
        var chPlanes = Array(repeating: [UInt16](repeating: 320, count: w * h), count: 4)
        for y in 16..<40 {
            let row = y * w
            for x in 16..<40 {
                chPlanes[0][row + x] = 12_000
                chPlanes[1][row + x] = 14_000
                chPlanes[2][row + x] = 16_000
                chPlanes[3][row + x] = 18_000
            }
        }
        for y in 72..<96 {
            let row = y * w
            for x in 72..<96 {
                chPlanes[0][row + x] = 15_000
                chPlanes[1][row + x] = 17_000
                chPlanes[2][row + x] = 19_000
                chPlanes[3][row + x] = 21_000
            }
        }
        let imgURL = t32Dir.appendingPathComponent("synthetic_4ch_audit.tif")
        try writeSyntheticMultiChannel16TIFF(width: w, height: h, channels: chPlanes, to: imgURL)
        model.open(urls: [imgURL])
        let loaded = await waitUntil(8.0) {
            !model.isLoading
                && model.bundle?.channels.count == 4
                && model.bundle?.sourceURLs.first?.lastPathComponent == imgURL.lastPathComponent
        }
        await pump(120)
        guard loaded, let b = model.bundle, b.channels.count == 4 else {
            try check("T32-full-functional-audit-regressions", false, "failed to load synthetic 4-channel TIFF")
            return
        }

        // 32.1: Companion RS-FISH CSV channelIndexByLabel produces 1-based c = 1, 2, 3, 4 (zero c = 0, exact order)
        let chMap: [String: Int] = Dictionary(
            b.channels.map { ($0.label, $0.index + 1) },
            uniquingKeysWith: { first, _ in first }
        )
        let fourChSpots: [SpotiflowSpot] = [
            SpotiflowSpot(id: 1, xPx: 20, yPx: 20, zPx: nil, probability: 0.95, wavelengthNm: b.channels[3].wavelengthNm, channelLabel: b.channels[3].label, cellID: nil, peakIntensity: 18_000),
            SpotiflowSpot(id: 2, xPx: 24, yPx: 24, zPx: nil, probability: 0.93, wavelengthNm: b.channels[0].wavelengthNm, channelLabel: b.channels[0].label, cellID: nil, peakIntensity: 12_000),
            SpotiflowSpot(id: 3, xPx: 28, yPx: 28, zPx: nil, probability: 0.91, wavelengthNm: b.channels[2].wavelengthNm, channelLabel: b.channels[2].label, cellID: nil, peakIntensity: 16_000),
            SpotiflowSpot(id: 4, xPx: 32, yPx: 32, zPx: nil, probability: 0.89, wavelengthNm: b.channels[1].wavelengthNm, channelLabel: b.channels[1].label, cellID: nil, peakIntensity: 14_000),
        ]
        let rsCSV = RadialSymmetrySpotCaller.formatRSFishCSV(spots: fourChSpots, channelIndexByLabel: chMap)
        let rsDataLines = rsCSV
            .split(separator: "\n", omittingEmptySubsequences: true)
            .dropFirst()
        let parsedChannelCols: [Int] = rsDataLines.compactMap { line in
            let cols = line.split(separator: ",", omittingEmptySubsequences: false)
            guard cols.count >= 5 else { return nil }
            return Int(cols[4].trimmingCharacters(in: .whitespaces))
        }
        let rsFish1BasedOK = (parsedChannelCols == [4, 1, 3, 2])
            && !parsedChannelCols.contains(0)
            && (Set(parsedChannelCols) == [1, 2, 3, 4])

        // 32.2: Explicit "Mask B = None" (secondaryMaskLayerID = nil) survives refreshCompartmentAnalysis() with >=2 mask layers
        let maskMeta = TIFFMetadata(
            width: w, height: h, bitsPerSample: 16, samplesPerPixel: 1,
            compression: 1, photometricInterpretation: 1, isBigEndian: false,
            ifdOffset: 0, imageDescription: nil
        )
        var maskAPixels = [UInt16](repeating: 0, count: w * h)
        var maskBPixels = [UInt16](repeating: 0, count: w * h)
        for y in 16..<40 {
            let row = y * w
            for x in 16..<40 {
                maskAPixels[row + x] = 1
                if x >= 22 && x < 34 && y >= 22 && y < 34 {
                    maskBPixels[row + x] = 1
                }
            }
        }
        for y in 72..<96 {
            let row = y * w
            for x in 72..<96 {
                maskAPixels[row + x] = 2
                if x >= 78 && x < 90 && y >= 78 && y < 90 {
                    maskBPixels[row + x] = 2
                }
            }
        }
        let maskAPlane = TIFFPlane(url: t32Dir.appendingPathComponent("mask_a.tif"), metadata: maskMeta, pixels: maskAPixels)
        let maskBPlane = TIFFPlane(url: t32Dir.appendingPathComponent("mask_b.tif"), metadata: maskMeta, pixels: maskBPixels)
        model.addMaskLayer(plane: maskAPlane, name: "Synthetic Mask A", source: .imported, url: nil, objectCount: 2, mode: .addNewLayer)
        let maskAID = model.activeMaskLayer?.id
        model.addMaskLayer(plane: maskBPlane, name: "Synthetic Mask B", source: .imported, url: nil, objectCount: 2, mode: .addNewLayer)
        let hasTwoMasks = model.maskLayers.count >= 2

        model.compartmentConfig = CompartmentSelectionConfig(
            primaryMaskLayerID: maskAID,
            secondaryMaskLayerID: nil,
            rule: .insidePrimary,
            rimWidthPx: 3,
            restrictToROIs: false
        )
        model.cachedCompartmentAnalysis = nil
        model.refreshCompartmentAnalysis()
        let compDone = await waitUntil(6.0) { !model.isComputingCompartmentAnalysis && model.cachedCompartmentAnalysis != nil }
        let maskBNonePreservedOK = hasTwoMasks
            && compDone
            && model.compartmentConfig.secondaryMaskLayerID == nil
            && model.cachedCompartmentAnalysis?.config.secondaryMaskLayerID == nil
            && model.cachedCompartmentAnalysis?.secondaryMaskName == nil

        // 32.3: 32-bit mask (>65,535 cell IDs #70001 & #70002) extracts exact 32-bit IDs AND saves losslessly after hiding #70001
        var labels32 = [UInt32](repeating: 0, count: w * h)
        for y in 16..<40 {
            let row = y * w
            for x in 16..<40 { labels32[row + x] = 70_001 }
        }
        for y in 72..<96 {
            let row = y * w
            for x in 72..<96 { labels32[row + x] = 70_002 }
        }
        let mask32URL = t32Dir.appendingPathComponent("synthetic_high_id_32bit.tif")
        try AppModel.writeUint32LabelTIFF(labels: labels32, width: w, height: h, physicalSizeXUm: nil, to: mask32URL)
        let loadedMask32 = try MaskReader.read(url: mask32URL, expectedWidth: w, expectedHeight: h)
        model.addMaskLayer(
            plane: loadedMask32.toUInt16TIFFPlane(),
            name: "Synthetic 32-bit Mask",
            source: .imported,
            url: mask32URL,
            objectCount: loadedMask32.uniqueCellCount,
            mode: .addNewLayer
        )
        var mask32ExtractedOK = false
        var mask32CuratedSaveOK = false
        if let layer32ID = model.activeMaskLayer?.id {
            model.maskPlanes32ByID[layer32ID] = loadedMask32
            model.lastMaskStats = nil
            model.extractActiveMaskStats()
            let stats1Ready = await waitUntil(6.0) { !model.isExtractingMaskStats && model.lastMaskStats != nil }
            let idsBefore = Set(model.lastMaskStats?.objects.map(\.id) ?? [])
            mask32ExtractedOK = stats1Ready && (idsBefore == [70_001, 70_002])

            model.toggleExcludeMaskCell(70_001)
            let stats2Ready = await waitUntil(6.0) {
                !model.isExtractingMaskStats && (model.lastMaskStats?.objects.map(\.id) == [70_002])
            }
            let idsAfter = model.lastMaskStats?.objects.map(\.id) ?? []
            if let curated32 = model.resolvedMaskPlanes32ByID()[layer32ID] ?? model.activeMask32Plane(for: model.bundle ?? b) {
                let curated32URL = t32Dir.appendingPathComponent("synthetic_high_id_32bit_curated.tif")
                try AppModel.writeLabelTIFF(maskPlane: curated32, physicalSizeXUm: b.physicalSizeXUm, to: curated32URL)
                let reloaded32 = try MaskReader.read(url: curated32URL, expectedWidth: w, expectedHeight: h)
                mask32CuratedSaveOK = stats2Ready
                    && (idsAfter == [70_002])
                    && (reloaded32.maxLabelID == 70_002)
                    && (reloaded32.uniqueCellCount == 1)
                    && (reloaded32.label(x: 24, y: 24) == 0)
                    && (reloaded32.label(x: 80, y: 80) == 70_002)
            }
        }
        let mask32OK = mask32ExtractedOK && mask32CuratedSaveOK

        // 32.4: Per-run setSpotCompartmentHighlight(runID:spotIDs:) stores/isolates spotCompartmentHighlightRunID & clears cleanly
        let runASpots: [SpotiflowSpot] = [
            SpotiflowSpot(id: 1, xPx: 24, yPx: 24, zPx: nil, probability: 0.94, wavelengthNm: b.channels[0].wavelengthNm, channelLabel: b.channels[0].label, cellID: 1, peakIntensity: 12_000),
            SpotiflowSpot(id: 2, xPx: 80, yPx: 80, zPx: nil, probability: 0.92, wavelengthNm: b.channels[1].wavelengthNm, channelLabel: b.channels[1].label, cellID: 2, peakIntensity: 17_000),
        ]
        let runBSpots: [SpotiflowSpot] = [
            SpotiflowSpot(id: 1, xPx: 26, yPx: 26, zPx: nil, probability: 0.88, wavelengthNm: b.channels[2].wavelengthNm, channelLabel: b.channels[2].label, cellID: 1, peakIntensity: 16_000),
        ]
        let runADS = SpotiflowDataset(
            sourceDirectory: t32Dir,
            channels: [
                SpotiflowChannelSummary(id: "c0", wavelengthNm: b.channels[0].wavelengthNm, label: b.channels[0].label, csvURL: t32Dir, heatmapURL: nil, totalSpots: 1, medianProbability: 0.94, meanProbability: 0.94, spotsInCells: 1, spotsOutsideCells: 0),
                SpotiflowChannelSummary(id: "c1", wavelengthNm: b.channels[1].wavelengthNm, label: b.channels[1].label, csvURL: t32Dir, heatmapURL: nil, totalSpots: 1, medianProbability: 0.92, meanProbability: 0.92, spotsInCells: 1, spotsOutsideCells: 0),
            ],
            spots: runASpots,
            defaultThreshold: 0.5,
            modelName: "SyntheticA"
        )
        let runBDS = SpotiflowDataset(
            sourceDirectory: t32Dir,
            channels: [
                SpotiflowChannelSummary(id: "c2", wavelengthNm: b.channels[2].wavelengthNm, label: b.channels[2].label, csvURL: t32Dir, heatmapURL: nil, totalSpots: 1, medianProbability: 0.88, meanProbability: 0.88, spotsInCells: 1, spotsOutsideCells: 0),
            ],
            spots: runBSpots,
            defaultThreshold: 0.5,
            modelName: "SyntheticB"
        )
        let runA = SpotiflowRun(id: "t32-run-a", name: "Run A", modelName: "SyntheticA", directory: t32Dir, dataset: runADS)
        let runB = SpotiflowRun(id: "t32-run-b", name: "Run B", modelName: "SyntheticB", directory: t32Dir, dataset: runBDS)
        model.customSpotiflowRuns = [runA, runB]
        model.activeSpotiflowRunID = runA.id
        model.spotProbThreshold = 0.5
        model.invalidateSpotCaches()

        model.setSpotCompartmentHighlight(runID: runA.id, spotIDs: [1])
        let highlightSetOK = (model.spotCompartmentHighlightRunID == runA.id)
            && (model.spotCompartmentHighlightIDs == [1])
            && (model.spotCompartmentHighlightRunID != runB.id)
        model.clearSpotCompartmentHighlight()
        let highlightClearedOK = (model.spotCompartmentHighlightRunID == nil)
            && model.spotCompartmentHighlightIDs.isEmpty
        let perRunHighlightOK = highlightSetOK && highlightClearedOK

        // 32.5: Unchecking includeSpots = false excludes the "Spots" section from DataStatsExporter.buildCustomSummaryResult
        var includeSpotsToggleOK = false
        if let exportInput = ExportDataBridge.buildInput(from: model) {
            let cfgWithSpots = SummaryConfig(
                grouping: .byChannel,
                metrics: [.count, .mean],
                includeGeometry: true,
                includeSpots: true,
                includeIntensity: true
            )
            let cfgNoSpots = SummaryConfig(
                grouping: .byChannel,
                metrics: [.count, .mean],
                includeGeometry: true,
                includeSpots: false,
                includeIntensity: true
            )
            let withSpots = DataStatsExporter.buildCustomSummaryResult(
                for: exportInput,
                selection: DataExportSelection(summaryConfig: cfgWithSpots)
            )
            let withoutSpots = DataStatsExporter.buildCustomSummaryResult(
                for: exportInput,
                selection: DataExportSelection(summaryConfig: cfgNoSpots)
            )
            let sectionsWith = Set(withSpots.rows.compactMap(\.cells.first))
            let sectionsWithout = Set(withoutSpots.rows.compactMap(\.cells.first))
            includeSpotsToggleOK = sectionsWith.contains("Spots") && !sectionsWithout.contains("Spots")
        }

        // 32.6: openSpatialCompartments() routes Export Studio straight into .compartmentAnalysis
        model.closeSubwindow(.exportStudio)
        model.pendingExportInitialPreviewKind = nil
        model.lastAppliedExportPreviewKind = nil
        let previewRevBefore = model.exportPreviewRequestRevision
        model.openSpatialCompartments()
        let previewRevDelta = model.exportPreviewRequestRevision - previewRevBefore
        await pump(120)
        let directCompPreviewOK = (previewRevDelta == 1)
            && (model.lastAppliedExportPreviewKind == .compartmentAnalysis || model.pendingExportInitialPreviewKind == .compartmentAnalysis)
        model.closeSubwindow(.exportStudio)

        // 32.7: DisplayRecipe capture & apply preserves showScaleBar, showMasks, and showClipOverlay
        let savedScaleBarBefore = model.showScaleBar
        model.setScaleBarDefault(false)
        model.showMasks = true
        if !model.showClipOverlay { model.toggleClipOverlay() }
        let capturedRecipe = model.currentDisplayRecipe()
        let capturedFlagsOK = (capturedRecipe?.showScaleBar == false)
            && (capturedRecipe?.showMasks == true)
            && (capturedRecipe?.showClipOverlay == true)
        model.setScaleBarDefault(true)
        model.showMasks = false
        if model.showClipOverlay { model.toggleClipOverlay() }
        if let capturedRecipe {
            model.applyDisplayRecipe(capturedRecipe)
        }
        let appliedFlagsOK = (model.showScaleBar == false)
            && (model.showMasks == true)
            && (model.showClipOverlay == true)
        if model.showClipOverlay { model.toggleClipOverlay() }
        model.setScaleBarDefault(savedScaleBarBefore)
        let recipeFlagsOK = capturedFlagsOK && appliedFlagsOK

        // 32.8: Out-of-range toggleVisibility(99) does NOT push an Undo entry or wipe preSoloVisibility
        model.setChannelVisible(0, true)
        model.setChannelVisible(1, true)
        model.setChannelVisible(2, false)
        model.setChannelVisible(3, true)
        model.solo(0)
        let undoCountBefore = model.undoStack.count
        let undoActionBefore = model.undoActionName
        model.toggleVisibility(99)
        let noSpuriousUndoOK = (model.undoStack.count == undoCountBefore)
            && (model.undoActionName == undoActionBefore)
        model.solo(0) // Un-solo: must restore exact preSoloVisibility [true, true, false, true]
        let restoredVis = model.bundle?.channels.map(\.display.isVisible) ?? []
        let preSoloPreservedOK = (restoredVis == [true, true, false, true])
        let outOfRangeToggleOK = noSpuriousUndoOK && preSoloPreservedOK

        let allT32OK = rsFish1BasedOK
            && maskBNonePreservedOK
            && mask32OK
            && perRunHighlightOK
            && includeSpotsToggleOK
            && directCompPreviewOK
            && recipeFlagsOK
            && outOfRangeToggleOK
        try check(
            "T32-full-functional-audit-regressions",
            allT32OK,
            "rsFish1Based=\(rsFish1BasedOK)(c=\(parsedChannelCols)), maskBNone=\(maskBNonePreservedOK), mask32=\(mask32OK)(ext=\(mask32ExtractedOK),save=\(mask32CuratedSaveOK)), perRunHL=\(perRunHighlightOK), includeSpots=\(includeSpotsToggleOK), compPreview=\(directCompPreviewOK)(revDelta=\(previewRevDelta)), recipeFlags=\(recipeFlagsOK), oobToggle=\(outOfRangeToggleOK)"
        )
    }
}
