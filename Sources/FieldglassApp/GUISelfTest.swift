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
        // Prevent macOS App Nap from throttling background Task.sleep timers during headless self-tests.
        let activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
            reason: "Fieldglass live GUI + Metal self-test"
        )
        let app = NSApplication.shared
        // Accessory policy runs real AppKit windows & Metal rendering without stealing foreground focus.
        app.setActivationPolicy(.accessory)
        let delegate = AppDelegate(initialURLs: [], quickViewURLs: [], startInBackground: true)
        AppDelegate.shared = delegate
        app.delegate = delegate

        Task { @MainActor in
            defer { ProcessInfo.processInfo.endActivity(activity) }
            // Wait a tick for applicationDidFinishLaunching to complete.
            try? await Task.sleep(for: .milliseconds(250))
            let code = await executeSuite(delegate: delegate, outDir: outputDirectory)
            exit(code)
        }
        app.run()
    }

    /// Renders deterministic live Metal GPU + SwiftUI frame sequences for documentation GIFs & MP4 videos.
    static func renderDemoFrames(outputDirectory: URL) {
        let activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
            reason: "Fieldglass demo frame render"
        )
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = AppDelegate(initialURLs: [], quickViewURLs: [], startInBackground: true)
        AppDelegate.shared = delegate
        app.delegate = delegate

        Task { @MainActor in
            defer { ProcessInfo.processInfo.endActivity(activity) }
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

        let env = ProcessInfo.processInfo.environment
        let dipsRoot = env["FIELDGLASS_TEST_DIPS_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        let base = dipsRoot?.appendingPathComponent("sample_zstack") ?? outDir.appendingPathComponent("__none__")
        let f7IMS = env["FIELDGLASS_TEST_IMS"].map { URL(fileURLWithPath: $0) } ?? base.appendingPathComponent("sample.ims")
        let dipsF7 = env["FIELDGLASS_TEST_DIPS_TILE"].map { URL(fileURLWithPath: $0) } ?? base.appendingPathComponent("_TIF_MaxProj/_405/_corrected/405nm_sample.tif")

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
                let sweepFwd: [Double] = (0...18).map { 0.12 + 0.76 * Double($0) / 18.0 }
                let sweepBack: [Double] = (1...17).map { 0.88 - 0.76 * Double($0) / 17.0 }
                let sweep: [Double] = sweepFwd + sweepBack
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
        let stitchedMosaic = env["FIELDGLASS_TEST_STITCHED"].map { URL(fileURLWithPath: $0) } ?? outDir.appendingPathComponent("__none_stitched__.tif")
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

        let env = ProcessInfo.processInfo.environment
        let dipsRoot = env["FIELDGLASS_TEST_DIPS_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) } ?? outDir.appendingPathComponent("__none_dips__")
        let scratch = env["FIELDGLASS_TEST_SCRATCH_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) } ?? outDir.appendingPathComponent("__none_scratch__")

        let imgAZStack = env["FIELDGLASS_TEST_ZSTACK"].map { URL(fileURLWithPath: $0) } ?? scratch.appendingPathComponent("sample_zstack.tif")
        let imgBRGB = env["FIELDGLASS_TEST_RGB"].map { URL(fileURLWithPath: $0) } ?? dipsRoot.appendingPathComponent("sample_rgb_composite.tif")
        let f7IMS = env["FIELDGLASS_TEST_IMS"].map { URL(fileURLWithPath: $0) } ?? dipsRoot.appendingPathComponent("sample.ims")
        let dipsLayout2 = env["FIELDGLASS_TEST_DIPS_TILE"].map { URL(fileURLWithPath: $0) } ?? dipsRoot.appendingPathComponent("_TIF_MaxProj/_405/_corrected/405nm_sample.tif")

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

            // Auto-generate deterministic synthetic fixtures when optional external fixtures are not configured
            let synthDir = outDir.appendingPathComponent("_synthetic_fixtures", isDirectory: true)
            try? fm.createDirectory(at: synthDir, withIntermediateDirectories: true)
            let effectiveImageA: URL
            let isRealZStack: Bool
            if fm.fileExists(atPath: imgAZStack.path) {
                effectiveImageA = imgAZStack
                isRealZStack = true
            } else {
                isRealZStack = false
                let dst = synthDir.appendingPathComponent("synthetic_3ch_fluorescence.tif")
                let sw = 512, sh = 512
                let tints: [ChannelTint] = [.blue, .green, .magenta]
                let labels = ["405 nm", "488 nm", "561 nm"]
                let wls = [405, 488, 561]
                var chs: [LoadedChannel] = []
                for c in 0..<3 {
                    var px = [UInt16](repeating: 150, count: sw * sh)
                    for k in 0..<18 {
                        let cx = 64 + ((k * 97 + c * 53) % (sw - 128))
                        let cy = 64 + ((k * 73 + c * 61) % (sh - 128))
                        let r = 24 + (k % 3) * 10
                        let y0 = max(0, cy - r), y1 = min(sh - 1, cy + r)
                        let x0 = max(0, cx - r), x1 = min(sw - 1, cx + r)
                        for y in y0...y1 {
                            for x in x0...x1 {
                                let d2 = Double((x - cx) * (x - cx) + (y - cy) * (y - cy))
                                let v = 200.0 + 48000.0 * exp(-d2 / Double(r * r / 3))
                                let cur = Int(px[y * sw + x])
                                px[y * sw + x] = UInt16(min(65535, max(cur, Int(v))))
                            }
                        }
                    }
                    let meta = TIFFMetadata(width: sw, height: sh, bitsPerSample: 16, samplesPerPixel: 1,
                                            compression: 1, photometricInterpretation: 1, isBigEndian: false,
                                            ifdOffset: 0, imageDescription: nil, pageIndex: c, totalPages: 3,
                                            channelName: labels[c], physicalSizeXUm: 0.212, physicalSizeYUm: 0.212,
                                            fileFormat: "ImageJ")
                    let plane = TIFFPlane(url: dst, metadata: meta, pixels: px)
                    let stats = HistogramMath.computeStats(pixels: px)
                    let disp = ChannelDisplaySettings(blackPoint: 120, whitePoint: 36000, gamma: 1.0,
                                                      tint: tints[c], lut: .tint, isVisible: true)
                    chs.append(LoadedChannel(index: c, label: labels[c], wavelengthNm: wls[c],
                                             plane: plane, stats: stats,
                                             rawSiblingURL: nil, rawPlane: nil, display: disp))
                }
                let b = ChannelBundle(title: "synthetic_3ch_fluorescence", sourceDirectory: synthDir,
                                      width: sw, height: sh, channels: chs,
                                      physicalSizeXUm: 0.212, physicalSizeYUm: 0.212,
                                      fileFormat: "ImageJ", sourceURLs: [dst])
                try HeadlessExporter.writeRaw16BitTIFF(bundle: b, to: dst, showRaw: false, preserveAllChannels: true)
                effectiveImageA = dst
            }

            let effectiveImageB: URL
            if fm.fileExists(atPath: imgBRGB.path) {
                effectiveImageB = imgBRGB
            } else {
                let dst = synthDir.appendingPathComponent("synthetic_rgb_composite.png")
                let sw = 256, sh = 256
                var rgba = [UInt8](repeating: 0, count: sw * sh * 4)
                for y in 0..<sh {
                    for x in 0..<sw {
                        let o = (y * sw + x) * 4
                        rgba[o] = UInt8((x * 255) / sw)
                        rgba[o + 1] = UInt8((y * 255) / sh)
                        rgba[o + 2] = UInt8(((x ^ y) & 0xFF))
                        rgba[o + 3] = 255
                    }
                }
                let cs = CGColorSpace(name: CGColorSpace.sRGB)!
                let ctx = CGContext(data: &rgba, width: sw, height: sh, bitsPerComponent: 8, bytesPerRow: sw * 4,
                                    space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                let cg = ctx.makeImage()!
                let dest = CGImageDestinationCreateWithURL(dst as CFURL, UTType.png.identifier as CFString, 1, nil)!
                CGImageDestinationAddImage(dest, cg, nil)
                CGImageDestinationFinalize(dest)
                effectiveImageB = dst
            }

            // ------------------------------------------------------------------
            // TEST 1: Open Image A via Finder open path
            // ------------------------------------------------------------------
            try check("fixture-imageA-exists", fm.fileExists(atPath: effectiveImageA.path))
            delegate.application(NSApp, open: [effectiveImageA])
            let loadedA = await waitUntil { !delegate.model.isLoading && delegate.model.bundle != nil }
            try check("T1-open-imageA", loadedA, delegate.model.bundle?.title ?? "nil")
            guard let win = delegate.mainWindow else { throw Failure(description: "mainWindow is nil") }
            // Prevent live mouse/trackpad scroll on the desktop from disturbing deterministic zoom/pan assertions!
            win.ignoresMouseEvents = true
            await pump(250)
            delegate.model.canvas?.reportViewportNow()
            await pump(150)

            if isRealZStack {
                try check("T1-imageA-zstack-dims", delegate.model.bundle?.stackDimensions?.sizeZ == 31,
                          "sizeZ=\(delegate.model.bundle?.stackDimensions?.sizeZ ?? -1)")
            }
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
            try check("fixture-imageB-exists", fm.fileExists(atPath: effectiveImageB.path))
            delegate.application(NSApp, open: [effectiveImageB])
            // Immediately after triggering open (before async decode finishes), bundle MUST NOT be Image A!
            try check("T3-zero-stale-flash-before-decode",
                      delegate.model.bundle == nil || delegate.model.bundle?.title == effectiveImageB.lastPathComponent || delegate.model.bundle?.title == effectiveImageB.deletingPathExtension().lastPathComponent,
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
            // TEST 4: Optional .ims Z-scrub/MIP + Split Grid, Ruler + Line Profile, 1600% Pixel Grid
            // ------------------------------------------------------------------
            let t4Target = fm.fileExists(atPath: f7IMS.path) ? f7IMS : effectiveImageA
            let t4IsIMS = fm.fileExists(atPath: f7IMS.path)
            delegate.application(NSApp, open: [t4Target])
            let loadedIMS = await waitUntil { !delegate.model.isLoading && delegate.model.bundle != nil }
            try check("T4-open-multichannel", loadedIMS, delegate.model.bundle?.title ?? "nil")
            await pump(200)
            delegate.model.canvas?.reportViewportNow()
            await pump(150)

            if t4IsIMS {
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
            }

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
            let rw = Double(delegate.model.bundle?.width ?? 512)
            let rh = Double(delegate.model.bundle?.height ?? 512)
            let pStart = delegate.model.viewPoint(fromImage: CGPoint(x: rw * 0.25, y: rh * 0.30))
            let pEnd = delegate.model.viewPoint(fromImage: CGPoint(x: rw * 0.75, y: rh * 0.65))
            let bs = delegate.model.backingScale
            delegate.model.rulerBegin(device: CGPoint(x: pStart.x * bs, y: pStart.y * bs))
            delegate.model.rulerDrag(device: CGPoint(x: pEnd.x * bs, y: pEnd.y * bs))
            await pump(200)
            let m = delegate.model.rulerMeasurement
            let prof = delegate.model.lineProfile
            try check("T4-ruler-calibrated-um", (m?.um ?? 0) > 10 && (m?.um ?? 0) < 200,
                      String(format: "%.2f µm (%.1f px)", m?.um ?? 0, m?.px ?? 0))
            try check("T4-line-profile-samples", (prof?.points.count ?? 0) > 100 && (prof?.values.count ?? 0) == 3,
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
            // TEST 5 & 8: Optional DIPS Layout 2 -> Masks + Stages + Wipe/Residual
            // ------------------------------------------------------------------
            if fm.fileExists(atPath: dipsLayout2.path) {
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

                if let denoised = delegate.model.bundle?.dipsStages.first(where: { !$0.isCurrent }) {
                    delegate.model.switchStage(to: denoised)
                    let stageDone = await waitUntil { !delegate.model.isStageLoading }
                    try check("T5-stage-switch-no-lockup", stageDone && !delegate.model.isStageLoading,
                              "stage=\(delegate.model.currentStage?.displayName ?? "?")")
                }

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
            }

            // ------------------------------------------------------------------
            // TEST 9: Interactive Cell Inspector + GPU Halo + DIPS Stats CSV (optional external fixture)
            // ------------------------------------------------------------------
            let verifyF7 = env["FIELDGLASS_TEST_DENOISED_TILE"].map { URL(fileURLWithPath: $0) } ?? dipsRoot.appendingPathComponent("__none_denoised__.tif")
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
            // TEST 10: Stitching Seam QC Overlay (S) + Worst-Seam Jump (optional external 3x3 mosaic)
            // ------------------------------------------------------------------
            let stitchedMosaic = env["FIELDGLASS_TEST_STITCHED"].map { URL(fileURLWithPath: $0) } ?? dipsRoot.appendingPathComponent("__none_stitched__.tif")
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
                delegate.model.canvas?.reportViewportNow()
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
            // TEST 14: Spotiflow Subpixel Spot Overlay & Investigator (optional external fixture)
            // ------------------------------------------------------------------
            let spotDemoDir = scratch.appendingPathComponent("spotiflow-demo")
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
            delegate.model.openSpotiflowInvestigator()
            delegate.model.presentSheet(.exportStudio(.custom))
            await pump(220)
            let sfWin = delegate.workbenchWindows.window(for: .spotManager)
            let expWin = delegate.workbenchWindows.window(for: .exportStudio)
            try check("T13-real-subwindows-simultaneous-nonmodal",
                      sfWin != nil && expWin != nil
                      && sfWin?.sheetParent == nil && expWin?.sheetParent == nil
                      && win.attachedSheet == nil
                      && sfWin?.styleMask.contains(.resizable) == true
                      && delegate.model.openWorkbenchWindows.contains(.spotManager)
                      && delegate.model.activeSpotsTab == .inspector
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

            // Also capture Process Correction Investigator + 3D Ortho & Line-Z (when available on target)
            delegate.model.reload(urls: [t4Target])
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
            delegate.quickView.show(urls: [t4Target])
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
                      (delegate.model.bundle?.title == t4Target.lastPathComponent || delegate.model.bundle?.title == t4Target.deletingPathExtension().lastPathComponent) && !delegate.model.cleanView && win.isVisible,
                      "cleanView=\(delegate.model.cleanView), title=\(delegate.model.bundle?.title ?? "nil")")
            delegate.model.canvas?.reportViewportNow()
            await pump(180)
            saveWindowSnapshot(win: win, model: delegate.model, to: outDir.appendingPathComponent("09_promoted_full_controls.png"))

            // ------------------------------------------------------------------
            // TEST 14: Spatial Companion GPU Verification (100% Synthetic: 250k GPU-instanced transcripts,
            //          >70,000 UInt32 Dual-Mask, Arbitrary 2-File Anaglyph/Wipe/Residual, Error Heatmap, Adjudication)
            // ------------------------------------------------------------------
            let spatialBundleDir = outDir.appendingPathComponent("synthetic_spatial.fgspatial", isDirectory: true)
            try writeSyntheticSpatialBundle(at: spatialBundleDir, width: 512, height: 512, pointCount: 250_000)

            // 14a: Arbitrary 2-File Compare (⌘D path without DIPS conventions)
            let synthPrimaryURL = spatialBundleDir.appendingPathComponent("primary_dapi.tif")
            let synthPartnerURL = spatialBundleDir.appendingPathComponent("partner_confocal.tif")
            delegate.model.reload(urls: [synthPrimaryURL])
            let loadedSynthPrimary = await waitUntil { !delegate.model.isLoading && delegate.model.bundle != nil }
            try check("T14-arbitrary-primary-loaded", loadedSynthPrimary)
            await pump(160)
            delegate.model.canvas?.reportViewportNow()
            let baseCompareImg = delegate.model.canvas?.snapshotOffscreenMetalCGImage()
            try check("T14-arbitrary-primary-render", baseCompareImg != nil)
            let baseSig = pixelSignature(baseCompareImg!)

            delegate.model.loadExternalPartnerImage(url: synthPartnerURL, label: "Confocal", defaultMode: .anaglyph)
            let partnerLoaded = await waitUntil { !delegate.model.isCompareLoading && delegate.model.activeCompare == .anaglyph }
            try check("T14-arbitrary-2file-anaglyph", partnerLoaded && delegate.model.compareSource == .externalPartner)
            await pump(120)
            let anaglyphImg = delegate.model.canvas?.snapshotOffscreenMetalCGImage()
            try check("T14-anaglyph-gpu-changed", anaglyphImg != nil && pixelSignature(anaglyphImg!).hash != baseSig.hash)

            delegate.model.setCompare(.wipe)
            await pump(80)
            let wipePartnerImg = delegate.model.canvas?.snapshotOffscreenMetalCGImage()
            try check("T14-arbitrary-wipe-gpu", wipePartnerImg != nil && pixelSignature(wipePartnerImg!).hash != baseSig.hash)

            // 14b: Full .fgspatial Bundle (250k transcripts GPU instancing + >70k UInt32 dual-mask + error heatmap)
            delegate.model.openSpatialBundle(at: spatialBundleDir, autoOpenWorkbench: false)
            let spatialLoaded = await waitUntil { !delegate.model.isLoading && delegate.model.spatialBundle != nil }
            try check("T14-fgspatial-bundle-loaded", spatialLoaded,
                      "points=\(delegate.model.spatialBundle?.points?.pointCount ?? 0)")
            await pump(180)
            delegate.model.canvas?.reportViewportNow()
            try check("T14-uint32-mask-over-70k",
                      (delegate.model.spatialMaskA?.maxLabelID ?? 0) > 70_000
                      && (delegate.model.spatialMaskB?.maxLabelID ?? 0) > 70_000,
                      "maxA=\(delegate.model.spatialMaskA?.maxLabelID ?? 0), maxB=\(delegate.model.spatialMaskB?.maxLabelID ?? 0)")

            delegate.model.showDualMaskOverlay = true
            delegate.model.showRegistrationErrorHeatmap = true
            delegate.model.showSpatialPoints = true
            delegate.model.spatialPointColorMode = .gene
            delegate.model.requestRedraw()
            await pump(120)
            let t0 = CFAbsoluteTimeGetCurrent()
            let spatialFullImg = delegate.model.canvas?.snapshotOffscreenMetalCGImage()
            let gpuFrameMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
            try check("T14-250k-points-dualmask-heatmap-render",
                      spatialFullImg != nil && pixelSignature(spatialFullImg!).nonBackground > 5000,
                      String(format: "250k GPU instanced frame = %.1f ms", gpuFrameMs))
            print(String(format: "  INFO  T14 250,000-transcript GPU-instanced Metal frame: %.1f ms", gpuFrameMs))

            // Verify GPU-side filtering (onlyReassigned + Stability color mode) visibly changes rendered pixels
            let sigAllPts = pixelSignature(spatialFullImg!)
            delegate.model.spatialPointColorMode = .stabilityTraffic
            delegate.model.spatialOnlyReassigned = true
            delegate.model.requestRedraw()
            await pump(100)
            let spatialFilteredImg = delegate.model.canvas?.snapshotOffscreenMetalCGImage()
            try check("T14-gpu-point-filter-changes-pixels",
                      spatialFilteredImg != nil && pixelSignature(spatialFilteredImg!).hash != sigAllPts.hash)
            // Click-inspect a segmented split cell (#70001 at center 32,32) to verify sub-millisecond mmap forensics card on canvas
            delegate.model.inspectSpatialCell(at: PixelCoord(x: 32, y: 32))
            await pump(100)
            try check("T14-spatial-cell-forensics-card",
                      delegate.model.selectedSpatialCellForensics != nil
                      && (delegate.model.selectedSpatialCellForensics?.matchStatus.hasPrefix("Split") == true)
                      && !(delegate.model.selectedSpatialCellForensics?.topGenes.isEmpty ?? true),
                      "status=\(delegate.model.selectedSpatialCellForensics?.matchStatus ?? "nil"), genes=\(delegate.model.selectedSpatialCellForensics?.topGenes.count ?? 0)")
            saveWindowSnapshot(win: win, model: delegate.model, to: outDir.appendingPathComponent("30_spatial_companion_canvas.png"))
            delegate.model.clearSpatialCellSelection()

            // 14c: Priority ROI fly-to + Adjudication write/reload + SpatialWorkbenchView Retina snapshot
            if let firstROI = delegate.model.spatialBundle?.priorityROIs.first {
                delegate.model.flyToPriorityROI(firstROI)
                delegate.model.recordSpatialAdjudication(
                    roiID: firstROI.id, cellIdA: 70_001, cellIdB: 70_002,
                    xPx: firstROI.centerPx.x, yPx: firstROI.centerPx.y,
                    verdict: .segMerge, note: "Synthetic self-test verdict"
                )
                let reloadedAdj = try SpatialCompanionLoader.loadAdjudications(from: delegate.model.spatialBundle!.adjudicationsURL)
                try check("T14-adjudication-persisted-jsonl",
                          reloadedAdj.count == 1 && reloadedAdj[0].verdict == .segMerge && reloadedAdj[0].roiId == firstROI.id)
            }
            await renderSwiftUISheetSnapshot(
                SpatialWorkbenchView(model: delegate.model),
                size: CGSize(width: 1180, height: 800),
                waitMs: 300,
                to: outDir.appendingPathComponent("31_spatial_workbench_ui.png")
            )
            try check("T14-spatial-workbench-snapshot",
                      FileManager.default.fileExists(atPath: outDir.appendingPathComponent("31_spatial_workbench_ui.png").path))

            // ------------------------------------------------------------------
            // TEST 15: Registration Studio GPU Nudge, BigWarp CSV Round-Trip, Spacebar Partner Blink,
            //          & 4-Channel Partner Composite Overlay (100% Synthetic)
            // ------------------------------------------------------------------
            let regStudioDir = outDir.appendingPathComponent("synthetic_reg_studio.fgspatial", isDirectory: true)
            try writeSyntheticMultiChannelSpatialBundle(at: regStudioDir, width: 512, height: 512)

            delegate.model.openSpatialBundle(at: regStudioDir, autoOpenWorkbench: false)
            let regStudioLoaded = await waitUntil { !delegate.model.isLoading && delegate.model.spatialBundle != nil }
            try check("T15-reg-studio-bundle-loaded", regStudioLoaded)
            await pump(180)
            delegate.model.canvas?.reportViewportNow()

            // Darkroom-first UX checks: no auto-slammed workbench, Split-Wipe active, RNA & landmarks off by default, calibrated blue DAPI
            try check("T15-darkroom-first-defaults",
                      !delegate.model.showSpatialWorkbench
                      && delegate.model.activeCompare == .wipe
                      && !delegate.model.showSpatialPoints
                      && !delegate.model.showBigWarpLandmarks
                      && delegate.model.bundle?.hasValidCalibration == true
                      && delegate.model.bundle?.channels.first?.display.tint == .blue,
                      "wb=\(delegate.model.showSpatialWorkbench), cmp=\(delegate.model.activeCompare), pts=\(delegate.model.showSpatialPoints), lm=\(delegate.model.showBigWarpLandmarks)")
            try check("T15-multichannel-partner-4ch",
                      delegate.model.partnerChannelStates.count == 4
                      && delegate.model.bigWarpLandmarks.count == 4,
                      "partnerCh=\(delegate.model.partnerChannelStates.count), lms=\(delegate.model.bigWarpLandmarks.count)")

            // 15a: Spacebar blink Primary <-> Partner cleanly with StageHUDPill
            delegate.model.setCompare(.off)
            await pump(80)
            let primaryOnlyImg = delegate.model.canvas?.snapshotOffscreenMetalCGImage()
            try check("T15-primary-only-render", primaryOnlyImg != nil)
            let primaryOnlySig = pixelSignature(primaryOnlyImg!)

            delegate.model.spaceAction()
            await pump(80)
            let blinkedPartnerImg = delegate.model.canvas?.snapshotOffscreenMetalCGImage()
            try check("T15-spacebar-blink-partner",
                      delegate.model.showPartnerBlink
                      && delegate.model.stageHUD != nil
                      && blinkedPartnerImg != nil
                      && pixelSignature(blinkedPartnerImg!).hash != primaryOnlySig.hash)
            delegate.model.spaceAction()
            await pump(60)
            try check("T15-spacebar-blink-back-primary", !delegate.model.showPartnerBlink)

            // 15b: Live 60 fps GPU Registration Nudge (ΔX=8, Δθ=3°) visibly shifts rendered Metal pixels
            delegate.model.setCompare(.anaglyph)
            await pump(100)
            let baseAnaglyphImg = delegate.model.canvas?.snapshotOffscreenMetalCGImage()
            try check("T15-anaglyph-baseline", baseAnaglyphImg != nil)
            let baseAnaglyphSig = pixelSignature(baseAnaglyphImg!)

            delegate.model.partnerNudge = SpatialManualNudge(
                dxPx: 8.0, dyPx: -4.0, dthetaDeg: 3.0, dscale: 1.0, flipX: false, flipY: false
            )
            delegate.model.requestRedraw()
            await pump(100)
            let nudgedAnaglyphImg = delegate.model.canvas?.snapshotOffscreenMetalCGImage()
            try check("T15-gpu-nudge-shifts-pixels",
                      nudgedAnaglyphImg != nil && pixelSignature(nudgedAnaglyphImg!).hash != baseAnaglyphSig.hash)

            // Save nudge to bundle & verify persistence in registration.json
            delegate.model.savePartnerNudgeToBundle()
            let reloadedRegBundle = try SpatialCompanionLoader.loadBundle(at: regStudioDir)
            try check("T15-nudge-persisted-to-bundle",
                      reloadedRegBundle.registration?.manualNudge?.dxPx == 8.0
                      && reloadedRegBundle.registration?.manualNudge?.dthetaDeg == 3.0)

            // 15c: BigWarp CSV export/import round-trip & live affine residual fit
            delegate.model.addLandmarkPair(fixedPx: CGPoint(x: 240, y: 260), movingPx: CGPoint(x: 235, y: 263))
            let tempCSV = outDir.appendingPathComponent("t15_bigwarp_roundtrip.csv")
            delegate.model.exportBigWarpCSV(to: tempCSV)
            delegate.model.bigWarpLandmarks = []
            delegate.model.importBigWarpCSV(from: tempCSV)
            try check("T15-bigwarp-csv-roundtrip-and-affine",
                      delegate.model.bigWarpLandmarks.count == 5
                      && delegate.model.lastAffineFit != nil
                      && delegate.model.lastAffineFit!.medianResidualUm.isFinite)

            // 15d: Multi-channel Partner Composite Overlay renders cleanly & channel toggle changes pixels
            delegate.model.setCompare(.partnerOverlay)
            await pump(100)
            let overlayAllImg = delegate.model.canvas?.snapshotOffscreenMetalCGImage()
            try check("T15-multichannel-partner-overlay-render",
                      overlayAllImg != nil
                      && pixelSignature(overlayAllImg!).nonBackground > 5000
                      && pixelSignature(overlayAllImg!).hash != primaryOnlySig.hash)
            let overlayAllSig = pixelSignature(overlayAllImg!)

            delegate.model.setPartnerChannelVisible(1, false)
            await pump(80)
            let overlayMutedCh1Img = delegate.model.canvas?.snapshotOffscreenMetalCGImage()
            try check("T15-partner-channel-toggle-updates-gpu",
                      overlayMutedCh1Img != nil && pixelSignature(overlayMutedCh1Img!).hash != overlayAllSig.hash)
            delegate.model.setPartnerChannelVisible(1, true)
            delegate.model.assignSmartCrossModalityColors(silent: true)
            let pTints = Set(delegate.model.bundle?.channels.map(\.display.tint) ?? [])
            let qTints = Set(delegate.model.partnerChannelStates.map(\.tint))
            try check("T15-smart-distinct-colors-no-collision",
                      pTints.isDisjoint(with: qTints) && qTints.count == 4,
                      "primary=\(pTints.count), partner=\(qTints.count)")

            delegate.model.showBigWarpLandmarks = true
            await pump(80)
            saveWindowSnapshot(win: win, model: delegate.model, to: outDir.appendingPathComponent("32_registration_studio_overlay.png"))

            // 15e: Cross-Modality Synchronized Split Grid (1 Primary + 4 Partner + 1 Merged Composite = 6 tiles)
            delegate.model.showBigWarpLandmarks = false
            delegate.model.toggleSplitGrid()
            await pump(100)
            let crossGridImg = delegate.model.canvas?.snapshotOffscreenMetalCGImage()
            // Verify Partner Tile #1 (top-center cell in 3x2 grid) actually has lit confocal pixels, not black!
            let partnerTileLit: Int = {
                guard let img = crossGridImg,
                      let tile1 = delegate.model.renderTiles.dropFirst().first,
                      let cropped = img.cropping(to: CGRect(
                          x: tile1.rect.minX, y: tile1.rect.minY,
                          width: tile1.rect.width, height: tile1.rect.height
                      )) else { return 0 }
                return pixelSignature(cropped).nonBackground
            }()
            try check("T15-cross-modality-split-grid",
                      delegate.model.splitGrid
                      && delegate.model.renderTiles.count == 6
                      && delegate.model.renderTiles.contains(where: { $0.source == .partner })
                      && delegate.model.renderTiles.last?.source == .mergedComposite
                      && crossGridImg != nil
                      && partnerTileLit > 2000,
                      "tiles=\(delegate.model.renderTiles.count), partnerTileLit=\(partnerTileLit)")
            saveWindowSnapshot(win: win, model: delegate.model, to: outDir.appendingPathComponent("34_cross_modality_split_grid.png"))
            delegate.model.toggleSplitGrid()
            await pump(60)

            // 15f: 1-click DAPI + Confocal Markers overlay preset
            delegate.model.applyDAPIPlusConfocalMarkersPreset()
            await pump(60)
            try check("T15-dapi-plus-markers-preset",
                      delegate.model.activeCompare == .partnerOverlay
                      && delegate.model.partnerChannelStates[0].isVisible == false
                      && delegate.model.partnerChannelStates[1].isVisible == true)

            delegate.model.activeSpatialTab = .registration
            await renderSwiftUISheetSnapshot(
                SpatialWorkbenchView(model: delegate.model),
                size: CGSize(width: 1180, height: 840),
                waitMs: 300,
                to: outDir.appendingPathComponent("33_registration_studio_workbench.png")
            )
            try check("T15-registration-studio-workbench-snapshot",
                      FileManager.default.fileExists(atPath: outDir.appendingPathComponent("33_registration_studio_workbench.png").path))

            // ------------------------------------------------------------------
            // TEST 16: Fiji Interop Suite (Custom .lut on Metal texture(27), Multi-ROI Manager, RoiSet.zip, Macro)
            // ------------------------------------------------------------------
            delegate.model.setCompare(.off)
            delegate.model.showBigWarpLandmarks = false
            await pump(80)
            let beforeLUTImg = delegate.model.canvas?.snapshotOffscreenMetalCGImage()
            let syntheticLUTURL = outDir.appendingPathComponent("HotLUT.lut")
            var lutBytes = Data(count: 768)
            for i in 0..<256 {
                lutBytes[i] = UInt8(min(255, i * 2))           // R
                lutBytes[256 + i] = UInt8(max(0, i * 2 - 255)) // G
                lutBytes[512 + i] = UInt8(255 - i)             // B
            }
            try lutBytes.write(to: syntheticLUTURL)
            delegate.model.installAndApplyFijiLUT(from: syntheticLUTURL, channelIndex: 0)
            await pump(100)
            let afterLUTImg = delegate.model.canvas?.snapshotOffscreenMetalCGImage()
            try check("T16-custom-fiji-lut-gpu-atlas",
                      beforeLUTImg != nil && afterLUTImg != nil
                      && pixelSignature(beforeLUTImg!).hash != pixelSignature(afterLUTImg!).hash,
                      "customLUT=\(delegate.model.bundle?.channels.first?.display.customLUTName ?? "nil")")

            delegate.model.clearAllManagedROIs()
            delegate.model.addManagedROI(ImageJROI.rectangle(name: "TumorCore", rect: CGRect(x: 40, y: 40, width: 90, height: 80), colorARGB: 0xFF34D399))
            delegate.model.addManagedROI(ImageJROI.oval(name: "Nucleus_A", rect: CGRect(x: 160, y: 90, width: 52, height: 48), colorARGB: 0xFF38BDF8))
            delegate.model.addManagedROI(ImageJROI.polygon(name: "Border_Poly", points: [
                CGPoint(x: 80, y: 170), CGPoint(x: 150, y: 165), CGPoint(x: 175, y: 230), CGPoint(x: 90, y: 240)
            ], closed: true, colorARGB: 0xFFF472B6))
            delegate.model.measureManagedROIs()
            let roiZipURL = outDir.appendingPathComponent("T16_RoiSet.zip")
            try ImageJROICodec.save(delegate.model.managedROIs, to: roiZipURL)
            let reloadedROIs = try ImageJROICodec.load(from: roiZipURL)
            let macroWithROIs = FijiBridge.buildMacro(for: FijiOpenRequest(
                urls: delegate.model.activeFileURLs, title: "T16",
                channels: [FijiOpenRequest.ChannelSpec(black: 0, white: 65535, lutName: "HotLUT", mergeSlot: 4, isVisible: true)],
                roiSetURL: roiZipURL
            ))
            let macroSoloColor = FijiBridge.buildMacro(for: FijiOpenRequest(
                urls: [URL(fileURLWithPath: "/tmp/stack4.tif")], title: "Solo488",
                channels: [
                    FijiOpenRequest.ChannelSpec(black: 100, white: 4000, lutName: "Green", mergeSlot: 2, isVisible: true),
                    FijiOpenRequest.ChannelSpec(black: 100, white: 4000, lutName: "Blue", mergeSlot: 3, isVisible: false),
                ]
            ))
            let macroSoloGray = FijiBridge.buildMacro(for: FijiOpenRequest(
                urls: [URL(fileURLWithPath: "/tmp/stack4.tif")], title: "SoloGray",
                channels: [
                    FijiOpenRequest.ChannelSpec(black: 100, white: 4000, lutName: "Grays", mergeSlot: 4, isVisible: true),
                    FijiOpenRequest.ChannelSpec(black: 100, white: 4000, lutName: "Blue", mergeSlot: 3, isVisible: false),
                ]
            ))
            let macroComposite = FijiBridge.buildMacro(for: FijiOpenRequest(
                urls: [URL(fileURLWithPath: "/tmp/stack4.tif")], title: "Comp2",
                channels: [
                    FijiOpenRequest.ChannelSpec(black: 100, white: 4000, lutName: "Green", mergeSlot: 2, isVisible: true),
                    FijiOpenRequest.ChannelSpec(black: 100, white: 4000, lutName: "Blue", mergeSlot: 3, isVisible: true),
                ]
            ))
            // Verify ROI duplication produces clean "#2" name and non-zero offset + flag toggle works
            let preDupCount = delegate.model.managedROIs.count
            let origROI = delegate.model.managedROIs[0]
            delegate.model.duplicateManagedROI(origROI.id)
            let dupROI = delegate.model.managedROIs.last
            let dupOk = (delegate.model.managedROIs.count == preDupCount + 1)
                && (dupROI?.name == "\(origROI.name) #2")
                && (dupROI?.bounds.origin != origROI.bounds.origin)
            if let dupID = dupROI?.id {
                delegate.model.toggleFlagManagedROI(dupID)
                let flaggedOk = delegate.model.managedROIs.first(where: { $0.id == dupID })?.isFlagged == true
                delegate.model.removeManagedROI(dupID)
                try check("T16-roi-duplicate-and-flag", dupOk && flaggedOk)
            }
            try check("T16-fiji-single-channel-vs-composite-macro",
                      macroSoloColor.contains("Stack.setDisplayMode(\"color\")") && !macroSoloColor.contains("Stack.setDisplayMode(\"composite\")")
                      && macroSoloGray.contains("Stack.setDisplayMode(\"grayscale\")") && !macroSoloGray.contains("Stack.setDisplayMode(\"composite\")")
                      && macroComposite.contains("Stack.setDisplayMode(\"composite\")"))
            try check("T16-roi-manager-measure-and-roiset-zip",
                      delegate.model.managedROIs.count == 3
                      && delegate.model.roiMeasurements.count == 3
                      && reloadedROIs.count == 3
                      && macroWithROIs.contains("roiManager(\"Open\""),
                      "rois=\(delegate.model.managedROIs.count), meas=\(delegate.model.roiMeasurements.count)")
            await pump(80)
            saveWindowSnapshot(win: win, model: delegate.model, to: outDir.appendingPathComponent("36_canvas_rois_fiji_lut.png"))
            await renderSwiftUISheetSnapshot(
                ROIManagerView(model: delegate.model),
                size: CGSize(width: 1080, height: 660),
                waitMs: 220,
                to: outDir.appendingPathComponent("35_roi_manager_workbench.png")
            )
            delegate.model.setCustomLUT(0, lut: nil)

            // ------------------------------------------------------------------
            // TEST 17: Live GPU Threshold Overlay (Full & ROI-Clipped) + Histogram + Particles + 2D Colocalization + Pinned 9×9 Matrix
            // ------------------------------------------------------------------
            let preThreshImg = delegate.model.canvas?.snapshotOffscreenMetalCGImage()
            delegate.model.setAnalysisScope(.fullImage)
            delegate.model.thresholdChannelIndex = 0
            delegate.model.applyAutoThreshold(.otsu)
            await pump(80)
            let redThreshImg = delegate.model.canvas?.snapshotOffscreenMetalCGImage()
            delegate.model.thresholdOverlayMode = 2 // Cyan Outline
            delegate.model.requestRedraw()
            await pump(80)
            let outlineThreshImg = delegate.model.canvas?.snapshotOffscreenMetalCGImage()
            delegate.model.runParticleAnalysis(minAreaPx: 4, restrictToROI: false)
            let liveCov = delegate.model.liveThresholdCoverage()
            // Verify pinning 9x9 pixel matrix shows real uint16 counts even without hover
            delegate.model.showPixelMatrix = true
            delegate.model.pinnedPixelMatrixCoord = PixelCoord(x: 128, y: 128)
            await pump(80)
            try check("T17-gpu-threshold-particles-and-pixel-matrix",
                      preThreshImg != nil && redThreshImg != nil && outlineThreshImg != nil
                      && pixelSignature(preThreshImg!).hash != pixelSignature(redThreshImg!).hash
                      && pixelSignature(redThreshImg!).hash != pixelSignature(outlineThreshImg!).hash
                      && delegate.model.activeAutoThresholdMethod == .otsu
                      && liveCov.percent > 5.0
                      && (delegate.model.lastParticleSummary?.particleCount ?? 0) > 0,
                      "particles=\(delegate.model.lastParticleSummary?.particleCount ?? 0), liveArea=\(String(format: "%.1f%%", liveCov.percent))")
            saveWindowSnapshot(win: win, model: delegate.model, to: outDir.appendingPathComponent("39_gpu_threshold_pixel_matrix.png"))
            delegate.model.analysisStudioTab = .threshold
            await renderSwiftUISheetSnapshot(
                AnalysisToolsView(model: delegate.model),
                size: CGSize(width: 980, height: 720),
                waitMs: 220,
                to: outDir.appendingPathComponent("37_analysis_studio_threshold.png")
            )
            // Compute cross-modality colocalization (Primary ch0 vs Partner ch0) & capture 2D Cytofluorogram screenshot
            delegate.model.runColocalization(channelA: 0, channelB: 0, usePartnerB: delegate.model.compareBundle != nil, roiID: nil)
            delegate.model.analysisStudioTab = .colocalization
            await renderSwiftUISheetSnapshot(
                AnalysisToolsView(model: delegate.model),
                size: CGSize(width: 980, height: 720),
                waitMs: 220,
                to: outDir.appendingPathComponent("38_analysis_studio_coloc.png")
            )
            try check("T17-colocalization-computed",
                      delegate.model.lastColocalization != nil
                      && delegate.model.lastColocalization!.pearsonR.isFinite
                      && FileManager.default.fileExists(atPath: outDir.appendingPathComponent("38_analysis_studio_coloc.png").path))
            // Verify ROI-scoped GPU threshold changes rendered pixels cleanly + context menu adapts to ROI & Canvas!
            if let firstROI = delegate.model.managedROIs.first {
                delegate.model.setAnalysisScope(.roi(firstROI.id))
                await pump(80)
                let scopedThreshImg = delegate.model.canvas?.snapshotOffscreenMetalCGImage()
                try check("T17-roi-scoped-gpu-threshold-clip",
                          scopedThreshImg != nil && pixelSignature(scopedThreshImg!).hash != pixelSignature(outlineThreshImg!).hash)
                let vpOrigin = delegate.model.viewOrigin
                let roiCenterDev = CGPoint(x: vpOrigin.x + firstROI.bounds.midX * delegate.model.scale,
                                           y: vpOrigin.y + firstROI.bounds.midY * delegate.model.scale)
                let roiMenu = delegate.model.buildCanvasContextMenu(atDevice: roiCenterDev)
                let roiTitles = roiMenu?.items.map(\.title) ?? []
                try check("T17-right-click-context-menu-on-roi",
                          roiTitles.contains("Copy Cropped PNG to Clipboard")
                          && roiTitles.contains("Run Cellpose on This ROI…")
                          && roiTitles.contains("Delete ROI"),
                          "items=\(roiTitles.count)")
                delegate.model.setAnalysisScope(.fullImage)
            }
            // Leave ROIs & threshold ON intentionally right before T18 loads a DIFFERENT image —
            // T18 MUST verify zero ROI/threshold leakage into the newly opened image!
            delegate.model.showPixelMatrix = false
            delegate.model.pinnedPixelMatrixCoord = nil
            await pump(60)

            // ------------------------------------------------------------------
            // TEST 18: 8-Channel Multiplex on Metal GPU + Native .npy & .fgproject Round-Trip
            // ------------------------------------------------------------------
            let npy8URL = outDir.appendingPathComponent("multiplex_8ch.npy")
            let mw = 256, mh = 256, mc = 8
            var npyHdr = "{'descr': '<u2', 'fortran_order': False, 'shape': (\(mc), \(mh), \(mw)), }"
            while (10 + npyHdr.utf8.count + 1) % 64 != 0 { npyHdr.append(" ") }
            npyHdr.append("\n")
            var npyBytes = Data([0x93, 0x4E, 0x55, 0x4D, 0x50, 0x59, 0x01, 0x00])
            var hdrLen16 = UInt16(npyHdr.utf8.count).littleEndian
            npyBytes.append(Data(bytes: &hdrLen16, count: 2))
            npyBytes.append(Data(npyHdr.utf8))
            for ch in 0..<mc {
                let cx = 40 + (ch % 4) * 58
                let cy = 64 + (ch / 4) * 120
                for y in 0..<mh {
                    for x in 0..<mw {
                        let d2 = Double((x - cx) * (x - cx) + (y - cy) * (y - cy))
                        let val = UInt16(clamping: Int(300.0 + 18000.0 * exp(-d2 / 420.0)))
                        var le = val.littleEndian
                        npyBytes.append(Data(bytes: &le, count: 2))
                    }
                }
            }
            try npyBytes.write(to: npy8URL)
            delegate.model.reload(urls: [npy8URL])
            guard await waitUntil(timeoutSec: 8.0, { delegate.model.bundle?.channels.count == 8 && !delegate.model.isLoading }) else {
                throw Failure(description: "T18 8-channel .npy failed to load")
            }
            try check("T18-rois-never-leak-into-new-image",
                      delegate.model.managedROIs.isEmpty
                      && delegate.model.selectedROIID == nil
                      && !delegate.model.thresholdEnabled
                      && delegate.model.analysisScope == .fullImage,
                      "rois=\(delegate.model.managedROIs.count), thresh=\(delegate.model.thresholdEnabled)")

            // Verify Threshold -> Live Label Mask + Promote Mask Cell -> Polygon ROI + Standalone Cellpose runner discovery!
            delegate.model.applyAutoThreshold(.otsu)
            delegate.model.convertThresholdToMaskOverlay(minAreaPx: 4)
            let promotedCellROI = delegate.model.promoteMaskCellToROI(cellID: 1)
            delegate.model.openRunner(.cellpose)
            await pump(100)
            let hasCellposePreview = delegate.model.runner.commandPreview(bundle: delegate.model.bundle).contains("fieldglass_cellpose.py")
            delegate.model.showRunnerSheet = false
            try check("T18-threshold-mask-promote-cell-roi-and-cellpose-runner",
                      delegate.model.hasActiveSegmentationMask
                      && promotedCellROI != nil
                      && hasCellposePreview,
                      "cells=\(delegate.model.bundle?.maskCellCount ?? 0), roi=\(promotedCellROI?.name ?? "nil")")
            delegate.model.clearAllManagedROIs()

            await pump(120)
            let img8All = delegate.model.canvas?.snapshotOffscreenMetalCGImage()
            delegate.model.toggleVisibility(7) // mute channel 8 (proves channels > 6 are genuinely rendered on Metal!)
            await pump(80)
            let img8Muted7 = delegate.model.canvas?.snapshotOffscreenMetalCGImage()
            delegate.model.toggleVisibility(7)
            await pump(60)
            let fgProjURL = outDir.appendingPathComponent("T18_session.fgproject")
            if let sess = delegate.model.buildProjectSession() {
                try sess.save(to: fgProjURL)
            }
            let sessReloaded = try FieldglassProjectSession.load(from: fgProjURL)
            try check("T18-8ch-multiplex-metal-npy-and-fgproject",
                      delegate.model.bundle?.channels.count == 8
                      && img8All != nil && img8Muted7 != nil
                      && pixelSignature(img8All!).hash != pixelSignature(img8Muted7!).hash
                      && sessReloaded.primaryPaths.count == 1,
                      "ch=\(delegate.model.bundle?.channels.count ?? 0)")
            saveWindowSnapshot(win: win, model: delegate.model, to: outDir.appendingPathComponent("40_8ch_multiplex_metal.png"))

            // ------------------------------------------------------------------
            // TEST 19: v1.3.0 UX Suite — Compact Channel Cards, Masks & Cellpose Manager, ROI Manager,
            //          9×9 Pixel Matrix, Keyboard Shortcuts Overlay, Tabbed Preferences & Native Undo/Redo
            // ------------------------------------------------------------------
            delegate.model.windowManager = delegate.workbenchWindows

            // 19a: Compact Channel Cards toggle -> capture -> restore
            let savedCompactOverride = delegate.model.compactChannelCardsOverride
            delegate.model.setCompactChannelCards(true)
            await pump(140)
            try check("T19-compact-channel-cards-on", delegate.model.effectiveCompactChannelCards)
            saveWindowSnapshot(win: win, model: delegate.model, to: outDir.appendingPathComponent("41_compact_channel_cards.png"))
            delegate.model.setCompactChannelCards(savedCompactOverride)
            await pump(80)

            // 19b: Masks & Cellpose Manager -> extract stats -> capture -> close
            delegate.model.syncMaskLayersFromBundle()
            delegate.model.openMaskManager()
            delegate.model.extractActiveMaskStats()
            let maskStatsReady = await waitUntil(timeoutSec: 5.0) {
                !delegate.model.isExtractingMaskStats && delegate.model.lastMaskStats != nil
            }
            try check("T19-mask-manager-open-and-stats",
                      delegate.model.openWorkbenchWindows.contains(.maskManager)
                      && maskStatsReady
                      && (delegate.model.lastMaskStats?.objectCount ?? 0) > 0,
                      "objects=\(delegate.model.lastMaskStats?.objectCount ?? 0)")
            await renderSwiftUISheetSnapshot(
                MaskManagerView(model: delegate.model),
                size: CGSize(width: 1120, height: 690),
                waitMs: 240,
                to: outDir.appendingPathComponent("mask_manager.png")
            )
            try check("T19-mask-manager-snapshot",
                      fm.fileExists(atPath: outDir.appendingPathComponent("mask_manager.png").path))
            delegate.model.closeSubwindow(.maskManager)
            await pump(80)
            try check("T19-mask-manager-closed",
                      !delegate.model.openWorkbenchWindows.contains(.maskManager)
                      && delegate.workbenchWindows.window(for: .maskManager) == nil)

            // 19c: Native Undo / Redo (⌘Z / ⇧⌘Z) on Managed ROIs
            delegate.model.clearUndoHistory()
            let roiCountStart = delegate.model.managedROIs.count
            delegate.model.addManagedROI(ImageJROI.rectangle(
                name: "Nucleus 1", rect: CGRect(x: 32, y: 32, width: 64, height: 64), colorARGB: 0xFF34D399
            ))
            let roiCountAdded = delegate.model.managedROIs.count
            delegate.model.performUndo()
            let roiCountAfterUndo = delegate.model.managedROIs.count
            delegate.model.performRedo()
            let roiCountAfterRedo = delegate.model.managedROIs.count
            try check("T19-native-undo-redo-roi",
                      roiCountAdded == roiCountStart + 1
                      && roiCountAfterUndo == roiCountStart
                      && roiCountAfterRedo == roiCountStart + 1,
                      "start=\(roiCountStart) added=\(roiCountAdded) undo=\(roiCountAfterUndo) redo=\(roiCountAfterRedo)")

            // 19d: ROI Manager v1.3 -> capture -> close
            delegate.model.openROIManager()
            await pump(140)
            try check("T19-roi-manager-open", delegate.model.openWorkbenchWindows.contains(.roiManager))
            await renderSwiftUISheetSnapshot(
                ROIManagerView(model: delegate.model),
                size: CGSize(width: 1140, height: 690),
                waitMs: 220,
                to: outDir.appendingPathComponent("roi_manager_v13.png")
            )
            try check("T19-roi-manager-v13-snapshot",
                      fm.fileExists(atPath: outDir.appendingPathComponent("roi_manager_v13.png").path))
            delegate.model.closeSubwindow(.roiManager)
            await pump(80)
            try check("T19-roi-manager-closed",
                      !delegate.model.openWorkbenchWindows.contains(.roiManager)
                      && delegate.workbenchWindows.window(for: .roiManager) == nil)

            // 19e: 9×9 Pixel Matrix pinned highlight -> capture -> turn off
            delegate.model.showPixelMatrix = true
            delegate.model.pinnedPixelMatrixCoord = PixelCoord(x: 64, y: 64)
            await pump(120)
            try check("T19-pixel-matrix-pinned",
                      delegate.model.showPixelMatrix && delegate.model.pinnedPixelMatrixCoord == PixelCoord(x: 64, y: 64))
            saveWindowSnapshot(win: win, model: delegate.model, to: outDir.appendingPathComponent("pixel_matrix_highlight.png"))
            delegate.model.showPixelMatrix = false
            delegate.model.pinnedPixelMatrixCoord = nil
            await pump(60)

            // 19f: Interactive Visual Keyboard Overlay Visualizer -> capture -> close
            delegate.model.openShortcuts()
            await pump(120)
            try check("T19-shortcuts-overlay-open", delegate.model.openWorkbenchWindows.contains(.shortcuts))
            await renderSwiftUISheetSnapshot(
                ShortcutsOverlayView(model: delegate.model),
                size: CGSize(width: 860, height: 640),
                waitMs: 180,
                to: outDir.appendingPathComponent("shortcuts_overlay.png")
            )
            await renderSwiftUISheetSnapshot(
                ShortcutsOverlayView(model: delegate.model, initialMode: .keyboardMap),
                size: CGSize(width: 860, height: 640),
                waitMs: 180,
                to: outDir.appendingPathComponent("shortcuts_keyboard_map.png")
            )
            try check("T19-shortcuts-overlay-snapshot",
                      fm.fileExists(atPath: outDir.appendingPathComponent("shortcuts_overlay.png").path)
                      && fm.fileExists(atPath: outDir.appendingPathComponent("shortcuts_keyboard_map.png").path))
            delegate.model.closeSubwindow(.shortcuts)
            await pump(80)
            try check("T19-shortcuts-overlay-closed",
                      !delegate.model.openWorkbenchWindows.contains(.shortcuts)
                      && delegate.workbenchWindows.window(for: .shortcuts) == nil)

            // 19g: Tabbed Preferences Window -> capture -> close
            delegate.model.openPreferences()
            await pump(120)
            try check("T19-preferences-open", delegate.model.openWorkbenchWindows.contains(.preferences))
            await renderSwiftUISheetSnapshot(
                PreferencesView(model: delegate.model),
                size: CGSize(width: 720, height: 540),
                waitMs: 180,
                to: outDir.appendingPathComponent("preferences.png")
            )
            try check("T19-preferences-snapshot",
                      fm.fileExists(atPath: outDir.appendingPathComponent("preferences.png").path))
            delegate.model.closeSubwindow(.preferences)
            await pump(80)
            try check("T19-preferences-closed",
                      !delegate.model.openWorkbenchWindows.contains(.preferences)
                      && delegate.workbenchWindows.window(for: .preferences) == nil)

            // 19h: Multi-Layer Spot Manager (5 runs) + Investigator 5-run non-overflow snapshot + layer removal
            if let b = delegate.model.bundle {
                let firstNm = b.channels.first?.wavelengthNm
                let firstLabel = b.channels.first?.label ?? "Ch 1"
                var sampleSpots: [SpotiflowSpot] = []
                for i in 1...12 {
                    let px = Double(20 + i * 16)
                    let py = Double(30 + (i % 4) * 40)
                    let prob = 0.72 + Double(i % 5) * 0.05
                    let peak = UInt16(4000 + i * 350)
                    sampleSpots.append(SpotiflowSpot(
                        id: i, xPx: px, yPx: py, zPx: nil, probability: prob,
                        wavelengthNm: firstNm, channelLabel: firstLabel, cellID: 1, peakIntensity: peak
                    ))
                }
                let chSum = SpotiflowChannelSummary(
                    id: "lbl-Ch 1", wavelengthNm: b.channels.first?.wavelengthNm,
                    label: b.channels.first?.label ?? "Ch 1",
                    csvURL: b.sourceDirectory, heatmapURL: nil,
                    totalSpots: sampleSpots.count, medianProbability: 0.82, meanProbability: 0.82,
                    spotsInCells: sampleSpots.count, spotsOutsideCells: 0
                )
                for rIdx in 1...5 {
                    let ds = SpotiflowDataset(
                        sourceDirectory: b.sourceDirectory,
                        channels: [chSum],
                        spots: sampleSpots,
                        defaultThreshold: 0.5,
                        modelName: rIdx == 1 ? "Spotiflow" : "RadialSymmetry (σ=1.5)"
                    )
                    let run = SpotiflowRun(
                        id: "selftest-spot-layer-\(rIdx)",
                        name: rIdx == 1 ? "Spotiflow general" : "RadialSymmetry (σ=1.5) #\(rIdx)",
                        modelName: rIdx == 1 ? "Spotiflow" : "RadialSymmetry",
                        directory: b.sourceDirectory,
                        dataset: ds
                    )
                    delegate.model.customSpotiflowRuns.append(run)
                }
                delegate.model.activeSpotiflowRunID = "selftest-spot-layer-1"
                delegate.model.showSpotiflowOverlay = true
                delegate.model.openSpotManager()
                await pump(140)
                try check("T19-spot-manager-5-layers",
                          delegate.model.openWorkbenchWindows.contains(.spotManager)
                          && delegate.model.allSpotiflowRuns.count >= 5)
                await renderSwiftUISheetSnapshot(
                    SpotManagerView(model: delegate.model),
                    size: CGSize(width: 1120, height: 680),
                    waitMs: 180,
                    to: outDir.appendingPathComponent("spot_manager.png")
                )
                try check("T19-spot-manager-snapshot",
                          fm.fileExists(atPath: outDir.appendingPathComponent("spot_manager.png").path))
                delegate.model.activeSpotsTab = .inspector
                await pump(100)
                await renderSwiftUISheetSnapshot(
                    SpotManagerView(model: delegate.model),
                    size: CGSize(width: 1120, height: 680),
                    waitMs: 180,
                    to: outDir.appendingPathComponent("spotiflow_investigator_5runs.png")
                )
                delegate.model.activeSpotsTab = .layers
                try check("T19-investigator-5runs-snapshot",
                          fm.fileExists(atPath: outDir.appendingPathComponent("spotiflow_investigator_5runs.png").path))
                let beforeRemove = delegate.model.allSpotiflowRuns.count
                delegate.model.removeSpotLayer("selftest-spot-layer-5")
                await pump(80)
                try check("T19-spot-layer-removal", delegate.model.allSpotiflowRuns.count == beforeRemove - 1)
                delegate.model.closeSubwindow(.spotManager)
                await pump(80)
                try check("T19-spot-manager-closed",
                          !delegate.model.openWorkbenchWindows.contains(.spotManager)
                          && delegate.workbenchWindows.window(for: .spotManager) == nil)
            }

            delegate.model.clearAllManagedROIs()
            delegate.model.clearUndoHistory()

            // ------------------------------------------------------------------
            // TEST 20: Simple | Advanced Mode + Folder Image Scrubber + 1020x660 Min-Size Audit
            // ------------------------------------------------------------------
            let folderDir = outDir.appendingPathComponent("t20_folder_eval", isDirectory: true)
            try? fm.removeItem(at: folderDir)
            try? fm.createDirectory(at: folderDir, withIntermediateDirectories: true)
            do {
                let tw = 256, th = 256
                var createdURLs: [URL] = []
                for idx in 1...3 {
                    var planes: [[UInt16]] = []
                    for ch in 0..<4 {
                        var px = [UInt16](repeating: 120, count: tw * th)
                        let cx = 64 + ((idx * 47 + ch * 31) % 128)
                        let cy = 64 + ((idx * 29 + ch * 43) % 128)
                        for y in 0..<th {
                            for x in 0..<tw {
                                let dx = Double(x - cx), dy = Double(y - cy)
                                let r2 = dx * dx + dy * dy
                                let val = 180.0 + 42000.0 * exp(-r2 / Double(180 + ch * 90))
                                px[y * tw + x] = UInt16(min(65535, Int(val)))
                            }
                        }
                        planes.append(px)
                    }
                    let tints: [ChannelTint] = [.blue, .green, .magenta, .cyan]
                    let labels = ["405 nm", "488 nm", "561 nm", "637 nm"]
                    let wls = [405, 488, 561, 637]
                    let dst = folderDir.appendingPathComponent(String(format: "sample_%02d_multichannel.tif", idx))
                    var loadedChannels: [LoadedChannel] = []
                    for ch in 0..<4 {
                        let meta = TIFFMetadata(width: tw, height: th, bitsPerSample: 16, samplesPerPixel: 1,
                                                compression: 1, photometricInterpretation: 1, isBigEndian: false,
                                                ifdOffset: 0, imageDescription: nil, pageIndex: ch, totalPages: 4,
                                                channelName: labels[ch], physicalSizeXUm: 0.212, physicalSizeYUm: 0.212,
                                                fileFormat: "ImageJ")
                        let plane = TIFFPlane(url: dst, metadata: meta, pixels: planes[ch])
                        let stats = HistogramMath.computeStats(pixels: planes[ch])
                        let display = ChannelDisplaySettings(blackPoint: 100, whitePoint: 28000, gamma: 1.0,
                                                             tint: tints[ch], lut: .tint, isVisible: true)
                        loadedChannels.append(LoadedChannel(index: ch, label: labels[ch], wavelengthNm: wls[ch],
                                                            plane: plane, stats: stats,
                                                            rawSiblingURL: nil, rawPlane: nil, display: display))
                    }
                    let synthBundle = ChannelBundle(
                        title: dst.deletingPathExtension().lastPathComponent,
                        sourceDirectory: folderDir,
                        width: tw, height: th,
                        channels: loadedChannels,
                        physicalSizeXUm: 0.212, physicalSizeYUm: 0.212,
                        fileFormat: "ImageJ",
                        sourceURLs: [dst]
                    )
                    try HeadlessExporter.writeRaw16BitTIFF(bundle: synthBundle, to: dst, showRaw: false, preserveAllChannels: true)
                    createdURLs.append(dst)
                }
                let prevPref = delegate.model.workspaceModePreference
                delegate.model.setWorkspaceModePreference(.auto)
                delegate.application(NSApp, open: [createdURLs[0]])
                let loadedT20 = await waitUntil { !delegate.model.isLoading && delegate.model.bundle != nil && delegate.model.folderTIFFs.count == 3 }
                try check("T20-folder-open-and-auto-simple",
                          loadedT20 && delegate.model.isSimpleMode && delegate.model.folderTIFFs.count == 3 && delegate.model.folderIndex == 0,
                          "mode=\(delegate.model.workspaceMode.rawValue), folder=\(delegate.model.folderPositionLabel ?? "nil")")
                await pump(180)
                delegate.model.canvas?.reportViewportNow()
                await pump(140)
                saveWindowSnapshot(win: win, model: delegate.model, to: outDir.appendingPathComponent("30_simple_mode_folder_scrubber.png"))

                delegate.model.stepFolder(by: 1)
                let stepped = await waitUntil { !delegate.model.isLoading && delegate.model.folderIndex == 1 }
                try check("T20-folder-step-next", stepped && delegate.model.folderIndex == 1)

                delegate.model.openFolderImage(at: 2)
                let jumped = await waitUntil { !delegate.model.isLoading && delegate.model.folderIndex == 2 }
                try check("T20-folder-jump-index", jumped && delegate.model.folderIndex == 2)

                let savedFrame = win.frame
                win.setContentSize(NSSize(width: 1020, height: 660))
                await pump(180)
                delegate.model.canvas?.reportViewportNow()
                await pump(140)
                saveWindowSnapshot(win: win, model: delegate.model, to: outDir.appendingPathComponent("31_narrow_1020x660_simple.png"))

                delegate.model.toggleWorkspaceMode()
                await pump(180)
                delegate.model.canvas?.reportViewportNow()
                await pump(140)
                try check("T20-toggle-to-advanced", !delegate.model.isSimpleMode && delegate.model.workspaceMode == .advanced)
                saveWindowSnapshot(win: win, model: delegate.model, to: outDir.appendingPathComponent("32_narrow_1020x660_advanced.png"))

                win.setFrame(savedFrame, display: true)
                delegate.model.setWorkspaceModePreference(prevPref)
                try? fm.removeItem(at: folderDir)
            }

            // ------------------------------------------------------------------
            // TEST 21: Built-In 4-Channel Sample Dataset Showcase
            // ------------------------------------------------------------------
            do {
                delegate.model.openSampleDataset()
                let loadedT21 = await waitUntil(timeoutSec: 15.0) {
                    !delegate.model.isLoading
                        && delegate.model.bundle != nil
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

                // ------------------------------------------------------------------
                // TEST 22: ROI Mask Layer Preservation, Spot Channel Selection & Window Resize Stress Audit
                // ------------------------------------------------------------------
                if let sampleB = delegate.model.bundle {
                    // 22a: Adding a new ROI-cropped mask layer MUST preserve the primary mask layer (even if maskLayers was not pre-synced!).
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

                        // Capture Retina snapshot of streamlined Masks Manager at standard & min size
                        await renderSwiftUISheetSnapshot(
                            MaskManagerView(model: delegate.model),
                            size: CGSize(width: 1120, height: 680),
                            waitMs: 180,
                            to: outDir.appendingPathComponent("34_masks_manager_redesigned.png")
                        )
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
                }
            }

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
        let host = makeResizableHostingView(view.preferredColorScheme(.dark))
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

    // MARK: - 100% Synthetic .fgspatial Fixture Generator for T14 GPU Self-Test

    private static func writeSyntheticSpatialBundle(at bundleDir: URL, width: Int, height: Int, pointCount: Int) throws {
        let fm = FileManager.default
        try? fm.removeItem(at: bundleDir)
        try fm.createDirectory(at: bundleDir.appendingPathComponent("masks", isDirectory: true), withIntermediateDirectories: true)
        try fm.createDirectory(at: bundleDir.appendingPathComponent("transcripts", isDirectory: true), withIntermediateDirectories: true)

        // Synthetic 16-bit primary and slightly shifted partner nuclei images
        var imgA = [UInt16](repeating: 400, count: width * height)
        var imgB = [UInt16](repeating: 400, count: width * height)
        var maskA = [UInt32](repeating: 0, count: width * height)
        var maskB = [UInt32](repeating: 0, count: width * height)

        let gridN = 8
        let cellStepX = width / gridN
        let cellStepY = height / gridN
        var nextID: UInt32 = 70_001
        for gy in 0..<gridN {
            for gx in 0..<gridN {
                let cx = gx * cellStepX + cellStepX / 2
                let cy = gy * cellStepY + cellStepY / 2
                let r = min(cellStepX, cellStepY) / 3
                let cid = nextID
                nextID += 1
                let splitRight = (gx + gy) % 3 == 0
                for dy in -r...r {
                    for dx in -r...r {
                        let d2 = dx * dx + dy * dy
                        guard d2 <= r * r else { continue }
                        let px = cx + dx, py = cy + dy
                        if px >= 0, px < width, py >= 0, py < height {
                            let val = UInt16(clamping: 12_000 + (r * r - d2) * 80)
                            imgA[py * width + px] = val
                            maskA[py * width + px] = cid
                            maskB[py * width + px] = (splitRight && dx > 2) ? (cid + 10_000) : cid
                        }
                        let sx = px + 3, sy = py - 2
                        if sx >= 0, sx < width, sy >= 0, sy < height {
                            imgB[sy * width + sx] = UInt16(clamping: 11_500 + (r * r - d2) * 75)
                        }
                    }
                }
            }
        }

        try writeSyntheticGrayscale16TIFF(width: width, height: height, pixels: imgA, to: bundleDir.appendingPathComponent("primary_dapi.tif"))
        try writeSyntheticGrayscale16TIFF(width: width, height: height, pixels: imgB, to: bundleDir.appendingPathComponent("partner_confocal.tif"))

        func writeU32(_ arr: [UInt32], to url: URL) throws {
            var d = Data(count: arr.count * 4)
            d.withUnsafeMutableBytes { raw in
                for (i, v) in arr.enumerated() {
                    raw.storeBytes(of: v.littleEndian, toByteOffset: i * 4, as: UInt32.self)
                }
            }
            try d.write(to: url)
        }
        try writeU32(maskA, to: bundleDir.appendingPathComponent("masks/seg_vendor.u32bin"))
        try writeU32(maskB, to: bundleDir.appendingPathComponent("masks/seg_confocal.u32bin"))

        // 32x32 float32 registration error grid
        let ew = 32, eh = 32
        var errBytes = Data(count: ew * eh * 4)
        errBytes.withUnsafeMutableBytes { raw in
            for y in 0..<eh {
                for x in 0..<ew {
                    let fx = 2.2 * Double(x) / Double(ew)
                    let fy = 0.8 * Double(y) / Double(eh)
                    let v = Float(0.15 + fx + fy)
                    raw.storeBytes(of: v.bitPattern.littleEndian, toByteOffset: (y * ew + x) * 4, as: UInt32.self)
                }
            }
        }
        try errBytes.write(to: bundleDir.appendingPathComponent("registration_error_um.f32bin"))

        // 250,000 deterministic synthetic transcripts
        var points: [SpatialPointGPU] = []
        points.reserveCapacity(pointCount)
        var rng: UInt64 = 0x5EED_CAFE_1234_5678
        func nextU32() -> UInt32 {
            rng = rng &* 6364136223846793005 &+ 1442695040888963407
            return UInt32(truncatingIfNeeded: rng >> 32)
        }
        for i in 0..<pointCount {
            let rx = Float(nextU32() % UInt32(width * 10)) / 10.0
            let ry = Float(nextU32() % UInt32(height * 10)) / 10.0
            let rz = Float(nextU32() % 60) / 10.0
            let gid = UInt16(i % 8)
            let qv100 = UInt16(1500 + (nextU32() % 2500))
            let ix = min(width - 1, max(0, Int(rx)))
            let iy = min(height - 1, max(0, Int(ry)))
            let cA = maskA[iy * width + ix]
            let cB = maskB[iy * width + ix]
            let reass = cA != cB
            let stab: UInt16 = reass ? UInt16(200 + (nextU32() % 450)) : UInt16(820 + (nextU32() % 180))
            var flags: UInt16 = 0
            if reass { flags |= SpatialPointGPU.flagReassigned }
            if cA > 0 { flags |= SpatialPointGPU.flagOverlapsNucleus }
            if i % 25 == 0 { flags |= SpatialPointGPU.flagVerticalZConflict }
            points.append(SpatialPointGPU(
                x: rx, y: ry, z: rz, geneId: gid, qv100: qv100,
                cellA: cA, cellB: cB, stability1000: stab, flags: flags
            ))
        }
        try SpatialMappedPoints.encode(points).write(to: bundleDir.appendingPathComponent("transcripts/points.fgpts"))

        let paletteHex: [UInt32] = [0xFF4D6D, 0x2CEAA3, 0x38BDF8, 0xFACC15, 0xC084FC, 0xFB923C, 0xF472B6, 0xA3E635]
        let genesArr: [[String: Any]] = (0..<8).map { g in
            ["id": g, "name": "SYN_GENE_\(g + 1)", "total_count": pointCount / 8, "color_hex": paletteHex[g]]
        }
        try JSONSerialization.data(withJSONObject: genesArr, options: [.prettyPrinted])
            .write(to: bundleDir.appendingPathComponent("transcripts/genes.json"))

        let regJSON = """
        {
          "method": "affine_bspline",
          "error_map_path": "registration_error_um.f32bin",
          "error_map_width": \(ew),
          "error_map_height": \(eh),
          "median_error_um": 0.85,
          "p95_error_um": 2.65,
          "max_error_um": 3.15,
          "matched_nuclei": 58,
          "unmatched_nuclei": 4,
          "ambiguous_nuclei": 2,
          "unresolved_fraction": 0.03,
          "landmarks": [
            {"id": "L1", "x_px": 128.0, "y_px": 128.0, "residual_um": 0.48, "status": "matched"},
            {"id": "L2", "x_px": 384.0, "y_px": 320.0, "residual_um": 1.62, "status": "matched"}
          ]
        }
        """
        try Data(regJSON.utf8).write(to: bundleDir.appendingPathComponent("registration.json"))

        let diffJSON = """
        {
          "mask_a_id": "vendor",
          "mask_b_id": "confocal",
          "total_transcripts": \(pointCount),
          "reassigned_transcripts": \(pointCount / 7),
          "reassigned_fraction": 0.143,
          "matched_1to1": 44,
          "split_count": 14,
          "merge_count": 6,
          "mean_stability": 0.81
        }
        """
        try Data(diffJSON.utf8).write(to: bundleDir.appendingPathComponent("masks/mask_diff_summary.json"))

        let roisJSON = """
        [
          {"id": "roi_01", "rank": 1, "bbox_px": [64, 64, 224, 224], "u_score": 0.94, "ambiguity": 0.81, "reason": "Split nuclei + high registration drift", "status": "pending"},
          {"id": "roi_02", "rank": 2, "bbox_px": [256, 256, 416, 416], "u_score": 0.79, "ambiguity": 0.66, "reason": "Vertical Z-conflict hotspot", "status": "pending"}
        ]
        """
        try Data(roisJSON.utf8).write(to: bundleDir.appendingPathComponent("priority_rois.json"))

        let manifestJSON = """
        {
          "schema": "fieldglass-spatial/v1",
          "study_name": "Synthetic GPU Companion Test",
          "width_px": \(width),
          "height_px": \(height),
          "pixel_size_um": 0.2125,
          "z_step_um": 0.5,
          "primary_image": "primary_dapi.tif",
          "partner_image": "partner_confocal.tif",
          "primary_label": "Widefield DAPI",
          "partner_label": "Confocal DAPI",
          "registration_path": "registration.json",
          "masks": [
            {"id": "vendor", "label": "Vendor Zarr", "tool": "xoa", "path": "masks/seg_vendor.u32bin", "format": "u32bin", "width": \(width), "height": \(height), "cell_count": 64},
            {"id": "confocal", "label": "Confocal Cellpose", "tool": "cellpose", "path": "masks/seg_confocal.u32bin", "format": "u32bin", "width": \(width), "height": \(height), "cell_count": 85}
          ],
          "default_mask_a": "vendor",
          "default_mask_b": "confocal",
          "mask_diff_path": "masks/mask_diff_summary.json",
          "genes_path": "transcripts/genes.json",
          "points_path": "transcripts/points.fgpts",
          "point_count": \(pointCount),
          "priority_rois_path": "priority_rois.json",
          "adjudications_path": "adjudications.jsonl"
        }
        """
        try Data(manifestJSON.utf8).write(to: bundleDir.appendingPathComponent("manifest.json"))
    }

    private static func writeSyntheticGrayscale16TIFF(width: Int, height: Int, pixels: [UInt16], to url: URL) throws {
        var data = Data()
        data.append(contentsOf: [0x49, 0x49, 42, 0])
        let pixelStart: UInt32 = 8
        let pixelByteCount = UInt32(width * height * 2)
        var ifdOffset = (pixelStart + pixelByteCount).littleEndian
        withUnsafeBytes(of: &ifdOffset) { data.append(contentsOf: $0) }
        var pxBytes = Data(count: Int(pixelByteCount))
        pxBytes.withUnsafeMutableBytes { raw in
            for (i, v) in pixels.enumerated() {
                raw.storeBytes(of: v.littleEndian, toByteOffset: i * 2, as: UInt16.self)
            }
        }
        data.append(pxBytes)
        let tags: [(UInt16, UInt16, UInt32, UInt32)] = [
            (256, 4, 1, UInt32(width)),
            (257, 4, 1, UInt32(height)),
            (258, 3, 1, 16),
            (259, 3, 1, 1),
            (262, 3, 1, 1),
            (273, 4, 1, pixelStart),
            (277, 3, 1, 1),
            (278, 4, 1, UInt32(height)),
            (279, 4, 1, pixelByteCount),
        ]
        var count = UInt16(tags.count).littleEndian
        withUnsafeBytes(of: &count) { data.append(contentsOf: $0) }
        for (id, ty, cnt, val) in tags {
            var a = id.littleEndian, b = ty.littleEndian, c = cnt.littleEndian, d = val.littleEndian
            withUnsafeBytes(of: &a) { data.append(contentsOf: $0) }
            withUnsafeBytes(of: &b) { data.append(contentsOf: $0) }
            withUnsafeBytes(of: &c) { data.append(contentsOf: $0) }
            withUnsafeBytes(of: &d) { data.append(contentsOf: $0) }
        }
        var nextZero: UInt32 = 0
        withUnsafeBytes(of: &nextZero) { data.append(contentsOf: $0) }
        try data.write(to: url)
    }

    private static func writeSyntheticMultiChannel16TIFF(
        width: Int,
        height: Int,
        channels: [[UInt16]],
        to url: URL
    ) throws {
        guard !channels.isEmpty else { return }
        let descStr = "ImageJ=1.54\nimages=\(channels.count)\nchannels=\(channels.count)\nslices=1\nframes=1\n\0"
        let descBytes = Array(descStr.utf8)
        let ifdOffset: UInt32 = 8
        let tagCount: UInt16 = 10
        let descOffset: UInt32 = ifdOffset + 2 + UInt32(tagCount) * 12 + 4
        var pixelStart: UInt32 = descOffset + UInt32(descBytes.count)
        if pixelStart % 2 != 0 { pixelStart += 1 }
        let planeByteCount = UInt32(width * height * 2)

        var data = Data()
        data.append(contentsOf: [0x49, 0x49, 42, 0])
        var ifdOffLE = ifdOffset.littleEndian
        withUnsafeBytes(of: &ifdOffLE) { data.append(contentsOf: $0) }

        // Sorted TIFF 6.0 tags (256..279)
        let tags: [(UInt16, UInt16, UInt32, UInt32)] = [
            (256, 4, 1, UInt32(width)),
            (257, 4, 1, UInt32(height)),
            (258, 3, 1, 16),
            (259, 3, 1, 1),
            (262, 3, 1, 1),
            (270, 2, UInt32(descBytes.count), descOffset),
            (273, 4, 1, pixelStart),
            (277, 3, 1, 1),
            (278, 4, 1, UInt32(height)),
            (279, 4, 1, planeByteCount),
        ]
        var countLE = tagCount.littleEndian
        withUnsafeBytes(of: &countLE) { data.append(contentsOf: $0) }
        for (id, ty, cnt, val) in tags {
            var a = id.littleEndian, b = ty.littleEndian, c = cnt.littleEndian, d = val.littleEndian
            withUnsafeBytes(of: &a) { data.append(contentsOf: $0) }
            withUnsafeBytes(of: &b) { data.append(contentsOf: $0) }
            withUnsafeBytes(of: &c) { data.append(contentsOf: $0) }
            withUnsafeBytes(of: &d) { data.append(contentsOf: $0) }
        }
        var nextZero: UInt32 = 0
        withUnsafeBytes(of: &nextZero) { data.append(contentsOf: $0) }
        data.append(contentsOf: descBytes)
        while UInt32(data.count) < pixelStart { data.append(0) }

        for plane in channels {
            var pxBytes = Data(count: Int(planeByteCount))
            pxBytes.withUnsafeMutableBytes { raw in
                for (i, v) in plane.enumerated() {
                    raw.storeBytes(of: v.littleEndian, toByteOffset: i * 2, as: UInt16.self)
                }
            }
            data.append(pxBytes)
        }
        try data.write(to: url)
    }

    private static func writeSyntheticMultiChannelSpatialBundle(at bundleDir: URL, width: Int, height: Int) throws {
        let fm = FileManager.default
        try? fm.removeItem(at: bundleDir)
        try fm.createDirectory(at: bundleDir.appendingPathComponent("images", isDirectory: true), withIntermediateDirectories: true)

        // Primary widefield DAPI (~400..5500) vs 4-channel confocal partner (~900..23000) to test independent windowing!
        var primary = [UInt16](repeating: 380, count: width * height)
        var ch0Dapi = [UInt16](repeating: 900, count: width * height)
        var ch1Green = [UInt16](repeating: 500, count: width * height)
        var ch2Orange = [UInt16](repeating: 500, count: width * height)
        var ch3Magenta = [UInt16](repeating: 500, count: width * height)

        let gridN = 6
        let stepX = width / gridN
        let stepY = height / gridN
        for gy in 0..<gridN {
            for gx in 0..<gridN {
                let cx = gx * stepX + stepX / 2
                let cy = gy * stepY + stepY / 2
                let r = min(stepX, stepY) / 3
                for dy in -r...r {
                    for dx in -r...r {
                        let d2 = dx * dx + dy * dy
                        guard d2 <= r * r else { continue }
                        let px = cx + dx, py = cy + dy
                        if px >= 0, px < width, py >= 0, py < height {
                            primary[py * width + px] = UInt16(clamping: 2_000 + (r * r - d2) * 18)
                            ch0Dapi[py * width + px] = UInt16(clamping: 9_000 + (r * r - d2) * 55)
                            if abs(dx - 5) <= 4 && abs(dy - 3) <= 4 {
                                ch1Green[py * width + px] = 19_500
                            }
                            if abs(dx + 6) <= 3 && abs(dy + 4) <= 3 {
                                ch2Orange[py * width + px] = 21_000
                            }
                            if abs(dx) <= 3 && abs(dy - 7) <= 3 {
                                ch3Magenta[py * width + px] = 22_000
                            }
                        }
                    }
                }
            }
        }

        try writeSyntheticGrayscale16TIFF(width: width, height: height, pixels: primary, to: bundleDir.appendingPathComponent("images/primary.tif"))
        try writeSyntheticMultiChannel16TIFF(
            width: width, height: height,
            channels: [ch0Dapi, ch1Green, ch2Orange, ch3Magenta],
            to: bundleDir.appendingPathComponent("images/partner.tif")
        )

        let bwCSV = """
        "Pt-0","true",80.0,80.0,82.0,79.0
        "Pt-1","true",420.0,90.0,421.5,89.0
        "Pt-2","true",85.0,415.0,86.5,414.5
        "Pt-3","true",415.0,420.0,416.0,419.0
        """
        try Data(bwCSV.utf8).write(to: bundleDir.appendingPathComponent("bigwarp_landmarks.csv"))

        let regJSON = """
        {
          "registration_method": "sift_ransac_affine_tps",
          "median_error_um": 0.36,
          "p95_error_um": 0.78,
          "detected_rotation_deg": 24.5,
          "detected_flip_x": false,
          "detected_flip_y": false,
          "detected_scale_ratio": 1.057,
          "whole_slide_bbox_px": [1024, 2048, 512, 512],
          "bigwarp_landmarks_path": "bigwarp_landmarks.csv",
          "z_alignment": {
            "z_offset_um": -1.25,
            "z_tilt_x": 0.0005,
            "z_tilt_y": -0.0004,
            "z_correlation": 0.93,
            "moving_z_step_um": 0.3,
            "fixed_z_step_um": 0.75
          }
        }
        """
        try Data(regJSON.utf8).write(to: bundleDir.appendingPathComponent("registration.json"))

        let manifestJSON = """
        {
          "schema": "fieldglass-spatial/v1",
          "study_name": "Synthetic Registration Studio 4ch",
          "width_px": \(width),
          "height_px": \(height),
          "pixel_size_um": 0.2125,
          "primary_image": "images/primary.tif",
          "partner_image": "images/partner.tif",
          "primary_label": "Widefield DAPI",
          "partner_label": "Confocal 4ch",
          "primary_wavelengths_nm": [405],
          "partner_channels": ["405 DAPI", "488 MarkerA", "561 MarkerB", "637 MarkerC"],
          "partner_wavelengths_nm": [405, 488, 561, 637],
          "partner_dapi_channel": 0,
          "bigwarp_landmarks_path": "bigwarp_landmarks.csv",
          "registration_path": "registration.json"
        }
        """
        try Data(manifestJSON.utf8).write(to: bundleDir.appendingPathComponent("manifest.json"))
    }
}
