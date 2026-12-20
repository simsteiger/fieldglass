import AppKit
import CoreGraphics
import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import FieldglassCore

/// End-to-end live GUI + Metal GPU self-test runner (`Fieldglass --gui-self-test <outDir>`).
/// Drives the real AppDelegate, NSWindow, NSHostingView(ContentView), CompositorMTKView,
/// MetalCompositor (real GPU shaders) and QuickViewController without disturbing user Spaces.
@MainActor
enum GUISelfTest {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    static func run(outputDirectory: URL) {
        RecentItemsStore.suppressRecording = true
        let app = NSApplication.shared
        // Accessory policy runs real AppKit windows & Metal rendering without stealing foreground focus.
        app.setActivationPolicy(.accessory)
        let delegate = AppDelegate(initialURLs: [], quickViewURLs: [], startInBackground: true)
        AppDelegate.shared = delegate
        app.delegate = delegate

        Task { @MainActor in
            // Wait a tick for applicationDidFinishLaunching to complete.
            try? await Task.sleep(for: .milliseconds(250))
            let code = await executeSuite(delegate: delegate, outDir: outputDirectory)
            exit(code)
        }
        app.run()
    }

    /// Renders deterministic live Metal GPU + SwiftUI frame sequences for documentation GIFs & MP4 videos.
    static func renderDemoFrames(outputDirectory: URL) {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = AppDelegate(initialURLs: [], quickViewURLs: [], startInBackground: true)
        AppDelegate.shared = delegate
        app.delegate = delegate

        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(250))
            let code = await executeDemoRender(delegate: delegate, outDir: outputDirectory)
            exit(code)
        }
        app.run()
    }

    private static func executeDemoRender(delegate: AppDelegate, outDir: URL) async -> Int32 {
        let fm = FileManager.default
        let zDir = outDir.appendingPathComponent("zstack", isDirectory: true)
        let wipeDir = outDir.appendingPathComponent("wipe", isDirectory: true)
        try? fm.createDirectory(at: zDir, withIntermediateDirectories: true)
        try? fm.createDirectory(at: wipeDir, withIntermediateDirectories: true)

        let home = fm.homeDirectoryForCurrentUser
        let base = home.appendingPathComponent("Projekte lokal/dips/Test_SAS_2/20251201_Dragonfly_test/reimage_PFAfixed_IF_m6A_C23_RNaseActrl_20251105")
        let f7IMS = base.appendingPathComponent("reimage_PFAfixed_IF_m6A_C23_RNaseActrl_2025-12-01_13.39.11_F7.ims")
        let dipsF7 = base.appendingPathComponent("_TIF_MaxProj 2/_405/_corrected/405nm_MAX_corr_reimage_PFAfixed_IF_m6A_C23_RNaseActrl_2025-12-01_13.39.11_F7.tif")

        func wait(_ timeout: Double = 10.0, _ pred: () -> Bool) async -> Bool {
            let end = Date().addingTimeInterval(timeout)
            while Date() < end {
                if pred() { return true }
                try? await Task.sleep(for: .milliseconds(20))
            }
            return pred()
        }

        // Sequence 1: Native 266 MB F7.ims 31-slice Z-stack focus scrub + MIP transition
        if fm.fileExists(atPath: f7IMS.path) {
            delegate.application(NSApp, open: [f7IMS])
            _ = await wait { !delegate.model.isLoading && delegate.model.bundle != nil }
            if let win = delegate.mainWindow {
                try? await Task.sleep(for: .milliseconds(200))
                delegate.model.canvas?.reportViewportNow()
                try? await Task.sleep(for: .milliseconds(120))
                var frame = 0
                for z in stride(from: 2, through: 29, by: 1) {
                    delegate.model.setZ(z)
                    _ = await wait { !delegate.model.isSliceLoading && delegate.model.bundle?.stackDimensions?.currentZ == z }
                    try? await Task.sleep(for: .milliseconds(35))
                    frame += 1
                    saveWindowSnapshot(win: win, model: delegate.model,
                                       to: zDir.appendingPathComponent(String(format: "frame_%03d.png", frame)))
                }
                delegate.model.toggleMIP()
                _ = await wait { !delegate.model.isMIPComputing && delegate.model.isMIP }
                try? await Task.sleep(for: .milliseconds(80))
                for _ in 0..<10 {
                    frame += 1
                    saveWindowSnapshot(win: win, model: delegate.model,
                                       to: zDir.appendingPathComponent(String(format: "frame_%03d.png", frame)))
                }
                print("Rendered \(frame) Z-stack + MIP frames to \(zDir.path)")
            }
        }

        // Sequence 2: DIPS Split-Curtain Stage Wipe (W) sweep + Signed Residual (D)
        if fm.fileExists(atPath: dipsF7.path) {
            delegate.application(NSApp, open: [dipsF7])
            _ = await wait { !delegate.model.isLoading && delegate.model.bundle != nil }
            if let win = delegate.mainWindow {
                if let denoised = delegate.model.bundle?.dipsStages.first(where: { !$0.isCurrent }) {
                    delegate.model.switchStage(to: denoised)
                    _ = await wait { !delegate.model.isStageLoading }
                }
                try? await Task.sleep(for: .milliseconds(120))
                delegate.model.canvas?.reportViewportNow()
                delegate.model.toggleCompare(.wipe)
                _ = await wait { !delegate.model.isCompareLoading && delegate.model.activeCompare == .wipe }
                var frame = 0
                let sweep: [Double] = (0...18).map { 0.12 + 0.76 * Double($0) / 18.0 }
                    + (1...17).map { 0.88 - 0.76 * Double($0) / 17.0 }
                for pos in sweep {
                    delegate.model.setWipe(fraction: pos)
                    try? await Task.sleep(for: .milliseconds(30))
                    frame += 1
                    saveWindowSnapshot(win: win, model: delegate.model,
                                       to: wipeDir.appendingPathComponent(String(format: "frame_%03d.png", frame)))
                }
                delegate.model.toggleCompare(.difference)
                _ = await wait { !delegate.model.isCompareLoading && delegate.model.activeCompare == .difference }
                for gain in [Float(2), 3, 4, 5, 5, 5, 4, 3, 3, 3] {
                    delegate.model.setDiffGain(gain)
                    try? await Task.sleep(for: .milliseconds(35))
                    frame += 1
                    saveWindowSnapshot(win: win, model: delegate.model,
                                       to: wipeDir.appendingPathComponent(String(format: "frame_%03d.png", frame)))
                }
                print("Rendered \(frame) Stage Wipe + Residual frames to \(wipeDir.path)")
            }
        }

        // Sequence 3: Pre-Stitch Tile Alignment Sweep (Nominal Cyan/Magenta drift -> Graph-Optimized crisp white lock)
        let stitchedMosaic = home.appendingPathComponent("Projekte lokal/dips/Test_SAS/_TIF_MaxProj/_stitched/NIH3T3_HybRISS_satRepeats_2023-07-13_13.58.32/NIH3T3_HybRISS_satRepeats_2023-07-13_13.58.32_Fused_multichannel.tif")
        if fm.fileExists(atPath: stitchedMosaic.path),
           let ov = DIPSPipeline.readStitchOverlay(for: [stitchedMosaic], imageWidth: 2860, imageHeight: 2868),
           let seam = ov.seams.first(where: { $0.orientation == "vertical" && $0.tileA == 2 && $0.tileB == 3 }) ?? ov.seams.first,
           let pair = try? PreStitchSeamLoader.loadPair(overlay: ov, seam: seam, wavelengthNm: 405) {
            let preDir = outDir.appendingPathComponent("prestitch", isDirectory: true)
            try? fm.createDirectory(at: preDir, withIntermediateDirectories: true)
            // Sweep dx/dy from exaggerated pre-stitch stage error (+26, -14) smoothly into exact Huber IRLS solution (0, 0), hold, then split curtain sweep
            var frame = 0
            let steps = 24
            for i in 0...steps {
                let t = Double(i) / Double(steps)
                let ease = 1.0 - pow(1.0 - t, 3.0)
                let dx = 26.0 * (1.0 - ease)
                let dy = -14.0 * (1.0 - ease)
                let sx = seam.solvedStepX + dx
                let sy = seam.solvedStepY + dy
                let m = PreStitchSeamLoader.evaluateAlignment(pair: pair, stepX: sx, stepY: sy)
                if let cg = PreStitchSeamLoader.renderPreview(pair: pair, stepX: sx, stepY: sy, mode: .anaglyph, highlightOverlap: true, blendWidthPx: ov.blendWidthPx, maxEdge: 800) {
                    frame += 1
                    saveAnnotatedCGImage(
                        cg,
                        title: String(format: "PRE-STITCH SEAM F%d↔F%d  ·  ANAGLYPH (Cyan=F%d / Magenta=F%d / White=Aligned)", seam.tileA, seam.tileB, seam.tileA, seam.tileB),
                        subtitle: String(format: "ΔX %+.1f px   ΔY %+.1f px   ·   Live ZNCC r = %.3f   ·   %@", dx, dy, m.zncc, abs(dx) < 0.2 ? "HUBER IRLS LOCKED" : "SLIDING TILE B"),
                        accentGreen: m.zncc >= 0.80,
                        to: preDir.appendingPathComponent(String(format: "frame_%03d.png", frame))
                    )
                }
            }
            // Hold locked crisp-white alignment for 8 frames, then sweep Split Curtain across the overlap
            let mLock = PreStitchSeamLoader.evaluateAlignment(pair: pair, stepX: seam.solvedStepX, stepY: seam.solvedStepY)
            if let lockedCG = PreStitchSeamLoader.renderPreview(pair: pair, stepX: seam.solvedStepX, stepY: seam.solvedStepY, mode: .anaglyph, highlightOverlap: true, blendWidthPx: ov.blendWidthPx, maxEdge: 800) {
                for _ in 0..<8 {
                    frame += 1
                    saveAnnotatedCGImage(
                        lockedCG,
                        title: String(format: "PRE-STITCH SEAM F%d↔F%d  ·  GRAPH-OPTIMIZED ALIGNMENT LOCKED", seam.tileA, seam.tileB),
                        subtitle: String(format: "ΔX +0.0 px   ΔY +0.0 px   ·   Live ZNCC r = %.3f   ·   IRLS residual %.2f px", mLock.zncc, seam.residualPx),
                        accentGreen: true,
                        to: preDir.appendingPathComponent(String(format: "frame_%03d.png", frame))
                    )
                }
            }
            for cIdx in 0...14 {
                let frac = 0.08 + 0.84 * Double(cIdx) / 14.0
                if let cg = PreStitchSeamLoader.renderPreview(pair: pair, stepX: seam.solvedStepX, stepY: seam.solvedStepY, mode: .curtain, curtain: frac, highlightOverlap: true, blendWidthPx: ov.blendWidthPx, maxEdge: 800) {
                    frame += 1
                    saveAnnotatedCGImage(
                        cg,
                        title: String(format: "PRE-STITCH SEAM F%d↔F%d  ·  SPLIT CURTAIN ACROSS OVERLAP CORRIDOR", seam.tileA, seam.tileB),
                        subtitle: String(format: "Curtain %d%%   ·   ◀ F%d ┃ F%d ▶   ·   ZNCC r = %.3f", Int((frac * 100).rounded()), seam.tileA, seam.tileB, mLock.zncc),
                        accentGreen: true,
                        to: preDir.appendingPathComponent(String(format: "frame_%03d.png", frame))
                    )
                }
            }
            print("Rendered \(frame) Pre-Stitch Alignment frames to \(preDir.path)")
        }
        return 0
    }

    private static func executeSuite(delegate: AppDelegate, outDir: URL) async -> Int32 {
        let fm = FileManager.default
        try? fm.createDirectory(at: outDir, withIntermediateDirectories: true)

        let home = FileManager.default.homeDirectoryForCurrentUser
        let base = home.appendingPathComponent("Projekte lokal/dips/Test_SAS_2/20251201_Dragonfly_test/reimage_PFAfixed_IF_m6A_C23_RNaseActrl_20251105")
        let scratch = home.appendingPathComponent("Library/Application Support/orca/chat-scratch/55a89ae9f6f70bc462b1a5746d924ff2")

        let imgAZStack = scratch.appendingPathComponent("f7-zstack-imagej/_TIF_Stack/_uncorrected/_multichannel/_UNCORRECTED_STACK_F7.tif")
        let imgBRGB = base.appendingPathComponent("_TIF_MaxProj/report/composite/reimage_PFAfixed_IF_m6A_C23_RNaseActrl_2025-12-01_13.39.11_F7_corrected_composite.tif")
        let f7IMS = base.appendingPathComponent("reimage_PFAfixed_IF_m6A_C23_RNaseActrl_2025-12-01_13.39.11_F7.ims")
        let dipsLayout2 = base.appendingPathComponent("_TIF_MaxProj 2/_405/_corrected/405nm_MAX_corr_reimage_PFAfixed_IF_m6A_C23_RNaseActrl_2025-12-01_13.39.11_F7.tif")

        var passed = 0
        var failures: [String] = []

        func check(_ name: String, _ cond: Bool, _ detail: String = "") throws {
            if !cond {
                throw Failure(description: "[\(name)] failed\(detail.isEmpty ? "" : ": \(detail)")")
            }
            passed += 1
            print("  PASS  \(name)\(detail.isEmpty ? "" : " — \(detail)")")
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

        do {
            print("=== Fieldglass Live GUI + Metal Self-Test Suite ===")
            let rssStart = currentRSSMB()
            print(String(format: "  INFO  Baseline RSS: %.1f MB", rssStart))

            // ------------------------------------------------------------------
            // TEST 1: Open Image A (31-slice DIPS ImageJ Z-stack) via Finder open path
            // ------------------------------------------------------------------
            try check("fixture-imageA-exists", fm.fileExists(atPath: imgAZStack.path))
            delegate.application(NSApp, open: [imgAZStack])
            let loadedA = await waitUntil { !delegate.model.isLoading && delegate.model.bundle != nil }
            try check("T1-open-imageA", loadedA, delegate.model.bundle?.title ?? "nil")
            guard let win = delegate.mainWindow else { throw Failure(description: "mainWindow is nil") }
            // Prevent live mouse/trackpad scroll on the desktop from disturbing deterministic zoom/pan assertions!
            win.ignoresMouseEvents = true
            await pump(250)
            delegate.model.canvas?.reportViewportNow()
            await pump(150)

            try check("T1-imageA-zstack-dims", delegate.model.bundle?.stackDimensions?.sizeZ == 31,
                      "sizeZ=\(delegate.model.bundle?.stackDimensions?.sizeZ ?? -1)")
            try check("T1-imageA-calibration", delegate.model.bundle?.hasValidCalibration == true,
                      String(format: "%.4f µm/px", delegate.model.bundle?.physicalSizeXUm ?? 0))
            try check("T1-imageA-gpu-textures-live", delegate.model.canvas?.hasLiveTextures == true || renderAndCheck(delegate.model))

            let metalA = delegate.model.canvas?.snapshotOffscreenMetalCGImage()
            try check("T1-imageA-metal-render", metalA != nil)
            let sigA = pixelSignature(metalA!)
            try check("T1-imageA-nonblack", sigA.nonBackground > 5000, "litPx=\(sigA.nonBackground)")
            saveWindowSnapshot(win: win, model: delegate.model, to: outDir.appendingPathComponent("01_image_a_zstack.png"))
            let rssA = currentRSSMB()
            print(String(format: "  INFO  RSS with Image A open: %.1f MB (sigA=%llu)", rssA, sigA.hash))

            // ------------------------------------------------------------------
            // TEST 2: Close window (exact Cmd+W / red close button path) -> verify buffer purge!
            // ------------------------------------------------------------------
            win.performClose(nil)
            await pump(250)
            try check("T2-window-closed", !win.isVisible, "isVisible=\(win.isVisible)")
            try check("T2-bundle-purged", delegate.model.bundle == nil, "bundle must be nil after close")
            try check("T2-gpu-textures-purged", delegate.model.canvas?.hasLiveTextures != true, "GPU textures must be purged")
            try check("T2-title-reset", win.title == "Fieldglass", "title=\(win.title)")
            let rssAfterClose = currentRSSMB()
            print(String(format: "  INFO  RSS after window close: %.1f MB (delta %.1f MB)", rssAfterClose, rssAfterClose - rssA))

            // ------------------------------------------------------------------
            // TEST 3: Open Image B right after close -> verify ZERO Image A flash & fresh Metal buffer!
            // ------------------------------------------------------------------
            try check("fixture-imageB-exists", fm.fileExists(atPath: imgBRGB.path))
            delegate.application(NSApp, open: [imgBRGB])
            // Immediately after triggering open (before async decode finishes), bundle MUST NOT be Image A!
            try check("T3-zero-stale-flash-before-decode",
                      delegate.model.bundle == nil || delegate.model.bundle?.title == imgBRGB.lastPathComponent,
                      "immediate bundle=\(delegate.model.bundle?.title ?? "nil")")
            let loadedB = await waitUntil { !delegate.model.isLoading && delegate.model.bundle != nil }
            try check("T3-open-imageB", loadedB, delegate.model.bundle?.title ?? "nil")
            await pump(250)
            delegate.model.canvas?.reportViewportNow()
            await pump(150)

            try check("T3-imageB-is-standardRGB", delegate.model.bundle?.isStandardRGB == true)
            let metalB = delegate.model.canvas?.snapshotOffscreenMetalCGImage()
            try check("T3-imageB-metal-render", metalB != nil)
            let sigB = pixelSignature(metalB!)
            try check("T3-imageB-buffer-changed-completely", sigB.hash != sigA.hash && sigB.nonBackground > 5000,
                      "sigA=\(sigA.hash) vs sigB=\(sigB.hash), litPx=\(sigB.nonBackground)")
            saveWindowSnapshot(win: win, model: delegate.model, to: outDir.appendingPathComponent("02_image_b_after_close.png"))

            // ------------------------------------------------------------------
            // TEST 4: Native 266 MB F7.ims -> Z-scrub, MIP, Split Grid, Ruler + Line Profile, 1600% Pixel Grid
            // ------------------------------------------------------------------
            try check("fixture-f7ims-exists", fm.fileExists(atPath: f7IMS.path))
            delegate.application(NSApp, open: [f7IMS])
            let loadedIMS = await waitUntil { !delegate.model.isLoading && delegate.model.bundle != nil }
            try check("T4-open-f7-ims", loadedIMS, delegate.model.bundle?.title ?? "nil")
            await pump(200)
            delegate.model.canvas?.reportViewportNow()
            await pump(150)

            try check("T4-ims-format-badge", delegate.model.bundle?.fileFormat == "IMS",
                      "format=\(delegate.model.bundle?.fileFormat ?? "nil")")
            try check("T4-ims-logical-z31-not-32", delegate.model.bundle?.stackDimensions?.sizeZ == 31,
                      "sizeZ=\(delegate.model.bundle?.stackDimensions?.sizeZ ?? -1)")
            try check("T4-ims-3-channels", delegate.model.bundle?.channels.count == 3,
                      delegate.model.bundle?.channels.map(\.label).joined(separator: ", ") ?? "")
            try check("T4-ims-calibration", delegate.model.bundle?.hasValidCalibration == true,
                      String(format: "%.4f µm/px", delegate.model.bundle?.physicalSizeXUm ?? 0))

            // Z-scrub +2 slices
            let z0 = delegate.model.displayZ
            delegate.model.stepZ(2)
            let zMoved = await waitUntil { !delegate.model.isSliceLoading && delegate.model.bundle?.stackDimensions?.currentZ == z0 + 2 }
            try check("T4-ims-z-scrub", zMoved, "z \(z0 + 1) -> \(delegate.model.displayZ + 1)")

            // Toggle MIP
            delegate.model.toggleMIP()
            let mipReady = await waitUntil { !delegate.model.isMIPComputing && delegate.model.isMIP }
            try check("T4-ims-mip", mipReady, "MIP of \(delegate.model.bundle?.stackDimensions?.sizeZ ?? 0)")
            await pump(200)
            saveWindowSnapshot(win: win, model: delegate.model, to: outDir.appendingPathComponent("03_f7_ims_mip_scalebar.png"))

            // 2x2 Split-Channel Grid (G)
            delegate.model.toggleSplitGrid()
            await pump(200)
            try check("T4-split-grid-active", delegate.model.splitGrid && delegate.model.renderTiles.count == 4,
                      "tiles=\(delegate.model.renderTiles.count)")
            let metalGrid = delegate.model.canvas?.snapshotOffscreenMetalCGImage()
            try check("T4-split-grid-metal-render", metalGrid != nil)
            saveWindowSnapshot(win: win, model: delegate.model, to: outDir.appendingPathComponent("04_f7_ims_split_grid.png"))
            delegate.model.toggleSplitGrid()
            await pump(120)

            // Distance Ruler + Bresenham Multi-Channel Line Intensity Profile (R)
            delegate.model.toggleRulerMode()
            try check("T4-ruler-mode-on", delegate.model.rulerMode)
            let pStart = delegate.model.viewPoint(fromImage: CGPoint(x: 340.5, y: 340.5))
            let pEnd = delegate.model.viewPoint(fromImage: CGPoint(x: 680.5, y: 520.5))
            let bs = delegate.model.backingScale
            delegate.model.rulerBegin(device: CGPoint(x: pStart.x * bs, y: pStart.y * bs))
            delegate.model.rulerDrag(device: CGPoint(x: pEnd.x * bs, y: pEnd.y * bs))
            await pump(200)
            let m = delegate.model.rulerMeasurement
            let prof = delegate.model.lineProfile
            try check("T4-ruler-calibrated-um", (m?.um ?? 0) > 30 && (m?.um ?? 0) < 60,
                      String(format: "%.2f µm (%.1f px)", m?.um ?? 0, m?.px ?? 0))
            try check("T4-line-profile-samples", (prof?.points.count ?? 0) > 300 && (prof?.values.count ?? 0) == 3,
                      "pts=\(prof?.points.count ?? 0), series=\(prof?.values.count ?? 0)")
            saveWindowSnapshot(win: win, model: delegate.model, to: outDir.appendingPathComponent("05_f7_ims_ruler_profile.png"))
            delegate.model.escapeAction()
            delegate.model.escapeAction()
            try check("T4-ruler-cleared-by-esc", delegate.model.ruler == nil && !delegate.model.rulerMode)

            // Pixel-Perfect 1600% zoom + Pixel Grid
            delegate.model.actualSize()
            for _ in 0..<4 { delegate.model.zoomStep(in: true) } // 100 -> 200 -> 400 -> 800 -> 1600%
            await pump(180)
            try check("T4-zoom-1600-ladder", abs(delegate.model.scale - 16.0) < 0.01, "scale=\(delegate.model.scale)")
            saveWindowSnapshot(win: win, model: delegate.model, to: outDir.appendingPathComponent("06_f7_ims_zoom1600_grid.png"))
            delegate.model.fit()
            await pump(120)

            // ------------------------------------------------------------------
            // TEST 5: DIPS Layout 2 (_TIF_MaxProj 2/_405/_corrected) -> Masks + Stages + Race test
            // ------------------------------------------------------------------
            try check("fixture-dips2-exists", fm.fileExists(atPath: dipsLayout2.path))
            delegate.application(NSApp, open: [dipsLayout2])
            let loadedDips = await waitUntil { !delegate.model.isLoading && !delegate.model.isEnrichingDIPS && delegate.model.bundle != nil }
            try check("T5-open-dips-layout2", loadedDips)
            let siblingsReady = await waitUntil(timeoutSec: 5.0) { delegate.model.siblingChannelURLs.count == 3 }
            try check("T5-siblings-wavelength-first", siblingsReady, "siblings=\(delegate.model.siblingChannelURLs.count)")
            try check("T5-masks-discovered", delegate.model.bundle?.hasMaskOverlay == true && delegate.model.bundle?.maskCellCount == 7,
                      "cells=\(delegate.model.bundle?.maskCellCount ?? 0)")
            try check("T5-stages-discovered", (delegate.model.bundle?.dipsStages.count ?? 0) >= 2,
                      delegate.model.bundle?.dipsStages.map(\.displayName).joined(separator: " | ") ?? "")
            await pump(180)
            saveWindowSnapshot(win: win, model: delegate.model, to: outDir.appendingPathComponent("07_dips_masks_stages.png"))

            // Rapid stage switch & verify isStageLoading settles to false (never locks up!)
            if let denoised = delegate.model.bundle?.dipsStages.first(where: { !$0.isCurrent }) {
                delegate.model.switchStage(to: denoised)
                let stageDone = await waitUntil { !delegate.model.isStageLoading }
                try check("T5-stage-switch-no-lockup", stageDone && !delegate.model.isStageLoading,
                          "stage=\(delegate.model.currentStage?.displayName ?? "?")")
            }

            // ------------------------------------------------------------------
            // TEST 8: GPU Split-Curtain Stage Wipe (W) & Signed Residual Difference (D)
            // ------------------------------------------------------------------
            delegate.model.toggleCompare(.wipe)
            let wipeReady = await waitUntil { !delegate.model.isCompareLoading && delegate.model.activeCompare == .wipe }
            try check("T8-stage-wipe-ready", wipeReady, "labels=\(delegate.model.compareLabels)")
            delegate.model.setWipe(fraction: 0.52)
            await pump(180)
            saveWindowSnapshot(win: win, model: delegate.model, to: outDir.appendingPathComponent("10_dips_stage_wipe.png"))

            delegate.model.toggleCompare(.difference)
            let diffReady = await waitUntil { !delegate.model.isCompareLoading && delegate.model.activeCompare == .difference }
            try check("T8-stage-residual-ready", diffReady, "gain=\(delegate.model.diffGain)x")
            await pump(180)
            saveWindowSnapshot(win: win, model: delegate.model, to: outDir.appendingPathComponent("11_dips_stage_residual.png"))
            delegate.model.setCompare(.off)

            // ------------------------------------------------------------------
            // TEST 9: Interactive Cell Inspector + GPU Halo + DIPS Stats CSV (verify_tiled F7)
            // ------------------------------------------------------------------
            let verifyF7 = home.appendingPathComponent("Projekte lokal/dips/verify_tiled/_TIF_MaxProj/_denoised/_405/405nm_MAX_reimage_PFAfixed_IF_m6A_C23_RNaseActrl_2025-12-01_13.39.11_F7_denoised.tif")
            if fm.fileExists(atPath: verifyF7.path) {
                delegate.application(NSApp, open: [verifyF7])
                let loadedVerify = await waitUntil { !delegate.model.isLoading && !delegate.model.isEnrichingDIPS && delegate.model.bundle != nil }
                try check("T9-open-verify-f7", loadedVerify)
                await pump(200)
                delegate.model.canvas?.reportViewportNow()
                await pump(120)
                try check("T9-dips-overview-present", delegate.model.bundle?.dipsOverview != nil,
                          "steps=\(delegate.model.bundle?.dipsOverview?.steps.filter(\.isPresent).map(\.step.label).joined(separator: ",") ?? "nil")")
                try check("T9-cell-stats-csv-loaded", (delegate.model.bundle?.cellTable?.cellCount ?? 0) > 0,
                          "cells=\(delegate.model.bundle?.cellTable?.cellCount ?? 0)")
                if let firstCell = delegate.model.bundle?.cellTable?.orderedCellIDs.first {
                    delegate.model.selectAndCenter(cell: firstCell)
                    await pump(180)
                    try check("T9-cell-selected-and-inspected", delegate.model.selectedCellID == firstCell && delegate.model.selectedCellStats != nil,
                              "cell=#\(firstCell), profile=\(delegate.model.selectedCellStats?.signalProfile ?? "—")")
                    saveWindowSnapshot(win: win, model: delegate.model, to: outDir.appendingPathComponent("12_dips_cell_inspector.png"))
                }
            }

            // ------------------------------------------------------------------
            // TEST 10: Stitching Seam QC Overlay (S) + Worst-Seam Jump (Test_SAS 3x3 mosaic)
            // ------------------------------------------------------------------
            let stitchedMosaic = home.appendingPathComponent("Projekte lokal/dips/Test_SAS/_TIF_MaxProj/_stitched/NIH3T3_HybRISS_satRepeats_2023-07-13_13.58.32/NIH3T3_HybRISS_satRepeats_2023-07-13_13.58.32_Fused_multichannel.tif")
            if fm.fileExists(atPath: stitchedMosaic.path) {
                delegate.application(NSApp, open: [stitchedMosaic])
                let loadedMosaic = await waitUntil { !delegate.model.isLoading && !delegate.model.isEnrichingDIPS && delegate.model.bundle != nil }
                try check("T10-open-stitched-mosaic", loadedMosaic)
                await pump(200)
                delegate.model.canvas?.reportViewportNow()
                await pump(120)
                try check("T10-stitch-overlay-parsed", (delegate.model.bundle?.stitchOverlay?.seams.count ?? 0) == 12,
                          "seams=\(delegate.model.bundle?.stitchOverlay?.seams.count ?? 0)")
                delegate.model.toggleSeams()
                await pump(160)
                try check("T10-stitch-seams-visible", delegate.model.showStitchSeams)
                saveWindowSnapshot(win: win, model: delegate.model, to: outDir.appendingPathComponent("13_dips_stitch_seams.png"))

                delegate.model.jumpToWorstSeam()
                await pump(160)
                try check("T10-worst-seam-zoom", abs(delegate.model.scale - 2.0) < 0.05, "scale=\(delegate.model.scale)")
                saveWindowSnapshot(win: win, model: delegate.model, to: outDir.appendingPathComponent("14_dips_worst_seam_zoom.png"))

                // Extreme zoom with Seams ON (800% -> 1600% -> 3200%): verify canvas layout stays strictly bounded!
                let canvasFrameBefore = delegate.model.canvas?.frame ?? .zero
                for _ in 0..<4 { delegate.model.zoomStep(in: true) } // 200 -> 400 -> 800 -> 1600 -> 3200%
                await pump(200)
                let canvasFrameAfter = delegate.model.canvas?.frame ?? .zero
                try check("T10-seams-zoom3200-no-layout-break",
                          abs(delegate.model.scale - 32.0) < 0.05
                          && abs(canvasFrameAfter.width - canvasFrameBefore.width) < 2
                          && abs(canvasFrameAfter.height - canvasFrameBefore.height) < 2,
                          "scale=\(delegate.model.scale), frameBefore=\(canvasFrameBefore.size), frameAfter=\(canvasFrameAfter.size)")
                saveWindowSnapshot(win: win, model: delegate.model, to: outDir.appendingPathComponent("14b_dips_seams_zoom3200.png"))
                delegate.model.fit()
                await pump(100)
                delegate.model.toggleSeams()

                // Verify clicking a GREEN Stats dot inspects population stats instead of opening the Runner!
                if let statsStep = delegate.model.bundle?.dipsOverview?.steps.first(where: { $0.step == .stats && $0.isPresent }) {
                    delegate.model.showRunnerSheet = false
                    delegate.model.showPopulationPopover = false
                    delegate.model.activate(step: statsStep)
                    try check("T10-green-stats-dot-never-opens-runner",
                              !delegate.model.showRunnerSheet && delegate.model.showPopulationPopover,
                              "runner=\(delegate.model.showRunnerSheet), pop=\(delegate.model.showPopulationPopover)")
                    delegate.model.showPopulationPopover = false
                }

                // ------------------------------------------------------------------
                // TEST 12: Stitch Graph Optimization & Interactive Pre-Stitch Seam Inspector
                // ------------------------------------------------------------------
                if let ov = delegate.model.bundle?.stitchOverlay {
                    try check("T12-stitch-graph-tiles-and-prestitch", ov.tiles.count == 9 && ov.hasPreStitchTiles && ov.meanResidualPx < 2.0,
                              "tiles=\(ov.tiles.count), preStitch=\(ov.hasPreStitchTiles), meanResid=\(String(format: "%.2f", ov.meanResidualPx))px")
                    delegate.model.openStitchInspector(seam: ov.seams.first { $0.orientation == "vertical" && $0.tileA == 2 && $0.tileB == 3 } ?? ov.worstResidualSeam)
                    await pump(350)
                    await renderSwiftUISheetSnapshot(StitchInspectorView(model: delegate.model), size: CGSize(width: 1120, height: 740), waitMs: 700,
                                                     to: outDir.appendingPathComponent("15_dips_stitch_graph_prestitch.png"))
                    delegate.model.showStitchInspector = false
                }
                if delegate.model.canInspectProcessCorrection {
                    await renderSwiftUISheetSnapshot(
                        ProcessInspectorView(model: delegate.model, initialVectorMode: .stitching),
                        size: CGSize(width: 1120, height: 740),
                        waitMs: 4200,
                        to: outDir.appendingPathComponent("21_process_inspector_final_stitch.png")
                    )
                    await renderSwiftUISheetSnapshot(
                        ProcessInspectorView(model: delegate.model, initialVectorMode: .chromatic),
                        size: CGSize(width: 1120, height: 740),
                        waitMs: 1200,
                        to: outDir.appendingPathComponent("21b_process_inspector_final_stitch_ca.png")
                    )
                    try check("T12-process-inspector-final-stitch-snapshot",
                              FileManager.default.fileExists(atPath: outDir.appendingPathComponent("21_process_inspector_final_stitch.png").path)
                              && FileManager.default.fileExists(atPath: outDir.appendingPathComponent("21b_process_inspector_final_stitch_ca.png").path))
                }
                // Verify clean dark-glass seam pills + zoom still working with seams enabled on real 3×3 stitched mosaic
                delegate.model.toggleSeams()
                if !delegate.model.showStitchSeams { delegate.model.toggleSeams() }
                let scaleBeforeSeamZoom = delegate.model.scale
                delegate.model.zoomStep(in: true)
                await pump(100)
                try check("T12-seam-overlay-zoom-works", delegate.model.scale > scaleBeforeSeamZoom,
                          "before=\(scaleBeforeSeamZoom) after=\(delegate.model.scale)")
                saveWindowSnapshot(win: win, model: delegate.model, to: outDir.appendingPathComponent("22_clean_seam_labels_zoomed.png"))
                delegate.model.toggleSeams()
                delegate.model.fit()
                await pump(80)
            }

            // ------------------------------------------------------------------
            // TEST 13: Pre-Stitch Raw .ims Multi-Tile Stage Grid (9 raw .ims tiles!)
            // ------------------------------------------------------------------
            let rawIMSTiles = IMSTileGridLoader.discoverStitchableTiles(
                from: (try? fm.contentsOfDirectory(at: f7IMS.deletingLastPathComponent(), includingPropertiesForKeys: nil)) ?? []
            )
            if rawIMSTiles.count >= 9 {
                delegate.model.openIMSTileGrid(urls: rawIMSTiles)
                await renderSwiftUISheetSnapshot(IMSTileGridView(model: delegate.model, urls: rawIMSTiles), size: CGSize(width: 1060, height: 740), waitMs: 1600,
                                                 to: outDir.appendingPathComponent("16_ims_pre_stitch_grid.png"))
                try check("T13-ims-pre-stitch-grid", delegate.model.showIMSTileGrid && rawIMSTiles.count == 9, "tiles=\(rawIMSTiles.count)")
                delegate.model.showIMSTileGrid = false
            }

            // ------------------------------------------------------------------
            // TEST 14: Spotiflow Subpixel Spot Overlay & Investigator (real Spotiflow MPS demo)
            // ------------------------------------------------------------------
            let spotDemoDir = home.appendingPathComponent("Library/Application Support/orca/chat-scratch/55a89ae9f6f70bc462b1a5746d924ff2/spotiflow-demo")
            let spotDemoFiles = ((try? fm.contentsOfDirectory(at: spotDemoDir, includingPropertiesForKeys: nil)) ?? [])
                .filter { $0.pathExtension.lowercased() == "tif" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
            if spotDemoFiles.count == 3 {
                delegate.application(NSApp, open: spotDemoFiles)
                let loadedSpot = await waitUntil { !delegate.model.isLoading && !delegate.model.isEnrichingDIPS && delegate.model.bundle != nil }
                try check("T14-open-spotiflow-demo", loadedSpot)
                await pump(220)
                delegate.model.canvas?.reportViewportNow()
                await pump(160)
                let sf = delegate.model.effectiveSpotiflow
                try check("T14-spotiflow-auto-discovered", (sf?.totalCount ?? 0) > 100 && delegate.model.showSpotiflowOverlay,
                          "spots=\(sf?.totalCount ?? 0), channels=\(sf?.channels.count ?? 0), inCells=\(sf?.totalSpotsPerCell.values.reduce(0, +) ?? 0)")
                delegate.model.spotProbThreshold = 0.65
                await pump(160)
                saveWindowSnapshot(win: win, model: delegate.model, to: outDir.appendingPathComponent("17_spotiflow_overlay.png"))
                await renderSwiftUISheetSnapshot(SpotiflowInvestigatorView(model: delegate.model), size: CGSize(width: 1120, height: 740), waitMs: 800,
                                                 to: outDir.appendingPathComponent("18_spotiflow_investigator.png"))
            }

            // ------------------------------------------------------------------
            // TEST 15: Bulletproof Fiji Macro Generation (dedup, .ims series_1, Merge Channels)
            // ------------------------------------------------------------------
            let imsReq = FijiOpenRequest(urls: [f7IMS, f7IMS, f7IMS], title: "F7.ims",
                                         channels: [.init(black: 100, white: 5000, lutName: "Blue", mergeSlot: 3, isVisible: true)],
                                         physicalSizeXUm: 0.1206, currentZOneBased: 16)
            let imsMacro = FijiBridge.buildMacro(for: imsReq)
            try check("T15-fiji-ims-dedup-bioformats", imsReq.urls.count == 1 && imsMacro.contains("Bio-Formats Importer") && imsMacro.contains("series_1") && imsMacro.contains("Stack.setSlice(16)"))
            let multiReq = FijiOpenRequest(urls: spotDemoFiles, title: "3ch",
                                           channels: [
                                               .init(black: 100, white: 4000, lutName: "Blue", mergeSlot: 3, isVisible: true),
                                               .init(black: 200, white: 6000, lutName: "Green", mergeSlot: 2, isVisible: true),
                                               .init(black: 300, white: 8000, lutName: "Magenta", mergeSlot: 6, isVisible: true),
                                           ], physicalSizeXUm: 0.1206)
            if spotDemoFiles.count == 3 {
                let multiMacro = FijiBridge.buildMacro(for: multiReq)
                try check("T15-fiji-multifile-merge", multiMacro.contains("Merge Channels...") && multiMacro.contains("c3=") && multiMacro.contains("c2=") && multiMacro.contains("c6="))
            }

            // ------------------------------------------------------------------
            // TEST 11: DIPS Runner Executable Discovery & Smart Multi-Run Spotiflow Batch UI
            // ------------------------------------------------------------------
            delegate.model.openRunner(.stats)
            await pump(100)
            try check("T11-dips-runner-executable", delegate.model.runner.executable != nil,
                      delegate.model.runner.executable?.path ?? "nil")
            try check("T11-dips-runner-preview", delegate.model.runner.commandPreview.contains("stats"),
                      delegate.model.runner.commandPreview)
            delegate.model.openRunner(.spots)
            delegate.model.runner.applyCompareModelsPreset(for: delegate.model.bundle)
            await pump(120)
            try check("T11-spotiflow-python-found", delegate.model.runner.spotiflowPython != nil,
                      delegate.model.runner.spotiflowPython?.path ?? "nil")
            try check("T11-spotiflow-3model-preset", delegate.model.runner.enabledSpotiflowCount == 3,
                      "runs=\(delegate.model.runner.enabledSpotiflowCount)")
            await renderSwiftUISheetSnapshot(
                DIPSRunnerSheet(model: delegate.model),
                size: CGSize(width: 760, height: 620),
                waitMs: 180,
                to: outDir.appendingPathComponent("19_dips_runner_spotiflow_batch.png")
            )
            delegate.model.showRunnerSheet = false

            // ------------------------------------------------------------------
            // TEST 12: Fixed HiLo Clipping View + Dual Histograms + Fiji Smart Brightness (⇧A)
            // ------------------------------------------------------------------
            if let beforeClipImg = delegate.model.canvas?.snapshotOffscreenMetalCGImage() {
                let sigBeforeClip = pixelSignature(beforeClipImg)
                delegate.model.toggleClipOverlay()
                await pump(120)
                if let afterClipImg = delegate.model.canvas?.snapshotOffscreenMetalCGImage() {
                    let sigAfterClip = pixelSignature(afterClipImg)
                    try check("T12-clip-hilo-visibly-renders-at-fit-zoom",
                              sigAfterClip.hash != sigBeforeClip.hash && delegate.model.showClipOverlay,
                              "before=\(sigBeforeClip.hash) after=\(sigAfterClip.hash)")
                }
                saveWindowSnapshot(win: win, model: delegate.model, to: outDir.appendingPathComponent("20_clip_hilo_and_histograms.png"))
                delegate.model.toggleClipOverlay()
                await pump(80)
            }
            // Clean ON ↔ OFF Smart Brightness toggle + Full Range toggle (⇧F) + preset deactivation!
            let bBeforeSmart = delegate.model.bundle?.channels.first?.display.blackPoint ?? 0
            delegate.model.smartBrightnessAll()
            let lvlOn = delegate.model.smartAutoLevelAll
            let bSmart = delegate.model.bundle?.channels.first?.display.blackPoint ?? 0
            let wSmart = delegate.model.bundle?.channels.first?.display.whitePoint ?? 0
            delegate.model.smartBrightnessAll() // second click MUST turn Smart OFF and restore prior window!
            let lvlOff = delegate.model.smartAutoLevelAll
            let bRestored = delegate.model.bundle?.channels.first?.display.blackPoint ?? 0
            try check("T12-smart-brightness-toggle-on-off",
                      lvlOn == 1 && lvlOff == 0 && bSmart >= bBeforeSmart && wSmart > bSmart && bRestored == bBeforeSmart,
                      "on=\(lvlOn) off=\(lvlOff) b0=\(bBeforeSmart) bSmart=\(bSmart) bRestored=\(bRestored)")

            // Per-channel Smart turns OFF cleanly when switching to 1-99%, Log, Full, or setGamma!
            delegate.model.smartBrightness(channel: 0)
            try check("T12-per-channel-smart-on", delegate.model.smartAutoLevel(channel: 0) == 1)
            delegate.model.applyPreset(.p1to99, channel: 0)
            try check("T12-per-channel-smart-clears-on-preset", delegate.model.smartAutoLevel(channel: 0) == 0)

            // Global Full Range toggle (⇧F) turns ON and OFF cleanly!
            delegate.model.toggleFullWindowAll()
            try check("T12-full-toggle-on", delegate.model.isFullWindowAll)
            delegate.model.toggleFullWindowAll()
            try check("T12-full-toggle-off", !delegate.model.isFullWindowAll)
            delegate.model.autoWindowAll()
            try check("T12-smart-resets-on-auto", delegate.model.smartAutoLevelAll == 0 && delegate.model.isAutoWindowAll)

            // Channel Solo restores prior visibility mask cleanly!
            delegate.model.toggleVisibility(0) // hide channel 0 intentionally
            delegate.model.solo(1)             // solo channel 1
            let soloed1 = delegate.model.isSoloed(1)
            delegate.model.solo(1)             // un-solo channel 1 -> channel 0 MUST stay hidden!
            let ch0StillHidden = delegate.model.bundle?.channels[0].display.isVisible == false
            delegate.model.toggleVisibility(0) // restore all visible
            try check("T12-solo-restores-prior-visibility", soloed1 && ch0StillHidden)

            // Ruler click-two-points + Line Width (5 px) + 2D Straightened Profile Strip!
            delegate.model.toggleRulerMode()
            let vpSize = delegate.model.viewportPixelSize
            let p1 = CGPoint(x: vpSize.width * 0.30, y: vpSize.height * 0.40)
            let p2 = CGPoint(x: vpSize.width * 0.70, y: vpSize.height * 0.58)
            delegate.model.rulerPressDown(device: p1)
            delegate.model.rulerReleaseUp(device: p1) // single click -> enters click-second-point mode!
            let awaiting2 = delegate.model.rulerAwaitingSecondClick
            delegate.model.rulerHoverMove(device: p2)
            delegate.model.rulerPressDown(device: p2) // second click commits line!
            delegate.model.rulerLineWidthPx = 5
            delegate.model.rulerProfileMode = .both
            await pump(160)
            let prof2D = delegate.model.lineProfile
            try check("T12-ruler-two-click-and-2d-strip",
                      awaiting2 && !delegate.model.rulerAwaitingSecondClick && (prof2D?.widthPx == 5) && ((prof2D?.stripValues.first?.count ?? 0) == (prof2D?.points.count ?? 0) * 5),
                      "awaiting2=\(awaiting2), width=\(prof2D?.widthPx ?? 0), pts=\(prof2D?.points.count ?? 0)")
            saveWindowSnapshot(win: win, model: delegate.model, to: outDir.appendingPathComponent("24_ruler_2d_profile_width.png"))
            delegate.model.clearRuler()
            delegate.model.toggleRulerMode()

            // Grid View with Per-Channel Spotiflow Spots & Panned Borders (zero bleed!)
            // Also verify Spotiflow channel Sync with image channel visibility!
            if delegate.model.effectiveSpotiflow != nil {
                delegate.model.showSpotiflowOverlay = true
                let allVisCount = delegate.model.filteredSpotiflowSpots().count
                // Solo channel 1 (488 nm) -> with Sync ON by default, filtered spots MUST drop to only channel 1's spots!
                delegate.model.solo(1)
                let soloVisCount = delegate.model.filteredSpotiflowSpots().count
                let gridSingleCount = delegate.model.filteredSpotiflowSpots(ignoringImageSync: true).count
                try check("T12-spotiflow-sync-and-grid-per-channel",
                          delegate.model.spotSyncWithImageChannels && soloVisCount < allVisCount && gridSingleCount == allVisCount,
                          "all=\(allVisCount) solo=\(soloVisCount) gridSingle=\(gridSingleCount)")
                delegate.model.solo(1) // un-solo

                delegate.model.toggleSplitGrid()
                delegate.model.zoomStep(in: true)
                delegate.model.pan(deviceDelta: CGPoint(x: 90, y: 65))
                await pump(200)
                saveWindowSnapshot(win: win, model: delegate.model, to: outDir.appendingPathComponent("25_grid_spotiflow_per_channel.png"))
                delegate.model.toggleSplitGrid()
                delegate.model.fit()
                await pump(120)
            }

            // ------------------------------------------------------------------
            // TEST 13: Unified Canvas Crop/ROI Box + Separated Spot Controls + Real Resizable Subwindows & ⌘Q + Per-Channel p + 3D Cutout Smart!
            // ------------------------------------------------------------------
            // Verify per-channel Spotiflow probability threshold controls work cleanly and reset cleanly
            if let sf = delegate.model.effectiveSpotiflow, sf.channels.count >= 2 {
                let beforeAll = delegate.model.filteredSpotiflowSpots().count
                delegate.model.setSpotChannelThreshold(0.95, for: sf.channels[0].label)
                let afterStrictCh0 = delegate.model.filteredSpotiflowSpots().count
                try check("T13-per-channel-spot-threshold-filters",
                          delegate.model.hasCustomPerChannelSpotThresholds && afterStrictCh0 <= beforeAll,
                          "before=\(beforeAll), after=\(afterStrictCh0)")
                delegate.model.resetSpotChannelThresholds()
                try check("T13-per-channel-spot-threshold-reset",
                          !delegate.model.hasCustomPerChannelSpotThresholds && delegate.model.filteredSpotiflowSpots().count == beforeAll)
            }

            // Draw a Canvas ROI box and capture the live separated Spotiflow sidebar card + top Spotiflow bar + bottom ROI Action Ribbon!
            delegate.model.spotROIRect = CGRect(x: 320, y: 280, width: 320, height: 280)
            await pump(140)
            saveWindowSnapshot(win: win, model: delegate.model, to: outDir.appendingPathComponent("26c_canvas_roi_action_ribbon.png"))

            // Snapshot Spotiflow Investigator scoped strictly to that drawn ROI box at BOTH default 1260×820 AND compact 1000×680!
            if delegate.model.effectiveSpotiflow != nil {
                delegate.model.spotInvestigationScope = .region(minX: 320, minY: 280, maxX: 640, maxY: 560)
                await renderSwiftUISheetSnapshot(
                    SpotiflowInvestigatorView(model: delegate.model),
                    size: CGSize(width: 1260, height: 820),
                    waitMs: 900,
                    to: outDir.appendingPathComponent("26d_spotiflow_investigator_roi_crop.png")
                )
                await renderSwiftUISheetSnapshot(
                    SpotiflowInvestigatorView(model: delegate.model),
                    size: CGSize(width: 1000, height: 680),
                    waitMs: 900,
                    to: outDir.appendingPathComponent("26e_spotiflow_investigator_compact_1000.png")
                )
                try check("T13-spotiflow-investigator-compact-1000-snapshot",
                          FileManager.default.fileExists(atPath: outDir.appendingPathComponent("26e_spotiflow_investigator_compact_1000.png").path))
            }

            // Verify real native resizable subwindows (WorkbenchWindowManager):
            // Multiple subwindows open simultaneously, zero modal sheet locking, ⌘Q terminates cleanly!
            delegate.model.windowManager = delegate.workbenchWindows
            delegate.model.presentSheet(.spotiflowInvestigator)
            delegate.model.presentSheet(.exportStudio(.custom))
            await pump(220)
            let sfWin = delegate.workbenchWindows.window(for: .spotiflowInvestigator)
            let expWin = delegate.workbenchWindows.window(for: .exportStudio)
            try check("T13-real-subwindows-simultaneous-nonmodal",
                      sfWin != nil && expWin != nil
                      && sfWin?.sheetParent == nil && expWin?.sheetParent == nil
                      && win.attachedSheet == nil
                      && sfWin?.styleMask.contains(.resizable) == true
                      && delegate.model.openWorkbenchWindows.contains(.spotiflowInvestigator)
                      && delegate.model.openWorkbenchWindows.contains(.exportStudio),
                      "open=\(delegate.model.openWorkbenchWindows.count), sfSheet=\(sfWin?.sheetParent != nil)")
            // Verify ⌘Q termination handler cleanly closes all subwindows and returns .terminateNow!
            let termReply = delegate.applicationShouldTerminate(NSApp)
            try check("T13-cmd-q-terminates-with-subwindows-open",
                      termReply == .terminateNow && delegate.workbenchWindows.openKinds.isEmpty && delegate.model.openWorkbenchWindows.isEmpty,
                      "reply=\(termReply.rawValue), remaining=\(delegate.workbenchWindows.openKinds.count)")

            // Capture Export & Crop Studio pre-loaded with the drawn ROI box + a real publishable cropped PNG with Color+Name Legend & Scale Bar!
            await renderSwiftUISheetSnapshot(
                ExportStudioView(model: delegate.model, initialScope: .custom),
                size: CGSize(width: 1140, height: 780),
                waitMs: 700,
                to: outDir.appendingPathComponent("26_export_crop_studio.png")
            )
            if let b = delegate.model.bundle {
                let pubURL = outDir.appendingPathComponent("26b_publishable_crop_legend_scalebar.png")
                _ = try HeadlessExporter.exportConfigured(
                    bundle: b,
                    config: ExportConfiguration(
                        layout: .composite, format: .png,
                        cropRect: ExportCropRect(x: 320, y: 280, width: 320, height: 280),
                        showScaleBar: true, showChannelLegend: true,
                        outputScale: 2
                    ),
                    to: pubURL
                )
                try check("T13-publishable-crop-legend-scalebar", FileManager.default.fileExists(atPath: pubURL.path))
            }
            try check("T13-export-crop-studio-snapshot",
                      FileManager.default.fileExists(atPath: outDir.appendingPathComponent("26_export_crop_studio.png").path))
            delegate.model.clearSpotROI()

            // Verify Reset Display cleanly resets Clip, Smart, Solo, and restores 1–99%
            delegate.model.smartBrightnessAll()
            delegate.model.toggleClipOverlay()
            delegate.model.resetDisplayAll()
            try check("T13-reset-display-clears-all",
                      delegate.model.smartAutoLevelAll == 0 && !delegate.model.showClipOverlay && delegate.model.isAutoWindowAll)

            // Contrast Lock (⌘K) persistence check across FOV open!
            delegate.model.setWindow(0, black: 222, white: 4444)
            delegate.model.toggleContrastLock()
            try check("T13-contrast-lock-on", delegate.model.isContrastLocked)

            // Also capture Process Correction Investigator + 3D Ortho & Line-Z on single tile F7.ims!
            delegate.model.reload(urls: [f7IMS])
            _ = await waitUntil { !delegate.model.isLoading && !delegate.model.isEnrichingDIPS && delegate.model.bundle != nil }
            await pump(200)
            try check("T13-contrast-lock-persisted-across-open", delegate.model.isContrastLocked)
            delegate.model.toggleContrastLock() // unlock for subsequent tests
            try check("T13-load-timing-recorded", delegate.model.lastLoadTiming != nil,
                      delegate.model.lastLoadTiming?.compactSummary ?? "nil")
            if delegate.model.canInspectProcessCorrection {
                await renderSwiftUISheetSnapshot(
                    ProcessInspectorView(model: delegate.model),
                    size: CGSize(width: 1180, height: 780),
                    waitMs: 900,
                    to: outDir.appendingPathComponent("23_process_inspector_tile_f7.png")
                )
                try check("T13-process-inspector-tile-f7-snapshot",
                          FileManager.default.fileExists(atPath: outDir.appendingPathComponent("23_process_inspector_tile_f7.png").path))
            }

            // 3D Orthogonal XY/XZ/YZ Viewer (overall + Cutout Smart Split!) & Oblique Line-Z Cross-Section on real 31-slice F7.ims!
            if delegate.model.canOpenZOrtho {
                let cellReq = ZOrthoRequest.cell(cellID: nil, rect: CGRect(x: 380, y: 380, width: 180, height: 180), title: "F7 Region")
                await renderSwiftUISheetSnapshot(
                    ZOrthoViewerView(model: delegate.model, request: cellReq),
                    size: CGSize(width: 1180, height: 800),
                    waitMs: 900,
                    to: outDir.appendingPathComponent("27_z_ortho_cell.png")
                )
                try check("T13-z-ortho-cell-snapshot",
                          FileManager.default.fileExists(atPath: outDir.appendingPathComponent("27_z_ortho_cell.png").path))

                await renderSwiftUISheetSnapshot(
                    ZOrthoViewerView(model: delegate.model, request: cellReq, initialCutoutSmart: true, initialSplitChannels: true),
                    size: CGSize(width: 1180, height: 800),
                    waitMs: 900,
                    to: outDir.appendingPathComponent("27b_z_ortho_cutout_smart_split.png")
                )
                try check("T13-z-ortho-cutout-smart-split-snapshot",
                          FileManager.default.fileExists(atPath: outDir.appendingPathComponent("27b_z_ortho_cutout_smart_split.png").path))

                let lineReq = ZOrthoRequest.line(start: CGPoint(x: 320, y: 420), end: CGPoint(x: 680, y: 540), widthPx: 5)
                await renderSwiftUISheetSnapshot(
                    ZOrthoViewerView(model: delegate.model, request: lineReq),
                    size: CGSize(width: 1180, height: 800),
                    waitMs: 900,
                    to: outDir.appendingPathComponent("28_z_ortho_line_z.png")
                )
                try check("T13-z-ortho-line-z-snapshot",
                          FileManager.default.fileExists(atPath: outDir.appendingPathComponent("28_z_ortho_line_z.png").path))
            }

            // ------------------------------------------------------------------
            // TEST 6: QuickView -> "Open in Fieldglass" Promotion (full controls + HUD memory purge!)
            // ------------------------------------------------------------------
            delegate.quickView.show(urls: [f7IMS])
            let qvLoaded = await waitUntil { !delegate.quickView.model.isLoading && delegate.quickView.model.bundle != nil }
            try check("T6-quickview-loaded", qvLoaded, delegate.quickView.model.bundle?.title ?? "nil")
            await pump(220)
            delegate.quickView.model.canvas?.reportViewportNow()
            await pump(150)
            if let qvWin = delegate.quickView.hudPanel {
                saveWindowSnapshot(win: qvWin, model: delegate.quickView.model, to: outDir.appendingPathComponent("08_quickview_hud.png"))
            }

            delegate.quickView.promote()
            await pump(250)
            try check("T6-quickview-hidden-and-purged", !delegate.quickView.isVisible && delegate.quickView.model.bundle == nil,
                      "qvVisible=\(delegate.quickView.isVisible), qvBundle=\(delegate.quickView.model.bundle == nil ? "nil" : "LEAKED")")
            try check("T6-promoted-main-has-full-controls",
                      delegate.model.bundle?.title == f7IMS.lastPathComponent && !delegate.model.cleanView && win.isVisible,
                      "cleanView=\(delegate.model.cleanView), title=\(delegate.model.bundle?.title ?? "nil")")
            delegate.model.canvas?.reportViewportNow()
            await pump(180)
            saveWindowSnapshot(win: win, model: delegate.model, to: outDir.appendingPathComponent("09_promoted_full_controls.png"))

            // ------------------------------------------------------------------
            // TEST 7: Final close window -> verify clean purge + WelcomeView Recent Files snapshot
            // ------------------------------------------------------------------
            win.performClose(nil)
            await pump(200)
            try check("T7-final-close-purge", !win.isVisible && delegate.model.bundle == nil && delegate.model.canvas?.hasLiveTextures != true)

            // Snapshot WelcomeView (Recent Files & Folders empty-state)
            await renderSwiftUISheetSnapshot(
                WelcomeView(model: delegate.model, isDropTargeted: false).background(Darkroom.canvas),
                size: CGSize(width: 900, height: 700),
                waitMs: 160,
                to: outDir.appendingPathComponent("29_welcome_recent_files.png")
            )
            let rssEnd = currentRSSMB()
            print(String(format: "  INFO  Final RSS after close: %.1f MB", rssEnd))

        } catch {
            failures.append("\(error)")
            print("  FAIL  \(error)")
        }

        print("=== Summary: \(passed) passed, \(failures.count) failed ===")
        return failures.isEmpty ? 0 : 1
    }

    private static func renderAndCheck(_ model: AppModel) -> Bool {
        _ = model.canvas?.snapshotOffscreenMetalCGImage()
        return model.canvas?.hasLiveTextures == true
    }

    private static func pixelSignature(_ img: CGImage) -> (hash: UInt64, nonBackground: Int) {
        let w = img.width, h = img.height
        let bytesPerRow = w * 4
        var buf = [UInt8](repeating: 0, count: bytesPerRow * h)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: &buf, width: w, height: h, bitsPerComponent: 8, bytesPerRow: bytesPerRow,
                                  space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return (0, 0)
        }
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        var hash: UInt64 = 14695981039346656037
        var lit = 0
        // Sample stride 4 for speed while checking across the entire frame.
        for i in stride(from: 0, to: w * h, by: 4) {
            let o = i * 4
            let r = buf[o], g = buf[o + 1], b = buf[o + 2]
            if Int(r) > 25 || Int(g) > 28 || Int(b) > 35 { lit += 1 }
            hash ^= UInt64(r) | (UInt64(g) << 8) | (UInt64(b) << 16)
            hash &*= 1099511628211
        }
        return (hash, lit * 4)
    }

    /// Captures the real SwiftUI NSHostingView chrome + overlays AND composites the live Metal GPU
    /// compositor output directly in the exact MTKView frame (since MTKView CAMetalLayers don't draw
    /// into AppKit cacheDisplay bitmaps).
    private static func saveWindowSnapshot(win: NSWindow, model: AppModel, to url: URL) {
        guard let content = win.contentView else { return }
        content.layoutSubtreeIfNeeded()
        let bounds = content.bounds
        let scale: CGFloat = 2.0
        let pxW = max(1, Int((bounds.width * scale).rounded()))
        let pxH = max(1, Int((bounds.height * scale).rounded()))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: pxW, height: pxH, bitsPerComponent: 8, bytesPerRow: pxW * 4,
                                  space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        ctx.setFillColor(red: 0.0431, green: 0.0549, blue: 0.0745, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: pxW, height: pxH))

        // 1. Render SwiftUI chrome (sidebar, HyperstackBar, InspectorBar) first.
        if let rep = content.bitmapImageRepForCachingDisplay(in: bounds) {
            content.cacheDisplay(in: bounds, to: rep)
            if let uiImg = rep.cgImage {
                ctx.draw(uiImg, in: CGRect(x: 0, y: 0, width: pxW, height: pxH))
            }
        }

        // 2. Render real Metal GPU compositor into the exact MTKView frame (handle flipped SwiftUI NSHostingView).
        if let canvas = model.canvas, let metalImg = canvas.snapshotOffscreenMetalCGImage() {
            let rectInContent = canvas.convert(canvas.bounds, to: content)
            let cgY = content.isFlipped ? (bounds.height - rectInContent.maxY) : rectInContent.minY
            let dst = CGRect(x: rectInContent.minX * scale, y: cgY * scale,
                             width: rectInContent.width * scale, height: rectInContent.height * scale)
            ctx.draw(metalImg, in: dst)

            // 3. Render SwiftUI CanvasOverlays (scale bar, ruler, line profile, split-grid labels) transparently above Metal.
            let overlayHost = NSHostingView(rootView: CanvasOverlays(model: model).preferredColorScheme(.dark))
            overlayHost.frame = CGRect(origin: .zero, size: canvas.bounds.size)
            overlayHost.wantsLayer = true
            overlayHost.layer?.backgroundColor = NSColor.clear.cgColor
            overlayHost.layoutSubtreeIfNeeded()
            if let oRep = overlayHost.bitmapImageRepForCachingDisplay(in: overlayHost.bounds) {
                overlayHost.cacheDisplay(in: overlayHost.bounds, to: oRep)
                if let oImg = oRep.cgImage {
                    ctx.draw(oImg, in: dst)
                }
            }
        }

        guard let out = ctx.makeImage(),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dest, out, nil)
        CGImageDestinationFinalize(dest)
    }

    /// Renders a live SwiftUI sheet view (e.g. StitchInspectorView, IMSTileGridView, SpotiflowInvestigatorView)
    /// inside an offscreen NSWindow so async .onAppear loaders finish and the real pixels are captured at 2× Retina.
    private static func renderSwiftUISheetSnapshot<V: View>(_ view: V, size: CGSize, waitMs: Int, to url: URL) async {
        let panel = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.backgroundColor = NSColor(red: 0.043, green: 0.055, blue: 0.075, alpha: 1)
        let host = NSHostingView(rootView: view.preferredColorScheme(.dark))
        host.frame = NSRect(origin: .zero, size: size)
        panel.contentView = host
        panel.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        // Yield cleanly on MainActor so Task.detached async loaders inside .onAppear deliver results to @ViewState.
        try? await Task.sleep(for: .milliseconds(waitMs))
        host.layoutSubtreeIfNeeded()
        try? await Task.sleep(for: .milliseconds(80))
        host.layoutSubtreeIfNeeded()
        let scale: CGFloat = 2.0
        let pxW = Int((size.width * scale).rounded())
        let pxH = Int((size.height * scale).rounded())
        if let space = CGColorSpace(name: CGColorSpace.sRGB),
           let ctx = CGContext(data: nil, width: pxW, height: pxH, bitsPerComponent: 8, bytesPerRow: pxW * 4,
                               space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
           let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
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

    private static func saveAnnotatedCGImage(_ image: CGImage, title: String, subtitle: String, accentGreen: Bool, to url: URL) {
        let headerH = 54
        let outW = max(image.width, 760)
        let outH = image.height + headerH
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: outW, height: outH, bitsPerComponent: 8, bytesPerRow: outW * 4,
                                  space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        ctx.setFillColor(red: 0.043, green: 0.055, blue: 0.075, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: outW, height: outH))
        ctx.setFillColor(red: 0.07, green: 0.088, blue: 0.12, alpha: 1)
        ctx.fill(CGRect(x: 0, y: image.height, width: outW, height: headerH))
        let imgX = (outW - image.width) / 2
        ctx.draw(image, in: CGRect(x: imgX, y: 0, width: image.width, height: image.height))
        ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 0.10)
        ctx.fill(CGRect(x: 0, y: image.height, width: outW, height: 1))

        let titleFont = CTFontCreateWithName("Menlo-Bold" as CFString, 12.5, nil)
        let subFont = CTFontCreateWithName("Menlo-Bold" as CFString, 11.5, nil)
        let tAttr = NSAttributedString(string: title, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): titleFont,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0.94, alpha: 1)
        ])
        let sColor = accentGreen
            ? CGColor(red: 0.22, green: 0.88, blue: 0.56, alpha: 1)
            : CGColor(red: 1.00, green: 0.72, blue: 0.22, alpha: 1)
        let sAttr = NSAttributedString(string: subtitle, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): subFont,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): sColor
        ])
        ctx.textPosition = CGPoint(x: 16, y: image.height + 30)
        CTLineDraw(CTLineCreateWithAttributedString(tAttr), ctx)
        ctx.textPosition = CGPoint(x: 16, y: image.height + 11)
        CTLineDraw(CTLineCreateWithAttributedString(sAttr), ctx)

        if let out = ctx.makeImage(),
           let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) {
            CGImageDestinationAddImage(dest, out, nil)
            CGImageDestinationFinalize(dest)
        }
    }

    private static func currentRSSMB() -> Double {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size) / 4
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? Double(info.resident_size) / (1024 * 1024) : 0
    }
}
