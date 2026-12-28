import AppKit
import CoreGraphics
import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import FieldglassCore

extension GUISelfTest {
    // MARK: - 100%-Synthetic Docs Screenshot Capture Suite (`--screenshot-dir <path>`)

    static func captureDocsScreenshots(
        delegate: AppDelegate,
        win: NSWindow,
        screenshotDir: URL
    ) async throws {
        func pump(_ ms: Int = 220) async {
            try? await Task.sleep(for: .milliseconds(ms))
        }
        func waitUntil(_ timeoutSec: Double = 10.0, _ predicate: () -> Bool) async -> Bool {
            let deadline = Date().addingTimeInterval(timeoutSec)
            while Date() < deadline {
                if predicate() { return true }
                try? await Task.sleep(for: .milliseconds(25))
            }
            return predicate()
        }

        let fm = FileManager.default
        let docsDir = screenshotDir.appendingPathComponent("docs", isDirectory: true)
        let fixturesDir = screenshotDir.appendingPathComponent("_docs_fixtures", isDirectory: true)
        try? fm.removeItem(at: fixturesDir)
        try fm.createDirectory(at: docsDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: fixturesDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: fixturesDir) }

        let model = delegate.model
        let prevSize = win.contentLayoutRect.size
        win.setContentSize(NSSize(width: 1440, height: 900))
        win.makeKeyAndOrderFront(nil)
        model.setWorkspaceMode(.advanced, userInitiated: false)
        model.activeInspectorTab = .channels
        model.sharedSummaryConfig = .publication

        // 1. Load built-in 4-channel calibrated fluorescence sample dataset (DAPI, F-Actin, RNA A, RNA B + Nuclei Mask)
        let sample = try SampleDatasetGenerator.ensureSampleDataset(
            in: fixturesDir.appendingPathComponent("sample_4ch", isDirectory: true)
        )
        model.open(urls: [sample.firstFieldURL])
        _ = await waitUntil(10.0) {
            !model.isLoading && model.bundle?.channels.count == 4 && !model.maskLayers.isEmpty
        }
        await pump(280)
        model.canvas?.reportViewportNow()
        await pump(160)

        // Screenshot 1: docs/hero-split-grid.png
        model.showMasks = false
        model.showManagedROIs = false
        model.showPixelMatrix = false
        model.showSpotiflowOverlay = false
        model.thresholdEnabled = false
        if model.showClipOverlay { model.toggleClipOverlay() }
        if !model.splitGrid { model.toggleSplitGrid() }
        model.canvas?.reportViewportNow()
        await pump(280)
        saveWindowSnapshot(win: win, model: model, to: docsDir.appendingPathComponent("hero-split-grid.png"))
        print("  DOCS  Captured docs/hero-split-grid.png")

        // Screenshot 10: docs/clip-hilo-histograms.png
        if model.splitGrid { model.toggleSplitGrid() }
        if !model.showClipOverlay { model.toggleClipOverlay() }
        model.canvas?.reportViewportNow()
        await pump(260)
        saveWindowSnapshot(win: win, model: model, to: docsDir.appendingPathComponent("clip-hilo-histograms.png"))
        print("  DOCS  Captured docs/clip-hilo-histograms.png")
        if model.showClipOverlay { model.toggleClipOverlay() }

        // Locate 3 prominent nuclei in the built-in nuclear mask for realistic biological ROIs
        var topCellIDs: [(id: UInt32, cx: Double, cy: Double, bbox: CGRect)] = []
        if let maskPlane = model.activeMaskLayer?.plane {
            struct Acc { var n = 0; var sx = 0.0; var sy = 0.0; var minX = Int.max; var minY = Int.max; var maxX = Int.min; var maxY = Int.min }
            var byLbl: [UInt16: Acc] = [:]
            for y in 0..<maskPlane.height {
                let row = y * maskPlane.width
                for x in 0..<maskPlane.width {
                    let lbl = maskPlane.pixels[row + x]
                    guard lbl > 0 else { continue }
                    var a = byLbl[lbl] ?? Acc()
                    a.n += 1
                    a.sx += Double(x)
                    a.sy += Double(y)
                    if x < a.minX { a.minX = x }
                    if x > a.maxX { a.maxX = x }
                    if y < a.minY { a.minY = y }
                    if y > a.maxY { a.maxY = y }
                    byLbl[lbl] = a
                }
            }
            topCellIDs = byLbl
                .filter { $0.value.n >= 200 }
                .sorted { $0.value.n > $1.value.n }
                .prefix(4)
                .map { lbl, a in
                    (
                        id: UInt32(lbl),
                        cx: a.sx / Double(a.n),
                        cy: a.sy / Double(a.n),
                        bbox: CGRect(x: a.minX, y: a.minY, width: a.maxX - a.minX + 1, height: a.maxY - a.minY + 1)
                    )
                }
        }

        // Screenshot 2: docs/roi-manager-measure.png (3 clean biological ROIs + multi-channel measurements + ScientificSummaryBar)
        model.clearAllManagedROIs()
        if let firstCell = topCellIDs.first, let nucROI = model.promoteMaskCellToROI(cellID: firstCell.id) {
            model.renameManagedROI(nucROI.id, to: "Nucleus 1")
        } else {
            model.addManagedROI(ImageJROI(name: "Nucleus 1", type: .oval, bounds: CGRect(x: 220, y: 220, width: 92, height: 84), strokeColorARGB: 0xFF38BDF8))
        }
        let cytoBox: CGRect = topCellIDs.dropFirst().first.map { $0.bbox.insetBy(dx: -24, dy: -24) }
            ?? CGRect(x: 420, y: 310, width: 140, height: 128)
        let fociBox: CGRect = topCellIDs.dropFirst(2).first.map { $0.bbox.insetBy(dx: -16, dy: -16) }
            ?? CGRect(x: 610, y: 490, width: 128, height: 120)
        model.addManagedROI(ImageJROI(name: "Cytoplasm A", type: .oval, bounds: cytoBox, strokeColorARGB: 0xFF2CEAA3))
        model.addManagedROI(ImageJROI(name: "Foci Cluster", type: .rect, bounds: fociBox, strokeColorARGB: 0xFFFACC15))
        model.measureManagedROIs()
        await pump(240)
        await renderSwiftUISheetSnapshot(
            ROIManagerView(model: model),
            size: CGSize(width: 1180, height: 760),
            waitMs: 300,
            to: docsDir.appendingPathComponent("roi-manager-measure.png")
        )
        print("  DOCS  Captured docs/roi-manager-measure.png")

        // Screenshot 3: docs/mask-manager.png (2 mask layers, multi-cell stats, 1 flagged cell, ScientificSummaryBar)
        if let primaryLayer = model.activeMaskLayer {
            let p = primaryLayer.plane
            let w = p.width, h = p.height
            var dilated = p.pixels
            let pad = 10
            for y in 0..<h {
                let row = y * w
                for x in 0..<w where p.pixels[row + x] != 0 {
                    let lbl = p.pixels[row + x]
                    let y0 = max(0, y - pad), y1 = min(h - 1, y + pad)
                    let x0 = max(0, x - pad), x1 = min(w - 1, x + pad)
                    for ny in y0...y1 {
                        let nrow = ny * w
                        for nx in x0...x1 where dilated[nrow + nx] == 0 {
                            let dx = nx - x, dy = ny - y
                            if dx * dx + dy * dy <= pad * pad {
                                dilated[nrow + nx] = lbl
                            }
                        }
                    }
                }
            }
            let bodyMeta = TIFFMetadata(
                width: w, height: h, bitsPerSample: 16, samplesPerPixel: 1,
                compression: 1, photometricInterpretation: 1, isBigEndian: false,
                ifdOffset: 0, imageDescription: nil
            )
            let bodyPlane = TIFFPlane(
                url: fixturesDir.appendingPathComponent("cell_bodies_mask.tif"),
                metadata: bodyMeta,
                pixels: dilated
            )
            model.addMaskLayer(
                plane: bodyPlane,
                name: "Cell Bodies",
                source: .cellposeSAM,
                url: nil,
                objectCount: primaryLayer.objectCount,
                mode: .addNewLayer
            )
            model.selectMaskLayer(primaryLayer.id)
        }
        if let flagTarget = topCellIDs.dropFirst().first?.id ?? topCellIDs.first?.id {
            model.toggleFlagMaskCell(flagTarget)
        }
        model.extractActiveMaskStats()
        _ = await waitUntil(6.0) { !model.isExtractingMaskStats && model.lastMaskStats != nil }
        await pump(180)
        await renderSwiftUISheetSnapshot(
            MaskManagerView(model: model),
            size: CGSize(width: 1180, height: 760),
            waitMs: 320,
            to: docsDir.appendingPathComponent("mask-manager.png")
        )
        print("  DOCS  Captured docs/mask-manager.png")

        // Screenshot 4: docs/analysis-studio-threshold.png (Otsu threshold + particles + ScientificSummaryBar)
        model.analysisStudioTab = .threshold
        model.thresholdChannelIndex = 0
        model.applyAutoThreshold(.otsu)
        model.thresholdOverlayMode = 2
        model.runParticleAnalysisAsync(minAreaPx: 12, maxAreaPx: Int.max, excludeEdges: false, silent: true)
        _ = await waitUntil(6.0) { model.lastParticleSummary != nil }
        await pump(180)
        await renderSwiftUISheetSnapshot(
            AnalysisToolsView(model: model),
            size: CGSize(width: 1180, height: 760),
            waitMs: 320,
            to: docsDir.appendingPathComponent("analysis-studio-threshold.png")
        )
        print("  DOCS  Captured docs/analysis-studio-threshold.png")

        // Screenshot 5: docs/gpu-threshold-contours.png (Main Darkroom + Cyan Outline threshold + ROIs + 9x9 pixel matrix)
        model.showMasks = false
        model.showManagedROIs = true
        model.thresholdEnabled = true
        model.thresholdOverlayMode = 2
        model.showPixelMatrix = true
        if let c0 = topCellIDs.first {
            model.pinnedPixelMatrixCoord = PixelCoord(x: Int(c0.cx.rounded()), y: Int(c0.cy.rounded()))
        } else {
            model.pinnedPixelMatrixCoord = PixelCoord(x: 512, y: 512)
        }
        model.canvas?.reportViewportNow()
        await pump(280)
        saveWindowSnapshot(win: win, model: model, to: docsDir.appendingPathComponent("gpu-threshold-contours.png"))
        print("  DOCS  Captured docs/gpu-threshold-contours.png")
        model.thresholdEnabled = false
        model.showPixelMatrix = false
        model.pinnedPixelMatrixCoord = nil

        // Detect real diffraction-limited spots on RNA A (ch 2) & RNA B (ch 3) of the built-in 4-ch dataset
        // + co-located 488 nm spots on the strongest 2-color overlaps so 3-color clusters also render authentically!
        if let b = model.bundle {
            let detected = RadialSymmetrySpotCaller.detect(
                bundle: b,
                channelIndices: [2, 3],
                params: RadialSymmetryParams(sigmaSpot: 1.4, sigmaBackground: 2.3, snrMultiplier: 4.5, minDistancePx: 3),
                showRaw: false,
                maskPlane: model.activeMaskLayer?.effectivePlane()
            )
            let preliminaryOverlap = SpotOverlapClusterEngine.analyze(
                spots: detected.spots,
                maxDistancePx: 3.0,
                physicalSizeXUm: b.physicalSizeXUm,
                scopeAreaPx2: Double(b.width * b.height),
                channelOrder: b.channels.map(\.label)
            )
            var combinedSpots = detected.spots
            var nextID = (combinedSpots.map(\.id).max() ?? 0) + 1
            let ch1 = b.channels[1]
            var ch1Added: [SpotiflowSpot] = []
            for cluster in preliminaryOverlap.clusters.prefix(24) {
                let cx = min(max(Int(cluster.centroidX.rounded()), 0), b.width - 1)
                let cy = min(max(Int(cluster.centroidY.rounded()), 0), b.height - 1)
                let pk = ch1.plane.sample(x: cx, y: cy) ?? 6_500
                let sp = SpotiflowSpot(
                    id: nextID,
                    xPx: cluster.centroidX + 0.35,
                    yPx: cluster.centroidY - 0.25,
                    zPx: nil,
                    probability: 0.93,
                    wavelengthNm: ch1.wavelengthNm,
                    channelLabel: ch1.label,
                    cellID: cluster.cellID,
                    peakIntensity: max(pk, 4_200)
                )
                nextID += 1
                ch1Added.append(sp)
            }
            combinedSpots.append(contentsOf: ch1Added)
            var channels = detected.channels
            if !ch1Added.isEmpty {
                let inCells = ch1Added.filter(\.isInsideCell).count
                channels.insert(
                    SpotiflowChannelSummary(
                        id: "ch1-488",
                        wavelengthNm: ch1.wavelengthNm,
                        label: ch1.label,
                        csvURL: fixturesDir,
                        heatmapURL: nil,
                        totalSpots: ch1Added.count,
                        medianProbability: 0.93,
                        meanProbability: 0.93,
                        spotsInCells: inCells,
                        spotsOutsideCells: ch1Added.count - inCells
                    ),
                    at: 0
                )
            }
            let docsDS = SpotiflowDataset(
                sourceDirectory: fixturesDir,
                channels: channels,
                spots: combinedSpots,
                defaultThreshold: 0.50,
                denseCluster: detected.denseCluster,
                modelName: "DoG + RS"
            )
            let docsRun = SpotiflowRun(
                id: "docs-rna-fish",
                name: "RNA FISH (488 + 561 + 637)",
                modelName: "DoG + RS",
                directory: fixturesDir,
                dataset: docsDS
            )
            model.customSpotiflowRuns = [docsRun]
            model.activeSpotiflowRunID = docsRun.id
            model.showSpotiflowOverlay = true
            model.spotProbThreshold = 0.50
            model.spotOverlapRadiusPx = 3.0
            model.spotInvestigationScope = .fullImage
            model.selectedSpotID = combinedSpots.first(where: { $0.wavelengthNm == 561 })?.id ?? combinedSpots.first?.id
            model.selectedSpotRunID = docsRun.id
            model.invalidateSpotCaches()

            // Precompute spatial compartments across Cell Bodies (Mask A) and Nuclei Mask (Mask B)
            let bodyLayer = model.maskLayers.first(where: { $0.name == "Cell Bodies" })
            let nucLayer = model.maskLayers.first(where: { $0.name != "Cell Bodies" })
            model.compartmentConfig = CompartmentSelectionConfig(
                primaryMaskLayerID: bodyLayer?.id ?? nucLayer?.id,
                secondaryMaskLayerID: (bodyLayer != nil) ? nucLayer?.id : nil,
                rule: .all,
                rimWidthPx: 4,
                restrictToROIs: false
            )
            model.refreshCompartmentAnalysis(config: model.compartmentConfig)
            _ = await waitUntil(8.0) { !model.isComputingCompartmentAnalysis && model.cachedCompartmentAnalysis != nil }
        }

        // Screenshot 6: docs/spotiflow-investigator.png (Spots window -> Layers & Table + ScientificSummaryBar)
        model.activeSpotsTab = .layers
        await renderSwiftUISheetSnapshot(
            SpotManagerView(model: model),
            size: CGSize(width: 1220, height: 780),
            waitMs: 420,
            to: docsDir.appendingPathComponent("spotiflow-investigator.png")
        )
        print("  DOCS  Captured docs/spotiflow-investigator.png")

        // Screenshot 7: docs/spots-psf-size.png (Spots -> PSF Size with 8x PSF Loupe, FWHM ellipse, curves, histogram, Mean PSF)
        await renderSwiftUISheetSnapshot(
            SpotiflowInvestigatorView(model: model, embedded: false, initialTab: .psfSize),
            size: CGSize(width: 1240, height: 820),
            waitMs: 550,
            to: docsDir.appendingPathComponent("spots-psf-size.png")
        )
        print("  DOCS  Captured docs/spots-psf-size.png")

        // Screenshot 8: docs/spots-multicolor-overlap.png (Spots -> Overlap with 2-color & 3-color clusters)
        await renderSwiftUISheetSnapshot(
            SpotiflowInvestigatorView(model: model, embedded: false, initialTab: .colocalization),
            size: CGSize(width: 1240, height: 820),
            waitMs: 480,
            to: docsDir.appendingPathComponent("spots-multicolor-overlap.png")
        )
        print("  DOCS  Captured docs/spots-multicolor-overlap.png")

        // Screenshot 9: docs/export-compartments-summary.png (Export Studio -> Measurements -> Custom Summary via ScientificSummaryTableView)
        model.sharedSummaryConfig = .publication
        await renderSwiftUISheetSnapshot(
            ExportStudioView(model: model, initialScope: .full, initialMode: .dataStats, initialPreviewKind: .customSummary),
            size: CGSize(width: 1280, height: 820),
            waitMs: 520,
            to: docsDir.appendingPathComponent("export-compartments-summary.png")
        )
        print("  DOCS  Captured docs/export-compartments-summary.png")

        // Screenshot 13: docs/shortcuts-overlay.png
        await renderSwiftUISheetSnapshot(
            ShortcutsOverlayView(model: model),
            size: CGSize(width: 1180, height: 760),
            waitMs: 240,
            to: docsDir.appendingPathComponent("shortcuts-overlay.png")
        )
        print("  DOCS  Captured docs/shortcuts-overlay.png")

        // Screenshot 14: docs/preferences.png
        model.activePreferencesTab = .general
        await renderSwiftUISheetSnapshot(
            PreferencesView(model: model),
            size: CGSize(width: 860, height: 640),
            waitMs: 240,
            to: docsDir.appendingPathComponent("preferences.png")
        )
        print("  DOCS  Captured docs/preferences.png")

        // Screenshot 11: docs/multiplex-8ch-metal.png (8-channel multiplex synthetic stack + Nucleus 1 ROI + 9x9 matrix)
        let mw = 512, mh = 512
        var chPlanes = Array(repeating: [UInt16](repeating: 320, count: mw * mh), count: 8)
        let cellCenters: [(Int, Int, Int)] = [
            (116, 118, 34), (258, 124, 38), (394, 136, 32),
            (132, 266, 36), (264, 256, 40), (402, 272, 35),
            (122, 396, 34), (266, 402, 37), (392, 398, 33),
        ]
        for (idx, cell) in cellCenters.enumerated() {
            let (cx, cy, r) = cell
            let outerR = r + 18
            for dy in -outerR...outerR {
                let py = cy + dy
                guard py >= 0 && py < mh else { continue }
                for dx in -outerR...outerR {
                    let px = cx + dx
                    guard px >= 0 && px < mw else { continue }
                    let d = hypot(Double(dx), Double(dy))
                    let off = py * mw + px
                    if d <= Double(r) {
                        let falloff = max(0.0, 1.0 - (d / Double(r)) * (d / Double(r)))
                        chPlanes[0][off] = max(chPlanes[0][off], UInt16(clamping: Int(4_000 + 24_000 * falloff)))
                        if abs(d - Double(r) * 0.90) <= 3.0 {
                            chPlanes[1][off] = max(chPlanes[1][off], 18_500)
                        }
                        if idx % 2 == 0 {
                            chPlanes[4][off] = max(chPlanes[4][off], UInt16(clamping: Int(3_500 + 16_000 * falloff)))
                        }
                    }
                    if d > Double(r) * 0.7 && d <= Double(outerR) {
                        let ring = max(0.0, 1.0 - abs(d - Double(r + 8)) / 10.0)
                        chPlanes[2][off] = max(chPlanes[2][off], UInt16(clamping: Int(2_500 + 15_000 * ring)))
                        let angle = atan2(Double(dy), Double(dx))
                        let spoke = 0.5 + 0.5 * cos(angle * 6.0 + Double(idx))
                        chPlanes[3][off] = max(chPlanes[3][off], UInt16(clamping: Int(1_800 + 12_000 * ring * spoke)))
                        if d >= Double(outerR) - 3.2 {
                            chPlanes[7][off] = max(chPlanes[7][off], 19_000)
                        }
                    }
                }
            }
            // Diffraction-limited RNA puncta on ch5 & ch6
            for k in 0..<5 {
                let sx = cx + ((k * 17 + idx * 11) % 44) - 22
                let sy = cy + ((k * 23 + idx * 7) % 44) - 22
                for dy in -3...3 {
                    for dx in -3...3 {
                        let px = sx + dx, py = sy + dy
                        guard px >= 0 && px < mw && py >= 0 && py < mh else { continue }
                        let g = exp(-Double(dx * dx + dy * dy) / 3.2)
                        let v = UInt16(clamping: Int(320.0 + 21_000.0 * g))
                        chPlanes[5][py * mw + px] = max(chPlanes[5][py * mw + px], v)
                        if k < 3 {
                            chPlanes[6][py * mw + px] = max(chPlanes[6][py * mw + px], v)
                        }
                    }
                }
            }
        }
        let multiplexURL = fixturesDir.appendingPathComponent("multiplex_8ch_tissue.tif")
        try writeSyntheticMultiChannel16TIFF(width: mw, height: mh, channels: chPlanes, to: multiplexURL)
        model.open(urls: [multiplexURL])
        _ = await waitUntil(8.0) {
            !model.isLoading && model.bundle?.channels.count == 8
        }
        if model.splitGrid { model.toggleSplitGrid() }
        model.clearAllManagedROIs()
        model.addManagedROI(ImageJROI(name: "Nucleus 1", type: .oval, bounds: CGRect(x: 224, y: 216, width: 80, height: 80), strokeColorARGB: 0xFF38BDF8))
        model.showManagedROIs = true
        model.showPixelMatrix = true
        model.pinnedPixelMatrixCoord = PixelCoord(x: 264, y: 256)
        model.canvas?.reportViewportNow()
        await pump(300)
        saveWindowSnapshot(win: win, model: model, to: docsDir.appendingPathComponent("multiplex-8ch-metal.png"))
        print("  DOCS  Captured docs/multiplex-8ch-metal.png")
        model.showPixelMatrix = false
        model.pinnedPixelMatrixCoord = nil
        model.showManagedROIs = false

        // Screenshot 12: docs/cross-modality-split-grid.png (Cross-Modality Synchronized Split Grid)
        let crossModDir = fixturesDir.appendingPathComponent("cross_modality_study.fgspatial", isDirectory: true)
        try writeSyntheticMultiChannelSpatialBundle(at: crossModDir, width: 512, height: 512)
        model.openSpatialBundle(at: crossModDir, autoOpenWorkbench: false)
        _ = await waitUntil(10.0) {
            !model.isLoading
                && model.bundle != nil
                && model.compareBundle != nil
                && model.partnerChannelStates.count == 4
        }
        if !model.splitGrid { model.toggleSplitGrid() }
        model.canvas?.reportViewportNow()
        await pump(320)
        saveWindowSnapshot(win: win, model: model, to: docsDir.appendingPathComponent("cross-modality-split-grid.png"))
        print("  DOCS  Captured docs/cross-modality-split-grid.png")

        if model.splitGrid { model.toggleSplitGrid() }
        win.setContentSize(prevSize)
    }

    // MARK: - Standalone Live Retina Design-Audit Capture (`--capture-design-audit <outDir>`)

    static func captureDesignAudit(outputDirectory: URL) {
        RecentItemsStore.suppressRecording = true
        let activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
            reason: "Fieldglass live Retina design-audit capture"
        )
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = AppDelegate(initialURLs: [], quickViewURLs: [], startInBackground: true)
        delegate.isRunningSelfTest = true
        AppDelegate.shared = delegate
        app.delegate = delegate

        Task { @MainActor in
            defer { ProcessInfo.processInfo.endActivity(activity) }
            try? await Task.sleep(for: .milliseconds(220))
            let code = await executeDesignAuditCapture(delegate: delegate, outDir: outputDirectory)
            exit(code)
        }
        app.run()
    }

    /// Captures a live 2× Retina PNG of the main Darkroom window (SwiftUI chrome + live Metal GPU + CanvasOverlays).
    private static func captureWindowPNG(
        window win: NSWindow,
        model: AppModel,
        size: NSSize,
        waitMs: Int = 260,
        to url: URL
    ) async {
        win.setContentSize(size)
        win.makeKeyAndOrderFront(nil)
        model.canvas?.reportViewportNow()
        try? await Task.sleep(for: .milliseconds(waitMs))
        win.contentView?.layoutSubtreeIfNeeded()
        model.canvas?.reportViewportNow()
        try? await Task.sleep(for: .milliseconds(100))
        saveWindowSnapshot(win: win, model: model, to: url)
    }

    /// Captures a live 2× Retina PNG of any SwiftUI workbench window view inside a dedicated NSWindow,
    /// guaranteeing crisp 2× pixel backing even on non-Retina displays and optional async readiness polling.
    private static func captureWindowPNG<V: View>(
        _ view: V,
        size: CGSize,
        waitMs: Int = 340,
        maxWaitMs: Int = 0,
        readyCheck: (() -> Bool)? = nil,
        to url: URL
    ) async {
        let panel = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.backgroundColor = NSColor(red: 0.043, green: 0.055, blue: 0.075, alpha: 1)
        let host = makeResizableHostingView(view.preferredColorScheme(.dark))
        host.frame = NSRect(origin: .zero, size: size)
        panel.contentView = host
        panel.orderBack(nil)
        host.layoutSubtreeIfNeeded()

        if let readyCheck, maxWaitMs > 0 {
            let deadline = Date().addingTimeInterval(Double(maxWaitMs) / 1000.0)
            while Date() < deadline {
                if readyCheck() { break }
                try? await Task.sleep(for: .milliseconds(30))
            }
        }
        try? await Task.sleep(for: .milliseconds(waitMs))
        host.layoutSubtreeIfNeeded()
        try? await Task.sleep(for: .milliseconds(90))
        host.layoutSubtreeIfNeeded()

        let scale: CGFloat = 2.0
        let pxW = max(1, Int((size.width * scale).rounded()))
        let pxH = max(1, Int((size.height * scale).rounded()))
        let rep: NSBitmapImageRep? = {
            if let native = host.bitmapImageRepForCachingDisplay(in: host.bounds),
               native.pixelsWide >= pxW, native.pixelsHigh >= pxH {
                return native
            }
            let hiDPI = NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: pxW,
                pixelsHigh: pxH,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
            )
            hiDPI?.size = host.bounds.size
            return hiDPI
        }()

        if let rep,
           let space = CGColorSpace(name: CGColorSpace.sRGB),
           let ctx = CGContext(
               data: nil,
               width: pxW,
               height: pxH,
               bitsPerComponent: 8,
               bytesPerRow: pxW * 4,
               space: space,
               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
           ) {
            ctx.setFillColor(red: 0.0431, green: 0.0549, blue: 0.0745, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: pxW, height: pxH))
            host.cacheDisplay(in: host.bounds, to: rep)
            if let img = rep.cgImage {
                ctx.draw(img, in: CGRect(x: 0, y: 0, width: pxW, height: pxH))
                if let out = ctx.makeImage(),
                   let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) {
                    CGImageDestinationAddImage(dest, out, nil)
                    CGImageDestinationFinalize(dest)
                }
            }
        }
        panel.orderOut(nil)
    }

    private static func executeDesignAuditCapture(delegate: AppDelegate, outDir: URL) async -> Int32 {
        let started = Date()
        func waitUntil(_ timeoutSec: Double = 10.0, _ predicate: () -> Bool) async -> Bool {
            let deadline = Date().addingTimeInterval(timeoutSec)
            while Date() < deadline {
                if predicate() { return true }
                try? await Task.sleep(for: .milliseconds(25))
            }
            return predicate()
        }

        let fm = FileManager.default
        let fixturesDir = fm.temporaryDirectory
            .appendingPathComponent("fieldglass-design-audit-fixtures-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        do {
            try fm.createDirectory(at: outDir, withIntermediateDirectories: true)
            try? fm.removeItem(at: fixturesDir)
            try fm.createDirectory(at: fixturesDir, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: fixturesDir) }

            delegate.showMainWindow()
            guard let win = delegate.mainWindow else {
                print("AUDIT ERROR: main window did not initialize")
                return 1
            }
            let model = delegate.model
            let prevSidebarWidth = model.sidebarWidth
            let prevScaleBar = model.showScaleBar
            defer {
                model.setSidebarWidth(prevSidebarWidth)
                if model.showScaleBar != prevScaleBar { model.toggleScaleBar() }
            }

            // ------------------------------------------------------------------
            // Fixture 1: Built-in 4-channel calibrated fluorescence sample dataset
            // ------------------------------------------------------------------
            let sample = try SampleDatasetGenerator.ensureSampleDataset(
                in: fixturesDir.appendingPathComponent("sample_4ch", isDirectory: true)
            )
            model.open(urls: [sample.firstFieldURL])
            let sampleLoaded = await waitUntil(10.0) {
                !model.isLoading && model.bundle?.channels.count == 4 && !model.maskLayers.isEmpty
            }
            guard sampleLoaded else {
                print("AUDIT ERROR: sample 4-ch dataset failed to load")
                return 1
            }

            // 1. fg_01_simple_mode.png — Darkroom in Simple Mode (1280x800)
            // Pin Simple Mode with userInitiated: true so background DIPS/mask discovery never auto-promotes back to Advanced.
            model.setWorkspaceMode(.simple, userInitiated: true)
            model.showMasks = false
            model.showManagedROIs = false
            model.showSpotiflowOverlay = false
            model.showPixelMatrix = false
            model.thresholdEnabled = false
            if !model.showScaleBar { model.toggleScaleBar() }
            if model.splitGrid { model.toggleSplitGrid() }
            if model.showClipOverlay { model.toggleClipOverlay() }
            await captureWindowPNG(
                window: win,
                model: model,
                size: NSSize(width: 1280, height: 800),
                waitMs: 320,
                to: outDir.appendingPathComponent("fg_01_simple_mode.png")
            )
            print("  AUDIT [01/14] fg_01_simple_mode.png")

            // Populate rich synthetic biological overlays on the 4-channel dataset:
            // - 2 mask layers (Nuclei Mask + Cell Bodies), cell #1 selected, cell #2 flagged, stats extracted
            // - 3 biological ROIs (Nucleus 1, Cytoplasm A, Foci Cluster), measured
            // - 3-channel diffraction-limited RNA FISH spots (488 + 561 + 637) + Compartments + Overlap
            var topCellIDs: [(id: UInt32, cx: Double, cy: Double, bbox: CGRect)] = []
            if let maskPlane = model.activeMaskLayer?.plane {
                struct Acc {
                    var n = 0; var sx = 0.0; var sy = 0.0
                    var minX = Int.max; var minY = Int.max; var maxX = Int.min; var maxY = Int.min
                }
                var byLbl: [UInt16: Acc] = [:]
                for y in 0..<maskPlane.height {
                    let row = y * maskPlane.width
                    for x in 0..<maskPlane.width {
                        let lbl = maskPlane.pixels[row + x]
                        guard lbl > 0 else { continue }
                        var a = byLbl[lbl] ?? Acc()
                        a.n += 1; a.sx += Double(x); a.sy += Double(y)
                        if x < a.minX { a.minX = x }
                        if x > a.maxX { a.maxX = x }
                        if y < a.minY { a.minY = y }
                        if y > a.maxY { a.maxY = y }
                        byLbl[lbl] = a
                    }
                }
                topCellIDs = byLbl
                    .filter { $0.value.n >= 200 }
                    .sorted { $0.value.n > $1.value.n }
                    .prefix(4)
                    .map { lbl, a in
                        (
                            id: UInt32(lbl),
                            cx: a.sx / Double(a.n),
                            cy: a.sy / Double(a.n),
                            bbox: CGRect(x: a.minX, y: a.minY, width: a.maxX - a.minX + 1, height: a.maxY - a.minY + 1)
                        )
                    }
            }

            // Dilate nuclei mask into secondary "Cell Bodies" layer for multi-layer masks & compartments
            if let primaryLayer = model.activeMaskLayer {
                let p = primaryLayer.plane
                let w = p.width, h = p.height
                var dilated = p.pixels
                let pad = 10
                for y in 0..<h {
                    let row = y * w
                    for x in 0..<w where p.pixels[row + x] != 0 {
                        let lbl = p.pixels[row + x]
                        let y0 = max(0, y - pad), y1 = min(h - 1, y + pad)
                        let x0 = max(0, x - pad), x1 = min(w - 1, x + pad)
                        for ny in y0...y1 {
                            let nrow = ny * w
                            for nx in x0...x1 where dilated[nrow + nx] == 0 {
                                let dx = nx - x, dy = ny - y
                                if dx * dx + dy * dy <= pad * pad {
                                    dilated[nrow + nx] = lbl
                                }
                            }
                        }
                    }
                }
                let bodyMeta = TIFFMetadata(
                    width: w, height: h, bitsPerSample: 16, samplesPerPixel: 1,
                    compression: 1, photometricInterpretation: 1, isBigEndian: false,
                    ifdOffset: 0, imageDescription: nil
                )
                let bodyPlane = TIFFPlane(
                    url: fixturesDir.appendingPathComponent("cell_bodies_mask.tif"),
                    metadata: bodyMeta,
                    pixels: dilated
                )
                model.addMaskLayer(
                    plane: bodyPlane,
                    name: "Cell Bodies",
                    source: .cellposeSAM,
                    url: nil,
                    objectCount: primaryLayer.objectCount,
                    mode: .addNewLayer
                )
                model.selectMaskLayer(primaryLayer.id)
            }

            // Flag cell #2 (or second prominent nucleus) and select cell #1 explicitly
            model.toggleFlagMaskCell(2)
            model.setSelectedCell(id32: 1)
            model.extractActiveMaskStats()
            _ = await waitUntil(6.0) { !model.isExtractingMaskStats && model.lastMaskStats != nil }

            // 3 biological ROIs measured across all 4 channels
            model.clearAllManagedROIs()
            if let firstCell = topCellIDs.first, let nucROI = model.promoteMaskCellToROI(cellID: firstCell.id) {
                model.renameManagedROI(nucROI.id, to: "Nucleus 1")
            } else {
                model.addManagedROI(ImageJROI(name: "Nucleus 1", type: .oval, bounds: CGRect(x: 220, y: 220, width: 92, height: 84), strokeColorARGB: 0xFF38BDF8))
            }
            let cytoBox: CGRect = topCellIDs.dropFirst().first.map { $0.bbox.insetBy(dx: -24, dy: -24) }
                ?? CGRect(x: 420, y: 310, width: 140, height: 128)
            let fociBox: CGRect = topCellIDs.dropFirst(2).first.map { $0.bbox.insetBy(dx: -16, dy: -16) }
                ?? CGRect(x: 610, y: 490, width: 128, height: 120)
            model.addManagedROI(ImageJROI(name: "Cytoplasm A", type: .oval, bounds: cytoBox, strokeColorARGB: 0xFF2CEAA3))
            model.addManagedROI(ImageJROI(name: "Foci Cluster", type: .rect, bounds: fociBox, strokeColorARGB: 0xFFFACC15))
            model.selectedROIID = model.managedROIs.first?.id
            model.measureManagedROIs()

            // 3-channel RNA FISH spots (488 + 561 + 637) + Spatial Compartments + Multi-Color Overlap
            if let b = model.bundle {
                let detected = RadialSymmetrySpotCaller.detect(
                    bundle: b,
                    channelIndices: [2, 3],
                    params: RadialSymmetryParams(sigmaSpot: 1.4, sigmaBackground: 2.3, snrMultiplier: 4.5, minDistancePx: 3),
                    showRaw: false,
                    maskPlane: model.activeMaskLayer?.effectivePlane()
                )
                let preliminaryOverlap = SpotOverlapClusterEngine.analyze(
                    spots: detected.spots,
                    maxDistancePx: 3.0,
                    physicalSizeXUm: b.physicalSizeXUm,
                    scopeAreaPx2: Double(b.width * b.height),
                    channelOrder: b.channels.map(\.label)
                )
                var combinedSpots = detected.spots
                var nextID = (combinedSpots.map(\.id).max() ?? 0) + 1
                let ch1 = b.channels[1]
                var ch1Added: [SpotiflowSpot] = []
                for cluster in preliminaryOverlap.clusters.prefix(24) {
                    let cx = min(max(Int(cluster.centroidX.rounded()), 0), b.width - 1)
                    let cy = min(max(Int(cluster.centroidY.rounded()), 0), b.height - 1)
                    let pk = ch1.plane.sample(x: cx, y: cy) ?? 6_500
                    ch1Added.append(SpotiflowSpot(
                        id: nextID,
                        xPx: cluster.centroidX + 0.35,
                        yPx: cluster.centroidY - 0.25,
                        zPx: nil,
                        probability: 0.93,
                        wavelengthNm: ch1.wavelengthNm,
                        channelLabel: ch1.label,
                        cellID: cluster.cellID,
                        peakIntensity: max(pk, 4_200)
                    ))
                    nextID += 1
                }
                combinedSpots.append(contentsOf: ch1Added)
                var channels = detected.channels
                if !ch1Added.isEmpty {
                    let inCells = ch1Added.filter(\.isInsideCell).count
                    channels.insert(
                        SpotiflowChannelSummary(
                            id: "ch1-488",
                            wavelengthNm: ch1.wavelengthNm,
                            label: ch1.label,
                            csvURL: fixturesDir,
                            heatmapURL: nil,
                            totalSpots: ch1Added.count,
                            medianProbability: 0.93,
                            meanProbability: 0.93,
                            spotsInCells: inCells,
                            spotsOutsideCells: ch1Added.count - inCells
                        ),
                        at: 0
                    )
                }
                let auditDS = SpotiflowDataset(
                    sourceDirectory: fixturesDir,
                    channels: channels,
                    spots: combinedSpots,
                    defaultThreshold: 0.50,
                    denseCluster: detected.denseCluster,
                    modelName: "DoG + RS"
                )
                let auditRun = SpotiflowRun(
                    id: "audit-rna-fish",
                    name: "RNA FISH (488 + 561 + 637)",
                    modelName: "DoG + RS",
                    directory: fixturesDir,
                    dataset: auditDS
                )
                model.customSpotiflowRuns = [auditRun]
                model.activeSpotiflowRunID = auditRun.id
                model.showSpotiflowOverlay = true
                model.spotProbThreshold = 0.50
                model.spotOverlapRadiusPx = 3.0
                model.spotInvestigationScope = .fullImage
                model.selectedSpotID = combinedSpots.first(where: { $0.wavelengthNm == 561 })?.id ?? combinedSpots.first?.id
                model.selectedSpotRunID = auditRun.id
                model.invalidateSpotCaches()

                let bodyLayer = model.maskLayers.first(where: { $0.name == "Cell Bodies" })
                let nucLayer = model.maskLayers.first(where: { $0.name != "Cell Bodies" })
                model.compartmentConfig = CompartmentSelectionConfig(
                    primaryMaskLayerID: bodyLayer?.id ?? nucLayer?.id,
                    secondaryMaskLayerID: (bodyLayer != nil) ? nucLayer?.id : nil,
                    rule: .all,
                    rimWidthPx: 4,
                    restrictToROIs: false
                )
                model.refreshCompartmentAnalysis(config: model.compartmentConfig)
                _ = await waitUntil(8.0) { !model.isComputingCompartmentAnalysis && model.cachedCompartmentAnalysis != nil }
            }

            // 2. fg_02_darkroom_layers_tab.png — Darkroom in Advanced Mode (1360x840), Sidebar on Layers tab
            model.setWorkspaceMode(.advanced, userInitiated: true)
            model.setSidebarWidth(316)
            model.activeInspectorTab = .layers
            model.showMasks = true
            model.showManagedROIs = true
            model.showSpotiflowOverlay = true
            if !model.showScaleBar { model.toggleScaleBar() }
            await captureWindowPNG(
                window: win,
                model: model,
                size: NSSize(width: 1360, height: 840),
                waitMs: 280,
                to: outDir.appendingPathComponent("fg_02_darkroom_layers_tab.png")
            )
            print("  AUDIT [02/14] fg_02_darkroom_layers_tab.png")

            // 3. fg_03_darkroom_tools_narrow.png — Darkroom (1160x800, sidebarWidth = 280), Sidebar on Tools tab
            model.setSidebarWidth(280)
            model.activeInspectorTab = .tools
            await captureWindowPNG(
                window: win,
                model: model,
                size: NSSize(width: 1160, height: 800),
                waitMs: 260,
                to: outDir.appendingPathComponent("fg_03_darkroom_tools_narrow.png")
            )
            print("  AUDIT [03/14] fg_03_darkroom_tools_narrow.png")
            model.setSidebarWidth(316)

            // 4. fg_04_dips_runner_cellpose.png — DIPS & AI Pipeline Runner (860x740) on Cellpose tab (Foci / Small preset!)
            model.runner.prepare(kind: .cellpose, bundle: model.bundle)
            model.runner.applyCellposePreset("foci", bundle: model.bundle)
            await captureWindowPNG(
                DIPSRunnerSheet(model: model),
                size: CGSize(width: 860, height: 740),
                waitMs: 320,
                to: outDir.appendingPathComponent("fg_04_dips_runner_cellpose.png")
            )
            print("  AUDIT [04/14] fg_04_dips_runner_cellpose.png")

            // 5. fg_05_dips_runner_process.png — DIPS & AI Pipeline Runner (860x740) on Process tab
            model.runner.prepare(kind: .process, bundle: model.bundle)
            await captureWindowPNG(
                DIPSRunnerSheet(model: model),
                size: CGSize(width: 860, height: 740),
                waitMs: 320,
                to: outDir.appendingPathComponent("fg_05_dips_runner_process.png")
            )
            print("  AUDIT [05/14] fg_05_dips_runner_process.png")

            // 6. fg_06_analysis_2d_coloc.png — Analysis Studio (1120x740) on 2D Colocalization tab with live Costes Cytofluorogram
            model.lastColocalization = nil
            model.analysisStudioTab = .colocalization
            await captureWindowPNG(
                AnalysisToolsView(model: model),
                size: CGSize(width: 1120, height: 740),
                waitMs: 300,
                maxWaitMs: 6000,
                readyCheck: { model.lastColocalization != nil },
                to: outDir.appendingPathComponent("fg_06_analysis_2d_coloc.png")
            )
            print("  AUDIT [06/14] fg_06_analysis_2d_coloc.png")

            // 9. fg_09_export_image_tab.png — Export Studio (1180x760) on Image tab (Split Grid / Overlays / Scalebar preview!)
            if !model.splitGrid { model.toggleSplitGrid() }
            if !model.showScaleBar { model.toggleScaleBar() }
            model.showMasks = true
            model.showManagedROIs = true
            model.showSpotiflowOverlay = true
            final class PreviewReadyFlag { var ready = false }
            let imagePreviewFlag = PreviewReadyFlag()
            await captureWindowPNG(
                ExportStudioView(
                    model: model,
                    initialScope: .full,
                    initialMode: .imageFigure,
                    initialStageTab: .preview,
                    onPreviewReady: { imagePreviewFlag.ready = true }
                ),
                size: CGSize(width: 1180, height: 760),
                waitMs: 320,
                maxWaitMs: 60_000,
                readyCheck: { imagePreviewFlag.ready },
                to: outDir.appendingPathComponent("fg_09_export_image_tab.png")
            )
            print("  AUDIT [09/14] fg_09_export_image_tab.png (ready=\(imagePreviewFlag.ready))")
            fflush(stdout)
            if model.splitGrid { model.toggleSplitGrid() }

            // 10. fg_10_masks_min_width_860.png — Masks Manager at 860x640 minimum width with cell #1 selected
            model.setSelectedCell(id32: 1)
            await captureWindowPNG(
                MaskManagerView(model: model),
                size: CGSize(width: 860, height: 640),
                waitMs: 360,
                to: outDir.appendingPathComponent("fg_10_masks_min_width_860.png")
            )
            print("  AUDIT [10/14] fg_10_masks_min_width_860.png")

            // 11. fg_11_roi_min_width_880.png — ROI Manager at 880x640 minimum width with 3 ROIs measured
            model.selectedROIID = model.managedROIs.first?.id
            await captureWindowPNG(
                ROIManagerView(model: model),
                size: CGSize(width: 880, height: 640),
                waitMs: 340,
                to: outDir.appendingPathComponent("fg_11_roi_min_width_880.png")
            )
            print("  AUDIT [11/14] fg_11_roi_min_width_880.png")

            // 12. fg_12_spots_min_width.png — Spots (Layers & Table) at 960x680 with 3-ch spots + Compartments + Overlap
            model.activeSpotsTab = .layers
            let spotsTableFlag = PreviewReadyFlag()
            await captureWindowPNG(
                SpotManagerView(
                    model: model,
                    onTableReady: { spotsTableFlag.ready = true }
                ),
                size: CGSize(width: 960, height: 680),
                waitMs: 240,
                maxWaitMs: 3_000,
                readyCheck: { spotsTableFlag.ready },
                to: outDir.appendingPathComponent("fg_12_spots_min_width.png")
            )
            print("  AUDIT [12/14] fg_12_spots_min_width.png (ready=\(spotsTableFlag.ready))")

            // 13. fg_13_export_measurements.png — Export Studio (1180x760) on Measurements tab (Custom Summary Table)
            model.sharedSummaryConfig = .publication
            let dataPreviewFlag = PreviewReadyFlag()
            await captureWindowPNG(
                ExportStudioView(
                    model: model,
                    initialScope: .full,
                    initialMode: .dataStats,
                    initialPreviewKind: .customSummary,
                    onPreviewReady: { dataPreviewFlag.ready = true }
                ),
                size: CGSize(width: 1180, height: 760),
                waitMs: 280,
                maxWaitMs: 45_000,
                readyCheck: { dataPreviewFlag.ready },
                to: outDir.appendingPathComponent("fg_13_export_measurements.png")
            )
            print("  AUDIT [13/14] fg_13_export_measurements.png (ready=\(dataPreviewFlag.ready))")
            fflush(stdout)

            // 14. fg_14_preferences.png — Settings (Preferences) at its default frame
            model.activePreferencesTab = .general
            await captureWindowPNG(
                PreferencesView(model: model),
                size: WorkbenchWindowKind.preferences.defaultSize,
                waitMs: 280,
                to: outDir.appendingPathComponent("fg_14_preferences.png")
            )
            print("  AUDIT [14/14] fg_14_preferences.png")

            // ------------------------------------------------------------------
            // Fixture 2: Synthetic 9-slice calibrated 3-channel OME-TIFF Z-stack
            // ------------------------------------------------------------------
            let zStackURL = fixturesDir.appendingPathComponent("synthetic_3ch_9z_calibrated.ome.tif")
            try writeSyntheticCalibratedMultiChannelZStackTIFF(
                width: 256,
                height: 256,
                sizeZ: 9,
                pixelSizeUm: 0.16,
                spacingZUm: 0.45,
                to: zStackURL
            )
            model.open(urls: [zStackURL])
            let zLoaded = await waitUntil(8.0) {
                !model.isLoading
                    && model.bundle?.channels.count == 3
                    && model.bundle?.stackDimensions?.sizeZ == 9
            }
            guard zLoaded else {
                print("AUDIT ERROR: synthetic 9-slice calibrated Z-stack failed to load")
                return 1
            }

            // 7. fg_07_z_ortho_3d.png — 3D Orthogonal Z-View (1120x760)
            let zReq = ZOrthoRequest.cell(
                cellID: nil,
                rect: CGRect(x: 36, y: 36, width: 184, height: 184),
                title: "Nucleus 3D Stack"
            )
            await captureWindowPNG(
                ZOrthoViewerView(model: model, request: zReq),
                size: CGSize(width: 1120, height: 760),
                waitMs: 950,
                to: outDir.appendingPathComponent("fg_07_z_ortho_3d.png")
            )
            print("  AUDIT [07/14] fg_07_z_ortho_3d.png")

            // ------------------------------------------------------------------
            // Fixture 3: Synthetic .fgspatial bundle (transcripts, masks, priority ROIs)
            // ------------------------------------------------------------------
            let spatialDir = fixturesDir.appendingPathComponent("audit_spatial.fgspatial", isDirectory: true)
            try writeSyntheticSpatialBundle(at: spatialDir, width: 512, height: 512, pointCount: 25_000)
            model.openSpatialBundle(at: spatialDir, autoOpenWorkbench: false)
            let spatialLoaded = await waitUntil(10.0) {
                !model.isLoading && model.spatialBundle != nil
            }
            guard spatialLoaded else {
                print("AUDIT ERROR: synthetic .fgspatial bundle failed to load")
                return 1
            }
            model.showDualMaskOverlay = true
            model.showRegistrationErrorHeatmap = true
            model.showSpatialPoints = true
            model.spatialPointColorMode = .gene
            if let firstROI = model.spatialBundle?.priorityROIs.first {
                model.flyToPriorityROI(firstROI)
                model.recordSpatialAdjudication(
                    roiID: firstROI.id,
                    cellIdA: 70_001,
                    cellIdB: 70_002,
                    xPx: firstROI.centerPx.x,
                    yPx: firstROI.centerPx.y,
                    verdict: .segMerge,
                    note: "Synthetic audit verdict"
                )
            }
            model.activeSpatialTab = .segmentation

            // 8. fg_08_spatial_workbench.png — Spatial Companion Workbench (1220x780)
            await captureWindowPNG(
                SpatialWorkbenchView(model: model),
                size: CGSize(width: 1220, height: 780),
                waitMs: 360,
                to: outDir.appendingPathComponent("fg_08_spatial_workbench.png")
            )
            print("  AUDIT [08/14] fg_08_spatial_workbench.png")

            let elapsed = Date().timeIntervalSince(started)
            print(String(format: "AUDIT COMPLETE: captured 14 live Retina PNGs in %.1fs -> %@", elapsed, outDir.path))
            return 0
        } catch {
            print("AUDIT ERROR: \(error.localizedDescription)")
            return 1
        }
    }

    /// Writes a calibrated 3-channel multi-Z 16-bit OME-TIFF (`XYCZT`) with 3D nuclei,
    /// perinuclear F-Actin shell, and diffraction-limited 3D RNA puncta across all Z slices.
    private static func writeSyntheticCalibratedMultiChannelZStackTIFF(
        width: Int,
        height: Int,
        sizeZ: Int,
        pixelSizeUm: Double,
        spacingZUm: Double,
        to url: URL
    ) throws {
        let sizeC = 3
        let totalPages = sizeC * sizeZ
        let planeBytes = width * height * 2

        let channelSpecs: [(name: String, color: Int32)] = [
            ("405 nm · DAPI", Int32(bitPattern: 0x38BDF8FF)),
            ("488 nm · F-Actin", Int32(bitPattern: 0x2CEAA3FF)),
            ("561 nm · RNA Foci", Int32(bitPattern: 0xFF5CA8FF)),
        ]

        // Precompute realistic 3D fluorescence volume in XYCZT order (page = z * sizeC + c)
        struct Spot3D { let x: Double; let y: Double; let z: Double; let amp: Double }
        let spots: [Spot3D] = [
            Spot3D(x: 128, y: 128, z: 4.0, amp: 26_000),
            Spot3D(x: 112, y: 128, z: 3.1, amp: 23_500),
            Spot3D(x: 146, y: 128, z: 5.2, amp: 24_000),
            Spot3D(x: 128, y: 104, z: 4.6, amp: 22_000),
            Spot3D(x: 128, y: 150, z: 2.8, amp: 21_500),
            Spot3D(x: 96, y: 114, z: 3.8, amp: 20_500),
            Spot3D(x: 158, y: 142, z: 5.7, amp: 22_500),
            Spot3D(x: 108, y: 148, z: 6.1, amp: 19_800),
            Spot3D(x: 142, y: 98, z: 2.2, amp: 21_000),
            Spot3D(x: 78, y: 128, z: 4.3, amp: 18_500),
            Spot3D(x: 176, y: 128, z: 3.5, amp: 19_200),
            Spot3D(x: 128, y: 78, z: 5.0, amp: 18_800),
        ]
        let nuclei: [(cx: Double, cy: Double, cz: Double, rx: Double, ry: Double, rz: Double)] = [
            (128.0, 128.0, Double(sizeZ - 1) * 0.5, 42.0, 34.0, 3.1),
            (58.0, 68.0, Double(sizeZ - 1) * 0.44, 28.0, 24.0, 2.7),
            (198.0, 190.0, Double(sizeZ - 1) * 0.56, 30.0, 25.0, 2.8),
        ]

        var planes: [[UInt16]] = []
        planes.reserveCapacity(totalPages)
        for z in 0..<sizeZ {
            let zf = Double(z)
            var dapi = [UInt16](repeating: 220, count: width * height)
            var actin = [UInt16](repeating: 210, count: width * height)
            var rna = [UInt16](repeating: 190, count: width * height)

            for y in 0..<height {
                let row = y * width
                let yf = Double(y)
                for x in 0..<width {
                    let xf = Double(x)
                    var dVal = 220.0
                    var aVal = 210.0

                    for (nIdx, nuc) in nuclei.enumerated() {
                        let dx = (xf - nuc.cx) / nuc.rx
                        let dy = (yf - nuc.cy) / nuc.ry
                        let dz = (zf - nuc.cz) / nuc.rz
                        let r2 = dx * dx + dy * dy + dz * dz
                        if r2 < 1.0 {
                            let core = 1.0 - r2
                            let tex = 0.86 + 0.14 * sin(xf * 0.24 + Double(nIdx)) * cos(yf * 0.21 + zf * 0.7)
                            // Smooth nucleolus cavity with soft radial falloff inside primary nucleus
                            let ndx = (xf - (nuc.cx - 10.0)) / 9.5
                            let ndy = (yf - (nuc.cy - 5.0)) / 8.5
                            let ndz = (zf - nuc.cz) / 1.7
                            let nr2 = ndx * ndx + ndy * ndy + ndz * ndz
                            let nucleolus = (nIdx == 0) ? (1.0 - 0.52 * exp(-nr2 * 1.65)) : 1.0
                            dVal = max(dVal, 220.0 + 25_000.0 * core * tex * nucleolus)
                        }
                        // 3D cytoplasmic actin shell & cortical arcs
                        let ax = (xf - nuc.cx) / (nuc.rx * 1.55)
                        let ay = (yf - nuc.cy) / (nuc.ry * 1.55)
                        let az = (zf - nuc.cz) / (nuc.rz * 1.18)
                        let ar = sqrt(ax * ax + ay * ay + az * az)
                        if ar > 0.62 && ar < 1.12 {
                            let shell = max(0.0, 1.0 - abs(ar - 0.88) / 0.24)
                            let ang = atan2(yf - nuc.cy, xf - nuc.cx)
                            let fibers = 0.55 + 0.45 * cos(ang * 5.0 + zf * 0.55 + Double(nIdx))
                            aVal = max(aVal, 210.0 + 16_500.0 * shell * fibers)
                        }
                    }

                    dapi[row + x] = UInt16(clamping: Int(dVal.rounded()))
                    actin[row + x] = UInt16(clamping: Int(aVal.rounded()))
                }
            }

            // Splat 3D diffraction-limited RNA puncta
            for sp in spots {
                let dz = zf - sp.z
                let gz = exp(-(dz * dz) / (2.0 * 0.92 * 0.92))
                guard gz > 0.01 else { continue }
                let cx = Int(sp.x.rounded())
                let cy = Int(sp.y.rounded())
                for dy in -6...6 {
                    let py = cy + dy
                    guard py >= 0 && py < height else { continue }
                    let row = py * width
                    for dx in -6...6 {
                        let px = cx + dx
                        guard px >= 0 && px < width else { continue }
                        let d2 = Double(px) - sp.x
                        let e2 = Double(py) - sp.y
                        let gxy = exp(-(d2 * d2 + e2 * e2) / (2.0 * 1.55 * 1.55))
                        let val = UInt16(clamping: Int((190.0 + sp.amp * gz * gxy).rounded()))
                        if val > rna[row + px] { rna[row + px] = val }
                    }
                }
            }

            planes.append(dapi)
            planes.append(actin)
            planes.append(rna)
        }

        // Build OME-XML metadata for IFD 0
        var tiffDataLines: [String] = []
        tiffDataLines.reserveCapacity(totalPages)
        for z in 0..<sizeZ {
            for c in 0..<sizeC {
                let page = z * sizeC + c
                tiffDataLines.append("      <TiffData IFD=\"\(page)\" FirstC=\"\(c)\" FirstZ=\"\(z)\" FirstT=\"0\" PlaneCount=\"1\"/>")
            }
        }
        let channelLines = channelSpecs.enumerated().map { idx, spec in
            "      <Channel ID=\"Channel:0:\(idx)\" Name=\"\(spec.name)\" Color=\"\(spec.color)\" SamplesPerPixel=\"1\"/>"
        }
        let omeXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <OME xmlns="http://www.openmicroscopy.org/Schemas/OME/2016-06">
          <Image ID="Image:0" Name="Synthetic 3D Confocal Z-Stack">
            <Pixels ID="Pixels:0" DimensionOrder="XYCZT" Type="uint16" SizeX="\(width)" SizeY="\(height)" SizeZ="\(sizeZ)" SizeC="\(sizeC)" SizeT="1" PhysicalSizeX="\(String(format: "%.4f", pixelSizeUm))" PhysicalSizeXUnit="µm" PhysicalSizeY="\(String(format: "%.4f", pixelSizeUm))" PhysicalSizeYUnit="µm" PhysicalSizeZ="\(String(format: "%.4f", spacingZUm))" PhysicalSizeZUnit="µm">
        \(channelLines.joined(separator: "\n"))
        \(tiffDataLines.joined(separator: "\n"))
            </Pixels>
          </Image>
        </OME>
        """ + "\0"
        let descBytes = Array(omeXML.utf8)

        // Layout:
        // [0..7]     TIFF header (little-endian, IFD0 offset = 8)
        // [IFD 0]    10 tags (includes tag 270 ImageDescription) + nextIFDOffset
        // [OME-XML]  padded to 2-byte alignment
        // [IFD 1..N-1] 9 tags each + nextIFDOffset
        // [Pixels 0..N-1] contiguous 16-bit planes
        let ifd0Offset: UInt32 = 8
        let ifd0Size: UInt32 = 2 + 10 * 12 + 4
        let descOffset: UInt32 = ifd0Offset + ifd0Size
        var otherIFDsStart: UInt32 = descOffset + UInt32(descBytes.count)
        if otherIFDsStart % 2 != 0 { otherIFDsStart += 1 }
        let subIFDSize: UInt32 = 2 + 9 * 12 + 4
        let pixelsStart: UInt32 = otherIFDsStart + UInt32(max(0, totalPages - 1)) * subIFDSize

        var data = Data()
        data.reserveCapacity(Int(pixelsStart) + totalPages * planeBytes)
        data.append(contentsOf: [0x49, 0x49, 42, 0])
        var firstIFDLE = ifd0Offset.littleEndian
        withUnsafeBytes(of: &firstIFDLE) { data.append(contentsOf: $0) }

        func appendIFD(tags: [(UInt16, UInt16, UInt32, UInt32)], nextIFD: UInt32) {
            var cnt = UInt16(tags.count).littleEndian
            withUnsafeBytes(of: &cnt) { data.append(contentsOf: $0) }
            for (id, ty, count, val) in tags {
                var a = id.littleEndian, b = ty.littleEndian, c = count.littleEndian, d = val.littleEndian
                withUnsafeBytes(of: &a) { data.append(contentsOf: $0) }
                withUnsafeBytes(of: &b) { data.append(contentsOf: $0) }
                withUnsafeBytes(of: &c) { data.append(contentsOf: $0) }
                withUnsafeBytes(of: &d) { data.append(contentsOf: $0) }
            }
            var nxt = nextIFD.littleEndian
            withUnsafeBytes(of: &nxt) { data.append(contentsOf: $0) }
        }

        let nextAfter0: UInt32 = totalPages > 1 ? otherIFDsStart : 0
        appendIFD(
            tags: [
                (256, 4, 1, UInt32(width)),
                (257, 4, 1, UInt32(height)),
                (258, 3, 1, 16),
                (259, 3, 1, 1),
                (262, 3, 1, 1),
                (270, 2, UInt32(descBytes.count), descOffset),
                (273, 4, 1, pixelsStart),
                (277, 3, 1, 1),
                (278, 4, 1, UInt32(height)),
                (279, 4, 1, UInt32(planeBytes)),
            ],
            nextIFD: nextAfter0
        )
        data.append(contentsOf: descBytes)
        while UInt32(data.count) < otherIFDsStart { data.append(0) }

        for page in 1..<totalPages {
            let stripOffset = pixelsStart + UInt32(page * planeBytes)
            let nextIFD: UInt32 = (page + 1 < totalPages)
                ? (otherIFDsStart + UInt32(page) * subIFDSize)
                : 0
            appendIFD(
                tags: [
                    (256, 4, 1, UInt32(width)),
                    (257, 4, 1, UInt32(height)),
                    (258, 3, 1, 16),
                    (259, 3, 1, 1),
                    (262, 3, 1, 1),
                    (273, 4, 1, stripOffset),
                    (277, 3, 1, 1),
                    (278, 4, 1, UInt32(height)),
                    (279, 4, 1, UInt32(planeBytes)),
                ],
                nextIFD: nextIFD
            )
        }

        for plane in planes {
            var pxBytes = Data(count: planeBytes)
            pxBytes.withUnsafeMutableBytes { raw in
                for (i, v) in plane.enumerated() {
                    raw.storeBytes(of: v.littleEndian, toByteOffset: i * 2, as: UInt16.self)
                }
            }
            data.append(pxBytes)
        }

        try data.write(to: url)
    }
}
