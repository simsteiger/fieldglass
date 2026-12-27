import AppKit
import Foundation
import UniformTypeIdentifiers
import FieldglassCore

// MARK: - Unified Analysis Scope (Shared by GPU Threshold Clip, Particle Counter & 2D Colocalization)

enum AnalysisScope: Hashable, Equatable, Sendable {
    case fullImage
    case quickCrop
    case roi(UUID)
}

enum ROICornerHandle: CaseIterable, Sendable {
    case topLeft, topRight, bottomLeft, bottomRight
    case top, bottom, left, right
    case lineStart, lineEnd

    var isCorner: Bool {
        switch self {
        case .topLeft, .topRight, .bottomLeft, .bottomRight: return true
        default: return false
        }
    }

    var isLineEndpoint: Bool {
        self == .lineStart || self == .lineEnd
    }
}

/// Transient multi-ROI drag / resize / crop-box rollback state attached per `AppModel` instance.
@MainActor
final class ROIInteractionState {
    var draggingROISnapshots: [(id: UUID, roi: ImageJROI)] = []
    var resizingROIInitialSnapshot: ImageJROI?
    var isDraggingSpotROI = false
    var resizingSpotROICorner: ROICornerHandle?
    var draggingSpotROIStartDevicePt: CGPoint?
    var draggingSpotROIStartImagePt: CGPoint?
    var draggingSpotROIInitialRect: CGRect?
    var draggingSpotROIDidMutate = false
    var activeUndoActionName: String?
}

private nonisolated(unsafe) var roiInteractionAssocKey: UInt8 = 0

/// Lightweight `@MainActor` target that bridges closure-backed `NSMenuItem` actions cleanly for canvas right-click menus.
@MainActor
final class CanvasMenuActionTarget: NSObject {
    private var handlers: [() -> Void] = []

    func makeItem(
        title: String,
        symbol: String? = nil,
        keyEquivalent: String = "",
        enabled: Bool = true,
        state: NSControl.StateValue = .off,
        handler: @escaping () -> Void
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(invoke(_:)), keyEquivalent: keyEquivalent)
        item.target = self
        item.tag = handlers.count
        item.isEnabled = enabled
        item.state = state
        if let symbol, let img = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) {
            img.isTemplate = true
            item.image = img
        }
        handlers.append(handler)
        return item
    }

    @objc private func invoke(_ sender: NSMenuItem) {
        let idx = sender.tag
        guard handlers.indices.contains(idx) else { return }
        handlers[idx]()
    }
}

/// Associated-object key keeping the `CanvasMenuActionTarget` alive for the exact lifetime of its `NSMenu`.
private nonisolated(unsafe) var canvasMenuTargetAssocKey: UInt8 = 0

/// Unified active region descriptor for the bottom canvas action bar (works identically for Quick Crop OR Selected Managed ROI!).
struct ActiveRegionContext: Equatable {
    let title: String
    let rect: CGRect
    let isManagedROI: Bool
    let roiID: UUID?
    let shapeLabel: String
}

// MARK: - AppModel Native Explorative Analysis Suite (Unified Regions/ROIs, GPU Threshold, Colocalization, Pixel Matrix)

extension AppModel {

    // MARK: Unified Drop Router (.lut, .roi, RoiSet.zip, .fgproject, Images)

    func handleDroppedURLs(_ urls: [URL]) {
        let files = urls.filter(\.isFileURL)
        guard !files.isEmpty else { return }
        if files.count == 1, files[0].pathExtension.lowercased() == "fgproject" {
            openProjectSession(from: files[0])
            return
        }
        let lutFiles = files.filter { $0.pathExtension.lowercased() == "lut" }
        let roiFiles = files.filter {
            let ext = $0.pathExtension.lowercased()
            return ext == "roi" || (ext == "zip" && $0.lastPathComponent.localizedCaseInsensitiveContains("roi"))
        }
        let remaining = files.filter { !lutFiles.contains($0) && !roiFiles.contains($0) }
        if !remaining.isEmpty {
            if lutFiles.isEmpty && roiFiles.isEmpty {
                reload(urls: remaining)
                return
            }
            // Show wait indicator immediately on frame 0, then install dropped `.lut` / decode `.roi`/`.zip` off `@MainActor`.
            let firstTarget = remaining[0]
            let startLoadToken = loadToken
            beginImmediateLoadingFeedback(
                title: remaining.count == 1 ? firstTarget.lastPathComponent : "\(remaining.count) files · \(firstTarget.deletingLastPathComponent().lastPathComponent)",
                stage: "Preparing dropped files…",
                detail: !roiFiles.isEmpty ? "Reading \(roiFiles.count) ROI file\(roiFiles.count == 1 ? "" : "s")…" : "Installing LUTs…",
                isRemoteVolume: RecentItemsStore.looksRemote(firstTarget.path),
                keepMountedIfOpen: false
            )
            Task { [weak self] in
                let prepared = await Task.detached(priority: .userInitiated) { () -> (luts: [FijiLUT]?, stagedROIs: [ImageJROI]) in
                    var updatedLUTs: [FijiLUT]? = nil
                    if !lutFiles.isEmpty {
                        for lutURL in lutFiles {
                            _ = try? FijiLUTLibrary.installUserLUT(from: lutURL)
                        }
                        updatedLUTs = FijiLUTLibrary.installedLUTs()
                    }
                    var stagedROIs: [ImageJROI] = []
                    for roiURL in roiFiles {
                        if let loaded = try? ImageJROICodec.load(from: roiURL) {
                            stagedROIs.append(contentsOf: loaded)
                        }
                    }
                    return (updatedLUTs, stagedROIs)
                }.value
                await MainActor.run {
                    guard let self, self.loadToken == startLoadToken else { return }
                    if let updatedLUTs = prepared.luts {
                        LUTGradientCache.invalidate()
                        self.installedFijiLUTs = updatedLUTs
                        self.pendingDroppedLUTs = lutFiles
                    }
                    if !roiFiles.isEmpty {
                        self.pendingRestoredROIs = prepared.stagedROIs.isEmpty ? nil : prepared.stagedROIs
                    }
                    self.reload(urls: remaining)
                }
            }
        } else {
            for (offset, lutURL) in lutFiles.enumerated() {
                installAndApplyFijiLUT(from: lutURL, channelIndex: offset)
            }
            if !roiFiles.isEmpty {
                let startLoadToken = loadToken
                let hasBundle = (bundle != nil)
                if !hasBundle {
                    beginImmediateLoadingFeedback(
                        title: roiFiles.count == 1 ? roiFiles[0].lastPathComponent : "\(roiFiles.count) ROI files",
                        stage: "Reading ImageJ ROIs…",
                        detail: nil,
                        isRemoteVolume: RecentItemsStore.looksRemote(roiFiles[0].path),
                        keepMountedIfOpen: false
                    )
                }
                Task { [weak self] in
                    let decoded = await Task.detached(priority: .userInitiated) { () -> [(url: URL, rois: [ImageJROI], error: String?)] in
                        roiFiles.map { roiURL in
                            do {
                                let loaded = try ImageJROICodec.load(from: roiURL)
                                return (roiURL, loaded, nil)
                            } catch {
                                return (roiURL, [], error.localizedDescription)
                            }
                        }
                    }.value
                    await MainActor.run {
                        guard let self, self.loadToken == startLoadToken else { return }
                        if !hasBundle {
                            self.clearImmediateLoadingFeedbackIfIdle()
                        }
                        let allLoaded = decoded.flatMap(\.rois)
                        if self.bundle == nil {
                            if !allLoaded.isEmpty {
                                var staged = self.pendingRestoredROIs ?? []
                                staged.append(contentsOf: allLoaded)
                                self.pendingRestoredROIs = staged
                                self.flashStatus("Staged \(allLoaded.count) ROI\(allLoaded.count == 1 ? "" : "s") — open an image to attach them")
                            } else if let err = decoded.compactMap(\.error).first {
                                self.errorMessage = "ROI import failed: \(err)"
                            } else {
                                self.flashStatus("No ImageJ ROIs found in dropped file")
                            }
                        } else if !allLoaded.isEmpty {
                            self.recordUndo("Import ImageJ ROIs")
                            self.spotROIRect = nil
                            self.managedROIs.append(contentsOf: allLoaded)
                            self.selectedROIID = allLoaded.first?.id
                            self.selectedROIIDs = allLoaded.first.map { [$0.id] } ?? []
                            self.showManagedROIs = true
                            self.bumpROIGeometryRevision()
                            self.measureManagedROIs()
                            self.scheduleAutoSaveSidecarIfEnabled()
                            let label = roiFiles.count == 1 ? roiFiles[0].lastPathComponent : "\(roiFiles.count) files"
                            self.flashStatus("Imported \(allLoaded.count) ImageJ ROI\(allLoaded.count == 1 ? "" : "s") from \(label)")
                            self.requestRedraw()
                        } else if let err = decoded.compactMap(\.error).first {
                            self.errorMessage = "ROI import failed: \(err)"
                        } else {
                            self.flashStatus("No ImageJ ROIs found in dropped file")
                        }
                    }
                }
            }
        }
    }

    // MARK: Floating Utility Subwindow Pinning (ROI Manager & Analysis Studio stay visible over canvas!)

    func isSubwindowFloating(_ kind: WorkbenchWindowKind) -> Bool {
        floatingSubwindows.contains(kind)
    }

    func toggleSubwindowFloating(_ kind: WorkbenchWindowKind) {
        let nowFloating: Bool
        if floatingSubwindows.contains(kind) {
            floatingSubwindows.remove(kind)
            nowFloating = false
        } else {
            floatingSubwindows.insert(kind)
            nowFloating = true
        }
        UserDefaults.standard.set(floatingSubwindows.map(\.rawValue), forKey: "FGFloatingSubwindows")
        windowManager?.setFloating(kind, floating: nowFloating)
        NotificationCenter.default.post(name: .fieldglassPreferencesDidChange, object: self)
        flashStatus(nowFloating ? "Pinned \(kind.title) above canvas" : "Unpinned \(kind.title)")
    }

    var roiInteraction: ROIInteractionState {
        if let existing = objc_getAssociatedObject(self, &roiInteractionAssocKey) as? ROIInteractionState {
            return existing
        }
        let created = ROIInteractionState()
        objc_setAssociatedObject(self, &roiInteractionAssocKey, created, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return created
    }

    // MARK: Unified Active Region (Bridges Quick Crop Box `X` & Managed ROIs seamlessly!)

    /// Returns the single active region of interest on canvas (Quick Crop Box takes priority if actively drawn,
    /// otherwise the currently selected Managed ROI).
    var activeRegionContext: ActiveRegionContext? {
        if let r = spotROIRect, r.width >= Self.minROISizePx, r.height >= Self.minROISizePx {
            return ActiveRegionContext(
                title: "Crop Region", rect: r, isManagedROI: false, roiID: nil, shapeLabel: "Crop"
            )
        }
        if showManagedROIs {
            let primaryROI: ImageJROI? = {
                if let selID = selectedROIID,
                   let match = managedROIs.first(where: { $0.id == selID && $0.isVisible && $0.type != .noRoi }) {
                    return match
                }
                let visSel = visibleSelectedROIIDs
                return managedROIs.first(where: { visSel.contains($0.id) && $0.type != .noRoi })
            }()
            if let roi = primaryROI {
                return ActiveRegionContext(
                    title: roi.name, rect: roi.bounds, isManagedROI: true, roiID: roi.id, shapeLabel: roi.type.displayName
                )
            }
        }
        return nil
    }

    /// Resolves `analysisScope` into a concrete `ImageJROI` (or `nil` for Full Image).
    var resolvedAnalysisROI: ImageJROI? {
        switch analysisScope {
        case .fullImage:
            return nil
        case .quickCrop:
            guard let r = spotROIRect, r.width >= Self.minROISizePx, r.height >= Self.minROISizePx else { return nil }
            return ImageJROI.rectangle(name: "Crop Region", rect: r)
        case .roi(let id):
            return managedROIs.first(where: { $0.id == id })
        }
    }

    /// Resolves `analysisScope` into a concrete `CGRect` for GPU clipping & particle bounding (or `nil` for Full Image).
    var resolvedAnalysisROIRect: CGRect? {
        resolvedAnalysisROI?.bounds
    }

    var analysisScopeDisplayLabel: String {
        switch analysisScope {
        case .fullImage: return "Full Image"
        case .quickCrop:
            if let r = spotROIRect { return "Crop (\(Int(r.width))×\(Int(r.height)) px)" }
            return "Full Image"
        case .roi(let id):
            if let roi = managedROIs.first(where: { $0.id == id }) {
                return "ROI: \(roi.name)"
            }
            return "Full Image"
        }
    }

    func setAnalysisScope(_ scope: AnalysisScope) {
        analysisScope = scope
        thresholdPrefixCache = nil
        lastParticleSummary = nil
        lastParticlePopulationMeanIntensity = nil
        lastColocalization = nil
        particleRequestToken &+= 1
        colocRequestToken &+= 1
        requestRedraw()
    }

    // Unified downstream actions from ANY active region (Quick Crop OR Selected Managed ROI!)

    func openExportForActiveRegion() {
        guard let ctx = activeRegionContext else {
            presentExportPanel()
            return
        }
        openExportForRect(ctx.rect)
    }

    func openExportForRect(_ rect: CGRect) {
        pendingExportCropRect = rect
        presentExportPanel(scope: .custom, mode: .imageFigure)
    }

    func openThresholdForROI(_ id: UUID) {
        guard managedROIs.contains(where: { $0.id == id }) else { return }
        setAnalysisScope(.roi(id))
        analysisStudioTab = .threshold
        if isDepthColorProjectionActive {
            warnDepthColorQuantificationBlocked()
        } else if !thresholdEnabled {
            toggleThresholdOverlay()
        }
        openAnalysisStudio()
    }

    func openColocalizationForROI(_ id: UUID) {
        guard managedROIs.contains(where: { $0.id == id }) else { return }
        setAnalysisScope(.roi(id))
        analysisStudioTab = .colocalization
        openAnalysisStudio()
    }

    func openCellposeForROI(_ id: UUID) {
        guard managedROIs.contains(where: { $0.id == id }) else { return }
        if spotROIRect != nil {
            recordUndo("Select ROI")
            spotROIRect = nil
        }
        selectedROIID = id
        selectedROIIDs = [id]
        runner.cellposeConfig.roiScope = .selectedROIs
        runner.cellposeConfig.outputMode = .addNewLayer
        openRunner(.cellpose)
    }

    func extractMaskStatsForROI(_ id: UUID) {
        guard managedROIs.contains(where: { $0.id == id }) else { return }
        if spotROIRect != nil {
            recordUndo("Select ROI")
            spotROIRect = nil
        }
        selectedROIID = id
        selectedROIIDs = [id]
        openMaskManager()
        extractActiveMaskStats(scope: .selectedROIs)
    }

    /// Copies the exact cropped publication PNG (preserving ALL live overlays: multi-layer masks, spots,
    /// ROIs, threshold, ruler, seams, partner compare, scale bar, channel legend, and 300 DPI metadata)
    /// directly to the macOS clipboard.
    func copyCroppedImageToClipboard(_ rect: CGRect, title: String = "ROI") {
        guard let b = bundle else { return }
        let cropRect = ExportCropRect(
            x: max(0, Int(rect.minX.rounded(.down))),
            y: max(0, Int(rect.minY.rounded(.down))),
            width: max(1, min(b.width, Int(rect.width.rounded()))),
            height: max(1, min(b.height, Int(rect.height.rounded())))
        ).clamped(toWidth: b.width, height: b.height)
        var cfg = buildLiveCanvasExportConfiguration(bundle: b, layout: .composite)
        cfg.cropRect = cropRect
        cfg.minOutputEdgePx = 560
        cfg.showChannelLegend = b.channels.count > 1 && !b.isStandardRGB && !b.isLabelMask
        cfg.channelLegendPlacement = .bottomStrip
        cfg.scaleBarInExternalStrip = true
        let finalCfg = cfg
        let partner = compareBundle
        Task { [weak self] in
            do {
                let (pngData, w, h) = try await Task.detached(priority: .userInitiated) { () throws -> (Data, Int, Int) in
                    let img = try HeadlessExporter.renderConfiguredCGImage(bundle: b, partner: partner, config: finalCfg)
                    guard let data = HeadlessExporter.encodePNGData(img, dpi: 300.0) else {
                        throw FieldglassError.exportFailed("PNG encoding failed.")
                    }
                    return (data, img.width, img.height)
                }.value
                await MainActor.run {
                    guard let self else { return }
                    ClipboardAndSaveHelper.copyData(
                        pngData,
                        type: .png,
                        status: "Copied \(title) (\(w)×\(h) PNG) to clipboard",
                        model: self
                    )
                }
            } catch {
                await MainActor.run {
                    self?.errorMessage = "Copy failed: \(error.localizedDescription)"
                }
            }
        }
    }

    func openZOrthoForActiveRegion() {
        guard let ctx = activeRegionContext, canOpenZOrtho else { return }
        openZOrthoForRect(ctx.rect, title: "\(ctx.title) (\(Int(ctx.rect.width))×\(Int(ctx.rect.height)))")
    }

    func openZOrthoForRect(_ rect: CGRect, title: String) {
        guard canOpenZOrtho else { return }
        openZOrtho(.cell(cellID: nil, rect: rect, title: title))
    }

    func sendActiveRegionToFiji() {
        guard let ctx = activeRegionContext else {
            flashStatus("Draw a Crop Box (X) or select an ROI first")
            return
        }
        sendRectToFiji(ctx.rect, label: ctx.title)
    }

    func sendRectToFiji(_ rect: CGRect, label: String) {
        guard let b = bundle else { return }
        let cropRect = ExportCropRect(
            x: max(0, Int(rect.minX.rounded(.down))),
            y: max(0, Int(rect.minY.rounded(.down))),
            width: max(1, min(b.width, Int(rect.width.rounded()))),
            height: max(1, min(b.height, Int(rect.height.rounded())))
        )
        let handoffDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/Fieldglass/FijiHandoff", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: handoffDir, withIntermediateDirectories: true)
            let visible = b.channels.filter(\.display.isVisible)
            // Always preserve all raw 16-bit channels in the Fiji hyperstack and reflect
            // Fieldglass channel visibility non-destructively via Stack.setActiveChannels(...).
            let channelsToSend = b.channels
            let baseTitle = (b.title as NSString).deletingPathExtension
            let cleanTitle = baseTitle.isEmpty ? b.title : baseTitle
            let channelSuffix: String = {
                if visible.count == 1 && b.channels.count > 1 {
                    let safeCh = visible[0].label
                        .replacingOccurrences(of: "[^A-Za-z0-9._-]", with: "_", options: .regularExpression)
                    return safeCh.isEmpty ? "_C\(visible[0].index + 1)" : "_\(safeCh)"
                }
                return ""
            }()
            let stem = "\(cleanTitle)_\(label)\(channelSuffix)"
                .replacingOccurrences(of: "[^A-Za-z0-9._-]", with: "_", options: .regularExpression)
            let dest = handoffDir.appendingPathComponent("\(stem)_\(cropRect.width)x\(cropRect.height).tif")
            let cropped = HeadlessExporter.cropBundle(b, to: cropRect)
            try HeadlessExporter.writeRaw16BitTIFF(
                bundle: cropped,
                to: dest,
                showRaw: showRaw,
                preserveAllChannels: true
            )

            let specs = channelsToSend.map { ch -> FijiOpenRequest.ChannelSpec in
                let info = FijiOpenRequest.lutInfo(for: ch.display)
                return FijiOpenRequest.ChannelSpec(
                    black: ch.display.blackPoint,
                    white: ch.display.whitePoint,
                    lutName: info.name,
                    mergeSlot: info.mergeSlot,
                    isVisible: visible.isEmpty ? true : ch.display.isVisible,
                    invertLUT: ch.display.lut == .invertedGray
                )
            }
            armRoundTripWatcher(urls: [dest], kind: .imageEdited, label: dest.lastPathComponent)
            let chDesc = channelsToSend.count == 1 ? channelsToSend[0].label : "\(channelsToSend.count) ch"
            FijiBridge.open(request: FijiOpenRequest(
                urls: [dest], title: dest.lastPathComponent, channels: specs,
                physicalSizeXUm: b.physicalSizeXUm, isLabelMask: b.isLabelMask
            )) { [weak self] msg, isErr in
                if isErr { self?.errorMessage = msg } else {
                    self?.flashStatus("Sent lossless 16-bit crop (\(label) · \(chDesc), raw pixels + display B/W) to Fiji · live watch active")
                }
            }
        } catch {
            errorMessage = "Crop handoff to Fiji failed: \(error.localizedDescription)"
        }
    }

    func openCellposeForActiveRegion(
        restrictToROI: Bool = true,
        scope: ROIRunScope? = nil,
        outputMode: CellposeOutputMode = .addNewLayer
    ) {
        if let scope {
            runner.cellposeConfig.roiScope = scope
        } else {
            runner.cellposeConfig.roiScope = (restrictToROI && activeRegionContext != nil) ? .activeRegion : .fullImage
        }
        runner.cellposeConfig.outputMode = outputMode
        openRunner(.cellpose)
    }

    func openROIManager() {
        presentSheet(.roiManager)
    }

    func toggleROIManager() {
        if showROIManager { closeSubwindow(.roiManager) } else { openROIManager() }
    }

    func openAnalysisStudio() {
        presentSheet(.analysisStudio)
    }

    func toggleAnalysisStudio() {
        if showAnalysisStudio { closeSubwindow(.analysisStudio) } else { openAnalysisStudio() }
    }

    func setROIDrawTool(_ tool: ROIDrawTool) {
        if roiDrawTool == tool {
            cancelActiveROIDraw()
            roiDrawTool = .none
            return
        }
        cancelActiveROIDraw()
        var exitedGrid = false
        if tool != .none {
            if splitGrid {
                toggleSplitGrid()
                exitedGrid = true
            }
            exitAllInteractiveModes(keeping: "roi")
            if compareMode == .wipe { setCompare(.off) }
            showManagedROIs = true
        }
        roiDrawTool = tool
        if tool != .none {
            let hint: String = switch tool {
            case .rectangle: "Draw Rectangle ROI on canvas · ⇧ square · ⌥/Space-drag pans · Esc cancels"
            case .oval: "Draw Oval ROI on canvas · ⇧ circle · ⌥/Space-drag pans · Esc cancels"
            case .line: "Draw Line ROI start → end · ⇧ 45° snap · Esc cancels"
            case .polygon: "Click Polygon vertices · Click start / Return closes · ⌫ undoes vertex"
            case .multiPoint: "Click Points · Return commits · ⌫ undoes last point"
            case .none: ""
            }
            flashStatus(exitedGrid ? "Exited Split Grid — \(hint)" : hint)
        }
        requestRedraw()
    }

    func cancelActiveROIDraw() {
        activeROIDragStart = nil
        activeROIDragCurrent = nil
        activePolygonPoints.removeAll()
        activeMultiPoints.removeAll()
    }

    /// Pops the most recent vertex while drawing a Polygon or Multi-Point ROI (`⌫` / `Delete`).
    @discardableResult
    func popLastActiveROIVertex() -> Bool {
        if !activePolygonPoints.isEmpty {
            activePolygonPoints.removeLast()
            requestRedraw()
            return true
        }
        if !activeMultiPoints.isEmpty {
            activeMultiPoints.removeLast()
            requestRedraw()
            return true
        }
        return false
    }

    /// Converts a device pixel point into continuous image coordinates for ROI drawing.
    /// When `rejectOutside` is true (e.g. Polygon/Multi-Point clicks), darkroom surround clicks return `nil`.
    func roiImagePoint(fromDevice device: CGPoint, rejectOutside: Bool = false) -> CGPoint? {
        guard let b = bundle, localize(device).tile != nil else { return nil }
        let p = imagePoint(fromDevice: device)
        if rejectOutside {
            guard p.x >= 0, p.y >= 0, p.x <= Double(b.width), p.y <= Double(b.height) else { return nil }
            return p
        }
        return CGPoint(
            x: min(max(0, Double(p.x)), Double(b.width)),
            y: min(max(0, Double(p.y)), Double(b.height))
        )
    }

    /// True ray-casting point-in-polygon test.
    private func pointInPolygon(_ p: CGPoint, _ poly: [CGPoint]) -> Bool {
        guard poly.count >= 3 else { return false }
        var inside = false
        var j = poly.count - 1
        for i in 0..<poly.count {
            let pi = poly[i], pj = poly[j]
            if ((pi.y > p.y) != (pj.y > p.y)),
               p.x < (pj.x - pi.x) * (p.y - pi.y) / ((pj.y - pi.y) + 1e-12) + pi.x {
                inside.toggle()
            }
            j = i
        }
        return inside
    }

    /// Computes the clamped screen-space rect (in SwiftUI view points) for an ROI's floating name pill,
    /// shared identically between `ManagedROIsCanvasOverlay` rendering and `hitTestManagedROI` hit-testing.
    static func roiNamePillRect(
        for roi: ImageJROI,
        pillSize: CGSize,
        ox: CGFloat,
        oy: CGFloat,
        pxScale: CGFloat,
        tileRectPt: CGRect
    ) -> CGRect {
        let vrMinX = ox + roi.bounds.minX * pxScale
        let vrMinY = oy + roi.bounds.minY * pxScale
        let rawY = vrMinY - pillSize.height - 2.0
        let maxX = max(tileRectPt.minX + 4.0, tileRectPt.maxX - pillSize.width - 4.0)
        let maxY = max(tileRectPt.minY + 4.0, tileRectPt.maxY - pillSize.height - 4.0)
        let clampedX: CGFloat
        let clampedY: CGFloat
        if rawY < tileRectPt.minY + 4.0 {
            clampedX = min(max(vrMinX + 4.0, tileRectPt.minX + 4.0), maxX)
            clampedY = min(max(vrMinY + 4.0, tileRectPt.minY + 4.0), maxY)
        } else {
            clampedX = min(max(vrMinX, tileRectPt.minX + 4.0), maxX)
            clampedY = min(rawY, maxY)
        }
        return CGRect(x: clampedX, y: clampedY, width: pillSize.width, height: pillSize.height)
    }

    /// Converts a device pixel click into view-point coordinates for the ROI-rendering tile under `device`.
    private func roiViewSpace(
        atDevice device: CGPoint
    ) -> (clickPt: CGPoint, tileRectPt: CGRect, ox: CGFloat, oy: CGFloat, pxScale: CGFloat)? {
        let loc = localize(device)
        guard let tileIdx = loc.tile else { return nil }
        let tiles = renderTiles
        guard tiles.indices.contains(tileIdx) else { return nil }
        let tile = tiles[tileIdx]
        let s = max(backingScale, 0.5)
        let tileRectPt = CGRect(
            x: tile.rect.minX / s, y: tile.rect.minY / s,
            width: tile.rect.width / s, height: tile.rect.height / s
        )
        let ox = (tile.rect.minX + viewOrigin.x) / s
        let oy = (tile.rect.minY + viewOrigin.y) / s
        let pxScale = CGFloat(scale / s)
        let clickPt = CGPoint(x: device.x / s, y: device.y / s)
        return (clickPt, tileRectPt, ox, oy, pxScale)
    }

    /// Undoable global visibility toggle for Managed ROIs.
    func setShowManagedROIs(_ visible: Bool) {
        guard visible != showManagedROIs else { return }
        recordUndo(visible ? "Show Managed ROIs" : "Hide Managed ROIs")
        showManagedROIs = visible
        if !visible {
            hoveredROIID = nil
        }
        bumpDisplayRevision()
        requestRedraw()
    }

    /// Single-ROI selection helper (`nil` deselects all Managed ROIs).
    func selectManagedROI(_ id: UUID?) {
        guard let id else {
            if selectedROIID != nil || !selectedROIIDs.isEmpty {
                selectedROIID = nil
                selectedROIIDs.removeAll()
                requestRedraw()
            }
            return
        }
        selectManagedROI(id, toggle: false, extend: false)
    }

    /// Canvas multi-selection helper supporting `⌘`-toggle and `⇧`-add alongside single selection.
    func selectManagedROI(_ id: UUID, toggle: Bool, extend: Bool) {
        guard managedROIs.contains(where: { $0.id == id }) else { return }
        var nextIDs = effectiveSelectedROIIDs
        if toggle {
            if nextIDs.contains(id) {
                nextIDs.remove(id)
                selectedROIIDs = nextIDs
                if selectedROIID == id {
                    selectedROIID = managedROIs.first(where: { nextIDs.contains($0.id) })?.id
                }
            } else {
                nextIDs.insert(id)
                selectedROIIDs = nextIDs
                selectedROIID = id
            }
        } else if extend {
            nextIDs.insert(id)
            selectedROIIDs = nextIDs
            selectedROIID = id
        } else {
            selectedROIID = id
            selectedROIIDs = [id]
        }
        if !selectedROIIDs.isEmpty && spotROIRect != nil {
            recordUndo("Select ROI")
            spotROIRect = nil
        }
        requestRedraw()
    }

    /// Screen-space hit-test for visible Managed ROIs (sorted smallest bounding area first):
    /// Priority: name pill -> border/line/point (<= 8 pt) -> already-selected interior -> small unselected interior (<= 140×140 pt).
    /// Large unselected closed-area ROIs (> 140 pt wide AND > 140 pt tall) do NOT block clicks deep in their interior unless `includeLargeUnselectedInterior` is true (e.g. `⌘`-click or right-click).
    func hitTestManagedROI(atDevice device: CGPoint, includeLargeUnselectedInterior: Bool = false) -> UUID? {
        guard showManagedROIs, !managedROIs.isEmpty, bundle != nil else { return nil }
        guard let vs = roiViewSpace(atDevice: device) else { return nil }
        let clickPt = vs.clickPt
        let ox = vs.ox, oy = vs.oy, pxScale = vs.pxScale, tileRectPt = vs.tileRectPt

        func vp(_ ip: CGPoint) -> CGPoint {
            CGPoint(x: ox + ip.x * pxScale, y: oy + ip.y * pxScale)
        }
        func vr(_ r: CGRect) -> CGRect {
            CGRect(x: ox + r.minX * pxScale, y: oy + r.minY * pxScale,
                   width: r.width * pxScale, height: r.height * pxScale)
        }

        let selSet = effectiveSelectedROIIDs
        let manyROIs = managedROIs.count > 25
        let borderTolPt: CGFloat = 8.0

        // Sort visible ROIs by smallest bounding area first; tie-break by reverse order (newest/topmost first).
        let candidates: [(roi: ImageJROI, area: Double, origIndex: Int)] = managedROIs.enumerated().compactMap { idx, roi in
            guard roi.isVisible, roi.type != .noRoi else { return nil }
            let area = Double(max(0, roi.bounds.width)) * Double(max(0, roi.bounds.height))
            return (roi, area, idx)
        }.sorted { a, b in
            if abs(a.area - b.area) > 1e-3 { return a.area < b.area }
            return a.origIndex > b.origIndex
        }

        // Tier 1: ROI Name Pill
        for entry in candidates {
            let roi = entry.roi
            let isSel = selSet.contains(roi.id)
            let isHover = (roi.id == hoveredROIID)
            guard !manyROIs || isSel || isHover else { continue }
            let estW = max(28.0, CGFloat(roi.name.count) * 5.9 + 10.0)
            let estH: CGFloat = 15.0
            let pillRect = Self.roiNamePillRect(
                for: roi,
                pillSize: CGSize(width: estW, height: estH),
                ox: ox, oy: oy, pxScale: pxScale, tileRectPt: tileRectPt
            ).insetBy(dx: -2.0, dy: -2.0)
            if pillRect.contains(clickPt) {
                return roi.id
            }
        }

        // Tier 2: Border / Perimeter / Line / Point (<= 8 pt in view points)
        for entry in candidates {
            let roi = entry.roi
            let boxPt = vr(roi.bounds)
            switch roi.type {
            case .rect:
                guard boxPt.insetBy(dx: -borderTolPt, dy: -borderTolPt).contains(clickPt) else { continue }
                if boxPt.width <= borderTolPt * 2 || boxPt.height <= borderTolPt * 2 {
                    return roi.id
                }
                if !boxPt.insetBy(dx: borderTolPt, dy: borderTolPt).contains(clickPt) {
                    return roi.id
                }
            case .oval:
                guard boxPt.insetBy(dx: -borderTolPt, dy: -borderTolPt).contains(clickPt) else { continue }
                let rx = max(0.5, boxPt.width * 0.5)
                let ry = max(0.5, boxPt.height * 0.5)
                let dxOut = (clickPt.x - boxPt.midX) / (rx + borderTolPt)
                let dyOut = (clickPt.y - boxPt.midY) / (ry + borderTolPt)
                guard dxOut * dxOut + dyOut * dyOut <= 1.0 else { continue }
                if rx <= borderTolPt || ry <= borderTolPt {
                    return roi.id
                }
                let dxIn = (clickPt.x - boxPt.midX) / max(0.5, rx - borderTolPt)
                let dyIn = (clickPt.y - boxPt.midY) / max(0.5, ry - borderTolPt)
                if dxIn * dxIn + dyIn * dyIn >= 1.0 {
                    return roi.id
                }
            case .polygon, .freehand, .traced:
                guard boxPt.insetBy(dx: -borderTolPt, dy: -borderTolPt).contains(clickPt) else { continue }
                if roi.points.count >= 2 {
                    let n = roi.points.count
                    for i in 0..<n {
                        let a = vp(roi.points[i])
                        let b = vp(roi.points[(i + 1) % n])
                        if distancePointToSegment(clickPt, a, b) <= Double(borderTolPt) {
                            return roi.id
                        }
                    }
                } else {
                    return roi.id
                }
            case .line:
                let a = vp(roi.lineStart ?? CGPoint(x: roi.bounds.minX, y: roi.bounds.minY))
                let b = vp(roi.lineEnd ?? CGPoint(x: roi.bounds.maxX, y: roi.bounds.maxY))
                if distancePointToSegment(clickPt, a, b) <= Double(borderTolPt) {
                    return roi.id
                }
            case .polyline, .freeline, .angle:
                guard boxPt.insetBy(dx: -borderTolPt, dy: -borderTolPt).contains(clickPt) else { continue }
                for i in 0..<max(0, roi.points.count - 1) {
                    if distancePointToSegment(clickPt, vp(roi.points[i]), vp(roi.points[i + 1])) <= Double(borderTolPt) {
                        return roi.id
                    }
                }
            case .point:
                let pts = roi.points.isEmpty ? [CGPoint(x: roi.bounds.midX, y: roi.bounds.midY)] : roi.points
                if pts.contains(where: { hypot(vp($0).x - clickPt.x, vp($0).y - clickPt.y) <= borderTolPt }) {
                    return roi.id
                }
            case .noRoi:
                break
            }
        }

        func containsInterior(_ roi: ImageJROI, boxPt: CGRect) -> Bool {
            switch roi.type {
            case .rect:
                return boxPt.contains(clickPt)
            case .oval:
                let rx = max(0.5, boxPt.width * 0.5)
                let ry = max(0.5, boxPt.height * 0.5)
                let dx = (clickPt.x - boxPt.midX) / rx
                let dy = (clickPt.y - boxPt.midY) / ry
                return dx * dx + dy * dy <= 1.0
            case .polygon, .freehand, .traced:
                guard boxPt.contains(clickPt) else { return false }
                if roi.points.count >= 3 {
                    return pointInPolygon(clickPt, roi.points.map(vp))
                }
                return true
            default:
                return false
            }
        }

        // Tier 3: Interior of an already-selected closed-area ROI
        for entry in candidates {
            let roi = entry.roi
            guard roi.type.isClosedArea, selSet.contains(roi.id) else { continue }
            if containsInterior(roi, boxPt: vr(roi.bounds)) {
                return roi.id
            }
        }

        // Tier 4: Interior of small unselected ROIs (or any unselected ROI when `includeLargeUnselectedInterior` is true)
        for entry in candidates {
            let roi = entry.roi
            guard roi.type.isClosedArea, !selSet.contains(roi.id) else { continue }
            let boxPt = vr(roi.bounds)
            let isLargeUnselected = (boxPt.width > 140.0 && boxPt.height > 140.0)
            if isLargeUnselected && !includeLargeUnselectedInterior { continue }
            if containsInterior(roi, boxPt: boxPt) {
                return roi.id
            }
        }

        return nil
    }

    private func distancePointToSegment(_ p: CGPoint, _ a: CGPoint, _ b: CGPoint) -> Double {
        let vx = Double(b.x - a.x), vy = Double(b.y - a.y)
        let wx = Double(p.x - a.x), wy = Double(p.y - a.y)
        let len2 = vx * vx + vy * vy
        guard len2 > 1e-6 else { return hypot(wx, wy) }
        let t = min(1.0, max(0.0, (wx * vx + wy * vy) / len2))
        return hypot(wx - t * vx, wy - t * vy)
    }

    func beginDraggingManagedROI(_ id: UUID, atDevice device: CGPoint) {
        guard let roi = managedROIs.first(where: { $0.id == id }) else { return }
        selectedROIID = id
        if !effectiveSelectedROIIDs.contains(id) {
            selectedROIIDs = [id]
        } else {
            selectedROIIDs = effectiveSelectedROIIDs
        }
        let groupIDs = visibleSelectedROIIDs.contains(id) ? visibleSelectedROIIDs : Set([id])
        let state = roiInteraction
        state.draggingROISnapshots = managedROIs.filter { groupIDs.contains($0.id) }.map { ($0.id, $0) }
        state.draggingSpotROIInitialRect = spotROIRect
        state.activeUndoActionName = nil

        draggingROIID = id
        draggingROIStartDevicePt = device
        draggingROIStartImagePt = imagePoint(fromDevice: device)
        draggingROILastImagePt = draggingROIStartImagePt
        draggingROIInitialBounds = roi.bounds
        draggingROIInitialPoints = roi.points
        draggingROIInitialLineStart = roi.lineStart
        draggingROIInitialLineEnd = roi.lineEnd
        draggingROIDidMutate = false
        requestRedraw()
    }

    func dragManagedROI(toDevice device: CGPoint) {
        guard let id = draggingROIID,
              let startDev = draggingROIStartDevicePt,
              let startImg = draggingROIStartImagePt,
              let b = bundle else { return }
        let state = roiInteraction
        let snapshots = state.draggingROISnapshots
        guard !snapshots.isEmpty else { return }

        // 4 pt drag deadzone prevents simple selection clicks from pushing bogus "Move ROI" undo snapshots!
        if !draggingROIDidMutate {
            let deadzoneDev = 4.0 * max(backingScale, 1.0)
            guard hypot(device.x - startDev.x, device.y - startDev.y) >= deadzoneDev else { return }
            let actionName = snapshots.count == 1 ? "Move ROI" : "Move \(snapshots.count) ROIs"
            recordUndo(actionName)
            state.activeUndoActionName = actionName
            spotROIRect = nil
            draggingROIDidMutate = true
        }

        let curPt = imagePoint(fromDevice: device)
        let rawDX = curPt.x - startImg.x
        let rawDY = curPt.y - startImg.y

        // Clamp rigidly against the group's union bounding box so multi-selected ROIs keep exact relative spacing!
        var groupMinX = CGFloat.greatestFiniteMagnitude
        var groupMinY = CGFloat.greatestFiniteMagnitude
        var groupMaxX = -CGFloat.greatestFiniteMagnitude
        var groupMaxY = -CGFloat.greatestFiniteMagnitude
        for entry in snapshots {
            groupMinX = min(groupMinX, entry.roi.bounds.minX)
            groupMinY = min(groupMinY, entry.roi.bounds.minY)
            groupMaxX = max(groupMaxX, entry.roi.bounds.maxX)
            groupMaxY = max(groupMaxY, entry.roi.bounds.maxY)
        }
        let dx = max(-groupMinX, min(CGFloat(b.width) - groupMaxX, rawDX))
        let dy = max(-groupMinY, min(CGFloat(b.height) - groupMaxY, rawDY))

        let movedIDs = Set(snapshots.map(\.id))
        var snapshotByID: [UUID: ImageJROI] = [:]
        snapshotByID.reserveCapacity(snapshots.count)
        for entry in snapshots { snapshotByID[entry.id] = entry.roi }

        for idx in managedROIs.indices {
            guard let orig = snapshotByID[managedROIs[idx].id] else { continue }
            var roi = managedROIs[idx]
            roi.bounds = orig.bounds.offsetBy(dx: dx, dy: dy)
            if !orig.points.isEmpty {
                roi.points = orig.points.map { CGPoint(x: $0.x + dx, y: $0.y + dy) }
            }
            if let s = orig.lineStart { roi.lineStart = CGPoint(x: s.x + dx, y: s.y + dy) }
            if let e = orig.lineEnd { roi.lineEnd = CGPoint(x: e.x + dx, y: e.y + dy) }
            managedROIs[idx] = roi
        }

        draggingROILastImagePt = curPt
        bumpROIGeometryRevision(liveDragOnly: true)
        if case .roi(let scopedID) = analysisScope, movedIDs.contains(scopedID) || scopedID == id {
            thresholdPrefixCache = nil
        }
        requestRedraw()
    }

    func endDraggingManagedROI() {
        let movedID = draggingROIID
        let didMutate = draggingROIDidMutate
        let state = roiInteraction
        let movedIDs = Set(state.draggingROISnapshots.map(\.id))

        draggingROIID = nil
        draggingROILastImagePt = nil
        draggingROIStartImagePt = nil
        draggingROIStartDevicePt = nil
        draggingROIInitialBounds = nil
        draggingROIInitialPoints = nil
        draggingROIInitialLineStart = nil
        draggingROIInitialLineEnd = nil
        draggingROIDidMutate = false
        state.draggingROISnapshots.removeAll()
        state.draggingSpotROIInitialRect = nil
        state.activeUndoActionName = nil

        if movedID != nil && !didMutate && spotROIRect != nil {
            recordUndo("Select ROI")
            spotROIRect = nil
            requestRedraw()
        }

        if movedID != nil && didMutate {
            bumpROIGeometryRevision()
            measureManagedROIs()
            scheduleAutoSaveSidecarIfEnabled()
            if case .roi(let scopedID) = analysisScope, movedIDs.contains(scopedID) || scopedID == movedID {
                thresholdPrefixCache = nil
                requestRedraw()
            }
        }
    }

    /// Screen-space hit-test (`10 pt` radius in view points) for the selected ROI's resize handles:
    /// 4 corners + (when >= 26 pt wide/tall) 4 edge midpoints for Rect/Oval, or 2 endpoint handles for Line ROIs.
    func hitTestROICornerHandle(atDevice device: CGPoint) -> (UUID, ROICornerHandle)? {
        guard showManagedROIs, let vs = roiViewSpace(atDevice: device) else { return nil }
        let targetID: UUID? = {
            if let selID = selectedROIID { return selID }
            let vis = visibleSelectedROIIDs
            return vis.count == 1 ? vis.first : nil
        }()
        guard let selID = targetID,
              let roi = managedROIs.first(where: { $0.id == selID && $0.isVisible }),
              roi.type == .rect || roi.type == .oval || roi.type == .line else { return nil }

        let clickPt = vs.clickPt
        let ox = vs.ox, oy = vs.oy, pxScale = vs.pxScale
        let hitRadiusPt: CGFloat = 10.0

        func vp(_ ip: CGPoint) -> CGPoint {
            CGPoint(x: ox + ip.x * pxScale, y: oy + ip.y * pxScale)
        }

        var handles: [(ROICornerHandle, CGPoint)] = []
        if roi.type == .line {
            let a = roi.lineStart ?? CGPoint(x: roi.bounds.minX, y: roi.bounds.minY)
            let b = roi.lineEnd ?? CGPoint(x: roi.bounds.maxX, y: roi.bounds.maxY)
            handles = [
                (.lineStart, vp(a)),
                (.lineEnd, vp(b)),
            ]
        } else {
            let vr = CGRect(
                x: ox + roi.bounds.minX * pxScale,
                y: oy + roi.bounds.minY * pxScale,
                width: roi.bounds.width * pxScale,
                height: roi.bounds.height * pxScale
            )
            handles = [
                (.topLeft, CGPoint(x: vr.minX, y: vr.minY)),
                (.topRight, CGPoint(x: vr.maxX, y: vr.minY)),
                (.bottomLeft, CGPoint(x: vr.minX, y: vr.maxY)),
                (.bottomRight, CGPoint(x: vr.maxX, y: vr.maxY)),
            ]
            if vr.width >= 26 && vr.height >= 26 {
                handles.append(contentsOf: [
                    (.top, CGPoint(x: vr.midX, y: vr.minY)),
                    (.bottom, CGPoint(x: vr.midX, y: vr.maxY)),
                    (.left, CGPoint(x: vr.minX, y: vr.midY)),
                    (.right, CGPoint(x: vr.maxX, y: vr.midY)),
                ])
            }
        }

        var best: (ROICornerHandle, CGFloat)?
        for (handle, pt) in handles {
            let dist = hypot(clickPt.x - pt.x, clickPt.y - pt.y)
            if dist <= hitRadiusPt && (best == nil || dist < best!.1) {
                best = (handle, dist)
            }
        }
        return best.map { (roi.id, $0.0) }
    }

    func beginResizingManagedROI(_ id: UUID, corner: ROICornerHandle) {
        guard let roi = managedROIs.first(where: { $0.id == id }) else { return }
        selectedROIID = id
        if !selectedROIIDs.contains(id) {
            selectedROIIDs = [id]
        }
        let state = roiInteraction
        state.resizingROIInitialSnapshot = roi
        state.draggingSpotROIInitialRect = spotROIRect
        state.activeUndoActionName = nil

        draggingROIID = id
        resizingROICorner = corner
        resizingROIAnchorBounds = roi.bounds
        draggingROIDidMutate = false

        // Clear any stale Crop Box atomically inside the active undo transaction so it never shadows the ROI.
        if spotROIRect != nil {
            recordUndo("Resize ROI")
            state.activeUndoActionName = "Resize ROI"
            spotROIRect = nil
            draggingROIDidMutate = true
        }
        requestRedraw()
    }

    func resizeManagedROI(toDevice device: CGPoint, constrainSquare: Bool = false) {
        guard let id = draggingROIID, let corner = resizingROICorner,
              let idx = managedROIs.firstIndex(where: { $0.id == id }),
              let b = bundle else { return }
        let state = roiInteraction
        if !draggingROIDidMutate {
            recordUndo("Resize ROI")
            state.activeUndoActionName = "Resize ROI"
            draggingROIDidMutate = true
        }
        let rawPt = imagePoint(fromDevice: device)
        let px = min(max(0.0, Double(rawPt.x)), Double(b.width))
        let py = min(max(0.0, Double(rawPt.y)), Double(b.height))

        if corner.isLineEndpoint {
            let orig = state.resizingROIInitialSnapshot ?? managedROIs[idx]
            let origStart = orig.lineStart ?? CGPoint(x: orig.bounds.minX, y: orig.bounds.minY)
            let origEnd = orig.lineEnd ?? CGPoint(x: orig.bounds.maxX, y: orig.bounds.maxY)
            let fixedPt = (corner == .lineStart) ? origEnd : origStart
            let movedPt = constrainedROIDragEnd(CGPoint(x: px, y: py), from: fixedPt, tool: .line, constrainSquare: constrainSquare)
            let newStart = (corner == .lineStart) ? movedPt : origStart
            let newEnd = (corner == .lineStart) ? origEnd : movedPt
            var roi = managedROIs[idx]
            roi.lineStart = newStart
            roi.lineEnd = newEnd
            roi.points = [newStart, newEnd]
            roi.bounds = CGRect(
                x: min(newStart.x, newEnd.x),
                y: min(newStart.y, newEnd.y),
                width: max(1.0, abs(newEnd.x - newStart.x)),
                height: max(1.0, abs(newEnd.y - newStart.y))
            )
            managedROIs[idx] = roi
            bumpROIGeometryRevision(liveDragOnly: true)
            if case .roi(let scopedID) = analysisScope, scopedID == id {
                thresholdPrefixCache = nil
            }
            requestRedraw()
            return
        }

        guard let anchor = resizingROIAnchorBounds else { return }
        let newBounds = Self.computeResizedRect(
            anchor: anchor,
            corner: corner,
            targetPoint: CGPoint(x: px, y: py),
            imageWidth: Double(b.width),
            imageHeight: Double(b.height),
            minDim: 4.0,
            constrainSquare: constrainSquare
        )
        var roi = managedROIs[idx]
        roi.bounds = newBounds
        managedROIs[idx] = roi
        bumpROIGeometryRevision(liveDragOnly: true)
        if case .roi(let scopedID) = analysisScope, scopedID == id {
            thresholdPrefixCache = nil
        }
        requestRedraw()
    }

    private static func computeResizedRect(
        anchor: CGRect,
        corner: ROICornerHandle,
        targetPoint: CGPoint,
        imageWidth: Double,
        imageHeight: Double,
        minDim: Double,
        constrainSquare: Bool
    ) -> CGRect {
        let px = Double(targetPoint.x)
        let py = Double(targetPoint.y)
        var x0 = Double(anchor.minX), y0 = Double(anchor.minY)
        var x1 = Double(anchor.maxX), y1 = Double(anchor.maxY)

        if constrainSquare && corner.isCorner {
            let anchorX: Double = (corner == .topLeft || corner == .bottomLeft) ? Double(anchor.maxX) : Double(anchor.minX)
            let anchorY: Double = (corner == .topLeft || corner == .topRight) ? Double(anchor.maxY) : Double(anchor.minY)
            let dx = px - anchorX
            let dy = py - anchorY
            let signX: Double = dx >= 0 ? 1.0 : -1.0
            let signY: Double = dy >= 0 ? 1.0 : -1.0
            let availX = signX > 0 ? (imageWidth - anchorX) : anchorX
            let availY = signY > 0 ? (imageHeight - anchorY) : anchorY
            let side = max(minDim, min(max(abs(dx), abs(dy)), min(availX, availY)))
            let endX = anchorX + signX * side
            let endY = anchorY + signY * side
            x0 = min(anchorX, endX); x1 = max(anchorX, endX)
            y0 = min(anchorY, endY); y1 = max(anchorY, endY)
        } else {
            switch corner {
            case .topLeft: x0 = px; y0 = py
            case .topRight: x1 = px; y0 = py
            case .bottomLeft: x0 = px; y1 = py
            case .bottomRight: x1 = px; y1 = py
            case .top: y0 = py
            case .bottom: y1 = py
            case .left: x0 = px
            case .right: x1 = px
            case .lineStart, .lineEnd: break
            }
            var nx0 = min(x0, x1), nx1 = max(x0, x1)
            var ny0 = min(y0, y1), ny1 = max(y0, y1)
            if nx1 - nx0 < minDim {
                if nx0 + minDim <= imageWidth { nx1 = nx0 + minDim } else { nx0 = max(0, nx1 - minDim) }
            }
            if ny1 - ny0 < minDim {
                if ny0 + minDim <= imageHeight { ny1 = ny0 + minDim } else { ny0 = max(0, ny1 - minDim) }
            }
            x0 = nx0; x1 = nx1; y0 = ny0; y1 = ny1
        }
        return CGRect(x: x0, y: y0, width: max(minDim, x1 - x0), height: max(minDim, y1 - y0))
    }

    func endResizingManagedROI() {
        let resizedID = draggingROIID
        let didMutate = draggingROIDidMutate
        let state = roiInteraction
        draggingROIID = nil
        resizingROICorner = nil
        resizingROIAnchorBounds = nil
        draggingROIDidMutate = false
        state.resizingROIInitialSnapshot = nil
        state.draggingSpotROIInitialRect = nil
        state.activeUndoActionName = nil
        if resizedID != nil && didMutate {
            bumpROIGeometryRevision()
            measureManagedROIs()
            scheduleAutoSaveSidecarIfEnabled()
            if case .roi(let scopedID) = analysisScope, scopedID == resizedID {
                thresholdPrefixCache = nil
                requestRedraw()
            }
        }
    }

    // MARK: Interactive Crop Box (`spotROIRect`) Resize Handles, Interior Drag & Shift-Square Constraint

    var activeSpotROIResizeCorner: ROICornerHandle? {
        roiInteraction.resizingSpotROICorner
    }

    var isDraggingSpotROIMutated: Bool {
        roiInteraction.draggingSpotROIDidMutate
    }

    /// Screen-space hit-test (`10 pt` radius) for the 4 corners + 4 edge midpoints of the active Crop Box (`spotROIRect`).
    func hitTestSpotROICornerHandle(atDevice device: CGPoint) -> ROICornerHandle? {
        guard !spotROIMode,
              let r = spotROIRect, r.width >= Self.minROISizePx, r.height >= Self.minROISizePx,
              let vs = roiViewSpace(atDevice: device) else { return nil }
        let clickPt = vs.clickPt
        let vr = CGRect(
            x: vs.ox + r.minX * vs.pxScale,
            y: vs.oy + r.minY * vs.pxScale,
            width: r.width * vs.pxScale,
            height: r.height * vs.pxScale
        )
        var handles: [(ROICornerHandle, CGPoint)] = [
            (.topLeft, CGPoint(x: vr.minX, y: vr.minY)),
            (.topRight, CGPoint(x: vr.maxX, y: vr.minY)),
            (.bottomLeft, CGPoint(x: vr.minX, y: vr.maxY)),
            (.bottomRight, CGPoint(x: vr.maxX, y: vr.maxY)),
        ]
        if vr.width >= 26 && vr.height >= 26 {
            handles.append(contentsOf: [
                (.top, CGPoint(x: vr.midX, y: vr.minY)),
                (.bottom, CGPoint(x: vr.midX, y: vr.maxY)),
                (.left, CGPoint(x: vr.minX, y: vr.midY)),
                (.right, CGPoint(x: vr.maxX, y: vr.midY)),
            ])
        }
        let hitRadiusPt: CGFloat = 10.0
        var best: (ROICornerHandle, CGFloat)?
        for (handle, pt) in handles {
            let dist = hypot(clickPt.x - pt.x, clickPt.y - pt.y)
            if dist <= hitRadiusPt && (best == nil || dist < best!.1) {
                best = (handle, dist)
            }
        }
        return best?.0
    }

    /// True when `device` hits the interior or border (`<= 8 pt`) of the active Crop Box (`spotROIRect`).
    func hitTestSpotROI(atDevice device: CGPoint) -> Bool {
        guard !spotROIMode,
              let r = spotROIRect, r.width >= Self.minROISizePx, r.height >= Self.minROISizePx,
              let vs = roiViewSpace(atDevice: device) else { return false }
        let vr = CGRect(
            x: vs.ox + r.minX * vs.pxScale,
            y: vs.oy + r.minY * vs.pxScale,
            width: r.width * vs.pxScale,
            height: r.height * vs.pxScale
        )
        return vr.insetBy(dx: -8.0, dy: -8.0).contains(vs.clickPt)
    }

    func spotROIDragConstrained(device p: CGPoint, constrainSquare: Bool) {
        guard spotROIMode, let start = spotROIDragStart, let b = bundle else { return }
        let ip = imagePoint(fromDevice: p)
        let rawEnd = CGPoint(x: min(max(ip.x, 0), Double(b.width)), y: min(max(ip.y, 0), Double(b.height)))
        let end = constrainSquare
            ? constrainedROIDragEnd(rawEnd, from: start, tool: .rectangle, constrainSquare: true)
            : rawEnd
        spotROIRect = CGRect(
            x: min(start.x, end.x), y: min(start.y, end.y),
            width: abs(end.x - start.x), height: abs(end.y - start.y)
        )
        requestRedraw()
    }

    func spotROIEndConstrained(device p: CGPoint, constrainSquare: Bool) {
        guard spotROIMode else { return }
        guard constrainSquare, let start = spotROIDragStart, let b = bundle else {
            spotROIEnd(device: p)
            return
        }
        let ip = imagePoint(fromDevice: p)
        let rawEnd = CGPoint(x: min(max(ip.x, 0), Double(b.width)), y: min(max(ip.y, 0), Double(b.height)))
        let end = constrainedROIDragEnd(rawEnd, from: start, tool: .rectangle, constrainSquare: true)
        let loc = localize(p)
        let tiles = renderTiles
        let tileOriginPt = (loc.tile.flatMap { tiles.indices.contains($0) ? tiles[$0].rect.origin : nil }) ?? .zero
        let o = viewOrigin
        let constrainedDevice = CGPoint(
            x: tileOriginPt.x + o.x + end.x * scale,
            y: tileOriginPt.y + o.y + end.y * scale
        )
        spotROIEnd(device: constrainedDevice)
    }

    func beginResizingSpotROI(corner: ROICornerHandle) {
        guard let r = spotROIRect else { return }
        let state = roiInteraction
        state.resizingSpotROICorner = corner
        state.draggingSpotROIInitialRect = r
        state.draggingSpotROIDidMutate = false
        state.activeUndoActionName = nil
        requestRedraw()
    }

    func resizeSpotROI(toDevice device: CGPoint, constrainSquare: Bool = false) {
        let state = roiInteraction
        guard let corner = state.resizingSpotROICorner,
              let anchor = state.draggingSpotROIInitialRect,
              let b = bundle else { return }
        if !state.draggingSpotROIDidMutate {
            recordUndo("Resize Crop Box")
            state.activeUndoActionName = "Resize Crop Box"
            state.draggingSpotROIDidMutate = true
        }
        let rawPt = imagePoint(fromDevice: device)
        let px = min(max(0.0, Double(rawPt.x)), Double(b.width))
        let py = min(max(0.0, Double(rawPt.y)), Double(b.height))
        spotROIRect = Self.computeResizedRect(
            anchor: anchor,
            corner: corner,
            targetPoint: CGPoint(x: px, y: py),
            imageWidth: Double(b.width),
            imageHeight: Double(b.height),
            minDim: Double(Self.minROISizePx),
            constrainSquare: constrainSquare
        )
        if analysisScope == .quickCrop {
            thresholdPrefixCache = nil
        }
        requestRedraw()
    }

    func endResizingSpotROI() {
        let state = roiInteraction
        let didMutate = state.draggingSpotROIDidMutate
        state.resizingSpotROICorner = nil
        state.draggingSpotROIInitialRect = nil
        state.draggingSpotROIDidMutate = false
        state.activeUndoActionName = nil
        if didMutate {
            if managedROIs.isEmpty { measureManagedROIs() }
            if analysisScope == .quickCrop { thresholdPrefixCache = nil }
            requestRedraw()
        }
    }

    func beginDraggingSpotROI(atDevice device: CGPoint) {
        guard let r = spotROIRect else { return }
        let state = roiInteraction
        state.isDraggingSpotROI = true
        state.draggingSpotROIStartDevicePt = device
        state.draggingSpotROIStartImagePt = imagePoint(fromDevice: device)
        state.draggingSpotROIInitialRect = r
        state.draggingSpotROIDidMutate = false
        state.activeUndoActionName = nil
        requestRedraw()
    }

    func dragSpotROI(toDevice device: CGPoint) {
        let state = roiInteraction
        guard state.isDraggingSpotROI,
              let startDev = state.draggingSpotROIStartDevicePt,
              let startImg = state.draggingSpotROIStartImagePt,
              let initRect = state.draggingSpotROIInitialRect,
              let b = bundle else { return }
        if !state.draggingSpotROIDidMutate {
            let deadzoneDev = 4.0 * max(backingScale, 1.0)
            guard hypot(device.x - startDev.x, device.y - startDev.y) >= deadzoneDev else { return }
            recordUndo("Move Crop Box")
            state.activeUndoActionName = "Move Crop Box"
            state.draggingSpotROIDidMutate = true
        }
        let curPt = imagePoint(fromDevice: device)
        let rawDX = curPt.x - startImg.x
        let rawDY = curPt.y - startImg.y
        let dx = max(-initRect.minX, min(CGFloat(b.width) - initRect.maxX, rawDX))
        let dy = max(-initRect.minY, min(CGFloat(b.height) - initRect.maxY, rawDY))
        spotROIRect = initRect.offsetBy(dx: dx, dy: dy)
        if analysisScope == .quickCrop {
            thresholdPrefixCache = nil
        }
        requestRedraw()
    }

    func endDraggingSpotROI() {
        let state = roiInteraction
        let didMutate = state.draggingSpotROIDidMutate
        state.isDraggingSpotROI = false
        state.draggingSpotROIStartDevicePt = nil
        state.draggingSpotROIStartImagePt = nil
        state.draggingSpotROIInitialRect = nil
        state.draggingSpotROIDidMutate = false
        state.activeUndoActionName = nil
        if didMutate {
            if managedROIs.isEmpty { measureManagedROIs() }
            if analysisScope == .quickCrop { thresholdPrefixCache = nil }
            requestRedraw()
        }
    }

    func zoomToSpotROI() {
        guard let r = spotROIRect, r.width >= Self.minROISizePx, r.height >= Self.minROISizePx else { return }
        let pad = max(24.0, max(r.width, r.height) * 0.35)
        let targetW = max(32.0, r.width + pad * 2)
        let targetH = max(32.0, r.height + pad * 2)
        let vp = contentPixelSize
        if vp.width > 0 && vp.height > 0 {
            let newScale = min(16.0, max(0.125, min(Double(vp.width) / targetW, Double(vp.height) / targetH)))
            focus(onImage: CGPoint(x: r.midX, y: r.midY), atScale: newScale)
        } else {
            focus(onImage: CGPoint(x: r.midX, y: r.midY), atScale: max(scale, 1.0))
        }
    }

    /// Cancels any active in-progress ROI move/resize or Crop Box move/resize/draw (`Esc` mid-drag rollback).
    /// Restores initial geometry, clears drag/resize flags on `AppModel` and `canvas`, and pops speculative undo entries.
    @discardableResult
    func cancelActiveROIMoveOrResize() -> Bool {
        let state = roiInteraction

        // 1. Active Managed ROI Resize (Rect, Oval, or Line endpoint)
        if let id = draggingROIID, resizingROICorner != nil {
            if let orig = state.resizingROIInitialSnapshot,
               let idx = managedROIs.firstIndex(where: { $0.id == id }) {
                managedROIs[idx] = orig
            } else if let anchor = resizingROIAnchorBounds,
                      let idx = managedROIs.firstIndex(where: { $0.id == id }) {
                managedROIs[idx].bounds = anchor
            }
            if let origSpot = state.draggingSpotROIInitialRect {
                spotROIRect = origSpot
            }
            if draggingROIDidMutate {
                popLastUndoIfMatching(state.activeUndoActionName ?? "Resize ROI")
            }
            draggingROIID = nil
            resizingROICorner = nil
            resizingROIAnchorBounds = nil
            draggingROIDidMutate = false
            state.resizingROIInitialSnapshot = nil
            state.draggingSpotROIInitialRect = nil
            state.activeUndoActionName = nil
            canvas?.clearActiveROIDragFlags()
            thresholdPrefixCache = nil
            bumpROIGeometryRevision()
            requestRedraw()
            return true
        }

        // 2. Active Managed ROI Move (single or multi-select group drag)
        if let id = draggingROIID {
            if !state.draggingROISnapshots.isEmpty {
                var byID: [UUID: ImageJROI] = [:]
                for entry in state.draggingROISnapshots { byID[entry.id] = entry.roi }
                for idx in managedROIs.indices {
                    if let orig = byID[managedROIs[idx].id] {
                        managedROIs[idx] = orig
                    }
                }
            } else if let idx = managedROIs.firstIndex(where: { $0.id == id }) {
                if let b0 = draggingROIInitialBounds { managedROIs[idx].bounds = b0 }
                if let p0 = draggingROIInitialPoints { managedROIs[idx].points = p0 }
                if let s0 = draggingROIInitialLineStart { managedROIs[idx].lineStart = s0 }
                if let e0 = draggingROIInitialLineEnd { managedROIs[idx].lineEnd = e0 }
            }
            if let origSpot = state.draggingSpotROIInitialRect {
                spotROIRect = origSpot
            }
            if draggingROIDidMutate {
                popLastUndoIfMatching(state.activeUndoActionName ?? "Move ROI")
            }
            draggingROIID = nil
            draggingROILastImagePt = nil
            draggingROIStartImagePt = nil
            draggingROIStartDevicePt = nil
            draggingROIInitialBounds = nil
            draggingROIInitialPoints = nil
            draggingROIInitialLineStart = nil
            draggingROIInitialLineEnd = nil
            draggingROIDidMutate = false
            state.draggingROISnapshots.removeAll()
            state.draggingSpotROIInitialRect = nil
            state.activeUndoActionName = nil
            canvas?.clearActiveROIDragFlags()
            thresholdPrefixCache = nil
            bumpROIGeometryRevision()
            requestRedraw()
            return true
        }

        // 3. Active Crop Box (`spotROIRect`) Move or Resize
        if state.isDraggingSpotROI || state.resizingSpotROICorner != nil {
            let undoLabel = state.activeUndoActionName ?? (state.resizingSpotROICorner != nil ? "Resize Crop Box" : "Move Crop Box")
            spotROIRect = state.draggingSpotROIInitialRect
            if state.draggingSpotROIDidMutate {
                popLastUndoIfMatching(undoLabel)
            }
            state.isDraggingSpotROI = false
            state.resizingSpotROICorner = nil
            state.draggingSpotROIStartDevicePt = nil
            state.draggingSpotROIStartImagePt = nil
            state.draggingSpotROIInitialRect = nil
            state.draggingSpotROIDidMutate = false
            state.activeUndoActionName = nil
            canvas?.clearActiveROIDragFlags()
            thresholdPrefixCache = nil
            requestRedraw()
            return true
        }

        // 4. Mid-drag Crop Box creation (`spotROIDragStart != nil`)
        if spotROIDragStart != nil {
            if undoStack.last?.actionName == "Draw Crop Box" {
                spotROIRect = undoStack.last?.spotROIRect
                popLastUndoIfMatching("Draw Crop Box")
            } else {
                spotROIRect = nil
            }
            spotROIDragStart = nil
            spotROIMode = false
            spotROIOpensInvestigatorOnRelease = false
            canvas?.clearActiveROIDragFlags()
            requestRedraw()
            return true
        }

        // 5. Mid-drag Rect/Oval/Line ROI creation (`activeROIDragStart != nil`)
        if activeROIDragStart != nil {
            activeROIDragStart = nil
            activeROIDragCurrent = nil
            canvas?.clearActiveROIDragFlags()
            requestRedraw()
            return true
        }

        return false
    }

    func deleteSelectedManagedROI() {
        let visibleIDs = visibleSelectedROIIDs
        guard !visibleIDs.isEmpty else {
            if !effectiveSelectedROIIDs.isEmpty {
                flashStatus("Selected ROI\(effectiveSelectedROIIDs.count == 1 ? "" : "s") hidden — show before deleting")
            }
            return
        }
        if visibleIDs.count == 1, let id = visibleIDs.first {
            let name = managedROIs.first(where: { $0.id == id })?.name ?? "ROI"
            removeManagedROI(id)
            flashStatus("Deleted \(name) (⌘Z to undo)")
            return
        }
        deleteROIs(ids: visibleIDs)
    }

    /// Multi-selection, batch delete, batch visibility, batch color & keyboard nudge for ROI Manager & Canvas!
    var effectiveSelectedROIIDs: Set<UUID> {
        var ids = selectedROIIDs
        if let sel = selectedROIID { ids.insert(sel) }
        return ids.intersection(Set(managedROIs.map(\.id)))
    }

    /// Visible subset of `effectiveSelectedROIIDs` (guards canvas `⌫` delete from removing hidden ROIs).
    var visibleSelectedROIIDs: Set<UUID> {
        let selected = effectiveSelectedROIIDs
        guard !selected.isEmpty else { return [] }
        return Set(managedROIs.filter { $0.isVisible && selected.contains($0.id) }.map(\.id))
    }

    func selectROI(_ id: UUID, toggleMulti: Bool = false, rangeExtend: Bool = false, inOrderedList ordered: [ImageJROI]? = nil) {
        if toggleMulti {
            if selectedROIIDs.contains(id) {
                selectedROIIDs.remove(id)
                if selectedROIID == id { selectedROIID = selectedROIIDs.first }
            } else {
                selectedROIIDs.insert(id)
                selectedROIID = id
            }
        } else if rangeExtend, let anchor = selectedROIID {
            let list = ordered ?? managedROIs
            if let i0 = list.firstIndex(where: { $0.id == anchor }),
               let i1 = list.firstIndex(where: { $0.id == id }) {
                let lo = min(i0, i1), hi = max(i0, i1)
                for r in list[lo...hi] { selectedROIIDs.insert(r.id) }
            }
            selectedROIID = id
        } else {
            selectedROIID = id
            selectedROIIDs = [id]
        }
        if spotROIRect != nil {
            recordUndo("Select ROI")
            spotROIRect = nil
        }
        if roiFollowSelection, !toggleMulti {
            zoomToManagedROI(id, preserveScale: true)
        }
        requestRedraw()
    }

    func selectAllROIs(_ rois: [ImageJROI]) {
        selectedROIIDs = Set(rois.map(\.id))
        if selectedROIID == nil || !selectedROIIDs.contains(selectedROIID!) {
            selectedROIID = rois.first?.id
        }
        requestRedraw()
    }

    func invertROISelection(_ rois: [ImageJROI]) {
        let all = Set(rois.map(\.id))
        let next = all.subtracting(effectiveSelectedROIIDs)
        selectedROIIDs = next
        selectedROIID = rois.first(where: { next.contains($0.id) })?.id
        requestRedraw()
    }

    func deleteSelectedROIs() {
        deleteROIs(ids: effectiveSelectedROIIDs)
    }

    private func deleteROIs(ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        recordUndo("Delete \(ids.count) ROI\(ids.count == 1 ? "" : "s")")
        managedROIs.removeAll { ids.contains($0.id) }
        selectedROIIDs.subtract(ids)
        if let sel = selectedROIID, ids.contains(sel) {
            selectedROIID = managedROIs.first(where: { selectedROIIDs.contains($0.id) })?.id ?? managedROIs.first?.id
            if let next = selectedROIID { selectedROIIDs.insert(next) }
        }
        if case .roi(let scopedID) = analysisScope, ids.contains(scopedID) {
            setAnalysisScope(.fullImage)
        }
        roiMeasurements.removeAll { ids.contains($0.roiID) }
        bumpROIGeometryRevision()
        scheduleAutoSaveSidecarIfEnabled()
        requestRedraw()
        flashStatus("Deleted \(ids.count) ROI\(ids.count == 1 ? "" : "s") (⌘Z to undo)")
    }

    func setSelectedROIsVisible(_ visible: Bool) {
        let ids = effectiveSelectedROIIDs
        guard !ids.isEmpty else { return }
        recordUndo(visible ? "Show ROIs" : "Hide ROIs")
        for i in managedROIs.indices where ids.contains(managedROIs[i].id) {
            managedROIs[i].isVisible = visible
        }
        bumpROIGeometryRevision()
        scheduleAutoSaveSidecarIfEnabled()
        requestRedraw()
    }

    func setSelectedROIsColor(_ argb: UInt32) {
        let ids = effectiveSelectedROIIDs
        guard !ids.isEmpty else { return }
        recordUndo("Recolor \(ids.count) ROIs")
        for i in managedROIs.indices where ids.contains(managedROIs[i].id) {
            managedROIs[i].strokeColorARGB = argb
        }
        bumpROIGeometryRevision()
        scheduleAutoSaveSidecarIfEnabled()
        requestRedraw()
    }

    func nudgeSelectedROIs(dx rawDX: Double, dy rawDY: Double) {
        let ids = effectiveSelectedROIIDs
        guard !ids.isEmpty, let b = bundle else { return }
        let visibleTargetIndices = managedROIs.indices.filter { ids.contains(managedROIs[$0].id) && managedROIs[$0].isVisible }
        guard !visibleTargetIndices.isEmpty else { return }
        recordCoalescedUndo("Nudge ROI", window: 0.5)
        for i in visibleTargetIndices {
            var roi = managedROIs[i]
            let dx = max(-roi.bounds.minX, min(CGFloat(b.width) - roi.bounds.maxX, CGFloat(rawDX)))
            let dy = max(-roi.bounds.minY, min(CGFloat(b.height) - roi.bounds.maxY, CGFloat(rawDY)))
            roi.bounds = roi.bounds.offsetBy(dx: dx, dy: dy)
            if !roi.points.isEmpty { roi.points = roi.points.map { CGPoint(x: $0.x + dx, y: $0.y + dy) } }
            if let s = roi.lineStart { roi.lineStart = CGPoint(x: s.x + dx, y: s.y + dy) }
            if let e = roi.lineEnd { roi.lineEnd = CGPoint(x: e.x + dx, y: e.y + dy) }
            managedROIs[i] = roi
        }
        thresholdPrefixCache = nil
        bumpROIGeometryRevision()
        scheduleDebouncedROIMeasure(delayMs: 120)
        scheduleAutoSaveSidecarIfEnabled()
        requestRedraw()
    }

    static let roiPaletteNamed: [(name: String, argb: UInt32)] = [
        ("Emerald", 0xFF34D399),
        ("Sky Cyan", 0xFF38BDF8),
        ("Gold", 0xFFFACC15),
        ("Rose Pink", 0xFFF472B6),
        ("Amber Orange", 0xFFFB923C),
        ("Violet", 0xFFA78BFA),
        ("Lime Green", 0xFF4ADE80),
        ("Electric Cyan", 0xFF22D3EE),
    ]

    func setManagedROIColor(_ id: UUID, argb: UInt32) {
        guard let i = managedROIs.firstIndex(where: { $0.id == id }) else { return }
        recordUndo("Change ROI Color")
        managedROIs[i].strokeColorARGB = argb
        bumpROIGeometryRevision()
        scheduleAutoSaveSidecarIfEnabled()
        requestRedraw()
    }

    func duplicateManagedROI(_ id: UUID) {
        guard let src = managedROIs.first(where: { $0.id == id }), let b = bundle else { return }
        // Pick a clear visible offset scaled to current zoom and flip inward when near right/bottom image borders
        // so duplicates never land invisibly stacked directly on top of the original!
        let step = max(12.0, min(48.0, 24.0 / max(scale, 0.25)))
        let roomRight = Double(b.width) - Double(src.bounds.maxX)
        let roomLeft = Double(src.bounds.minX)
        let dx: Double = roomRight >= step ? step : (roomLeft >= step ? -step : (roomRight >= roomLeft ? max(0, roomRight) : -max(0, roomLeft)))

        let roomDown = Double(b.height) - Double(src.bounds.maxY)
        let roomUp = Double(src.bounds.minY)
        let dy: Double = roomDown >= step ? step : (roomUp >= step ? -step : (roomDown >= roomUp ? max(0, roomDown) : -max(0, roomUp)))

        // Clean incremental numbering ("Cell-25 #2", "Cell-25 #3") instead of "Cell-25 copy copy"
        var baseName = src.name.trimmingCharacters(in: .whitespacesAndNewlines)
        while baseName.hasSuffix(" copy") {
            baseName = String(baseName.dropLast(5)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let hashRange = baseName.range(of: #" #\d+$"#, options: .regularExpression) {
            baseName = String(baseName[..<hashRange.lowerBound])
        }
        if baseName.isEmpty { baseName = "ROI" }
        let existingNames = Set(managedROIs.map(\.name))
        var suffix = 2
        while existingNames.contains("\(baseName) #\(suffix)") { suffix += 1 }

        let copy = ImageJROI(
            name: "\(baseName) #\(suffix)",
            type: src.type,
            bounds: src.bounds.offsetBy(dx: dx, dy: dy),
            points: src.points.map { CGPoint(x: $0.x + dx, y: $0.y + dy) },
            lineStart: src.lineStart.map { CGPoint(x: $0.x + dx, y: $0.y + dy) },
            lineEnd: src.lineEnd.map { CGPoint(x: $0.x + dx, y: $0.y + dy) },
            strokeWidth: src.strokeWidth,
            strokeColorARGB: Self.roiPaletteARGB[managedROIs.count % Self.roiPaletteARGB.count],
            cPosition: src.cPosition,
            zPosition: src.zPosition,
            tPosition: src.tPosition,
            isVisible: true,
            isFlagged: false
        )
        addManagedROI(copy)
    }

    /// Batch undoable duplicate of all `effectiveSelectedROIIDs`, offsetting them cleanly within image bounds and selecting the new copies.
    func duplicateSelectedManagedROIs() {
        let selIDs = effectiveSelectedROIIDs
        let sources = managedROIs.filter { selIDs.contains($0.id) }
        guard !sources.isEmpty, let b = bundle else { return }
        if sources.count == 1 {
            duplicateManagedROI(sources[0].id)
            return
        }

        let step = max(12.0, min(48.0, 24.0 / max(scale, 0.25)))
        var unionMinX = Double.greatestFiniteMagnitude
        var unionMinY = Double.greatestFiniteMagnitude
        var unionMaxX = -Double.greatestFiniteMagnitude
        var unionMaxY = -Double.greatestFiniteMagnitude
        for src in sources {
            unionMinX = min(unionMinX, Double(src.bounds.minX))
            unionMinY = min(unionMinY, Double(src.bounds.minY))
            unionMaxX = max(unionMaxX, Double(src.bounds.maxX))
            unionMaxY = max(unionMaxY, Double(src.bounds.maxY))
        }
        let roomRight = Double(b.width) - unionMaxX
        let roomLeft = unionMinX
        let groupDX: Double = roomRight >= step ? step : (roomLeft >= step ? -step : (roomRight >= roomLeft ? max(0, roomRight) : -max(0, roomLeft)))
        let roomDown = Double(b.height) - unionMaxY
        let roomUp = unionMinY
        let groupDY: Double = roomDown >= step ? step : (roomUp >= step ? -step : (roomDown >= roomUp ? max(0, roomDown) : -max(0, roomUp)))

        var existingNames = Set(managedROIs.map(\.name))
        var created: [ImageJROI] = []
        created.reserveCapacity(sources.count)
        let basePaletteStart = managedROIs.count

        for (offsetIdx, src) in sources.enumerated() {
            var baseName = src.name.trimmingCharacters(in: .whitespacesAndNewlines)
            while baseName.hasSuffix(" copy") {
                baseName = String(baseName.dropLast(5)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if let hashRange = baseName.range(of: #" #\d+$"#, options: .regularExpression) {
                baseName = String(baseName[..<hashRange.lowerBound])
            }
            if baseName.isEmpty { baseName = "ROI" }
            var suffix = 2
            while existingNames.contains("\(baseName) #\(suffix)") { suffix += 1 }
            let newName = "\(baseName) #\(suffix)"
            existingNames.insert(newName)

            let dx = max(-Double(src.bounds.minX), min(Double(b.width) - Double(src.bounds.maxX), groupDX))
            let dy = max(-Double(src.bounds.minY), min(Double(b.height) - Double(src.bounds.maxY), groupDY))

            created.append(ImageJROI(
                name: newName,
                type: src.type,
                bounds: src.bounds.offsetBy(dx: dx, dy: dy),
                points: src.points.map { CGPoint(x: $0.x + dx, y: $0.y + dy) },
                lineStart: src.lineStart.map { CGPoint(x: $0.x + dx, y: $0.y + dy) },
                lineEnd: src.lineEnd.map { CGPoint(x: $0.x + dx, y: $0.y + dy) },
                strokeWidth: src.strokeWidth,
                strokeColorARGB: Self.roiPaletteARGB[(basePaletteStart + offsetIdx) % Self.roiPaletteARGB.count],
                cPosition: src.cPosition,
                zPosition: src.zPosition,
                tPosition: src.tPosition,
                isVisible: true,
                isFlagged: false
            ))
        }

        recordUndo("Duplicate \(created.count) ROIs")
        spotROIRect = nil
        managedROIs.append(contentsOf: created)
        selectedROIIDs = Set(created.map(\.id))
        selectedROIID = created.last?.id
        showManagedROIs = true
        bumpROIGeometryRevision()
        measureManagedROIs()
        scheduleAutoSaveSidecarIfEnabled()
        flashStatus("Duplicated \(created.count) ROIs")
        requestRedraw()
    }

    // MARK: Smart ROI Curation (Flag, Hide, Bulk Clean)

    func toggleFlagManagedROI(_ id: UUID) {
        guard let i = managedROIs.firstIndex(where: { $0.id == id }) else { return }
        recordUndo(managedROIs[i].isFlagged ? "Unflag ROI" : "Flag ROI")
        managedROIs[i].isFlagged.toggle()
        bumpROIGeometryRevision()
        scheduleAutoSaveSidecarIfEnabled()
        requestRedraw()
        flashStatus(managedROIs[i].isFlagged ? "Flagged \(managedROIs[i].name)" : "Unflagged \(managedROIs[i].name)")
    }

    func flagSelectedManagedROIs(_ flagged: Bool) {
        let ids = effectiveSelectedROIIDs
        guard !ids.isEmpty else { return }
        recordUndo(flagged ? "Flag Selected ROIs" : "Unflag Selected ROIs")
        for i in managedROIs.indices where ids.contains(managedROIs[i].id) {
            managedROIs[i].isFlagged = flagged
        }
        bumpROIGeometryRevision()
        scheduleAutoSaveSidecarIfEnabled()
        requestRedraw()
        flashStatus("\(flagged ? "Flagged" : "Unflagged") \(ids.count) ROI\(ids.count == 1 ? "" : "s")")
    }

    func hideFlaggedManagedROIs() {
        let count = managedROIs.filter { $0.isFlagged && $0.isVisible }.count
        guard count > 0 else {
            flashStatus("No visible flagged ROIs")
            return
        }
        recordUndo("Hide Flagged ROIs")
        for i in managedROIs.indices where managedROIs[i].isFlagged {
            managedROIs[i].isVisible = false
        }
        bumpROIGeometryRevision()
        scheduleAutoSaveSidecarIfEnabled()
        requestRedraw()
        flashStatus("Hidden \(count) flagged ROI\(count == 1 ? "" : "s")")
    }

    func deleteHiddenManagedROIs() {
        let hiddenIDs = Set(managedROIs.filter { !$0.isVisible }.map(\.id))
        guard !hiddenIDs.isEmpty else {
            flashStatus("No hidden ROIs to delete")
            return
        }
        recordUndo("Delete Hidden ROIs")
        managedROIs.removeAll { hiddenIDs.contains($0.id) }
        selectedROIIDs.subtract(hiddenIDs)
        if let sel = selectedROIID, hiddenIDs.contains(sel) {
            selectedROIID = managedROIs.first?.id
            if let next = selectedROIID {
                selectedROIIDs = [next]
            } else {
                selectedROIIDs = []
            }
        }
        if case .roi(let scopedID) = analysisScope, hiddenIDs.contains(scopedID) {
            setAnalysisScope(.fullImage)
        }
        roiMeasurements.removeAll { hiddenIDs.contains($0.roiID) }
        bumpROIGeometryRevision()
        scheduleAutoSaveSidecarIfEnabled()
        requestRedraw()
        flashStatus("Deleted \(hiddenIDs.count) hidden ROI\(hiddenIDs.count == 1 ? "" : "s")")
    }

    // MARK: Open Crop / ROI / Cell in Independent Darkroom Window (⇧⌘N) + Save Image / Dataset (⌘S)

    private struct CroppedDatasetSnapshot {
        let cropRect: ExportCropRect
        let bundle: ChannelBundle
        let masks: [SegmentationMaskLayer]
        let activeMaskIndex: Int
        let customColoredMaskIndices: Set<Int>
        let rois: [ImageJROI]
        let spotRuns: [SpotiflowRun]
        let spotRunMeta: [(run: SpotiflowRun, displayName: String, isVisible: Bool, colorARGB: UInt32)]
    }

    private func buildCroppedDataset(
        for rect: CGRect,
        title: String,
        stageForWindow: Bool
    ) -> CroppedDatasetSnapshot? {
        guard let b = bundle else { return nil }
        let imageBounds = CGRect(x: 0, y: 0, width: b.width, height: b.height)
        let clipped = rect.intersection(imageBounds)
        guard !clipped.isNull, !clipped.isEmpty else { return nil }
        let x0 = max(0, min(b.width - 1, Int(floor(clipped.minX))))
        let y0 = max(0, min(b.height - 1, Int(floor(clipped.minY))))
        let x1 = max(x0 + 1, min(b.width, Int(ceil(clipped.maxX))))
        let y1 = max(y0 + 1, min(b.height, Int(ceil(clipped.maxY))))
        let cropRect = ExportCropRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
            .clamped(toWidth: b.width, height: b.height)
        guard cropRect.width >= 2, cropRect.height >= 2 else { return nil }

        syncMaskLayersFromBundle()
        var croppedBundle = HeadlessExporter.cropBundle(b, to: cropRect, recomputeStats: true)
        let cleanCropTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedCropTitle = cleanCropTitle.isEmpty ? "Crop" : cleanCropTitle
        let workspaceTitle = "\(b.title) · \(resolvedCropTitle)"
        let ox = cropRect.x, oy = cropRect.y, cw = cropRect.width, ch = cropRect.height

        var resolvedDir = b.sourceDirectory
        var resolvedURLs: [URL] = []
        var resolvedChannels = croppedBundle.channels
        var stagedURLForMasks: URL? = nil

        if stageForWindow {
            let stageDir = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Caches/Fieldglass/CroppedWorkspaces/\(UUID().uuidString.prefix(8))", isDirectory: true)
            let safeStem = workspaceTitle
                .replacingOccurrences(of: "[^A-Za-z0-9._-]+", with: "_", options: .regularExpression)
                .trimmingCharacters(in: CharacterSet(charactersIn: "._- "))
            let stagedURL = stageDir.appendingPathComponent("\(safeStem.isEmpty ? "crop" : safeStem).tif")
            if (try? HeadlessExporter.writeRaw16BitTIFF(bundle: croppedBundle, to: stagedURL, showRaw: showRaw, preserveAllChannels: true)) != nil {
                resolvedDir = stageDir
                resolvedURLs = [stagedURL]
                stagedURLForMasks = stagedURL
                resolvedChannels = croppedBundle.channels.map { c in
                    let pixels = (showRaw ? c.rawPlane?.pixels : nil) ?? c.plane.pixels
                    let meta = (showRaw ? c.rawPlane?.metadata : nil) ?? c.plane.metadata
                    let stagedPlane = TIFFPlane(url: stagedURL, metadata: meta, pixels: pixels)
                    let stats = (showRaw && c.rawPlane != nil) ? HistogramMath.computeStats(pixels: pixels) : c.stats
                    return LoadedChannel(
                        id: c.id, index: c.index, label: c.label, wavelengthNm: c.wavelengthNm,
                        plane: stagedPlane, stats: stats,
                        rawSiblingURL: nil, rawPlane: nil, display: c.display
                    )
                }
            }
        }

        // Pass `maskPlane: nil, maskCellCount: 0` so `finishLoad` never synthesizes a duplicate "Primary Mask" layer.
        croppedBundle = ChannelBundle(
            title: workspaceTitle,
            sourceDirectory: resolvedDir,
            width: croppedBundle.width,
            height: croppedBundle.height,
            channels: resolvedChannels,
            isStandardRGB: croppedBundle.isStandardRGB,
            physicalSizeXUm: croppedBundle.physicalSizeXUm,
            physicalSizeYUm: croppedBundle.physicalSizeYUm,
            fileFormat: croppedBundle.fileFormat,
            isLabelMask: croppedBundle.isLabelMask,
            maskPlane: nil,
            maskCellCount: 0,
            sourceURLs: resolvedURLs
        )

        // Crop every loaded mask layer (applying active cell exclusions cleanly) and preserve active/color indices.
        var croppedMasks: [SegmentationMaskLayer] = []
        var activeCroppedMaskIdx = 0
        var customColorIndices = Set<Int>()
        let activeSourceID = activeMaskLayer?.id
        for layer in maskLayers where layer.plane.width == b.width && layer.plane.height == b.height {
            let eff = layer.effectivePlane()
            var sub = [UInt16](repeating: 0, count: cw * ch)
            eff.pixels.withUnsafeBufferPointer { src in
                sub.withUnsafeMutableBufferPointer { dst in
                    guard let s = src.baseAddress, let d = dst.baseAddress else { return }
                    for y in 0..<ch {
                        let sOff = (oy + y) * b.width + ox
                        let dOff = y * cw
                        d.advanced(by: dOff).update(from: s.advanced(by: sOff), count: cw)
                    }
                }
            }
            let count = DIPSInspector.countUniqueLabels(in: sub)
            let subMeta = TIFFMetadata(
                width: cw, height: ch, bitsPerSample: 16, samplesPerPixel: 1,
                compression: 1, photometricInterpretation: 1, isBigEndian: false,
                ifdOffset: 0, imageDescription: nil,
                physicalSizeXUm: b.physicalSizeXUm, physicalSizeYUm: b.physicalSizeYUm
            )
            let subPlane = TIFFPlane(url: stagedURLForMasks ?? resolvedDir.appendingPathComponent("crop_mask.tif"), metadata: subMeta, pixels: sub)
            let newIdx = croppedMasks.count
            if layer.id == activeSourceID { activeCroppedMaskIdx = newIdx }
            if customColoredMaskLayerIDs.contains(layer.id) { customColorIndices.insert(newIdx) }
            croppedMasks.append(SegmentationMaskLayer(
                name: layer.name,
                source: layer.source,
                url: nil,
                plane: subPlane,
                objectCount: count,
                isVisible: layer.isVisible,
                colorARGB: layer.colorARGB,
                roiScopeLabel: title,
                modelLabel: layer.modelLabel
            ))
        }

        // Translate overlapping managed ROIs into the crop's coordinate frame, dropping redundant full-frame source rect/oval ROIs.
        let cropCG = CGRect(x: Double(ox), y: Double(oy), width: Double(cw), height: Double(ch))
        let translatedROIs: [ImageJROI] = managedROIs.compactMap { roi in
            guard roi.bounds.intersects(cropCG) else { return nil }
            let dx = -Double(ox), dy = -Double(oy)
            let shiftedBounds = roi.bounds.offsetBy(dx: dx, dy: dy)
                .intersection(CGRect(x: 0, y: 0, width: Double(cw), height: Double(ch)))
            guard !shiftedBounds.isNull, shiftedBounds.width >= 1 || shiftedBounds.height >= 1 else { return nil }
            if shiftedBounds.width >= Double(cw) - 2 && shiftedBounds.height >= Double(ch) - 2
                && (roi.type == .rect || roi.type == .oval) {
                return nil
            }
            return ImageJROI(
                name: roi.name,
                type: roi.type,
                bounds: shiftedBounds,
                points: roi.points.map { CGPoint(x: min(Double(cw), max(0, $0.x + dx)), y: min(Double(ch), max(0, $0.y + dy))) },
                lineStart: roi.lineStart.map { CGPoint(x: min(Double(cw), max(0, $0.x + dx)), y: min(Double(ch), max(0, $0.y + dy))) },
                lineEnd: roi.lineEnd.map { CGPoint(x: min(Double(cw), max(0, $0.x + dx)), y: min(Double(ch), max(0, $0.y + dy))) },
                strokeWidth: roi.strokeWidth,
                strokeColorARGB: roi.strokeColorARGB,
                cPosition: roi.cPosition,
                zPosition: roi.zPosition,
                tPosition: roi.tPosition,
                isVisible: roi.isVisible,
                isFlagged: roi.isFlagged
            )
        }

        // Filter & translate Spotiflow / RS-FISH spots inside the crop
        var translatedRuns: [SpotiflowRun] = []
        var translatedRunMeta: [(run: SpotiflowRun, displayName: String, isVisible: Bool, colorARGB: UInt32)] = []
        for run in allSpotiflowRuns {
            let localSpots: [SpotiflowSpot] = run.dataset.spots.compactMap { sp in
                let nx = sp.xPx - Double(ox)
                let ny = sp.yPx - Double(oy)
                guard nx >= 0, ny >= 0, nx <= Double(cw), ny <= Double(ch) else { return nil }
                return SpotiflowSpot(
                    id: sp.id,
                    xPx: nx,
                    yPx: ny,
                    zPx: sp.zPx,
                    probability: sp.probability,
                    wavelengthNm: sp.wavelengthNm,
                    channelLabel: sp.channelLabel,
                    cellID: sp.cellID,
                    peakIntensity: sp.peakIntensity
                )
            }
            guard !localSpots.isEmpty else { continue }
            var byLabel: [String: [SpotiflowSpot]] = [:]
            var spotsPerCell: [UInt16: [Int: Int]] = [:]
            var totalSpotsPerCell: [UInt16: Int] = [:]
            for sp in localSpots {
                byLabel[sp.channelLabel, default: []].append(sp)
                if let cid = sp.cellID {
                    totalSpotsPerCell[cid, default: 0] += 1
                    if let wl = sp.wavelengthNm {
                        spotsPerCell[cid, default: [:]][wl, default: 0] += 1
                    }
                }
            }
            let chSummaries = byLabel.keys.sorted().map { lbl -> SpotiflowChannelSummary in
                let list = byLabel[lbl] ?? []
                let probs = list.map(\.probability).sorted()
                let meanP = probs.isEmpty ? 0 : probs.reduce(0, +) / Double(probs.count)
                let medP = probs.isEmpty ? 0 : probs[probs.count / 2]
                let inCells = list.filter { $0.cellID != nil }.count
                return SpotiflowChannelSummary(
                    id: lbl,
                    wavelengthNm: list.first?.wavelengthNm,
                    label: lbl,
                    csvURL: run.dataset.sourceDirectory,
                    heatmapURL: nil,
                    totalSpots: list.count,
                    medianProbability: medP,
                    meanProbability: meanP,
                    spotsInCells: inCells,
                    spotsOutsideCells: list.count - inCells
                )
            }
            let subDS = SpotiflowDataset(
                sourceDirectory: run.dataset.sourceDirectory,
                channels: chSummaries,
                spots: localSpots,
                defaultThreshold: run.dataset.defaultThreshold,
                spotsPerCell: spotsPerCell,
                totalSpotsPerCell: totalSpotsPerCell,
                denseCluster: nil,
                modelName: run.dataset.modelName
            )
            let displayName = spotLayerDisplayName(run)
            let subRun = SpotiflowRun(
                id: run.id + "-crop",
                name: displayName,
                modelName: run.modelName,
                directory: run.directory,
                dataset: subDS
            )
            translatedRuns.append(subRun)
            translatedRunMeta.append((
                run: subRun,
                displayName: displayName,
                isVisible: isSpotLayerVisible(run.id),
                colorARGB: spotLayerColorARGB(run)
            ))
        }

        return CroppedDatasetSnapshot(
            cropRect: cropRect,
            bundle: croppedBundle,
            masks: croppedMasks,
            activeMaskIndex: activeCroppedMaskIdx,
            customColoredMaskIndices: customColorIndices,
            rois: translatedROIs,
            spotRuns: translatedRuns,
            spotRunMeta: translatedRunMeta
        )
    }

    func openActiveRegionInNewWindow() {
        guard let ctx = activeRegionContext else {
            flashStatus("Draw a Crop Box (X) or select an ROI first")
            return
        }
        openCropInNewWindow(ctx.rect, title: ctx.title)
    }

    /// True when the active plane is a synthetic Depth-Color Z-projection whose uint16 values encode Z-indices rather than fluorescence intensities.
    var isDepthColorProjectionActive: Bool {
        isMIP && zProjectionMode == .depthColor
    }

    func warnDepthColorQuantificationBlocked() {
        flashStatus("Depth-Color Z-projection encodes Z-index colors, not fluorescence intensities — switch to Max/Mean/Z-slice to quantify")
    }

    func openCropInNewWindow(_ rect: CGRect, title: String) {
        guard let b = bundle,
              let snap = buildCroppedDataset(for: rect, title: title, stageForWindow: true) else { return }

        let spotMeta = snap.spotRunMeta.map {
            CroppedSpotRunMetadata(
                runID: $0.run.id,
                displayName: $0.displayName,
                isVisible: $0.isVisible,
                colorARGB: $0.colorARGB
            )
        }
        let activeCroppedSpotID: String? = activeSpotiflowRun.map { $0.id + "-crop" }
        let displayState = CroppedWorkspaceDisplayState(
            workspaceMode: workspaceMode,
            activeInspectorTab: activeInspectorTab,
            showMasks: showMasks,
            showManagedROIs: showManagedROIs,
            maskOpacity: maskOpacity,
            maskRenderStyle: maskRenderStyle,
            activeMaskLayerIndex: snap.activeMaskIndex,
            customColoredMaskIndices: snap.customColoredMaskIndices,
            showSpotiflowOverlay: showSpotiflowOverlay,
            spotProbThreshold: spotProbThreshold,
            spotMarkerStyle: spotMarkerStyle,
            spotColorMode: spotColorMode,
            showScaleBar: showScaleBar,
            showClipOverlay: showClipOverlay,
            showPixelGrid: showPixelGrid,
            spotRunMetadata: spotMeta,
            activeSpotRunID: activeCroppedSpotID,
            spotChannelThresholds: spotChannelThresholds,
            spotSyncWithImageChannels: spotSyncWithImageChannels,
            hiddenSpotChannels: hiddenSpotChannels
        )
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedTitle = cleanTitle.isEmpty ? "Crop" : cleanTitle
        let winTitle = "\(b.title) — \(resolvedTitle) (\(snap.cropRect.width)×\(snap.cropRect.height))"
        if let openWin = onOpenBundleInNewWindow {
            openWin(snap.bundle, snap.masks, snap.rois, snap.spotRuns, winTitle, displayState)
        } else {
            flashStatus("New window handler unavailable")
        }
    }

    /// First-class Save Image / Dataset dialog (`⌘S`): saves the active workspace (including unsaved cropouts!)
    /// OR an explicit crop region as:
    ///   0. 16-bit Multi-Channel TIFF (`.tif`) + optional companion masks, ROIs, spots & display recipe
    ///   1. Fieldglass Project (`.fgproject`) — self-contained package with embedded 16-bit image + all layers
    ///   2. Split Per-Channel 16-bit TIFFs (Folder) — one calibrated TIFF per channel + optional masks & `RoiSet.zip`
    func presentSaveDatasetPanel(
        cropRect: CGRect? = nil,
        suggestedTitle: String? = nil,
        onSaved: (@MainActor () -> Void)? = nil,
        onDismissWithoutSaving: (@MainActor () -> Void)? = nil
    ) {
        guard let b = bundle else {
            flashStatus("Open an image first")
            onDismissWithoutSaving?()
            return
        }
        syncMaskLayersFromBundle()

        let targetBundle: ChannelBundle
        let targetMasks: [SegmentationMaskLayer]
        let targetROIs: [ImageJROI]
        let targetSpotRuns: [(run: SpotiflowRun, displayName: String, isVisible: Bool, colorARGB: UInt32)]
        let partnerForProject: ChannelBundle?
        let defaultBaseName: String

        if let cropRect {
            let cropLabel = suggestedTitle?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                ? suggestedTitle!
                : "Crop"
            guard let snap = buildCroppedDataset(for: cropRect, title: cropLabel, stageForWindow: false) else {
                flashStatus("Invalid crop region")
                onDismissWithoutSaving?()
                return
            }
            targetBundle = snap.bundle
            targetMasks = snap.masks
            targetROIs = snap.rois
            targetSpotRuns = snap.spotRunMeta
            partnerForProject = nil
            let cleanTitle = (b.title as NSString).deletingPathExtension
            let base = cleanTitle.isEmpty ? b.title : cleanTitle
            defaultBaseName = "\(base)_\(cropLabel)"
                .replacingOccurrences(of: "[^A-Za-z0-9._-]+", with: "_", options: .regularExpression)
                .trimmingCharacters(in: CharacterSet(charactersIn: "._- "))
        } else {
            targetBundle = b
            targetMasks = maskLayers
            targetROIs = effectiveExportROIs()
            targetSpotRuns = allSpotiflowRuns.map { run in
                (run: run, displayName: spotLayerDisplayName(run), isVisible: isSpotLayerVisible(run.id), colorARGB: spotLayerColorARGB(run))
            }
            partnerForProject = compareBundle
            let cleanTitle = (suggestedTitle ?? b.title)
                .replacingOccurrences(of: " · ", with: "_")
            let withoutExt = (cleanTitle as NSString).deletingPathExtension
            let base = withoutExt.isEmpty ? cleanTitle : withoutExt
            defaultBaseName = base
                .replacingOccurrences(of: "[^A-Za-z0-9._-]+", with: "_", options: .regularExpression)
                .trimmingCharacters(in: CharacterSet(charactersIn: "._- "))
        }

        let safeBaseName = defaultBaseName.isEmpty ? "Fieldglass_Dataset" : defaultBaseName
        let hasCompanions = !targetMasks.isEmpty || !targetROIs.isEmpty || !targetSpotRuns.isEmpty || !targetBundle.isLabelMask

        let panel = NSSavePanel()
        panel.title = cropRect != nil ? "Save Crop as Dataset" : "Save Image / Dataset"
        panel.prompt = "Save"
        panel.canCreateDirectories = true
        if !isUnsavedCropWorkspace && !b.sourceDirectory.path.contains("/Library/Caches/Fieldglass/") {
            panel.directoryURL = b.sourceDirectory
        }
        panel.allowedContentTypes = [.tiff]
        panel.nameFieldStringValue = "\(safeBaseName).tif"

        let controller = SaveDatasetAccessoryController(
            panel: panel,
            defaultCompanionsOn: hasCompanions,
            channelCount: targetBundle.channels.count,
            maskCount: targetMasks.count,
            roiCount: targetROIs.count,
            spotLayerCount: targetSpotRuns.count
        )
        panel.accessoryView = controller.view

        let response = panel.runModal()
        let selectedFormat = controller.selectedFormat
        let saveCompanions = controller.saveCompanions
        _ = controller // keep delegate/controller alive through modal lifecycle

        guard response == .OK, let rawDest = panel.url else {
            onDismissWithoutSaving?()
            return
        }

        let recipe = DisplayRecipe.capture(
            from: targetBundle,
            showScaleBar: showScaleBar,
            showMasks: showMasks,
            showClipOverlay: showClipOverlay
        )
        let useRaw = showRaw
        let isSavingActiveWindow = (cropRect == nil)
        let savedLoadToken = loadToken
        let wasUnsavedCrop = isUnsavedCropWorkspace
        let wasMultiPlane = targetBundle.stackDimensions?.isMultiPlane == true
        let savedMaskIDs = Set(targetMasks.map(\.id))
        let activeMaskName = activeMaskLayer?.name
        let activeMaskID = isSavingActiveWindow ? activeMaskLayer?.id : targetMasks.first?.id
        let activeSpotName = activeSpotiflowRun.map { spotLayerDisplayName($0) }
        let activeSpotID = isSavingActiveWindow ? activeSpotiflowRun?.id : targetSpotRuns.first?.run.id
        let spotThresh = targetSpotRuns.isEmpty ? nil : spotProbThreshold
        let showSpotsFlag = targetSpotRuns.isEmpty ? nil : showSpotiflowOverlay
        let compareModeRaw = isSavingActiveWindow ? compareMode.rawValue : nil
        let partnerNudgeCopy = isSavingActiveWindow ? partnerNudge : nil
        let wipePosCopy = isSavingActiveWindow ? wipePosition : nil
        let partnerPathCopy = isSavingActiveWindow ? (arbitraryPartnerURL?.path ?? compareBundle?.sourceURLs.first?.path) : nil
        let partnerLabelCopy = isSavingActiveWindow ? arbitraryPartnerLabel : nil
        let landmarksCopy = isSavingActiveWindow ? bigWarpLandmarks : []
        let zIdx = isSavingActiveWindow && targetBundle.stackDimensions?.hasZ == true ? displayZ : nil
        let tIdx = isSavingActiveWindow && targetBundle.stackDimensions?.hasT == true ? displayT : nil
        let mipFlag = isSavingActiveWindow && targetBundle.stackDimensions?.hasZ == true ? isMIP : nil
        let summaryCfgCopy = sharedSummaryConfig
        let compartmentCfgCopy = compartmentConfig
        let spotChThreshCopy = spotChannelThresholds.isEmpty ? nil : spotChannelThresholds
        let hiddenSpotChCopy = hiddenSpotChannels.isEmpty ? nil : Array(hiddenSpotChannels).sorted()
        let spotCellFilterRawCopy = spotCellFilter.rawValue
        let spotSyncCopy = spotSyncWithImageChannels
        let spotMatchRadiusCopy = spotMatchRadiusPx
        let spotOverlapRadiusCopy = spotOverlapRadiusPx
        let spotMarkerStyleCopy = spotMarkerStyle
        let spotColorModeRawCopy = spotColorMode.rawValue
        let maskRenderStyleRawCopy = Self.maskRenderStyleRawString(maskRenderStyle)
        let maskOpacityCopy = Double(maskOpacity)
        let showManagedROIsCopy = showManagedROIs
        let removedSpotIDsCopy = (isSavingActiveWindow && !removedSpotLayerIDs.isEmpty) ? Array(removedSpotLayerIDs).sorted() : nil
        let planes32Snapshot = isSavingActiveWindow ? resolvedMaskPlanes32ByID() : [:]
        let rawPlanes32Snapshot = isSavingActiveWindow ? resolvedRawMaskPlanes32ByID() : [:]
        let spatialBundlePathCopy = isSavingActiveWindow ? spatialBundle?.bundleURL.path : nil
        let channelIndexByLabel: [String: Int] = {
            var map: [String: Int] = [:]
            for ch in targetBundle.channels {
                let oneBased = ch.index + 1
                if map[ch.label] == nil {
                    map[ch.label] = oneBased
                }
                if let nm = ch.wavelengthNm {
                    if map["\(nm) nm"] == nil { map["\(nm) nm"] = oneBased }
                    if map["\(nm)nm"] == nil { map["\(nm)nm"] = oneBased }
                    if map["\(nm)"] == nil { map["\(nm)"] = oneBased }
                }
            }
            return map
        }()

        flashStatus("Saving \(rawDest.lastPathComponent)…")

        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) { () -> Result<SaveDatasetOutcome, any Error> in
                Result {
                    let fm = FileManager.default
                    switch selectedFormat {
                    case .multiChannelTIFF:
                        let ext = rawDest.pathExtension.lowercased()
                        let dest = (ext == "tif" || ext == "tiff")
                            ? rawDest
                            : rawDest.appendingPathExtension("tif")
                        try HeadlessExporter.writeRaw16BitTIFF(
                            bundle: targetBundle,
                            to: dest,
                            showRaw: useRaw,
                            preserveAllChannels: true
                        )
                        let stem = DIPSInspector.tiffStem(of: dest)
                        let parentDir = dest.deletingLastPathComponent()
                        var savedMaskURLs: [UUID: URL] = [:]
                        var parts = ["\(targetBundle.channels.count) ch 16-bit TIFF"]

                        if saveCompanions {
                            try recipe.save(to: parentDir.appendingPathComponent("\(stem).fieldglass.json"))
                            if !targetROIs.isEmpty {
                                try ImageJROICodec.save(targetROIs, to: parentDir.appendingPathComponent("\(stem).fieldglass_rois.zip"))
                                parts.append("\(targetROIs.count) ROIs")
                            }
                            if !targetMasks.isEmpty {
                                let masksDir = parentDir.appendingPathComponent("_fieldglass_masks", isDirectory: true)
                                try fm.createDirectory(at: masksDir, withIntermediateDirectories: true)
                                var usedSlugs = Set<String>()
                                for (i, layer) in targetMasks.enumerated() {
                                    let slug = FilenameSlugifier.uniqueSlug(from: layer.name, fallback: "layer\(i + 1)", used: &usedSlugs)
                                    let maskURL = masksDir.appendingPathComponent("\(stem)_fg_\(slug)_mask.tif")
                                    try AppModel.writeEffectiveLabelTIFF(
                                        for: layer,
                                        mask32: planes32Snapshot[layer.id],
                                        physicalSizeXUm: targetBundle.hasValidCalibration ? targetBundle.physicalSizeXUm : nil,
                                        physicalSizeYUm: targetBundle.hasValidCalibration ? targetBundle.effectivePhysicalSizeYUm : nil,
                                        to: maskURL
                                    )
                                    savedMaskURLs[layer.id] = maskURL
                                }
                                parts.append("\(targetMasks.count) mask\(targetMasks.count == 1 ? "" : "s")")
                            }
                            if !targetSpotRuns.isEmpty {
                                let spotsRoot = parentDir.appendingPathComponent("_spots", isDirectory: true)
                                var usedRunSlugs = Set<String>()
                                var writtenRuns = 0
                                for (i, entry) in targetSpotRuns.enumerated() where !entry.run.dataset.spots.isEmpty {
                                    let rSlug = FilenameSlugifier.uniqueSlug(from: entry.displayName, fallback: "spots\(i + 1)", used: &usedRunSlugs)
                                    let csvURL = spotsRoot
                                        .appendingPathComponent(rSlug, isDirectory: true)
                                        .appendingPathComponent("\(stem)_spots.csv")
                                    try RadialSymmetrySpotCaller.exportRSFishCSV(
                                        spots: entry.run.dataset.spots,
                                        to: csvURL,
                                        channelIndexByLabel: channelIndexByLabel
                                    )
                                    writtenRuns += 1
                                }
                                if writtenRuns > 0 {
                                    parts.append("\(writtenRuns) spot layer\(writtenRuns == 1 ? "" : "s")")
                                }
                            }
                        }
                        return .tiff(dest: dest, stem: stem, savedMaskURLs: savedMaskURLs, summary: parts.joined(separator: " · "))

                    case .fieldglassProject:
                        let dest = rawDest.pathExtension.lowercased() == "fgproject"
                            ? rawDest
                            : rawDest.appendingPathExtension("fgproject")
                        let session = FieldglassProjectSession(
                            schemaVersion: FieldglassProjectSession.currentSchemaVersion,
                            primaryPaths: targetBundle.sourceURLs.map(\.path),
                            partnerPath: partnerPathCopy,
                            partnerLabel: partnerLabelCopy,
                            spatialBundlePath: spatialBundlePathCopy,
                            primaryRecipe: recipe,
                            partnerNudge: partnerNudgeCopy,
                            compareModeRaw: compareModeRaw,
                            wipePosition: wipePosCopy,
                            managedROIs: targetROIs,
                            activeMaskLayerName: activeMaskName,
                            activeSpotLayerName: activeSpotName,
                            spotThreshold: spotThresh,
                            showSpotOverlay: showSpotsFlag,
                            bigWarpLandmarks: landmarksCopy,
                            viewportCenterX: nil,
                            viewportCenterY: nil,
                            viewportScale: nil,
                            zIndex: zIdx,
                            tIndex: tIdx,
                            isMIP: mipFlag,
                            summaryConfig: summaryCfgCopy,
                            compartmentConfig: compartmentCfgCopy,
                            spotChannelThresholds: spotChThreshCopy,
                            hiddenSpotChannels: hiddenSpotChCopy,
                            spotCellFilterRaw: spotCellFilterRawCopy,
                            spotSyncWithImageChannels: spotSyncCopy,
                            spotMatchRadiusPx: spotMatchRadiusCopy,
                            spotOverlapRadiusPx: spotOverlapRadiusCopy,
                            spotMarkerStyle: spotMarkerStyleCopy,
                            spotColorModeRaw: spotColorModeRawCopy,
                            maskRenderStyleRaw: maskRenderStyleRawCopy,
                            maskOpacity: maskOpacityCopy,
                            showManagedROIs: showManagedROIsCopy,
                            activeMaskLayerID: activeMaskID,
                            activeSpotLayerID: activeSpotID,
                            removedSpotLayerIDs: removedSpotIDsCopy
                        )
                        try FieldglassProjectSession.savePackage(
                            session: session,
                            primaryBundle: targetBundle,
                            partnerBundle: partnerForProject,
                            maskLayers: targetMasks,
                            maskPlanes32ByID: rawPlanes32Snapshot,
                            spotRuns: targetSpotRuns,
                            embedImageData: true,
                            to: dest
                        )
                        var parts = [
                            "\(targetBundle.channels.count) ch",
                            "\(targetROIs.count) ROIs",
                            "\(targetMasks.count) mask\(targetMasks.count == 1 ? "" : "s")",
                        ]
                        if !targetSpotRuns.isEmpty {
                            parts.append("\(targetSpotRuns.count) spot layer\(targetSpotRuns.count == 1 ? "" : "s")")
                        }
                        parts.append("Embedded")
                        return .project(dest: dest, detail: parts.joined(separator: " · "))

                    case .splitPerChannelFolder:
                        let cleanPathExt = rawDest.pathExtension.lowercased()
                        let dest = (cleanPathExt == "tif" || cleanPathExt == "tiff" || cleanPathExt == "fgproject")
                            ? rawDest.deletingPathExtension()
                            : rawDest
                        try fm.createDirectory(at: dest, withIntermediateDirectories: true)
                        let stem = dest.lastPathComponent
                        var usedChSlugs = Set<String>()
                        var savedChannelURLs: [URL] = []
                        var savedMaskURLs: [UUID: URL] = [:]
                        for ch in targetBundle.channels {
                            let chSlug = FilenameSlugifier.uniqueSlug(from: ch.label, fallback: "C\(ch.index + 1)", used: &usedChSlugs)
                            let singleBundle = ChannelBundle(
                                title: "\(stem)_\(chSlug)",
                                sourceDirectory: dest,
                                width: targetBundle.width,
                                height: targetBundle.height,
                                channels: [ch],
                                isStandardRGB: false,
                                physicalSizeXUm: targetBundle.physicalSizeXUm,
                                physicalSizeYUm: targetBundle.physicalSizeYUm,
                                fileFormat: "TIFF",
                                isLabelMask: targetBundle.isLabelMask
                            )
                            let chURL = dest.appendingPathComponent("\(stem)_C\(ch.index + 1)_\(chSlug).tif")
                            try HeadlessExporter.writeRaw16BitTIFF(
                                bundle: singleBundle,
                                to: chURL,
                                showRaw: useRaw,
                                preserveAllChannels: true
                            )
                            savedChannelURLs.append(chURL)
                        }
                        var parts = ["\(targetBundle.channels.count) split 16-bit TIFF\(targetBundle.channels.count == 1 ? "" : "s")"]
                        if saveCompanions {
                            try recipe.save(to: dest.appendingPathComponent("\(stem).fieldglass.json"))
                            if !targetROIs.isEmpty {
                                try ImageJROICodec.save(targetROIs, to: dest.appendingPathComponent("RoiSet.zip"))
                                parts.append("RoiSet.zip (\(targetROIs.count))")
                            }
                            if !targetMasks.isEmpty {
                                let masksDir = dest.appendingPathComponent("_masks", isDirectory: true)
                                try fm.createDirectory(at: masksDir, withIntermediateDirectories: true)
                                var usedSlugs = Set<String>()
                                for (i, layer) in targetMasks.enumerated() {
                                    let slug = FilenameSlugifier.uniqueSlug(from: layer.name, fallback: "layer\(i + 1)", used: &usedSlugs)
                                    let maskURL = masksDir.appendingPathComponent("\(stem)_\(slug)_mask.tif")
                                    try AppModel.writeEffectiveLabelTIFF(
                                        for: layer,
                                        mask32: planes32Snapshot[layer.id],
                                        physicalSizeXUm: targetBundle.hasValidCalibration ? targetBundle.physicalSizeXUm : nil,
                                        physicalSizeYUm: targetBundle.hasValidCalibration ? targetBundle.effectivePhysicalSizeYUm : nil,
                                        to: maskURL
                                    )
                                    savedMaskURLs[layer.id] = maskURL
                                }
                                parts.append("\(targetMasks.count) mask\(targetMasks.count == 1 ? "" : "s")")
                            }
                            if !targetSpotRuns.isEmpty {
                                let spotsRoot = dest.appendingPathComponent("_spots", isDirectory: true)
                                var usedRunSlugs = Set<String>()
                                var writtenRuns = 0
                                for (i, entry) in targetSpotRuns.enumerated() where !entry.run.dataset.spots.isEmpty {
                                    let rSlug = FilenameSlugifier.uniqueSlug(from: entry.displayName, fallback: "spots\(i + 1)", used: &usedRunSlugs)
                                    let csvURL = spotsRoot
                                        .appendingPathComponent(rSlug, isDirectory: true)
                                        .appendingPathComponent("\(stem)_spots.csv")
                                    try RadialSymmetrySpotCaller.exportRSFishCSV(
                                        spots: entry.run.dataset.spots,
                                        to: csvURL,
                                        channelIndexByLabel: channelIndexByLabel
                                    )
                                    writtenRuns += 1
                                }
                                if writtenRuns > 0 {
                                    parts.append("\(writtenRuns) spot layer\(writtenRuns == 1 ? "" : "s")")
                                }
                            }
                        }
                        return .splitFolder(dest: dest, channelURLs: savedChannelURLs, savedMaskURLs: savedMaskURLs, summary: parts.joined(separator: " · "))
                    }
                }
            }.value

            await MainActor.run {
                guard let self else {
                    onDismissWithoutSaving?()
                    return
                }
                let sameActiveDocument = isSavingActiveWindow && self.loadToken == savedLoadToken
                let canRebindFlat2D = sameActiveDocument && (!wasMultiPlane || wasUnsavedCrop)
                switch result {
                case .success(let outcome):
                    switch outcome {
                    case .tiff(let dest, let stem, let savedMaskURLs, let summary):
                        if sameActiveDocument {
                            for i in self.maskLayers.indices {
                                let id = self.maskLayers[i].id
                                if let savedURL = savedMaskURLs[id] {
                                    self.maskLayers[i].url = savedURL
                                    self.dirtyMaskLayerIDs.remove(id)
                                }
                            }
                            if canRebindFlat2D {
                                self.rebindSavedWorkspace(primaryURL: dest, displayTitle: stem)
                            }
                        }
                        self.flashStatus("Saved \(dest.lastPathComponent) (\(summary))")
                    case .project(let dest, let detail):
                        RecentItemsStore.recordProject(url: dest, detail: detail, projects: &self.recentProjects)
                        if sameActiveDocument {
                            self.dirtyMaskLayerIDs.subtract(savedMaskIDs)
                            let embeddedPrimary = dest.appendingPathComponent("images/primary.tif")
                            if canRebindFlat2D && FileManager.default.fileExists(atPath: embeddedPrimary.path) {
                                self.rebindSavedWorkspace(
                                    primaryURL: embeddedPrimary,
                                    displayTitle: dest.deletingPathExtension().lastPathComponent,
                                    recordInRecents: false
                                )
                            } else if wasUnsavedCrop {
                                self.isUnsavedCropWorkspace = false
                                self.cleanupStagedCropCacheDirectory()
                            }
                        }
                        self.flashStatus("Saved \(dest.lastPathComponent) (\(detail))")
                    case .splitFolder(let dest, let channelURLs, let savedMaskURLs, let summary):
                        if sameActiveDocument {
                            for i in self.maskLayers.indices {
                                let id = self.maskLayers[i].id
                                if let savedURL = savedMaskURLs[id] {
                                    self.maskLayers[i].url = savedURL
                                    self.dirtyMaskLayerIDs.remove(id)
                                }
                            }
                            if canRebindFlat2D {
                                self.rebindSavedSplitFolderWorkspace(
                                    folderURL: dest,
                                    channelURLs: channelURLs,
                                    displayTitle: dest.lastPathComponent
                                )
                            }
                        }
                        self.flashStatus("Saved \(dest.lastPathComponent)/ (\(summary))")
                    }
                    onSaved?()
                case .failure(let error):
                    self.errorMessage = "Save dataset failed: \(error.localizedDescription)"
                    onDismissWithoutSaving?()
                }
            }
        }
    }

    func computeBlackBorderCrop(completion: @escaping @MainActor (BorderCropAnalysis?) -> Void) {
        guard let b = bundle, !b.isLabelMask else {
            completion(nil)
            return
        }
        let useRaw = showRaw
        let token = loadToken
        let isZStackNotMIP = (b.stackDimensions?.sizeZ ?? 1) > 1 && !isMIP && !b.sourceURLs.isEmpty
        Task { [weak self] in
            let analysis = await Task.detached(priority: .userInitiated) { () -> BorderCropAnalysis in
                if isZStackNotMIP, let dims = b.stackDimensions {
                    let zIndices = StitchBorderCropper.sampledZIndices(sizeZ: dims.sizeZ, currentZ: dims.currentZ)
                    var additionalPlanes: [[TIFFPlane]] = []
                    additionalPlanes.reserveCapacity(zIndices.count)
                    for z in zIndices where z != dims.currentZ {
                        if let sliceBundle = try? ChannelLoader.loadSlice(
                            of: b,
                            zIndex: z,
                            tIndex: dims.currentT,
                            mip: false
                        ), sliceBundle.width == b.width, sliceBundle.height == b.height {
                            let planes = sliceBundle.channels.map { (useRaw ? $0.rawPlane : nil) ?? $0.plane }
                            if !planes.isEmpty {
                                additionalPlanes.append(planes)
                            }
                        }
                    }
                    return StitchBorderCropper.analyze(bundle: b, showRaw: useRaw, additionalPlanes: additionalPlanes)
                }
                return StitchBorderCropper.analyze(bundle: b, showRaw: useRaw)
            }.value
            await MainActor.run {
                guard let self, self.loadToken == token else {
                    completion(nil)
                    return
                }
                completion(analysis)
            }
        }
    }

    func previewBlackBorderTrim() {
        guard let b = bundle, !b.isLabelMask else { return }
        let isMultiZ = (b.stackDimensions?.sizeZ ?? 1) > 1 && !isMIP
        flashStatus(isMultiZ ? "Scanning stitched edges across Z-stack…" : "Scanning stitched edges for black borders…")
        computeBlackBorderCrop { [weak self] analysis in
            guard let self, let analysis else { return }
            guard analysis.hasBlackBorders else {
                self.flashStatus("No black stitch borders detected")
                return
            }
            let r = analysis.cropRect
            self.setSpotROIRect(CGRect(x: r.x, y: r.y, width: r.width, height: r.height))
            self.spotROIMode = false
            self.requestRedraw()
            self.flashStatus("Black border trim ready: \(analysis.summaryText) — press ⇧⌘N to open trimmed in new window or Export")
        }
    }

    func trimBlackBordersIntoNewWindow() {
        guard let b = bundle, !b.isLabelMask else { return }
        let isMultiZ = (b.stackDimensions?.sizeZ ?? 1) > 1 && !isMIP
        flashStatus(isMultiZ ? "Scanning Z-stack edges before trimming…" : "Trimming black stitch borders…")
        computeBlackBorderCrop { [weak self] analysis in
            guard let self, let analysis else { return }
            guard analysis.hasBlackBorders else {
                self.flashStatus("No black stitch borders detected")
                return
            }
            let r = analysis.cropRect
            self.openCropInNewWindow(
                CGRect(x: r.x, y: r.y, width: r.width, height: r.height),
                title: "Trimmed"
            )
            self.flashStatus("Trimmed black borders: \(analysis.summaryText)")
        }
    }

    func promptRenameManagedROI(_ id: UUID) {
        guard let roi = managedROIs.first(where: { $0.id == id }) else { return }
        let alert = NSAlert()
        alert.messageText = "Rename ROI"
        alert.informativeText = "Enter a name for \(roi.name):"
        alert.addButton(withTitle: "Rename")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.stringValue = roi.name
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        if alert.runModal() == .alertFirstButtonReturn {
            renameManagedROI(id, to: field.stringValue)
        }
    }

    private func constrainedROIDragEnd(_ rawEnd: CGPoint, from start: CGPoint, tool: ROIDrawTool, constrainSquare: Bool) -> CGPoint {
        guard constrainSquare, let b = bundle else { return rawEnd }
        let dx = Double(rawEnd.x - start.x)
        let dy = Double(rawEnd.y - start.y)
        switch tool {
        case .rectangle, .oval:
            let signX: Double = dx >= 0 ? 1.0 : -1.0
            let signY: Double = dy >= 0 ? 1.0 : -1.0
            let availX = signX > 0 ? (Double(b.width) - Double(start.x)) : Double(start.x)
            let availY = signY > 0 ? (Double(b.height) - Double(start.y)) : Double(start.y)
            let side = min(max(abs(dx), abs(dy)), min(availX, availY))
            return CGPoint(x: Double(start.x) + signX * side, y: Double(start.y) + signY * side)
        case .line:
            let len = hypot(dx, dy)
            guard len >= 1.0 else { return rawEnd }
            let step = Double.pi / 4.0
            let angle = (atan2(dy, dx) / step).rounded() * step
            let ex = min(max(0.0, Double(start.x) + cos(angle) * len), Double(b.width))
            let ey = min(max(0.0, Double(start.y) + sin(angle) * len), Double(b.height))
            return CGPoint(x: ex, y: ey)
        default:
            return rawEnd
        }
    }

    func roiToolMouseDown(device: CGPoint, clickCount: Int) {
        guard roiDrawTool != .none else { return }
        let isVertexTool = (roiDrawTool == .polygon || roiDrawTool == .multiPoint)
        guard let imgPt = roiImagePoint(fromDevice: device, rejectOutside: isVertexTool) else { return }
        let s = max(backingScale, 0.5)
        let pxScale = max(0.05, CGFloat(scale / s))
        let closeRadiusImg = 10.0 / pxScale
        let dupRadiusImg = 4.0 / pxScale
        let multiPointFinishImg = 2.5 / pxScale

        switch roiDrawTool {
        case .rectangle, .oval, .line:
            activeROIDragStart = imgPt
            activeROIDragCurrent = imgPt
        case .polygon:
            if activePolygonPoints.count >= 3,
               let first = activePolygonPoints.first,
               hypot(imgPt.x - first.x, imgPt.y - first.y) <= closeRadiusImg {
                commitActivePolygonROI()
            } else if clickCount >= 2, activePolygonPoints.count >= 3 {
                commitActivePolygonROI()
            } else if let last = activePolygonPoints.last,
                      hypot(imgPt.x - last.x, imgPt.y - last.y) <= dupRadiusImg {
                // Skip duplicate vertex on clickCount == 1 (or <3-vertex double-click) right on top of the last vertex.
                break
            } else {
                activePolygonPoints.append(imgPt)
            }
        case .multiPoint:
            if clickCount >= 2, let last = activeMultiPoints.last,
               hypot(imgPt.x - last.x, imgPt.y - last.y) <= multiPointFinishImg {
                // Only treat double-click as finish when clicking within <= 2.5 pt of the last placed point;
                // rapid clicks on distinct nearby puncta remain distinct points (Return / right-click Finish commits).
                commitActiveMultiPointROI()
            } else {
                activeMultiPoints.append(imgPt)
            }
        case .none:
            break
        }
        requestRedraw()
    }

    func roiToolMouseDragged(atDevice p: CGPoint, constrainSquare: Bool = false) {
        guard roiDrawTool == .rectangle || roiDrawTool == .oval || roiDrawTool == .line,
              let start = activeROIDragStart,
              let rawPt = roiImagePoint(fromDevice: p) else { return }
        activeROIDragCurrent = constrainedROIDragEnd(rawPt, from: start, tool: roiDrawTool, constrainSquare: constrainSquare)
        requestRedraw()
    }

    func roiToolMouseDragged(device: CGPoint) {
        roiToolMouseDragged(atDevice: device, constrainSquare: false)
    }

    func roiToolMouseUp(atDevice p: CGPoint, constrainSquare: Bool = false) {
        guard roiDrawTool == .rectangle || roiDrawTool == .oval || roiDrawTool == .line,
              let start = activeROIDragStart else { return }
        let rawEnd = roiImagePoint(fromDevice: p) ?? activeROIDragCurrent ?? start
        let end = constrainedROIDragEnd(rawEnd, from: start, tool: roiDrawTool, constrainSquare: constrainSquare)
        activeROIDragStart = nil
        activeROIDragCurrent = nil

        let rect = CGRect(
            x: min(start.x, end.x), y: min(start.y, end.y),
            width: abs(end.x - start.x), height: abs(end.y - start.y)
        )
        let color = Self.roiPaletteARGB[managedROIs.count % Self.roiPaletteARGB.count]
        let idx = managedROIs.count + 1
        var created = false
        switch roiDrawTool {
        case .rectangle:
            if rect.width >= 3, rect.height >= 3 {
                addManagedROI(ImageJROI.rectangle(name: String(format: "ROI-%03d", idx), rect: rect, colorARGB: color))
                created = true
            }
        case .oval:
            if rect.width >= 3, rect.height >= 3 {
                addManagedROI(ImageJROI.oval(name: String(format: "Oval-%03d", idx), rect: rect, colorARGB: color))
                created = true
            }
        case .line:
            if hypot(end.x - start.x, end.y - start.y) >= 3 {
                addManagedROI(ImageJROI.line(name: String(format: "Line-%03d", idx), start: start, end: end, colorARGB: color))
                created = true
            }
        default:
            break
        }
        if created && !roiKeepDrawingAfterCreate {
            roiDrawTool = .none
        }
    }

    func roiToolMouseUp(device: CGPoint) {
        roiToolMouseUp(atDevice: device, constrainSquare: false)
    }

    func commitActivePolygonROI() {
        guard activePolygonPoints.count >= 3 else {
            activePolygonPoints.removeAll()
            return
        }
        let color = Self.roiPaletteARGB[managedROIs.count % Self.roiPaletteARGB.count]
        let roi = ImageJROI.polygon(
            name: String(format: "Poly-%03d", managedROIs.count + 1),
            points: activePolygonPoints, closed: true, colorARGB: color
        )
        activePolygonPoints.removeAll()
        addManagedROI(roi)
        if !roiKeepDrawingAfterCreate { roiDrawTool = .none }
    }

    func commitActiveMultiPointROI() {
        guard !activeMultiPoints.isEmpty else { return }
        let color = Self.roiPaletteARGB[managedROIs.count % Self.roiPaletteARGB.count]
        let roi = ImageJROI.multiPoint(
            name: String(format: "Pts-%03d", managedROIs.count + 1),
            points: activeMultiPoints, colorARGB: color
        )
        activeMultiPoints.removeAll()
        addManagedROI(roi)
        if !roiKeepDrawingAfterCreate { roiDrawTool = .none }
    }

    private static let roiPaletteARGB: [UInt32] = [
        0xFF34D399, // Emerald
        0xFF38BDF8, // Sky Cyan
        0xFFFACC15, // Gold
        0xFFF472B6, // Rose Pink
        0xFFFB923C, // Orange
        0xFFA78BFA, // Violet
        0xFF4ADE80, // Green
        0xFF22D3EE, // Electric Cyan
    ]

    func addManagedROI(_ roi: ImageJROI) {
        recordUndo("Add \(roi.name)")
        spotROIRect = nil
        managedROIs.append(roi)
        selectedROIID = roi.id
        selectedROIIDs = [roi.id]
        showManagedROIs = true
        bumpROIGeometryRevision()
        measureManagedROIs()
        scheduleAutoSaveSidecarIfEnabled()
        flashStatus("Added \(roi.name) (\(roi.type.displayName))")
        requestRedraw()
    }

    /// ImageJ `T` shortcut: promotes active Crop Box or Ruler into the ROI Manager cleanly (and clears the temporary crop overlay so there are never duplicate stacked boxes!).
    func addCurrentSelectionToROIManager() {
        if !activePolygonPoints.isEmpty {
            commitActivePolygonROI()
            return
        }
        if !activeMultiPoints.isEmpty {
            commitActiveMultiPointROI()
            return
        }
        let color = Self.roiPaletteARGB[managedROIs.count % Self.roiPaletteARGB.count]
        if let r = spotROIRect, r.width >= Self.minROISizePx, r.height >= Self.minROISizePx {
            let newROI = ImageJROI.rectangle(name: String(format: "ROI-%03d", managedROIs.count + 1), rect: r, colorARGB: color)
            recordUndo("Promote Crop Box to ROI")
            spotROIRect = nil // promote cleanly — no duplicate box!
            managedROIs.append(newROI)
            selectedROIID = newROI.id
            selectedROIIDs = [newROI.id]
            showManagedROIs = true
            bumpROIGeometryRevision()
            measureManagedROIs()
            scheduleAutoSaveSidecarIfEnabled()
            flashStatus("Added \(newROI.name) (\(newROI.type.displayName))")
            requestRedraw()
            return
        }
        if let line = ruler {
            let newROI = ImageJROI.line(name: String(format: "Line-%03d", managedROIs.count + 1), start: line.start, end: line.end, colorARGB: color)
            addManagedROI(newROI)
            return
        }
        flashStatus("Draw a Crop Box (X), Ruler (R), or pick an ROI tool first")
    }

    func removeManagedROI(_ id: UUID) {
        let name = managedROIs.first(where: { $0.id == id })?.name ?? "ROI"
        recordUndo("Delete \(name)")
        managedROIs.removeAll { $0.id == id }
        selectedROIIDs.remove(id)
        if selectedROIID == id {
            selectedROIID = managedROIs.first(where: { selectedROIIDs.contains($0.id) })?.id ?? managedROIs.first?.id
            if let s = selectedROIID { selectedROIIDs.insert(s) }
        }
        if case .roi(let scopedID) = analysisScope, scopedID == id {
            setAnalysisScope(.fullImage)
        }
        roiMeasurements.removeAll { $0.roiID == id }
        bumpROIGeometryRevision()
        scheduleAutoSaveSidecarIfEnabled()
        requestRedraw()
    }

    func clearAllManagedROIs() {
        if !managedROIs.isEmpty { recordUndo("Clear All ROIs") }
        managedROIs.removeAll()
        selectedROIID = nil
        selectedROIIDs.removeAll()
        if case .roi = analysisScope { setAnalysisScope(.fullImage) }
        roiMeasurements.removeAll()
        cancelActiveROIDraw()
        bumpROIGeometryRevision()
        scheduleAutoSaveSidecarIfEnabled()
        requestRedraw()
    }

    func renameManagedROI(_ id: UUID, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let i = managedROIs.firstIndex(where: { $0.id == id }) else { return }
        guard managedROIs[i].name != trimmed else { return }
        recordUndo("Rename ROI")
        managedROIs[i].name = trimmed
        if let mi = roiMeasurements.firstIndex(where: { $0.roiID == id }) {
            let old = roiMeasurements[mi]
            roiMeasurements[mi] = ROIMeasurementResult(
                id: old.id,
                roiID: old.roiID,
                roiName: trimmed,
                roiType: old.roiType,
                pixelCount: old.pixelCount,
                areaUm2: old.areaUm2,
                perimeterPx: old.perimeterPx,
                perimeterUm: old.perimeterUm,
                centroidX: old.centroidX,
                centroidY: old.centroidY,
                cellCount: old.cellCount,
                spotCount: old.spotCount,
                channels: old.channels,
                isFlagged: old.isFlagged
            )
        }
        bumpROIGeometryRevision()
        scheduleAutoSaveSidecarIfEnabled()
        requestRedraw()
    }

    func toggleManagedROIVisibility(_ id: UUID) {
        guard let i = managedROIs.firstIndex(where: { $0.id == id }) else { return }
        recordUndo(managedROIs[i].isVisible ? "Hide ROI" : "Show ROI")
        managedROIs[i].isVisible.toggle()
        bumpROIGeometryRevision()
        scheduleAutoSaveSidecarIfEnabled()
        requestRedraw()
    }

    func zoomToManagedROI(_ id: UUID, preserveScale: Bool = false) {
        guard let roi = managedROIs.first(where: { $0.id == id }) else { return }
        if spotROIRect != nil {
            recordUndo("Select \(roi.name)")
            spotROIRect = nil
        }
        selectedROIID = id
        if !selectedROIIDs.contains(id) {
            selectedROIIDs = [id]
        }
        if preserveScale {
            focus(onImage: CGPoint(x: roi.bounds.midX, y: roi.bounds.midY), atScale: max(scale, 0.5))
            return
        }
        let pad = max(24.0, max(roi.bounds.width, roi.bounds.height) * 0.35)
        let targetW = max(32.0, roi.bounds.width + pad * 2)
        let targetH = max(32.0, roi.bounds.height + pad * 2)
        let vp = contentPixelSize
        if vp.width > 0 && vp.height > 0 {
            let newScale = min(16.0, max(0.125, min(Double(vp.width) / targetW, Double(vp.height) / targetH)))
            focus(onImage: CGPoint(x: roi.bounds.midX, y: roi.bounds.midY), atScale: newScale)
        } else {
            focus(onImage: CGPoint(x: roi.bounds.midX, y: roi.bounds.midY), atScale: max(scale, 1.0))
        }
    }

    func measureManagedROIs() {
        roiMeasureTask?.cancel()
        roiMeasureTask = nil
        roiMeasureToken &+= 1
        let myToken = roiMeasureToken

        guard let b = bundle else { roiMeasurements = []; return }
        if isDepthColorProjectionActive {
            warnDepthColorQuantificationBlocked()
            roiMeasurements = []
            return
        }
        let rois = effectiveExportROIs()
        guard !rois.isEmpty else { roiMeasurements = []; return }

        let totalROIPixelArea: Double = rois.reduce(0.0) { acc, roi in
            acc + max(1.0, Double(roi.bounds.width)) * max(1.0, Double(roi.bounds.height))
        }
        let totalSpots = effectiveSpotiflow?.totalCount ?? 0

        // Run synchronously for small ROIs + modest spot counts (instant & deterministic for unit/GUI self-tests);
        // offload multi-megapixel ROIs or large (>5k) spot clouds to Task.detached guarded by roiMeasureToken + loadToken.
        if totalROIPixelArea <= 200_000 && totalSpots <= 5_000 {
            let spots: [SpotiflowSpot]? = effectiveSpotiflow != nil ? filteredSpotiflowSpots(ignoringImageSync: true) : nil
            let activePlane16 = activeMaskLayer?.effectivePlane()
                ?? (b.isLabelMask ? b.channels.first?.plane : b.maskPlane)
            let activeMask32 = activeMask32Plane(for: b)
            roiMeasurements = ROIMeasurementEngine.measure(
                rois: rois,
                in: b,
                partner: compareBundle,
                showRaw: showRaw,
                maskPlane: activePlane16,
                mask32: activeMask32,
                spots: spots
            )
            return
        }

        let snapLoadToken = loadToken
        let snapPartner = compareBundle
        let snapShowRaw = showRaw
        let snapActiveLayer = activeMaskLayer
        let snapRawMask32: MaskPlane? = activeMaskLayer.flatMap { rawMask32Plane(for: $0) }
        let snapFallbackMask16: TIFFPlane? = b.isLabelMask ? b.channels.first?.plane : b.maskPlane
        let snapSpatialMaskA: MaskPlane? = (activeMaskLayer == nil && showDualMaskOverlay) ? spatialMaskA : nil
        let snapSpots: [SpotiflowSpot]? = effectiveSpotiflow != nil ? filteredSpotiflowSpots(ignoringImageSync: true) : nil

        roiMeasureTask = Task { [weak self] in
            let measured = await Task.detached(priority: .userInitiated) { () -> [ROIMeasurementResult] in
                if Task.isCancelled { return [] }
                let resolvedMask32: MaskPlane? = {
                    if let raw32 = snapRawMask32, let layer = snapActiveLayer {
                        return AppModel.effectiveMask32Plane(from: raw32, excludedCellIDs: layer.excludedCellIDs)
                    }
                    return snapSpatialMaskA
                }()
                let resolvedPlane16: TIFFPlane? = snapActiveLayer?.effectivePlane() ?? snapFallbackMask16
                if Task.isCancelled { return [] }
                return ROIMeasurementEngine.measure(
                    rois: rois,
                    in: b,
                    partner: snapPartner,
                    showRaw: snapShowRaw,
                    maskPlane: resolvedPlane16,
                    mask32: resolvedMask32,
                    spots: snapSpots
                )
            }.value
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, self.roiMeasureToken == myToken, self.loadToken == snapLoadToken else { return }
                self.roiMeasurements = measured
                self.roiMeasureTask = nil
            }
        }
    }

    private func visibleROIMeasurementsForExport() -> [ROIMeasurementResult] {
        guard let b = bundle else { return [] }
        let visibleROIs = effectiveExportROIs().filter(\.isVisible)
        guard !visibleROIs.isEmpty else { return [] }
        let visibleIDs = Set(visibleROIs.map(\.id))
        let existingVisible = roiMeasurements.filter { visibleIDs.contains($0.roiID) }
        if existingVisible.count == visibleROIs.count {
            return existingVisible
        }
        guard !isDepthColorProjectionActive else { return [] }
        let spots: [SpotiflowSpot]? = effectiveSpotiflow != nil ? filteredSpotiflowSpots(ignoringImageSync: true) : nil
        let activePlane16 = activeMaskLayer?.effectivePlane()
            ?? (b.isLabelMask ? b.channels.first?.plane : b.maskPlane)
        let activeMask32 = activeMask32Plane(for: b)
        return ROIMeasurementEngine.measure(
            rois: visibleROIs,
            in: b,
            partner: compareBundle,
            showRaw: showRaw,
            maskPlane: activePlane16,
            mask32: activeMask32,
            spots: spots
        )
    }

    // MARK: Mask ↔ ROI ↔ Spot Interoperability

    var hasActiveSegmentationMask: Bool {
        if activeMaskLayer != nil || spatialMaskA != nil { return true }
        guard let b = bundle else { return false }
        return b.isLabelMask || b.maskPlane != nil
    }

    /// Promotes a segmented Cellpose or Spatial mask cell into an exact-contour Polygon Managed ROI (preserves concavities!).
    @discardableResult
    func promoteMaskCellToROI(cellID: UInt32) -> ImageJROI? {
        guard cellID > 0, let b = bundle else { return nil }
        guard let roi = buildExactContourROI(
            forCellID: cellID,
            bundle: b,
            colorARGB: Self.roiPaletteARGB[managedROIs.count % Self.roiPaletteARGB.count]
        ) else {
            flashStatus("Cell #\(cellID) not found in active mask")
            return nil
        }
        addManagedROI(roi)
        return roi
    }

    /// Scans `rect` in the active mask and promotes up to `limit` unique segmented cells into exact-contour Polygon ROIs!
    func promoteMaskCellsInRect(_ rect: CGRect, limit: Int = 40) {
        guard let b = bundle else { return }
        let x0 = max(0, min(b.width - 1, Int(floor(rect.minX))))
        let y0 = max(0, min(b.height - 1, Int(floor(rect.minY))))
        let x1 = max(x0, min(b.width - 1, Int(ceil(rect.maxX))))
        let y1 = max(y0, min(b.height - 1, Int(ceil(rect.maxY))))
        let excluded = activeMaskLayer?.excludedCellIDs ?? []
        var foundIDs = Set<UInt32>()
        let activeM32 = activeMask32Plane(for: b)

        if let m32 = activeM32 {
            let w = m32.width
            m32.labels.withUnsafeBufferPointer { buf in
                let base = buf.baseAddress!
                for y in y0...y1 {
                    let row = y * w
                    for x in x0...x1 {
                        let cid = base[row + x]
                        if cid > 0 && !excluded.contains(cid) { foundIDs.insert(cid) }
                    }
                }
            }
        } else if let m16 = activeMaskLayer?.effectivePlane() ?? (b.isLabelMask ? b.channels.first?.plane : b.maskPlane),
                  m16.width == b.width, m16.height == b.height {
            let w = m16.width
            m16.pixels.withUnsafeBufferPointer { buf in
                let base = buf.baseAddress!
                for y in y0...y1 {
                    let row = y * w
                    for x in x0...x1 {
                        let cid = UInt32(base[row + x])
                        if cid > 0 && !excluded.contains(cid) { foundIDs.insert(cid) }
                    }
                }
            }
        }

        let sortedIDs = foundIDs.sorted().prefix(limit)
        guard !sortedIDs.isEmpty else {
            flashStatus("No segmented mask cells found inside this region")
            return
        }
        let existingNames = Set(managedROIs.map(\.name))
        let newIDs = sortedIDs.filter { !existingNames.contains("Cell-\($0)") }
        if !newIDs.isEmpty {
            recordUndo("Promote Mask Cells to ROIs")
            spotROIRect = nil
        }
        // Precompute FULL bounding boxes across the entire mask so cells touching the rect border are traced cleanly.
        let targetSet = Set(newIDs)
        var fullBounds: [UInt32: (minX: Int, minY: Int, maxX: Int, maxY: Int)] = [:]
        if let m32 = activeM32 {
            let w = m32.width, h = m32.height
            m32.labels.withUnsafeBufferPointer { buf in
                let base = buf.baseAddress!
                for y in 0..<h {
                    let row = y * w
                    for x in 0..<w {
                        let cid = base[row + x]
                        guard cid > 0, targetSet.contains(cid) else { continue }
                        if var cur = fullBounds[cid] {
                            if x < cur.minX { cur.minX = x }; if x > cur.maxX { cur.maxX = x }
                            if y < cur.minY { cur.minY = y }; if y > cur.maxY { cur.maxY = y }
                            fullBounds[cid] = cur
                        } else {
                            fullBounds[cid] = (x, y, x, y)
                        }
                    }
                }
            }
        } else if let m16 = activeMaskLayer?.effectivePlane() ?? (b.isLabelMask ? b.channels.first?.plane : b.maskPlane),
                  m16.width == b.width, m16.height == b.height {
            let w = m16.width, h = m16.height
            m16.pixels.withUnsafeBufferPointer { buf in
                let base = buf.baseAddress!
                for y in 0..<h {
                    let row = y * w
                    for x in 0..<w {
                        let cid = UInt32(base[row + x])
                        guard cid > 0, targetSet.contains(cid) else { continue }
                        if var cur = fullBounds[cid] {
                            if x < cur.minX { cur.minX = x }; if x > cur.maxX { cur.maxX = x }
                            if y < cur.minY { cur.minY = y }; if y > cur.maxY { cur.maxY = y }
                            fullBounds[cid] = cur
                        } else {
                            fullBounds[cid] = (x, y, x, y)
                        }
                    }
                }
            }
        }

        var added = 0
        for cid in newIDs {
            let color = Self.roiPaletteARGB[managedROIs.count % Self.roiPaletteARGB.count]
            if let roi = buildExactContourROI(forCellID: cid, bundle: b, precomputedBounds: fullBounds[cid], colorARGB: color) {
                managedROIs.append(roi)
                added += 1
            }
        }
        showManagedROIs = true
        if let last = managedROIs.last {
            selectedROIID = last.id
            selectedROIIDs = [last.id]
        }
        bumpROIGeometryRevision()
        measureManagedROIs()
        scheduleAutoSaveSidecarIfEnabled()
        flashStatus("Promoted \(added) mask cell contour\(added == 1 ? "" : "s") into ROI Manager\(foundIDs.count > limit ? " (first \(limit) of \(foundIDs.count))" : "")")
        requestRedraw()
    }

    private func buildExactContourROI(
        forCellID cellID: UInt32,
        bundle b: ChannelBundle,
        precomputedBounds: (minX: Int, minY: Int, maxX: Int, maxY: Int)? = nil,
        colorARGB: UInt32
    ) -> ImageJROI? {
        let w = b.width, h = b.height
        let m32: MaskPlane? = activeMask32Plane(for: b)
        let m16: TIFFPlane? = (m32 == nil) ? (activeMaskLayer?.effectivePlane() ?? (b.isLabelMask ? b.channels.first?.plane : b.maskPlane)) : nil
        guard m32 != nil || (m16 != nil && m16!.width == w && m16!.height == h && cellID <= UInt32(UInt16.max)) else {
            return nil
        }

        var minX = precomputedBounds?.minX ?? Int.max
        var minY = precomputedBounds?.minY ?? Int.max
        var maxX = precomputedBounds?.maxX ?? Int.min
        var maxY = precomputedBounds?.maxY ?? Int.min

        if precomputedBounds == nil {
            if let m32 {
                m32.labels.withUnsafeBufferPointer { buf in
                    let base = buf.baseAddress!
                    for y in 0..<h {
                        let row = y * w
                        for x in 0..<w where base[row + x] == cellID {
                            if x < minX { minX = x }; if x > maxX { maxX = x }
                            if y < minY { minY = y }; if y > maxY { maxY = y }
                        }
                    }
                }
            } else if let m16 {
                let target = UInt16(cellID)
                m16.pixels.withUnsafeBufferPointer { buf in
                    let base = buf.baseAddress!
                    for y in 0..<h {
                        let row = y * w
                        for x in 0..<w where base[row + x] == target {
                            if x < minX { minX = x }; if x > maxX { maxX = x }
                            if y < minY { minY = y }; if y > maxY { maxY = y }
                        }
                    }
                }
            }
        }

        guard minX <= maxX, minY <= maxY else { return nil }
        let bw = maxX - minX + 1
        let bh = maxY - minY + 1
        let pw = bw + 2
        let ph = bh + 2
        var grid = [UInt8](repeating: 0, count: pw * ph)

        var anyForeground = false
        if let m32 {
            m32.labels.withUnsafeBufferPointer { buf in
                let base = buf.baseAddress!
                for ly in 0..<bh {
                    let sRow = (minY + ly) * w + minX
                    let dRow = (ly + 1) * pw + 1
                    for lx in 0..<bw where base[sRow + lx] == cellID {
                        grid[dRow + lx] = 1
                        anyForeground = true
                    }
                }
            }
        } else if let m16 {
            let target = UInt16(cellID)
            m16.pixels.withUnsafeBufferPointer { buf in
                let base = buf.baseAddress!
                for ly in 0..<bh {
                    let sRow = (minY + ly) * w + minX
                    let dRow = (ly + 1) * pw + 1
                    for lx in 0..<bw where base[sRow + lx] == target {
                        grid[dRow + lx] = 1
                        anyForeground = true
                    }
                }
            }
        }

        guard anyForeground else { return nil }

        // Isolate the largest 8-connected component so a detached 1-2 px noise speck sharing
        // `cellID` above the main cell never hijacks Moore-neighbor tracing (preventing bogus 2×2 px polygons).
        var visited = [Int32](repeating: 0, count: pw * ph)
        var nextCompID: Int32 = 0
        var bestCompID: Int32 = 0
        var bestCompPixels = 0
        var bestStartX = -1
        var bestStartY = -1
        var queue: [Int] = []
        queue.reserveCapacity(min(4096, pw * ph / 4))
        let neighOffsets = [-pw - 1, -pw, -pw + 1, -1, 1, pw - 1, pw, pw + 1]

        for gy in 1...bh {
            let rowOff = gy * pw
            for gx in 1...bw {
                let idx = rowOff + gx
                guard grid[idx] == 1 && visited[idx] == 0 else { continue }
                nextCompID += 1
                let cid = nextCompID
                visited[idx] = cid
                queue.removeAll(keepingCapacity: true)
                queue.append(idx)
                var head = 0
                // Since we scan top-to-bottom, left-to-right, the seed pixel (gx, gy) is guaranteed
                // to be the topmost-leftmost pixel of its component (empty to the West).
                while head < queue.count {
                    let cur = queue[head]
                    head += 1
                    for off in neighOffsets {
                        let nb = cur + off
                        if grid[nb] == 1 && visited[nb] == 0 {
                            visited[nb] = cid
                            queue.append(nb)
                        }
                    }
                }
                if queue.count > bestCompPixels {
                    bestCompPixels = queue.count
                    bestCompID = cid
                    bestStartX = gx
                    bestStartY = gy
                }
            }
        }

        guard bestCompID > 0, bestStartX >= 1, bestStartY >= 1 else { return nil }
        if nextCompID > 1 {
            for i in 0..<grid.count where grid[i] == 1 && visited[i] != bestCompID {
                grid[i] = 0
            }
        }

        let traced = Self.traceMooreBoundary(grid: grid, width: pw, height: ph, startX: bestStartX, startY: bestStartY)
            .map { CGPoint(x: Double(minX + $0.x - 1) + 0.5, y: Double(minY + $0.y - 1) + 0.5) }
        let simplified = Self.simplifyClosedPolygon(traced, tolerance: 0.75, maxVertices: 256)
        if simplified.count >= 3 {
            var area2 = 0.0
            for i in 0..<simplified.count {
                let p0 = simplified[i]
                let p1 = simplified[(i + 1) % simplified.count]
                area2 += Double(p0.x) * Double(p1.y) - Double(p1.x) * Double(p0.y)
            }
            if abs(area2) * 0.5 >= max(0.5, Double(bestCompPixels) * 0.15) {
                return ImageJROI.polygon(name: "Cell-\(cellID)", points: simplified, closed: true, colorARGB: colorARGB)
            }
        }
        let rect = CGRect(x: minX, y: minY, width: max(2, bw), height: max(2, bh))
        return ImageJROI.rectangle(name: "Cell-\(cellID)", rect: rect, colorARGB: colorARGB)
    }

    /// Exact 8-connected Moore-neighbor outer contour trace on a 1-pixel zero-padded binary grid
    /// using Jacob's stopping criterion (handles concavities, thin bridges, pinch points, and 1-px cells cleanly).
    private static func traceMooreBoundary(grid: [UInt8], width: Int, height: Int, startX: Int, startY: Int) -> [(x: Int, y: Int)] {
        // Clockwise neighbor offsets starting from West (index 0): W, NW, N, NE, E, SE, S, SW
        let dirs: [(dx: Int, dy: Int)] = [(-1, 0), (-1, -1), (0, -1), (1, -1), (1, 0), (1, 1), (0, 1), (-1, 1)]
        var contour: [(x: Int, y: Int)] = [(startX, startY)]
        var cx = startX, cy = startY
        // Entered topmost-leftmost start pixel from West (guaranteed empty)
        let initialBackDir = 0
        var backDir = initialBackDir
        var firstStepDir: Int? = nil
        let maxSteps = max(32, width * height * 4)
        var steps = 0

        while steps < maxSteps {
            steps += 1
            var foundNext = false
            // Scan clockwise starting immediately after backDir (pointing from C back to entry pixel).
            for offset in 1...8 {
                let d = (backDir + offset) & 7
                let nx = cx + dirs[d].dx
                let ny = cy + dirs[d].dy
                if nx >= 0, nx < width, ny >= 0, ny < height, grid[ny * width + nx] == 1 {
                    // Entering N from C in direction d sets nextBackDir pointing from N back to C.
                    let nextBackDir = (d + 4) & 7
                    if let first = firstStepDir {
                        // Jacob's stopping criterion: either re-entering start with initialBackDir
                        // or repeating the exact first outgoing step from start.
                        if (nx == startX && ny == startY && nextBackDir == initialBackDir)
                            || (cx == startX && cy == startY && d == first) {
                            if contour.count > 1, let last = contour.last, last.x == startX && last.y == startY {
                                contour.removeLast()
                            }
                            return contour
                        }
                    } else {
                        firstStepDir = d
                    }
                    contour.append((nx, ny))
                    cx = nx
                    cy = ny
                    backDir = nextBackDir
                    foundNext = true
                    break
                }
            }
            if !foundNext { break }
        }
        if contour.count > 1, let last = contour.last, last.x == startX && last.y == startY {
            contour.removeLast()
        }
        return contour
    }

    /// Ramer–Douglas–Peucker simplification for closed polygon contours (collapses pixel staircases while preserving concavities).
    private static func simplifyClosedPolygon(_ pts: [CGPoint], tolerance: Double, maxVertices: Int) -> [CGPoint] {
        guard pts.count > 4 else { return pts }
        func rdp(_ slice: ArraySlice<CGPoint>, eps: Double) -> [CGPoint] {
            guard slice.count > 2 else { return Array(slice) }
            let a = slice.first!, b = slice.last!
            let dx = Double(b.x - a.x), dy = Double(b.y - a.y)
            let lenSq = dx * dx + dy * dy
            var maxDist = -1.0
            var splitIdx = slice.startIndex
            for i in (slice.startIndex + 1)..<(slice.endIndex - 1) {
                let p = slice[i]
                let dist: Double
                if lenSq < 1e-12 {
                    dist = hypot(Double(p.x - a.x), Double(p.y - a.y))
                } else {
                    dist = abs(dy * Double(p.x - a.x) - dx * Double(p.y - a.y)) / lenSq.squareRoot()
                }
                if dist > maxDist {
                    maxDist = dist
                    splitIdx = i
                }
            }
            if maxDist > eps {
                let left = rdp(slice[slice.startIndex...splitIdx], eps: eps)
                let right = rdp(slice[splitIdx..<slice.endIndex], eps: eps)
                return Array(left.dropLast()) + right
            }
            return [a, b]
        }

        // Split closed ring at the two farthest opposite points for symmetric RDP simplification
        let half = pts.count / 2
        var eps = tolerance
        var result: [CGPoint] = pts
        for _ in 0..<5 {
            let p1 = rdp(pts[0...half], eps: eps)
            var secondHalf = Array(pts[half..<pts.count])
            secondHalf.append(pts[0])
            let p2 = rdp(secondHalf[0..<secondHalf.count], eps: eps)
            result = Array(p1.dropLast()) + Array(p2.dropLast())
            if result.count <= maxVertices { break }
            eps *= 1.6
        }
        return result
    }

    /// Creates a crisp centered ROI box around a Spotiflow spot for immediate intensity/colocalization analysis.
    func createROIAroundSpot(_ spot: SpotiflowSpot, sizePx: Double = 40) {
        guard let b = bundle else { return }
        let half = sizePx * 0.5
        let x0 = max(0, min(Double(b.width) - sizePx, spot.xPx - half))
        let y0 = max(0, min(Double(b.height) - sizePx, spot.yPx - half))
        let r = CGRect(x: x0, y: y0, width: min(sizePx, Double(b.width)), height: min(sizePx, Double(b.height)))
        let color = Self.roiPaletteARGB[managedROIs.count % Self.roiPaletteARGB.count]
        addManagedROI(ImageJROI.rectangle(name: "Spot-\(spot.id)", rect: r, colorARGB: color))
    }

    /// Monotone-chain 2D convex hull for fast, clean cell-contour Polygon ROIs.
    private static func convexHull(of pts: [CGPoint]) -> [CGPoint] {
        guard pts.count >= 3 else { return pts }
        let sorted = pts.sorted { a, b in a.x == b.x ? a.y < b.y : a.x < b.x }
        func cross(_ o: CGPoint, _ a: CGPoint, _ b: CGPoint) -> Double {
            Double(a.x - o.x) * Double(b.y - o.y) - Double(a.y - o.y) * Double(b.x - o.x)
        }
        var lower: [CGPoint] = []
        for p in sorted {
            while lower.count >= 2 && cross(lower[lower.count - 2], lower[lower.count - 1], p) <= 0 {
                lower.removeLast()
            }
            lower.append(p)
        }
        var upper: [CGPoint] = []
        for p in sorted.reversed() {
            while upper.count >= 2 && cross(upper[upper.count - 2], upper[upper.count - 1], p) <= 0 {
                upper.removeLast()
            }
            upper.append(p)
        }
        lower.removeLast()
        upper.removeLast()
        return lower + upper
    }

    /// Builds a 16-bit connected-component label plane from the current threshold range and particle filters,
    /// honoring exact Polygon/Oval/Freehand ROI shapes when scoped to a non-rectangular ROI.
    private func buildThresholdLabelPlane(
        minAreaPx: Int = 8,
        maxAreaPx: Int = Int.max,
        excludeEdges: Bool = false
    ) -> (plane: TIFFPlane, keptObjects: Int, channelLabel: String)? {
        guard !isDepthColorProjectionActive else {
            warnDepthColorQuantificationBlocked()
            return nil
        }
        guard let b = bundle, b.channels.indices.contains(thresholdChannelIndex) else { return nil }
        let ch = b.channels[thresholdChannelIndex]
        let plane = showRaw ? (ch.rawPlane ?? ch.plane) : ch.plane
        let w = plane.width, h = plane.height
        let lo = min(thresholdLower, thresholdUpper), hi = max(thresholdLower, thresholdUpper)
        let activeROI = resolvedAnalysisROI
        let roiRect = activeROI?.bounds
        let x0 = roiRect.map { max(0, min(w - 1, Int(floor($0.minX)))) } ?? 0
        let y0 = roiRect.map { max(0, min(h - 1, Int(floor($0.minY)))) } ?? 0
        let x1 = roiRect.map { max(x0, min(w - 1, Int(ceil($0.maxX)) - 1)) } ?? (w - 1)
        let y1 = roiRect.map { max(y0, min(h - 1, Int(ceil($0.maxY)) - 1)) } ?? (h - 1)

        // Exact ROI shape membership mask for non-rectangular ROIs (Polygon / Oval / Freehand / Traced)
        let shapeMask: [Bool]? = {
            guard let roi = activeROI, roi.type != .rect else { return nil }
            let indices = ROIMeasurementEngine.samplePixelIndices(for: roi, width: w, height: h)
            var mask = [Bool](repeating: false, count: w * h)
            for idx in indices where idx >= 0 && idx < mask.count {
                mask[idx] = true
            }
            return mask
        }()

        var visited = [Bool](repeating: false, count: w * h)
        var labels = [UInt16](repeating: 0, count: w * h)
        var nextLabel: UInt16 = 1
        var keptObjects = 0
        var stack: [Int] = []
        var component: [Int] = []
        stack.reserveCapacity(256)
        component.reserveCapacity(256)
        let minA = max(1, minAreaPx)
        let maxA = max(minA, maxAreaPx)

        plane.pixels.withUnsafeBufferPointer { buf in
            let base = buf.baseAddress!
            for y in y0...y1 {
                let row = y * w
                for x in x0...x1 {
                    let start = row + x
                    guard !visited[start] else { continue }
                    if let shapeMask, !shapeMask[start] { continue }
                    let v = base[start]
                    guard v >= lo && v <= hi else { continue }
                    visited[start] = true
                    stack.removeAll(keepingCapacity: true)
                    component.removeAll(keepingCapacity: true)
                    stack.append(start)
                    var touchesEdge = false
                    while let idx = stack.popLast() {
                        component.append(idx)
                        let cx = idx % w, cy = idx / w
                        if cx == x0 || cx == x1 || cy == y0 || cy == y1 { touchesEdge = true }
                        if let shapeMask, !touchesEdge {
                            if cx > 0 && !shapeMask[idx - 1]
                                || cx + 1 < w && !shapeMask[idx + 1]
                                || cy > 0 && !shapeMask[idx - w]
                                || cy + 1 < h && !shapeMask[idx + w] {
                                touchesEdge = true
                            }
                        }
                        for ny in max(y0, cy - 1)...min(y1, cy + 1) {
                            let nrow = ny * w
                            for nx in max(x0, cx - 1)...min(x1, cx + 1) {
                                let nIdx = nrow + nx
                                if !visited[nIdx] {
                                    if let shapeMask, !shapeMask[nIdx] { continue }
                                    let nv = base[nIdx]
                                    if nv >= lo && nv <= hi {
                                        visited[nIdx] = true
                                        stack.append(nIdx)
                                    }
                                }
                            }
                        }
                    }
                    if component.count >= minA && component.count <= maxA && !(excludeEdges && touchesEdge) {
                        let lbl = nextLabel
                        for idx in component { labels[idx] = lbl }
                        keptObjects += 1
                        if nextLabel < UInt16.max { nextLabel &+= 1 }
                    }
                }
            }
        }

        let maskURL = b.sourceDirectory.appendingPathComponent("\(b.title)_threshold_mask.tif")
        let maskMeta = TIFFMetadata(width: w, height: h, bitsPerSample: 16, samplesPerPixel: 1,
                                    compression: 1, photometricInterpretation: 1, isBigEndian: false,
                                    ifdOffset: 0, imageDescription: nil)
        return (TIFFPlane(url: maskURL, metadata: maskMeta, pixels: labels), keptObjects, ch.label)
    }

    func convertThresholdToMaskOverlay(minAreaPx: Int = 8, maxAreaPx: Int = Int.max, excludeEdges: Bool = false) {
        guard let built = buildThresholdLabelPlane(minAreaPx: minAreaPx, maxAreaPx: maxAreaPx, excludeEdges: excludeEdges) else { return }
        guard built.keptObjects > 0 else {
            flashStatus("No objects match current threshold and size filters")
            return
        }
        addMaskLayer(
            plane: built.plane,
            name: "Threshold (\(built.channelLabel))",
            source: .threshold,
            url: nil,
            objectCount: built.keptObjects,
            roiScopeLabel: analysisScopeDisplayLabel,
            modelLabel: activeAutoThresholdMethod?.rawValue ?? "Manual",
            mode: .addNewLayer
        )
        thresholdEnabled = false
        flashStatus("Added mask layer “Threshold (\(built.channelLabel))” (\(Fmt.grouped(built.keptObjects)) objects)")
    }

    func saveThresholdMaskTIFF(minAreaPx: Int = 8, maxAreaPx: Int = Int.max, excludeEdges: Bool = false) {
        guard let b = bundle,
              let built = buildThresholdLabelPlane(minAreaPx: minAreaPx, maxAreaPx: maxAreaPx, excludeEdges: excludeEdges) else { return }
        guard built.keptObjects > 0 else {
            flashStatus("No objects match current threshold and size filters")
            return
        }
        let panel = NSSavePanel()
        panel.title = "Save Threshold Label Mask (.tif)"
        panel.allowedContentTypes = [.tiff]
        let stem = (b.title as NSString).deletingPathExtension
        let safeCh = built.channelLabel.replacingOccurrences(of: "[^A-Za-z0-9._-]", with: "_", options: .regularExpression)
        panel.nameFieldStringValue = "\(stem.isEmpty ? b.title : stem)_\(safeCh)_threshold_mask.tif"
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        do {
            try Self.writeUint16LabelTIFF(
                plane: built.plane,
                physicalSizeXUm: b.hasValidCalibration ? b.physicalSizeXUm : nil,
                to: dest
            )
            flashStatus("Saved \(Fmt.grouped(built.keptObjects))-object mask to \(dest.lastPathComponent)")
        } catch {
            errorMessage = "Failed to save mask TIFF: \(error.localizedDescription)"
        }
    }

    /// Loads any saved uint8/uint16/uint32 label mask TIFF (e.g. from Cellpose / SAM or import) into Fieldglass's multi-layer mask stack!
    func attachMaskOverlay(
        from maskURL: URL,
        mode: CellposeOutputMode = .addNewLayer,
        layerName: String? = nil,
        source: MaskLayerSource = .cellposeSAM,
        roiScopeLabel: String? = nil,
        modelLabel: String? = nil,
        expectedLoadToken: Int? = nil,
        onResult: ((Bool) -> Void)? = nil
    ) {
        let token = expectedLoadToken ?? loadToken
        Task { [weak self] in
            let loaded: Result<(TIFFPlane, Int, MaskPlane?), Error> = await Task.detached(priority: .userInitiated) {
                do {
                    // Decode raw integer label IDs via `readMaskUInt32` FIRST so 8-bit masks never undergo ×257 scaling!
                    let mask32 = try TIFFReader.readMaskUInt32(url: maskURL)
                    let plane = mask32.toUInt16TIFFPlane()
                    let preserved32: MaskPlane? = mask32.maxLabelID > UInt32(UInt16.max) ? mask32 : nil
                    return .success((plane, mask32.uniqueCellCount, preserved32))
                } catch let maskErr {
                    if let plane = try? TIFFReader.read(url: maskURL) {
                        return .success((plane, DIPSInspector.countUniqueLabels(in: plane.pixels), nil))
                    }
                    return .failure(maskErr)
                }
            }.value
            await MainActor.run {
                guard let self, self.loadToken == token, let cur = self.bundle else {
                    onResult?(false)
                    return
                }
                let plane: TIFFPlane
                let cells: Int
                let mask32: MaskPlane?
                switch loaded {
                case .success(let triple):
                    plane = triple.0
                    cells = triple.1
                    mask32 = triple.2
                case .failure(let err):
                    self.errorMessage = "Could not decode mask \(maskURL.lastPathComponent): \(err.localizedDescription)"
                    onResult?(false)
                    return
                }
                guard plane.width == cur.width && plane.height == cur.height else {
                    self.errorMessage = "Mask dimensions (\(plane.width)×\(plane.height)) don't match image (\(cur.width)×\(cur.height))"
                    onResult?(false)
                    return
                }
                guard cells > 0 else {
                    self.flashStatus("Mask contains 0 objects — no blank mask layer added")
                    onResult?(false)
                    return
                }
                let defaultName = layerName ?? maskURL.deletingPathExtension().lastPathComponent
                    .replacingOccurrences(of: "_mask", with: "")
                self.addMaskLayer(
                    plane: plane,
                    name: defaultName,
                    source: source,
                    url: maskURL,
                    objectCount: cells,
                    roiScopeLabel: roiScopeLabel,
                    modelLabel: modelLabel,
                    mode: mode,
                    mask32: mask32
                )
                onResult?(true)
            }
        }
    }

    func copyPixelValues(at coord: PixelCoord) {
        let s = samples(at: coord)
        guard !s.isEmpty else { return }
        let text = "(\(coord.x), \(coord.y))\t" + s.map { "\($0.label)=\($0.value)" }.joined(separator: "\t")
        ClipboardAndSaveHelper.copyText(text, status: "Copied raw 16-bit values at (\(coord.x), \(coord.y))", model: self)
    }

    func pinPixelMatrix(at coord: PixelCoord) {
        showPixelMatrix = true
        pinnedPixelMatrixCoord = coord
        flashStatus("Pinned 9×9 raw uint16 matrix at (\(coord.x), \(coord.y))")
    }

    // MARK: Thoughtful Context-Sensitive Right-Click Menu on Canvas

    func buildCanvasContextMenu(atDevice device: CGPoint) -> NSMenu? {
        guard let b = bundle else { return nil }
        let menu = NSMenu(title: "Canvas Context")
        menu.autoenablesItems = false
        let target = CanvasMenuActionTarget()
        objc_setAssociatedObject(menu, &canvasMenuTargetAssocKey, target, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)

        let imgPt = imagePoint(fromDevice: device)
        let ix = Int(imgPt.x.rounded(.down))
        let iy = Int(imgPt.y.rounded(.down))
        let pixelCoord: PixelCoord? = (ix >= 0 && iy >= 0 && ix < b.width && iy < b.height) ? PixelCoord(x: ix, y: iy) : nil

        // QuickView HUD: expose ONLY QuickView-supported actions (never ROI/Crop draw traps or dead workbench buttons!)
        if isQuickView {
            if let p = pixelCoord {
                let readout = samples(at: p).prefix(4).map { "\($0.label): \($0.value)" }.joined(separator: " · ")
                let header = NSMenuItem(title: "(\(p.x), \(p.y))  \(readout)", action: nil, keyEquivalent: "")
                header.isEnabled = false
                menu.addItem(header)
                menu.addItem(.separator())
                menu.addItem(target.makeItem(title: "Copy Raw 16-bit Pixel Values", symbol: "doc.on.doc") { [weak self] in
                    self?.copyPixelValues(at: p)
                })
            }
            menu.addItem(target.makeItem(title: "Calibrated Ruler (R)", symbol: "ruler", state: rulerMode ? .on : .off) { [weak self] in
                self?.toggleRulerMode()
            })
            menu.addItem(.separator())
            menu.addItem(target.makeItem(title: "Actual Size (1:1)", symbol: "1.magnifyingglass") { [weak self] in self?.actualSize() })
            menu.addItem(target.makeItem(title: "Fit to Window (0)", symbol: "arrow.up.left.and.arrow.down.right") { [weak self] in self?.fit() })

            let overlaysSub = NSMenu(title: "Overlays")
            if b.hasMaskOverlay {
                overlaysSub.addItem(target.makeItem(title: "Segmentation Masks (M)", state: showMasks ? .on : .off) { [weak self] in self?.toggleMasks() })
            }
            if canShowScaleBar {
                overlaysSub.addItem(target.makeItem(title: "Scale Bar (B)", state: showScaleBar ? .on : .off) { [weak self] in self?.toggleScaleBar() })
            }
            if !overlaysSub.items.isEmpty {
                let ovItem = NSMenuItem(title: "Overlays", action: nil, keyEquivalent: "")
                ovItem.submenu = overlaysSub
                menu.addItem(ovItem)
            }

            menu.addItem(.separator())
            if let promote = onPromoteFromQuickView {
                menu.addItem(target.makeItem(title: "Open in Full Darkroom (↩)", symbol: "rectangle.expand.vertical") {
                    promote()
                })
            }
            menu.addItem(target.makeItem(title: "Copy Composite PNG (⇧⌘C)", symbol: "doc.on.doc") { [weak self] in self?.copyCompositeToPasteboard() })
            menu.addItem(target.makeItem(title: "Quick Export PNG… (⇧⌘E)", symbol: "square.and.arrow.up") { [weak self] in self?.presentQuickExportPNGPanel() })
            menu.addItem(target.makeItem(title: "Open in Fiji (⇧⌘F)", symbol: "arrow.up.forward.app") { [weak self] in self?.openActiveInFiji() })
            return menu
        }

        // 0. Mid-drawing Polygon / Multi-Point right-click actions
        if roiDrawTool == .polygon && !activePolygonPoints.isEmpty {
            let count = activePolygonPoints.count
            let header = NSMenuItem(title: "Drawing Polygon · \(count) \(count == 1 ? "vertex" : "vertices")", action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)
            menu.addItem(.separator())
            menu.addItem(target.makeItem(
                title: "Finish Polygon (↩)",
                symbol: "checkmark.circle",
                enabled: count >= 3
            ) { [weak self] in self?.commitActivePolygonROI() })
            menu.addItem(target.makeItem(
                title: "Undo Last Vertex (⌫)",
                symbol: "arrow.uturn.backward",
                enabled: count > 0
            ) { [weak self] in _ = self?.popLastActiveROIVertex() })
            menu.addItem(target.makeItem(
                title: "Cancel Drawing (Esc)",
                symbol: "xmark.circle"
            ) { [weak self] in
                self?.cancelActiveROIDraw()
                self?.roiDrawTool = .none
                self?.requestRedraw()
            })
            return menu
        }
        if roiDrawTool == .multiPoint && !activeMultiPoints.isEmpty {
            let count = activeMultiPoints.count
            let header = NSMenuItem(title: "Drawing Multi-Point · \(count) \(count == 1 ? "point" : "points")", action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)
            menu.addItem(.separator())
            menu.addItem(target.makeItem(
                title: "Finish Multi-Point (↩)",
                symbol: "checkmark.circle",
                enabled: count > 0
            ) { [weak self] in self?.commitActiveMultiPointROI() })
            menu.addItem(target.makeItem(
                title: "Undo Last Point (⌫)",
                symbol: "arrow.uturn.backward",
                enabled: count > 0
            ) { [weak self] in _ = self?.popLastActiveROIVertex() })
            menu.addItem(target.makeItem(
                title: "Cancel Drawing (Esc)",
                symbol: "xmark.circle"
            ) { [weak self] in
                self?.cancelActiveROIDraw()
                self?.roiDrawTool = .none
                self?.requestRedraw()
            })
            return menu
        }

        // 1. Right-clicked inside the active Quick Crop Box (`spotROIRect`) -> prioritize BEFORE underlying Managed ROIs!
        if let crop = spotROIRect, crop.width >= Self.minROISizePx, crop.height >= Self.minROISizePx, crop.contains(imgPt) {
            let header = NSMenuItem(title: "Crop Box · \(Int(crop.width.rounded()))×\(Int(crop.height.rounded())) px", action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)
            menu.addItem(.separator())
            menu.addItem(target.makeItem(title: "Save as Managed ROI (T)", symbol: "plus") { [weak self] in self?.addCurrentSelectionToROIManager() })
            menu.addItem(target.makeItem(title: "Open Crop in New Window (⇧⌘N)", symbol: "macwindow.badge.plus") { [weak self] in self?.openCropInNewWindow(crop, title: "Crop") })
            menu.addItem(target.makeItem(title: "Save Crop as Dataset…", symbol: "externaldrive.badge.plus") { [weak self] in self?.presentSaveDatasetPanel(cropRect: crop, suggestedTitle: "Crop") })
            menu.addItem(target.makeItem(title: "Copy Cropped PNG to Clipboard", symbol: "doc.on.doc") { [weak self] in self?.copyCroppedImageToClipboard(crop, title: "Crop") })
            menu.addItem(target.makeItem(title: "Crop & Export…", symbol: "square.and.arrow.up") { [weak self] in self?.openExportForRect(crop) })
            if canOpenZOrtho {
                menu.addItem(target.makeItem(title: "3D Orthogonal Z-View", symbol: "cube") { [weak self] in
                    self?.openZOrthoForRect(crop, title: "Crop (\(Int(crop.width))×\(Int(crop.height)))")
                })
            }
            menu.addItem(target.makeItem(title: "Send 16-bit Crop to Fiji", symbol: "arrow.up.forward.app") { [weak self] in
                self?.sendRectToFiji(crop, label: "Crop")
            })
            menu.addItem(.separator())
            if !b.isLabelMask {
                menu.addItem(target.makeItem(title: "GPU Threshold inside Crop", symbol: "slider.horizontal.3") { [weak self] in self?.openThresholdForActiveRegion() })
                if b.channels.count >= 2 || compareBundle != nil {
                    menu.addItem(target.makeItem(title: "2D Colocalization inside Crop", symbol: "circle.grid.cross") { [weak self] in self?.openColocalizationForActiveRegion() })
                }
                menu.addItem(target.makeItem(title: "Run Cellpose on This Crop…", symbol: "brain.head.profile") { [weak self] in self?.openCellposeForActiveRegion(restrictToROI: true) })
            }
            if effectiveSpotiflow != nil {
                menu.addItem(target.makeItem(title: "Investigate Spotiflow Spots in Crop", symbol: "sparkles") { [weak self] in self?.openSpotsForActiveRegion() })
            }
            if hasActiveSegmentationMask {
                menu.addItem(target.makeItem(title: "Promote Mask Cells in Crop → ROIs", symbol: "hexagon.fill") { [weak self] in self?.promoteMaskCellsInRect(crop) })
            }
            menu.addItem(.separator())
            menu.addItem(target.makeItem(title: "Clear Crop Box", symbol: "xmark") { [weak self] in self?.clearSpotROI(recordUndoHistory: true) })
            return menu
        }

        // 2. Right-clicked a Managed ROI -> select it (without silently deleting `spotROIRect`!) & offer shape-appropriate actions
        if let roiID = hitTestManagedROI(atDevice: device, includeLargeUnselectedInterior: true),
           let roi = managedROIs.first(where: { $0.id == roiID }) {
            selectedROIID = roiID
            if !selectedROIIDs.contains(roiID) {
                selectedROIIDs = [roiID]
            }
            requestRedraw()

            let isClosedArea = roi.type.isClosedArea
            let umSuffix: String = {
                guard let um = b.physicalSizeXUm, um > 0 else { return "" }
                return String(format: " · %.1f×%.1f µm", roi.bounds.width * um, roi.bounds.height * um)
            }()
            var headerText = "ROI: \(roi.name) · \(Int(roi.bounds.width.rounded()))×\(Int(roi.bounds.height.rounded())) px\(umSuffix)"
            if let m = roiMeasurements.first(where: { $0.roiID == roiID }) {
                var extra: [String] = []
                if let c = m.cellCount { extra.append("\(c) cells") }
                if let sp = m.spotCount { extra.append("\(sp) spots") }
                if !extra.isEmpty { headerText += " (\(extra.joined(separator: " · ")))" }
            }
            let header = NSMenuItem(title: headerText, action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)
            menu.addItem(.separator())

            menu.addItem(target.makeItem(title: "Zoom to ROI", symbol: "scope") { [weak self] in self?.zoomToManagedROI(roiID) })
            menu.addItem(target.makeItem(title: "Measure in ROI Manager", symbol: "tablecells") { [weak self] in
                self?.measureManagedROIs()
                self?.openROIManager()
            })
            menu.addItem(target.makeItem(title: "Rename ROI…", symbol: "pencil") { [weak self] in self?.promptRenameManagedROI(roiID) })
            menu.addItem(target.makeItem(title: "Duplicate ROI", symbol: "plus.square.on.square") { [weak self] in self?.duplicateManagedROI(roiID) })
            menu.addItem(target.makeItem(title: roi.isFlagged ? "Unflag ROI" : "Flag ROI", symbol: roi.isFlagged ? "flag.slash" : "flag") { [weak self] in self?.toggleFlagManagedROI(roiID) })
            menu.addItem(target.makeItem(title: "Hide ROI", symbol: "eye.slash") { [weak self] in self?.toggleManagedROIVisibility(roiID) })

            if isClosedArea {
                menu.addItem(target.makeItem(title: "Open ROI in New Window (⇧⌘N)", symbol: "macwindow.badge.plus") { [weak self] in self?.openCropInNewWindow(roi.bounds, title: roi.name) })
                menu.addItem(target.makeItem(title: "Save Crop as Dataset…", symbol: "externaldrive.badge.plus") { [weak self] in self?.presentSaveDatasetPanel(cropRect: roi.bounds, suggestedTitle: roi.name) })
            }

            let colorSub = NSMenu(title: "Color")
            for swatch in Self.roiPaletteNamed {
                colorSub.addItem(target.makeItem(
                    title: swatch.name,
                    state: roi.strokeColorARGB == swatch.argb ? .on : .off
                ) { [weak self] in self?.setManagedROIColor(roiID, argb: swatch.argb) })
            }
            let colorItem = NSMenuItem(title: "ROI Color", action: nil, keyEquivalent: "")
            colorItem.submenu = colorSub
            menu.addItem(colorItem)

            if isClosedArea {
                menu.addItem(.separator())
                menu.addItem(target.makeItem(title: "Copy Cropped PNG to Clipboard", symbol: "doc.on.doc") { [weak self] in self?.copyCroppedImageToClipboard(roi.bounds, title: roi.name) })
                menu.addItem(target.makeItem(title: "Crop & Export ROI…", symbol: "square.and.arrow.up") { [weak self] in self?.openExportForRect(roi.bounds) })
                if canOpenZOrtho {
                    menu.addItem(target.makeItem(title: "3D Orthogonal Z-View of ROI", symbol: "cube") { [weak self] in
                        self?.openZOrthoForRect(roi.bounds, title: roi.name)
                    })
                }
                menu.addItem(target.makeItem(title: "Send 16-bit Crop to Fiji", symbol: "arrow.up.forward.app") { [weak self] in
                    self?.sendRectToFiji(roi.bounds, label: roi.name)
                })

                menu.addItem(.separator())
                if !b.isLabelMask {
                    menu.addItem(target.makeItem(title: "GPU Threshold inside ROI", symbol: "slider.horizontal.3") { [weak self] in
                        self?.openThresholdForROI(roiID)
                    })
                    if b.channels.count >= 2 || compareBundle != nil {
                        menu.addItem(target.makeItem(title: "2D Colocalization inside ROI", symbol: "circle.grid.cross") { [weak self] in
                            self?.openColocalizationForROI(roiID)
                        })
                    }
                    menu.addItem(target.makeItem(title: "Run Cellpose on This ROI…", symbol: "brain.head.profile") { [weak self] in
                        self?.openCellposeForROI(roiID)
                    })
                }
                if effectiveSpotiflow != nil {
                    menu.addItem(target.makeItem(title: "Investigate Spotiflow Spots in ROI", symbol: "sparkles") { [weak self] in
                        let r = roi.bounds
                        self?.openSpotiflowInvestigator(scope: .region(minX: Double(r.minX), minY: Double(r.minY), maxX: Double(r.maxX), maxY: Double(r.maxY)))
                    })
                }
                if hasActiveSegmentationMask {
                    menu.addItem(target.makeItem(title: "Promote Mask Cells in ROI → ROIs", symbol: "hexagon.fill") { [weak self] in
                        self?.promoteMaskCellsInRect(roi.bounds)
                    })
                }
            }

            menu.addItem(.separator())
            menu.addItem(target.makeItem(title: "Export RoiSet.zip…", symbol: "archivebox") { [weak self] in self?.presentExportRoiSetPanel() })
            menu.addItem(target.makeItem(title: "Delete ROI", symbol: "trash") { [weak self] in self?.removeManagedROI(roiID) })
            return menu
        }

        // 3. Right-clicked on a Spotiflow Spot
        if showSpotiflowOverlay, let hit = hitTestSpotWithRun(atDevice: device) {
            let spot = hit.spot
            let hitRunID = hit.runID
            selectedSpotID = spot.id
            selectedSpotRunID = hitRunID
            let cellTag = spot.cellID.map { " · Cell #\($0)" } ?? ""
            let header = NSMenuItem(
                title: String(format: "Spot #%d · %@ · p = %.2f%@", spot.id, spot.channelLabel, spot.probability, cellTag),
                action: nil, keyEquivalent: ""
            )
            header.isEnabled = false
            menu.addItem(header)
            menu.addItem(.separator())
            menu.addItem(target.makeItem(title: "Inspect in 8× PSF Loupe", symbol: "sparkle.magnifyingglass") { [weak self] in
                self?.selectedSpotID = spot.id
                self?.selectedSpotRunID = hitRunID
                self?.openSpotiflowInvestigator(scope: .spotNeighborhood(spotID: spot.id, centerX: spot.xPx, centerY: spot.yPx, radiusPx: 48))
            })
            if let cid = spot.cellID {
                menu.addItem(target.makeItem(title: "Scope Investigator to Cell #\(cid)", symbol: "hexagon") { [weak self] in
                    self?.setSelectedCell(id32: UInt32(cid))
                    self?.openSpotiflowInvestigator(scope: .cell(cid))
                })
                menu.addItem(target.makeItem(title: "Promote Cell #\(cid) → Managed ROI", symbol: "selection.pin.in.out") { [weak self] in
                    self?.promoteMaskCellToROI(cellID: UInt32(cid))
                })
            }
            menu.addItem(target.makeItem(title: "Create 40×40 px ROI around Spot", symbol: "plus.rectangle") { [weak self] in
                self?.createROIAroundSpot(spot, sizePx: 40)
            })
            if canOpenZOrtho {
                let r = CGRect(x: max(0, spot.xPx - 48), y: max(0, spot.yPx - 48), width: 96, height: 96)
                menu.addItem(target.makeItem(title: "3D Orthogonal Z-View around Spot", symbol: "cube") { [weak self] in
                    self?.openZOrthoForRect(r, title: "Spot #\(spot.id)")
                })
            }
            return menu
        }

        // 4. Right-clicked on a Segmented Mask Cell (16-bit Cellpose or 32-bit Spatial mask)
        if let p = pixelCoord {
            let activeM32 = showDualMaskOverlay ? spatialMaskA : activeMask32Plane(for: b)
            var hitCell32: UInt32? = nil
            if (showDualMaskOverlay || showMasks), let m32 = activeM32 {
                if let lbl = m32.label(x: p.x, y: p.y), lbl > 0 { hitCell32 = lbl }
            }
            if hitCell32 == nil, activeM32 == nil, let lbl16 = labelID(at: p), lbl16 > 0 {
                hitCell32 = UInt32(lbl16)
            }

            if let cid = hitCell32 {
                let header = NSMenuItem(title: "Segmented Cell #\(cid)  (\(p.x), \(p.y))", action: nil, keyEquivalent: "")
                header.isEnabled = false
                menu.addItem(header)
                menu.addItem(.separator())
                menu.addItem(target.makeItem(title: "Select & Inspect Cell #\(cid)", symbol: "scope") { [weak self] in
                    self?.selectCell(atDevice: device)
                })
                let canCurateCell = (activeM32 == nil || !maskLayers.isEmpty)
                if canCurateCell {
                    menu.addItem(target.makeItem(
                        title: isMaskCellFlagged(cid) ? "Unflag Cell #\(cid)" : "Flag Cell #\(cid)",
                        symbol: isMaskCellFlagged(cid) ? "flag.slash" : "flag"
                    ) { [weak self] in
                        self?.toggleFlagMaskCell(cid)
                    })
                    menu.addItem(target.makeItem(title: "Hide / Exclude Cell #\(cid)", symbol: "eye.slash") { [weak self] in
                        self?.toggleExcludeMaskCell(cid)
                    })
                    menu.addItem(target.makeItem(title: "Erase Cell #\(cid) from Mask", symbol: "trash") { [weak self] in
                        self?.eraseMaskCellPermanently(cid)
                    })
                    if activeMaskExcludedCount > 0 {
                        menu.addItem(target.makeItem(title: "Restore Hidden Cells (\(activeMaskExcludedCount))", symbol: "arrow.uturn.backward") { [weak self] in
                            self?.unhideAllMaskCells()
                        })
                    }
                }
                menu.addItem(target.makeItem(title: "Promote Cell #\(cid) → Contour ROI", symbol: "selection.pin.in.out") { [weak self] in
                    self?.promoteMaskCellToROI(cellID: cid)
                })
                let cellRect: CGRect? = {
                    if let m32 = activeM32, m32.width == b.width, m32.height == b.height {
                        let w = m32.width, h = m32.height
                        var minX = w, maxX = -1, minY = h, maxY = -1
                        m32.labels.withUnsafeBufferPointer { buf in
                            guard let base = buf.baseAddress else { return }
                            for y in 0..<h {
                                let row = y * w
                                for x in 0..<w where base[row + x] == cid {
                                    if x < minX { minX = x }
                                    if x > maxX { maxX = x }
                                    if y < minY { minY = y }
                                    if y > maxY { maxY = y }
                                }
                            }
                        }
                        if maxX >= minX, maxY >= minY {
                            let pad = 20
                            let x0 = max(0, minX - pad)
                            let y0 = max(0, minY - pad)
                            let x1 = min(w, maxX + 1 + pad)
                            let y1 = min(h, maxY + 1 + pad)
                            return CGRect(x: x0, y: y0, width: max(1, x1 - x0), height: max(1, y1 - y0))
                        }
                    }
                    if let m16 = activeMaskLayer?.effectivePlane() ?? (b.isLabelMask ? b.channels.first?.plane : b.maskPlane),
                       cid <= UInt32(UInt16.max),
                       let r = ZOrthoExtractor.cellBoundingRect(in: m16, cellID: UInt16(cid), padPx: 20) {
                        return r
                    }
                    return nil
                }()
                if let cellRect {
                    menu.addItem(target.makeItem(title: "Open Cell #\(cid) in New Window", symbol: "macwindow.badge.plus") { [weak self] in
                        self?.openCropInNewWindow(cellRect, title: "Cell-\(cid)")
                    })
                    menu.addItem(target.makeItem(title: "Save Crop as Dataset…", symbol: "externaldrive.badge.plus") { [weak self] in
                        self?.presentSaveDatasetPanel(cropRect: cellRect, suggestedTitle: "Cell-\(cid)")
                    })
                    if canOpenZOrtho {
                        menu.addItem(target.makeItem(title: "3D Orthogonal Z-View of Cell #\(cid)", symbol: "cube") { [weak self] in
                            self?.openZOrthoForRect(cellRect, title: "Cell #\(cid)")
                        })
                    }
                    menu.addItem(target.makeItem(title: "Copy Cell #\(cid) PNG to Clipboard", symbol: "doc.on.doc") { [weak self] in
                        self?.copyCroppedImageToClipboard(cellRect, title: "Cell #\(cid)")
                    })
                    menu.addItem(target.makeItem(title: "Crop & Export Cell #\(cid)…", symbol: "square.and.arrow.up") { [weak self] in
                        self?.openExportForRect(cellRect)
                    })
                    menu.addItem(target.makeItem(title: "Send Cell #\(cid) 16-bit Crop to Fiji", symbol: "arrow.up.forward.app") { [weak self] in
                        self?.sendRectToFiji(cellRect, label: "Cell_\(cid)")
                    })
                }
                if effectiveSpotiflow != nil, cid <= UInt32(UInt16.max) {
                    menu.addItem(target.makeItem(title: "Investigate Spotiflow Spots in Cell #\(cid)", symbol: "sparkles") { [weak self] in
                        self?.setSelectedCell(id32: cid)
                        self?.openSpotiflowInvestigator(scope: .cell(UInt16(cid)))
                    })
                }
                menu.addItem(.separator())
                menu.addItem(target.makeItem(title: "Copy Raw 16-bit Values at (\(p.x), \(p.y))", symbol: "doc.on.doc") { [weak self] in
                    self?.copyPixelValues(at: p)
                })
                menu.addItem(target.makeItem(title: "Pin 9×9 Pixel Matrix at (\(p.x), \(p.y))", symbol: "grid") { [weak self] in
                    self?.pinPixelMatrix(at: p)
                })
                return menu
            }
        }

        // 5. Right-clicked on Open Canvas
        if let p = pixelCoord {
            let readout = samples(at: p).prefix(4).map { "\($0.label): \($0.value)" }.joined(separator: " · ")
            let header = NSMenuItem(title: "(\(p.x), \(p.y))  \(readout)", action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)
            menu.addItem(.separator())
        }

        let drawSub = NSMenu(title: "Draw ROI")
        for tool in ROIDrawTool.allCases where tool != .none {
            drawSub.addItem(target.makeItem(title: tool.rawValue, symbol: tool.symbol) { [weak self] in
                self?.setROIDrawTool(tool)
            })
        }
        let drawItem = NSMenuItem(title: "Draw ROI", action: nil, keyEquivalent: "")
        drawItem.submenu = drawSub
        menu.addItem(drawItem)

        menu.addItem(target.makeItem(title: "Drag Crop Box (X)", symbol: "crop") { [weak self] in
            self?.toggleSpotROIMode(autoOpenInvestigator: false)
        })
        menu.addItem(target.makeItem(title: "Calibrated Ruler (R)", symbol: "ruler") { [weak self] in
            self?.toggleRulerMode()
        })

        if let p = pixelCoord {
            menu.addItem(.separator())
            menu.addItem(target.makeItem(title: "Copy Raw 16-bit Pixel Values", symbol: "doc.on.doc") { [weak self] in
                self?.copyPixelValues(at: p)
            })
            menu.addItem(target.makeItem(title: "Pin 9×9 Pixel Matrix Here", symbol: "grid") { [weak self] in
                self?.pinPixelMatrix(at: p)
            })
        }

        menu.addItem(.separator())
        if !b.isLabelMask {
            menu.addItem(target.makeItem(title: "Run Cellpose Segmentation…", symbol: "brain.head.profile") { [weak self] in
                self?.openCellposeForActiveRegion(restrictToROI: false)
            })
            menu.addItem(target.makeItem(title: "Run Spotiflow Spot Detection…", symbol: "sparkles") { [weak self] in
                self?.openRunner(.spots)
            })
            menu.addItem(target.makeItem(title: "Open Analysis Studio…", symbol: "waveform.path.ecg") { [weak self] in
                self?.openAnalysisStudio()
            })
        }
        menu.addItem(target.makeItem(title: "Open ROI Manager…", symbol: "selection.pin.in.out") { [weak self] in
            self?.openROIManager()
        })
        menu.addItem(target.makeItem(title: "Open Masks Manager…", symbol: "circle.hexagongrid") { [weak self] in
            self?.openMaskManager()
        })

        menu.addItem(.separator())
        menu.addItem(target.makeItem(title: "Actual Size (1:1)", symbol: "1.magnifyingglass") { [weak self] in self?.actualSize() })
        menu.addItem(target.makeItem(title: "Fit to Window (0)", symbol: "arrow.up.left.and.arrow.down.right") { [weak self] in self?.fit() })

        let overlaysSub = NSMenu(title: "Overlays")
        if b.hasMaskOverlay || spatialMaskA != nil || !maskLayers.isEmpty || b.maskURL != nil {
            overlaysSub.addItem(target.makeItem(title: "Segmentation Masks (M)", state: showMasks ? .on : .off) { [weak self] in self?.toggleMasks() })
        }
        if canShowSpots {
            overlaysSub.addItem(target.makeItem(title: "Spotiflow Spots (O)", state: showSpotiflowOverlay ? .on : .off) { [weak self] in self?.toggleSpots() })
        }
        if canShowSeams {
            overlaysSub.addItem(target.makeItem(title: "Stitching Seams (S)", state: showStitchSeams ? .on : .off) { [weak self] in self?.toggleSeams() })
        }
        if !managedROIs.isEmpty {
            overlaysSub.addItem(target.makeItem(title: "Managed ROIs", state: showManagedROIs ? .on : .off) { [weak self] in
                self?.setShowManagedROIs(!(self?.showManagedROIs ?? true))
            })
        }
        if canShowScaleBar {
            overlaysSub.addItem(target.makeItem(title: "Scale Bar (B)", state: showScaleBar ? .on : .off) { [weak self] in self?.toggleScaleBar() })
        }
        if !overlaysSub.items.isEmpty {
            let ovItem = NSMenuItem(title: "Overlays", action: nil, keyEquivalent: "")
            ovItem.submenu = overlaysSub
            menu.addItem(ovItem)
        }

        menu.addItem(.separator())
        menu.addItem(target.makeItem(title: "Save Image / Dataset… (⌘S)", symbol: "externaldrive") { [weak self] in self?.presentSaveDatasetPanel() })
        menu.addItem(target.makeItem(title: "Open Active Stack in Fiji (⇧⌘F)", symbol: "arrow.up.forward.app") { [weak self] in self?.openActiveInFiji() })
        menu.addItem(target.makeItem(title: "Export & Crop Studio… (⌘E)", symbol: "square.and.arrow.up") { [weak self] in self?.presentExportPanel() })
        return menu
    }

    func copyROIMeasurementsTSV() {
        let rows = visibleROIMeasurementsForExport()
        guard !rows.isEmpty else {
            flashStatus("No visible ROI measurements to copy")
            return
        }
        let tsv = ROIMeasurementEngine.formatTable(rows, delimiter: "\t")
        ClipboardAndSaveHelper.copyText(
            tsv,
            status: "Copied \(rows.count) ROI measurement\(rows.count == 1 ? "" : "s") (TSV — paste into Excel/Prism/R)",
            model: self
        )
    }

    func exportROIMeasurementsCSV() {
        let rows = visibleROIMeasurementsForExport()
        guard !rows.isEmpty else {
            flashStatus("No visible ROI measurements to export")
            return
        }
        let safeStem = FilenameSlugifier.slug(from: bundle?.title ?? "Fieldglass", fallback: "Fieldglass")
        ClipboardAndSaveHelper.presentTextSavePanel(
            title: "Export Multi-Channel ROI Measurements (CSV)",
            defaultFilename: "\(safeStem)_measurements.csv",
            allowedContentTypes: [.commaSeparatedText],
            content: ROIMeasurementEngine.formatTable(rows, delimiter: ","),
            successStatus: { dest in "Exported measurements to \(dest.lastPathComponent)" },
            model: self
        )
    }

    // MARK: Live GPU Interactive Thresholding (O(1) Live %Area + Scoped Auto-Threshold + Particle Counter)

    func toggleThresholdOverlay() {
        guard let b = bundle, !b.isLabelMask else { return }
        if !thresholdEnabled && isDepthColorProjectionActive {
            warnDepthColorQuantificationBlocked()
            return
        }
        recordUndo(thresholdEnabled ? "Hide Threshold Overlay" : "Show Threshold Overlay")
        thresholdEnabled.toggle()
        if thresholdEnabled {
            if thresholdChannelIndex >= b.channels.count { thresholdChannelIndex = 0 }
            if activeAutoThresholdMethod == nil && thresholdLower == 500 && thresholdUpper == 65535 {
                let prevApplying = isApplyingUndoRedo
                isApplyingUndoRedo = true
                applyAutoThreshold(.otsu)
                isApplyingUndoRedo = prevApplying
            }
        }
        requestRedraw()
    }

    func setManualThreshold(lower: UInt16, upper: UInt16) {
        if isDepthColorProjectionActive {
            warnDepthColorQuantificationBlocked()
            return
        }
        let lo = min(lower, upper)
        let hi = max(lower, upper)
        guard lo != thresholdLower || hi != thresholdUpper || activeAutoThresholdMethod != nil || !thresholdEnabled else { return }
        recordCoalescedUndo("Adjust Threshold", window: 0.5)
        thresholdLower = lo
        thresholdUpper = hi
        activeAutoThresholdMethod = nil
        thresholdEnabled = true
        requestRedraw()
    }

    private func histogramForCurrentThresholdScope() -> (counts: [Int], total: Int)? {
        guard let b = bundle, b.channels.indices.contains(thresholdChannelIndex) else { return nil }
        let ch = b.channels[thresholdChannelIndex]
        let plane = showRaw ? (ch.rawPlane ?? ch.plane) : ch.plane
        if let roi = resolvedAnalysisROI {
            let indices = ROIMeasurementEngine.samplePixelIndices(for: roi, width: plane.width, height: plane.height)
            guard !indices.isEmpty else { return nil }
            var counts = [Int](repeating: 0, count: 65536)
            plane.pixels.withUnsafeBufferPointer { buf in
                let base = buf.baseAddress!
                for idx in indices { counts[Int(base[idx])] &+= 1 }
            }
            return (counts, indices.count)
        }
        let counts = HistogramMath.histogramCounts(pixels: plane.pixels)
        return (counts, plane.pixels.count)
    }

    /// O(1) instant foreground coverage for the active threshold channel & scope (cached prefix sum; 0.00 ms while dragging sliders!).
    func liveThresholdCoverage() -> (foreground: Int, total: Int, percent: Double) {
        guard let b = bundle, b.channels.indices.contains(thresholdChannelIndex) else { return (0, 0, 0) }
        let roiTag: String = {
            guard let roi = resolvedAnalysisROI else { return "full" }
            let r = roi.bounds
            return "\(roiGeometryRevision):\(roi.id.uuidString):\(roi.type.rawValue):\(Int(r.minX)),\(Int(r.minY)),\(Int(r.width)),\(Int(r.height))"
        }()
        let key = "\(imagePixelGeneration):\(thresholdChannelIndex):\(showRaw):\(roiTag)"
        let prefix: [Int]
        let total: Int
        if let cached = thresholdPrefixCache, cached.key == key {
            prefix = cached.prefix
            total = cached.total
        } else if let hist = histogramForCurrentThresholdScope() {
            var ps = [Int](repeating: 0, count: 65537)
            var running = 0
            for i in 0..<65536 {
                running += hist.counts[i]
                ps[i + 1] = running
            }
            thresholdPrefixCache = (key: key, total: hist.total, prefix: ps)
            prefix = ps
            total = hist.total
        } else {
            return (0, 0, 0)
        }
        let lo = Int(min(thresholdLower, thresholdUpper))
        let hi = Int(max(thresholdLower, thresholdUpper))
        let fg = max(0, prefix[hi + 1] - prefix[lo])
        let pct = total > 0 ? (Double(fg) / Double(total)) * 100.0 : 0.0
        return (fg, total, pct)
    }

    func applyAutoThreshold(_ method: AutoThresholdMethod) {
        if isDepthColorProjectionActive {
            warnDepthColorQuantificationBlocked()
            return
        }
        guard let b = bundle, b.channels.indices.contains(thresholdChannelIndex),
              let hist = histogramForCurrentThresholdScope() else { return }
        recordUndo("Auto Threshold (\(method.rawValue))")
        let ch = b.channels[thresholdChannelIndex]
        let t = ThresholdEngine.autoThreshold(method: method, histogram65536: hist.counts)
        thresholdLower = t
        thresholdUpper = 65535
        activeAutoThresholdMethod = method
        thresholdEnabled = true
        flashStatus("\(method.rawValue) threshold on \(ch.label) (\(analysisScopeDisplayLabel)): ≥ \(Fmt.grouped(t))")
        requestRedraw()
    }

    /// Runs connected-component particle analysis honoring non-rectangular `ImageJROI` shapes (Polygon/Oval/Freehand)
    /// so `% Area`, Particle Counts, Population Mean Intensity, and Created Mask Layers agree pixel-for-pixel.
    private nonisolated static func analyzeParticlesRespectingShape(
        plane: TIFFPlane,
        lower: UInt16,
        upper: UInt16,
        minAreaPx: Int,
        maxAreaPx: Int,
        excludeEdges: Bool,
        roi: ImageJROI?,
        physicalSizeXUm: Double?,
        maxReportedParticles: Int = 2000
    ) -> (summary: ParticleAnalysisSummary, populationMeanIntensity: Double?) {
        if roi == nil || roi?.type == .rect {
            let full = ThresholdEngine.analyzeParticles(
                plane: plane, lower: lower, upper: upper,
                minAreaPx: minAreaPx, maxAreaPx: maxAreaPx,
                excludeEdges: excludeEdges, roi: roi?.bounds,
                physicalSizeXUm: physicalSizeXUm,
                maxReportedParticles: Int.max
            )
            let popMean: Double? = full.particles.isEmpty
                ? nil
                : (full.particles.reduce(0.0) { $0 + $1.meanIntensity } / Double(full.particles.count))
            let truncated = full.particles.count > maxReportedParticles
                ? Array(full.particles.prefix(maxReportedParticles))
                : full.particles
            let summary = ParticleAnalysisSummary(
                lowerThreshold: full.lowerThreshold,
                upperThreshold: full.upperThreshold,
                foregroundPixels: full.foregroundPixels,
                totalPixels: full.totalPixels,
                areaFractionPercent: full.areaFractionPercent,
                particleCount: full.particleCount,
                excludedEdgeCount: full.excludedEdgeCount,
                meanParticleAreaPx: full.meanParticleAreaPx,
                meanParticleAreaUm2: full.meanParticleAreaUm2,
                particles: truncated
            )
            return (summary, popMean)
        }
        guard let roi else {
            return (ParticleAnalysisSummary(
                lowerThreshold: lower, upperThreshold: upper, foregroundPixels: 0, totalPixels: 0,
                areaFractionPercent: 0, particleCount: 0, excludedEdgeCount: 0,
                meanParticleAreaPx: 0, meanParticleAreaUm2: nil, particles: []
            ), nil)
        }

        let w = plane.width
        let h = plane.height
        let x0 = max(0, min(w, Int(floor(roi.bounds.minX))))
        let y0 = max(0, min(h, Int(floor(roi.bounds.minY))))
        let x1 = max(x0, min(w, Int(ceil(roi.bounds.maxX))))
        let y1 = max(y0, min(h, Int(ceil(roi.bounds.maxY))))
        let rw = max(0, x1 - x0)
        let rh = max(0, y1 - y0)
        let boxPx = rw * rh
        guard rw > 0, rh > 0 else {
            return (ParticleAnalysisSummary(
                lowerThreshold: lower, upperThreshold: upper, foregroundPixels: 0, totalPixels: 0,
                areaFractionPercent: 0, particleCount: 0, excludedEdgeCount: 0,
                meanParticleAreaPx: 0, meanParticleAreaUm2: nil, particles: []
            ), nil)
        }

        let sampledIndices = ROIMeasurementEngine.samplePixelIndices(for: roi, width: w, height: h)
        guard !sampledIndices.isEmpty else {
            return (ParticleAnalysisSummary(
                lowerThreshold: lower, upperThreshold: upper, foregroundPixels: 0, totalPixels: 0,
                areaFractionPercent: 0, particleCount: 0, excludedEdgeCount: 0,
                meanParticleAreaPx: 0, meanParticleAreaUm2: nil, particles: []
            ), nil)
        }

        let lo = min(lower, upper)
        let hi = max(lower, upper)
        var inShape = [Bool](repeating: false, count: boxPx)
        var mask = [UInt8](repeating: 0, count: boxPx)
        var totalShapePx = 0
        var fgCount = 0

        plane.pixels.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            for flatIdx in sampledIndices {
                let gx = flatIdx % w
                let gy = flatIdx / w
                let rx = gx - x0
                let ry = gy - y0
                guard rx >= 0 && rx < rw && ry >= 0 && ry < rh else { continue }
                let localIdx = ry * rw + rx
                if !inShape[localIdx] {
                    inShape[localIdx] = true
                    totalShapePx += 1
                    let v = base[flatIdx]
                    if v >= lo && v <= hi {
                        mask[localIdx] = 1
                        fgCount += 1
                    }
                }
            }
        }

        var queue = [Int]()
        queue.reserveCapacity(512)
        var particles: [DetectedParticle] = []
        var totalParticleCount = 0
        var excludedEdgeCount = 0
        var totalParticlePx = 0
        var totalParticleMeanIntensitySum = 0.0
        let pxAreaUm2 = physicalSizeXUm.flatMap { $0 > 0 ? ($0 * $0) : nil }
        let neighbors = [(-1, -1), (0, -1), (1, -1), (-1, 0), (1, 0), (-1, 1), (0, 1), (1, 1)]

        plane.pixels.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            for startIdx in 0..<boxPx where mask[startIdx] == 1 {
                mask[startIdx] = 2
                queue.removeAll(keepingCapacity: true)
                queue.append(startIdx)
                var head = 0
                var minX = rw, maxX = 0, minY = rh, maxY = 0
                var sumX = 0.0, sumY = 0.0, sumVal = 0.0
                var maxVal: UInt16 = 0
                var touchesEdge = false
                while head < queue.count {
                    let cur = queue[head]
                    head += 1
                    let cx = cur % rw
                    let cy = cur / rw
                    if cx == 0 || cx == rw - 1 || cy == 0 || cy == rh - 1 {
                        touchesEdge = true
                    } else if !touchesEdge {
                        if !inShape[cur - 1] || !inShape[cur + 1] || !inShape[cur - rw] || !inShape[cur + rw] {
                            touchesEdge = true
                        }
                    }
                    if cx < minX { minX = cx }
                    if cx > maxX { maxX = cx }
                    if cy < minY { minY = cy }
                    if cy > maxY { maxY = cy }
                    let gx = x0 + cx
                    let gy = y0 + cy
                    sumX += Double(gx) + 0.5
                    sumY += Double(gy) + 0.5
                    let v = base[gy * w + gx]
                    sumVal += Double(v)
                    if v > maxVal { maxVal = v }
                    for (dx, dy) in neighbors {
                        let nx = cx + dx, ny = cy + dy
                        if nx >= 0 && nx < rw && ny >= 0 && ny < rh {
                            let ni = ny * rw + nx
                            if mask[ni] == 1 {
                                mask[ni] = 2
                                queue.append(ni)
                            }
                        }
                    }
                }
                let area = queue.count
                guard area >= minAreaPx && area <= maxAreaPx else { continue }
                if excludeEdges && touchesEdge {
                    excludedEdgeCount += 1
                    continue
                }
                totalParticleCount += 1
                totalParticlePx += area
                let pMean = sumVal / Double(area)
                totalParticleMeanIntensitySum += pMean
                if particles.count < maxReportedParticles {
                    particles.append(DetectedParticle(
                        id: totalParticleCount,
                        pixelCount: area,
                        areaUm2: pxAreaUm2.map { Double(area) * $0 },
                        bounds: CGRect(x: x0 + minX, y: y0 + minY, width: maxX - minX + 1, height: maxY - minY + 1),
                        centroid: CGPoint(x: sumX / Double(area), y: sumY / Double(area)),
                        meanIntensity: pMean,
                        maxIntensity: maxVal,
                        integratedDensity: sumVal
                    ))
                }
            }
        }

        let meanPx = totalParticleCount > 0 ? Double(totalParticlePx) / Double(totalParticleCount) : 0
        let popMean: Double? = totalParticleCount > 0 ? totalParticleMeanIntensitySum / Double(totalParticleCount) : nil
        let summary = ParticleAnalysisSummary(
            lowerThreshold: lo,
            upperThreshold: hi,
            foregroundPixels: fgCount,
            totalPixels: totalShapePx,
            areaFractionPercent: totalShapePx > 0 ? (Double(fgCount) / Double(totalShapePx)) * 100.0 : 0,
            particleCount: totalParticleCount,
            excludedEdgeCount: excludedEdgeCount,
            meanParticleAreaPx: meanPx,
            meanParticleAreaUm2: pxAreaUm2.map { meanPx * $0 },
            particles: particles
        )
        return (summary, popMean)
    }

    func runParticleAnalysis(
        minAreaPx: Int = 4,
        maxAreaPx: Int = Int.max,
        excludeEdges: Bool = false,
        restrictToROI: Bool? = nil,
        silent: Bool = false
    ) {
        guard let b = bundle, b.channels.indices.contains(thresholdChannelIndex) else { return }
        if isDepthColorProjectionActive {
            warnDepthColorQuantificationBlocked()
            lastParticleSummary = nil
            lastParticlePopulationMeanIntensity = nil
            return
        }
        particleRequestToken &+= 1
        let ch = b.channels[thresholdChannelIndex]
        let plane = showRaw ? (ch.rawPlane ?? ch.plane) : ch.plane
        let useROI = restrictToROI ?? (analysisScope != .fullImage)
        let targetROI: ImageJROI? = useROI
            ? (resolvedAnalysisROI ?? activeRegionContext.map { ImageJROI.rectangle(name: $0.title, rect: $0.rect) })
            : nil
        let analyzed = Self.analyzeParticlesRespectingShape(
            plane: plane,
            lower: thresholdLower,
            upper: thresholdUpper,
            minAreaPx: max(1, minAreaPx),
            maxAreaPx: maxAreaPx,
            excludeEdges: excludeEdges,
            roi: targetROI,
            physicalSizeXUm: b.hasValidCalibration ? b.physicalSizeXUm : nil
        )
        lastParticleSummary = analyzed.summary
        lastParticlePopulationMeanIntensity = analyzed.populationMeanIntensity
        if !silent {
            flashStatus("Found \(Fmt.grouped(analyzed.summary.particleCount)) objects · \(String(format: "%.2f%%", analyzed.summary.areaFractionPercent)) area")
        }
    }

    func runParticleAnalysisAsync(
        minAreaPx: Int = 4,
        maxAreaPx: Int = Int.max,
        excludeEdges: Bool = false,
        restrictToROI: Bool? = nil,
        silent: Bool = true,
        onComplete: (@MainActor (Bool) -> Void)? = nil
    ) {
        guard let b = bundle, b.channels.indices.contains(thresholdChannelIndex) else {
            onComplete?(false)
            return
        }
        if isDepthColorProjectionActive {
            warnDepthColorQuantificationBlocked()
            lastParticleSummary = nil
            lastParticlePopulationMeanIntensity = nil
            onComplete?(false)
            return
        }
        let ch = b.channels[thresholdChannelIndex]
        let plane = showRaw ? (ch.rawPlane ?? ch.plane) : ch.plane
        let useROI = restrictToROI ?? (analysisScope != .fullImage)
        let targetROI: ImageJROI? = useROI
            ? (resolvedAnalysisROI ?? activeRegionContext.map { ImageJROI.rectangle(name: $0.title, rect: $0.rect) })
            : nil
        let lower = thresholdLower
        let upper = thresholdUpper
        let physX = b.hasValidCalibration ? b.physicalSizeXUm : nil
        let token = loadToken
        let pxGen = imagePixelGeneration
        let chIdx = thresholdChannelIndex
        particleRequestToken &+= 1
        let reqToken = particleRequestToken

        Task { [weak self] in
            let analyzed = await Task.detached(priority: .userInitiated) {
                Self.analyzeParticlesRespectingShape(
                    plane: plane,
                    lower: lower,
                    upper: upper,
                    minAreaPx: max(1, minAreaPx),
                    maxAreaPx: maxAreaPx,
                    excludeEdges: excludeEdges,
                    roi: targetROI,
                    physicalSizeXUm: physX
                )
            }.value
            await MainActor.run {
                guard let self, self.loadToken == token, self.imagePixelGeneration == pxGen,
                      self.particleRequestToken == reqToken,
                      self.thresholdChannelIndex == chIdx,
                      self.thresholdLower == lower, self.thresholdUpper == upper else {
                    onComplete?(true)
                    return
                }
                self.lastParticleSummary = analyzed.summary
                self.lastParticlePopulationMeanIntensity = analyzed.populationMeanIntensity
                if !silent {
                    self.flashStatus("Found \(Fmt.grouped(analyzed.summary.particleCount)) objects · \(String(format: "%.2f%%", analyzed.summary.areaFractionPercent)) area")
                }
                onComplete?(false)
            }
        }
    }

    func addDetectedParticlesToROIManager(limit: Int = 200) {
        guard let summary = lastParticleSummary, !summary.particles.isEmpty else { return }
        recordUndo("Add Particles to ROI Manager")
        let slice = summary.particles.prefix(limit)
        for p in slice {
            managedROIs.append(ImageJROI.rectangle(
                name: String(format: "Object-%03d", p.id),
                rect: p.bounds,
                colorARGB: 0xFF22D3EE
            ))
        }
        showManagedROIs = true
        bumpROIGeometryRevision()
        measureManagedROIs()
        scheduleAutoSaveSidecarIfEnabled()
        flashStatus("Added \(slice.count) object ROIs to ROI Manager")
        requestRedraw()
    }

    // MARK: Real-Time 2-Channel Colocalization

    func runColocalization(
        channelA: Int,
        channelB: Int,
        usePartnerB: Bool,
        roiID: UUID? = nil,
        manualThresholdA: UInt16? = nil,
        manualThresholdB: UInt16? = nil
    ) {
        guard let b = bundle, b.channels.indices.contains(channelA) else { return }
        if isDepthColorProjectionActive {
            warnDepthColorQuantificationBlocked()
            lastColocalization = nil
            return
        }
        let chA = b.channels[channelA]
        let planeA = showRaw ? (chA.rawPlane ?? chA.plane) : chA.plane

        let planeB: TIFFPlane
        let labelB: String
        if usePartnerB, let p = compareBundle, p.channels.indices.contains(channelB) {
            planeB = p.channels[channelB].plane
            labelB = "Partner: \(p.channels[channelB].label)"
        } else if b.channels.indices.contains(channelB) {
            let chB = b.channels[channelB]
            planeB = showRaw ? (chB.rawPlane ?? chB.plane) : chB.plane
            labelB = chB.label
        } else {
            return
        }

        let roi: ImageJROI? = roiID.flatMap { id in managedROIs.first(where: { $0.id == id }) } ?? resolvedAnalysisROI
        guard let result = ColocalizationEngine.analyze(
            planeA: planeA, labelA: chA.label,
            planeB: planeB, labelB: labelB,
            roi: roi,
            manualThresholdA: manualThresholdA,
            manualThresholdB: manualThresholdB
        ) else {
            flashStatus("Colocalization requires matching pixel dimensions")
            return
        }
        lastColocalization = result
    }

    func runColocalizationAsync(
        channelA: Int,
        channelB: Int,
        usePartnerB: Bool,
        roiID: UUID? = nil,
        manualThresholdA: UInt16? = nil,
        manualThresholdB: UInt16? = nil,
        onComplete: (@MainActor (ColocalizationResult?, Bool) -> Void)? = nil
    ) {
        guard let b = bundle, b.channels.indices.contains(channelA) else {
            onComplete?(nil, false)
            return
        }
        if isDepthColorProjectionActive {
            warnDepthColorQuantificationBlocked()
            lastColocalization = nil
            onComplete?(nil, false)
            return
        }
        let chA = b.channels[channelA]
        let planeA = showRaw ? (chA.rawPlane ?? chA.plane) : chA.plane

        let planeB: TIFFPlane
        let labelB: String
        if usePartnerB, let p = compareBundle, p.channels.indices.contains(channelB) {
            planeB = p.channels[channelB].plane
            labelB = "Partner: \(p.channels[channelB].label)"
        } else if b.channels.indices.contains(channelB) {
            let chB = b.channels[channelB]
            planeB = showRaw ? (chB.rawPlane ?? chB.plane) : chB.plane
            labelB = chB.label
        } else {
            onComplete?(nil, false)
            return
        }

        let roi: ImageJROI? = roiID.flatMap { id in managedROIs.first(where: { $0.id == id }) } ?? resolvedAnalysisROI
        let labelA = chA.label
        let token = loadToken
        let pxGen = imagePixelGeneration
        let dimMismatch = (planeA.width != planeB.width || planeA.height != planeB.height)
        colocRequestToken += 1
        let reqToken = colocRequestToken

        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                ColocalizationEngine.analyze(
                    planeA: planeA, labelA: labelA,
                    planeB: planeB, labelB: labelB,
                    roi: roi,
                    manualThresholdA: manualThresholdA,
                    manualThresholdB: manualThresholdB
                )
            }.value
            await MainActor.run {
                guard let self, self.loadToken == token, self.imagePixelGeneration == pxGen,
                      self.colocRequestToken == reqToken else {
                    onComplete?(nil, true)
                    return
                }
                if let result {
                    self.lastColocalization = result
                } else {
                    self.lastColocalization = nil
                    self.flashStatus(dimMismatch
                        ? "Colocalization requires matching pixel dimensions (\(planeA.width)×\(planeA.height) vs \(planeB.width)×\(planeB.height))"
                        : "Colocalization unavailable for the selected region (insufficient pixels)")
                }
                onComplete?(result, false)
            }
        }
    }

    // MARK: Live 9×9 Raw uint16 Pixel Matrix Inspector (with Pin/Freeze & Copy TSV!)

    func togglePixelMatrix() {
        showPixelMatrix.toggle()
        if !showPixelMatrix { pinnedPixelMatrixCoord = nil }
        flashStatus(showPixelMatrix ? "9×9 Raw Pixel Matrix Inspector on" : "Pixel Matrix Inspector off")
    }

    func togglePinPixelMatrix() {
        if pinnedPixelMatrixCoord != nil {
            pinnedPixelMatrixCoord = nil
        } else if let c = cursor {
            pinnedPixelMatrixCoord = c
        } else if let b = bundle {
            pinnedPixelMatrixCoord = PixelCoord(x: b.width / 2, y: b.height / 2)
        }
    }

    func pixelMatrixAroundCursor(channelIndex: Int, radius: Int = 4) -> (center: PixelCoord, rows: [[UInt16?]])? {
        guard let b = bundle, b.channels.indices.contains(channelIndex) else { return nil }
        guard let c = pinnedPixelMatrixCoord ?? cursor else { return nil }
        let ch = b.channels[channelIndex]
        let plane = showRaw ? (ch.rawPlane ?? ch.plane) : ch.plane
        var rows: [[UInt16?]] = []
        for dy in -radius...radius {
            var row: [UInt16?] = []
            for dx in -radius...radius {
                row.append(plane.sample(x: c.x + dx, y: c.y + dy))
            }
            rows.append(row)
        }
        return (c, rows)
    }

    func copyPixelMatrixTSV(channelIndex: Int) {
        guard let mat = pixelMatrixAroundCursor(channelIndex: channelIndex, radius: 4) else { return }
        let tsv = mat.rows.map { row in
            row.map { $0.map(String.init) ?? "" }.joined(separator: "\t")
        }.joined(separator: "\n") + "\n"
        ClipboardAndSaveHelper.copyText(
            tsv,
            status: "Copied 9×9 raw uint16 matrix at (\(mat.center.x), \(mat.center.y))",
            model: self
        )
    }

    // MARK: Unified Color / LUT Helpers & 5D Time-Series Trajectory

    func presentImportLUTPanel(channelIndex: Int = 0) {
        let panel = NSOpenPanel()
        panel.title = "Import ImageJ / Fiji .lut File"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [UTType(filenameExtension: "lut") ?? .data]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        installAndApplyFijiLUT(from: url, channelIndex: channelIndex)
    }

    func applyChannelLUTToAll(fromIndex sourceIndex: Int) {
        guard let b = bundle, b.channels.indices.contains(sourceIndex) else { return }
        let src = b.channels[sourceIndex].display
        recordUndo("Apply LUT to All Channels")
        if let customName = src.customLUTName,
           let custom = FijiLUTLibrary.lookup(name: customName, path: src.customLUTPath) {
            mutateAllChannelDisplays { _, d in
                d.customLUTName = custom.name
                d.customLUTPath = custom.sourceURL?.path
            }
            flashStatus("Applied Fiji LUT “\(custom.name)” to all channels")
        } else {
            mutateAllChannelDisplays { _, d in
                d.lut = src.lut
                d.customLUTName = nil
                d.customLUTPath = nil
            }
            flashStatus("Applied \(src.lut.shortLabel) LUT to all channels")
        }
    }

    func computeTimeSeriesProfile() {
        guard let b = bundle, !isComputingTimeSeries else { return }
        if let sidecar = TimeSeriesAnalyzer.loadPhotobleachingSidecar(for: b), b.stackDimensions?.hasT != true {
            timeSeriesProfile = sidecar
            flashStatus("Loaded photobleaching sidecar (\(sidecar.frameCount) frames)")
            return
        }
        guard b.stackDimensions?.hasT == true else {
            flashStatus("Active image has only 1 time frame")
            return
        }
        let z = displayZ
        let mip = isMIP
        let roi = activeRegionContext?.rect
        let label = activeRegionContext.map { "ROI: \($0.title)" } ?? "Full Image"
        let token = loadToken
        isComputingTimeSeries = true
        Task { [weak self] in
            let prof = await Task.detached(priority: .userInitiated) {
                TimeSeriesAnalyzer.computeLiveTrajectory(bundle: b, zIndex: z, isMIP: mip, roiRect: roi, scopeLabel: label)
            }.value
            await MainActor.run {
                guard let self, self.loadToken == token else { return }
                self.isComputingTimeSeries = false
                if let prof {
                    self.timeSeriesProfile = prof
                    self.flashStatus("Computed \(prof.frameCount)-frame intensity trajectory (\(label))")
                }
            }
        }
    }

    func copyTimeSeriesTSV() {
        guard let prof = timeSeriesProfile else { return }
        ClipboardAndSaveHelper.copyText(
            TimeSeriesProfile.formatTSV(prof),
            status: "Copied \(prof.frameCount)-frame time-series table (TSV)",
            model: self
        )
    }

    // MARK: Multimodal Workspace Project (.fgproject Package: All Image Data + All Masks + All ROIs + All Spot Layers!)

    func buildProjectSession() -> FieldglassProjectSession? {
        guard let b = bundle else { return nil }
        syncMaskLayersFromBundle()
        let recipe = DisplayRecipe.capture(from: b, showScaleBar: showScaleBar, showMasks: showMasks, showClipOverlay: showClipOverlay)
        let activeSpotName = activeSpotiflowRun.map { spotLayerDisplayName($0) }
        return FieldglassProjectSession(
            schemaVersion: FieldglassProjectSession.currentSchemaVersion,
            primaryPaths: b.sourceURLs.map(\.path),
            partnerPath: arbitraryPartnerURL?.path ?? compareBundle?.sourceURLs.first?.path,
            partnerLabel: arbitraryPartnerLabel,
            spatialBundlePath: spatialBundle?.bundleURL.path,
            primaryRecipe: recipe,
            partnerNudge: partnerNudge,
            compareModeRaw: compareMode.rawValue,
            wipePosition: wipePosition,
            managedROIs: managedROIs,
            activeMaskLayerName: activeMaskLayer?.name,
            activeSpotLayerName: activeSpotName,
            spotThreshold: allSpotiflowRuns.isEmpty ? nil : spotProbThreshold,
            showSpotOverlay: allSpotiflowRuns.isEmpty ? nil : showSpotiflowOverlay,
            bigWarpLandmarks: bigWarpLandmarks,
            viewportCenterX: Double(center.x),
            viewportCenterY: Double(center.y),
            viewportScale: isFitMode ? nil : scale,
            zIndex: b.stackDimensions?.hasZ == true ? displayZ : nil,
            tIndex: b.stackDimensions?.hasT == true ? displayT : nil,
            isMIP: b.stackDimensions?.hasZ == true ? isMIP : nil,
            summaryConfig: sharedSummaryConfig,
            compartmentConfig: compartmentConfig,
            spotChannelThresholds: spotChannelThresholds.isEmpty ? nil : spotChannelThresholds,
            hiddenSpotChannels: hiddenSpotChannels.isEmpty ? nil : Array(hiddenSpotChannels).sorted(),
            spotCellFilterRaw: spotCellFilter.rawValue,
            spotSyncWithImageChannels: spotSyncWithImageChannels,
            spotMatchRadiusPx: spotMatchRadiusPx,
            spotOverlapRadiusPx: spotOverlapRadiusPx,
            spotMarkerStyle: spotMarkerStyle,
            spotColorModeRaw: spotColorMode.rawValue,
            maskRenderStyleRaw: Self.maskRenderStyleRawString(maskRenderStyle),
            maskOpacity: Double(maskOpacity),
            showManagedROIs: showManagedROIs,
            activeMaskLayerID: activeMaskLayer?.id,
            activeSpotLayerID: activeSpotiflowRun?.id,
            removedSpotLayerIDs: removedSpotLayerIDs.isEmpty ? nil : Array(removedSpotLayerIDs).sorted(),
            removedMaskLayerPaths: removedMaskLayerPaths.isEmpty ? nil : Array(removedMaskLayerPaths).sorted()
        )
    }

    func presentSaveProjectPanel(
        onSaved: (@MainActor () -> Void)? = nil,
        onDismissWithoutSaving: (@MainActor () -> Void)? = nil
    ) {
        guard let b = bundle, let session = buildProjectSession() else {
            flashStatus("Open an image first to save a .fgproject workspace")
            onDismissWithoutSaving?()
            return
        }
        syncMaskLayersFromBundle()
        let panel = NSSavePanel()
        panel.title = "Save Fieldglass Imaging Project (.fgproject)"
        panel.message = "Saves ROIs, Mask Layers, Spot Layers, LUTs/display recipes, landmarks, and either linked or embedded 16-bit image data."
        let stem = (b.title as NSString).deletingPathExtension
        panel.nameFieldStringValue = "\(stem.isEmpty ? b.title : stem).fgproject"
        panel.allowedContentTypes = [UTType(filenameExtension: "fgproject") ?? .package]

        let hasHyperstack = (b.stackDimensions?.isMultiPlane == true)
        let primaryBytes = Int64(b.width) * Int64(b.height) * Int64(max(1, b.channels.count)) * 2
        let partnerBytes = compareBundle.map { Int64($0.width) * Int64($0.height) * Int64(max(1, $0.channels.count)) * 2 } ?? 0
        let masksBytes = maskLayers.reduce(Int64(0)) { $0 + Int64($1.plane.width) * Int64($1.plane.height) * 2 }
        let estBytes = primaryBytes + partnerBytes + masksBytes
        let estMB = max(1, Int((Double(estBytes) / 1_048_576.0).rounded()))
        let forceEmbed = isUnsavedCropWorkspace

        let accessory = NSView(frame: NSRect(x: 0, y: 0, width: 560, height: 48))
        let checkboxTitle: String = {
            if forceEmbed {
                return "Embed full 16-bit image data (~\(estMB) MB · Required for unsaved cropouts)"
            }
            if hasHyperstack {
                return "Embed current 2D slice only (~\(estMB) MB · flattens Z/T stack)"
            }
            return "Embed full 16-bit image data inside .fgproject (~\(estMB) MB · self-contained & portable)"
        }()
        let embedCheckbox = NSButton(checkboxWithTitle: checkboxTitle, target: nil, action: nil)
        embedCheckbox.state = (forceEmbed || (!hasHyperstack && estBytes <= 400_000_000)) ? .on : .off
        embedCheckbox.isEnabled = !forceEmbed
        embedCheckbox.frame = NSRect(x: 4, y: 24, width: 552, height: 22)
        let noteLabel = NSTextField(labelWithString: forceEmbed
            ? "Required for unsaved cropouts so the saved .fgproject never links to temporary cache files."
            : (hasHyperstack
                ? "Unchecked (Recommended for Z/T): links full 3D/5D stack on disk while embedding ROIs, masks & spots."
                : "Checked: portable 2D copy across Macs. Unchecked: lightweight linked project referencing original paths."))
        noteLabel.font = NSFont.systemFont(ofSize: 11)
        noteLabel.textColor = NSColor.secondaryLabelColor
        noteLabel.frame = NSRect(x: 22, y: 4, width: 534, height: 18)
        accessory.addSubview(embedCheckbox)
        accessory.addSubview(noteLabel)
        panel.accessoryView = accessory

        guard panel.runModal() == .OK, let dest = panel.url else {
            onDismissWithoutSaving?()
            return
        }
        let embedImages = forceEmbed || (embedCheckbox.state == .on)
        let savedLoadToken = loadToken
        let wasUnsavedCrop = isUnsavedCropWorkspace
        let wasMultiPlane = hasHyperstack
        let layersSnapshot = maskLayers
        let savedMaskIDs = Set(layersSnapshot.map(\.id))
        let planes32Snapshot = resolvedRawMaskPlanes32ByID()
        let partnerSnapshot = compareBundle
        let spotRunsSnapshot: [(run: SpotiflowRun, displayName: String, isVisible: Bool, colorARGB: UInt32)] = allSpotiflowRuns.map { run in
            (run: run, displayName: spotLayerDisplayName(run), isVisible: isSpotLayerVisible(run.id), colorARGB: spotLayerColorARGB(run))
        }
        let roiCount = managedROIs.count
        let channelCount = b.channels.count
        flashStatus("Saving project \(dest.lastPathComponent)…")

        Task { [weak self] in
            let saveResult = await Task.detached(priority: .userInitiated) { () -> Result<Void, any Error> in
                Result {
                    try FieldglassProjectSession.savePackage(
                        session: session,
                        primaryBundle: b,
                        partnerBundle: partnerSnapshot,
                        maskLayers: layersSnapshot,
                        maskPlanes32ByID: planes32Snapshot,
                        spotRuns: spotRunsSnapshot,
                        embedImageData: embedImages,
                        to: dest
                    )
                }
            }.value

            await MainActor.run {
                guard let self else {
                    onDismissWithoutSaving?()
                    return
                }
                let sameActiveDocument = (self.loadToken == savedLoadToken)
                switch saveResult {
                case .success:
                    if sameActiveDocument {
                        self.dirtyMaskLayerIDs.subtract(savedMaskIDs)
                        if forceEmbed {
                            let embeddedPrimary = dest.appendingPathComponent("images/primary.tif")
                            if (!wasMultiPlane || wasUnsavedCrop) && FileManager.default.fileExists(atPath: embeddedPrimary.path) {
                                self.rebindSavedWorkspace(
                                    primaryURL: embeddedPrimary,
                                    displayTitle: dest.deletingPathExtension().lastPathComponent,
                                    recordInRecents: false
                                )
                            } else if wasUnsavedCrop {
                                self.isUnsavedCropWorkspace = false
                                self.cleanupStagedCropCacheDirectory()
                            }
                        }
                    }
                    var parts = [
                        "\(channelCount) ch",
                        "\(roiCount) ROIs",
                        "\(layersSnapshot.count) mask\(layersSnapshot.count == 1 ? "" : "s")"
                    ]
                    if !spotRunsSnapshot.isEmpty {
                        parts.append("\(spotRunsSnapshot.count) spot layer\(spotRunsSnapshot.count == 1 ? "" : "s")")
                    }
                    if embedImages { parts.append("Embedded") }
                    let detail = parts.joined(separator: " · ")
                    RecentItemsStore.recordProject(url: dest, detail: detail, projects: &self.recentProjects)
                    self.flashStatus("Saved project \(dest.lastPathComponent) (\(detail))")
                    onSaved?()
                case .failure(let error):
                    self.errorMessage = "Save project failed: \(error.localizedDescription)"
                    onDismissWithoutSaving?()
                }
            }
        }
    }

    func presentOpenProjectPanel() {
        let panel = NSOpenPanel()
        panel.title = "Open Fieldglass Imaging Project (.fgproject)"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [UTType(filenameExtension: "fgproject") ?? .package, .json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        openProjectSession(from: url)
    }

    func openProjectSession(from url: URL) {
        let token = beginProjectSessionLoading(
            title: url.lastPathComponent,
            detail: RecentItemsStore.shortenHome(url.deletingLastPathComponent().path),
            isRemoteVolume: RecentItemsStore.looksRemote(url.path)
        )

        struct DecodedProjectPayload: Sendable {
            let session: FieldglassProjectSession
            let restoredMasks: [SegmentationMaskLayer]
            let restoredMaskPlanes32ByID: [UUID: MaskPlane]
            let precomputedActiveMaskEffectivePlane: (layerID: UUID, plane: TIFFPlane)?
            let restoredSpots: [(run: SpotiflowRun, record: SavedSpotLayerRecord, csvURL: URL)]
            let prebuiltSpotSpatialIndices: [String: SpotiflowSpatialIndex]
            let warnings: [String]
            let spatialURL: URL?
            let primaryURLs: [URL]
        }

        loadTask = Task { [weak self] in
            let workTask = Task.detached(priority: .userInitiated) { () -> Result<DecodedProjectPayload, any Error> in
                if Task.isCancelled { return .failure(CancellationError()) }
                return Result {
                    let loadedPkg: FieldglassProjectSession.LoadedProjectPackage
                    do {
                        loadedPkg = try FieldglassProjectSession.loadPackage(from: url)
                    } catch {
                        let legacySession = try FieldglassProjectSession.load(from: url)
                        loadedPkg = FieldglassProjectSession.LoadedProjectPackage(
                            session: legacySession,
                            primaryURLs: legacySession.resolvedPrimaryURLs(projectURL: url),
                            partnerURL: legacySession.resolvedPartnerURL(projectURL: url),
                            maskPlanes: [],
                            warnings: legacySession.schemaVersionWarning.map { [$0] } ?? []
                        )
                    }
                    if Task.isCancelled { throw CancellationError() }
                    let session = loadedPkg.session

                    var restoredMasks: [SegmentationMaskLayer] = []
                    var restoredPlanes32ByID: [UUID: MaskPlane] = [:]
                    var warnings = loadedPkg.warnings

                    if !loadedPkg.maskPlanes.isEmpty {
                        for entry in loadedPkg.maskPlanes {
                            if Task.isCancelled { throw CancellationError() }
                            let rec = entry.record
                            let mask32 = entry.plane
                            let layerID = rec.layerID ?? UUID()
                            let plane16 = mask32.toUInt16TIFFPlane()
                            let objCount = max(rec.objectCount, mask32.uniqueCellCount)
                            restoredMasks.append(SegmentationMaskLayer(
                                id: layerID,
                                name: rec.name,
                                source: rec.source,
                                url: mask32.url,
                                plane: plane16,
                                objectCount: objCount,
                                isVisible: rec.isVisible,
                                colorARGB: rec.colorARGB,
                                roiScopeLabel: rec.roiScopeLabel,
                                modelLabel: rec.modelLabel,
                                excludedCellIDs: Set(rec.excludedCellIDs ?? []),
                                flaggedCellIDs: Set(rec.flaggedCellIDs ?? [])
                            ))
                            if mask32.maxLabelID > UInt32(UInt16.max) || loadedPkg.maskPlanes32ByID[layerID] != nil {
                                restoredPlanes32ByID[layerID] = mask32
                            }
                        }
                    } else if let records = session.maskLayerRecords {
                        for rec in records {
                            if Task.isCancelled { throw CancellationError() }
                            let maskURL: URL? = {
                                if let rel = rec.relativePath {
                                    let u = url.appendingPathComponent(rel)
                                    if FileManager.default.fileExists(atPath: u.path) { return u }
                                }
                                if let ext = rec.externalPath {
                                    let u = URL(fileURLWithPath: ext)
                                    if FileManager.default.fileExists(atPath: u.path) { return u }
                                }
                                return nil
                            }()
                            guard let mURL = maskURL else {
                                let displayRef = rec.relativePath ?? rec.externalPath ?? rec.name
                                let filename = URL(fileURLWithPath: displayRef).lastPathComponent
                                let msg = "Missing mask layer “\(rec.name)” (\(filename))."
                                if !warnings.contains(msg) { warnings.append(msg) }
                                continue
                            }
                            let layerID = rec.layerID ?? UUID()
                            if let mask32 = (try? TIFFReader.readMaskUInt32(url: mURL)) ?? (try? MaskReader.read(url: mURL)) {
                                restoredMasks.append(SegmentationMaskLayer(
                                    id: layerID,
                                    name: rec.name,
                                    source: rec.source,
                                    url: mURL,
                                    plane: mask32.toUInt16TIFFPlane(),
                                    objectCount: max(rec.objectCount, mask32.uniqueCellCount),
                                    isVisible: rec.isVisible,
                                    colorARGB: rec.colorARGB,
                                    roiScopeLabel: rec.roiScopeLabel,
                                    modelLabel: rec.modelLabel,
                                    excludedCellIDs: Set(rec.excludedCellIDs ?? []),
                                    flaggedCellIDs: Set(rec.flaggedCellIDs ?? [])
                                ))
                                if mask32.maxLabelID > UInt32(UInt16.max) {
                                    restoredPlanes32ByID[layerID] = mask32
                                }
                            } else if let plane = try? TIFFReader.read(url: mURL) {
                                restoredMasks.append(SegmentationMaskLayer(
                                    id: layerID,
                                    name: rec.name,
                                    source: rec.source,
                                    url: mURL,
                                    plane: plane,
                                    objectCount: rec.objectCount,
                                    isVisible: rec.isVisible,
                                    colorARGB: rec.colorARGB,
                                    roiScopeLabel: rec.roiScopeLabel,
                                    modelLabel: rec.modelLabel,
                                    excludedCellIDs: Set(rec.excludedCellIDs ?? []),
                                    flaggedCellIDs: Set(rec.flaggedCellIDs ?? [])
                                ))
                            } else {
                                let msg = "Unreadable mask layer “\(rec.name)” (\(mURL.lastPathComponent))."
                                if !warnings.contains(msg) { warnings.append(msg) }
                            }
                        }
                    }

                    let precomputedActiveMaskEffectivePlane: (layerID: UUID, plane: TIFFPlane)? = {
                        guard !restoredMasks.isEmpty else { return nil }
                        let active = session.activeMaskLayerID.flatMap { id in
                            restoredMasks.first(where: { $0.id == id })
                        } ?? session.activeMaskLayerName.flatMap { name in
                            restoredMasks.first(where: { $0.name == name })
                        } ?? restoredMasks.first(where: \.isVisible) ?? restoredMasks[0]
                        if let raw32 = restoredPlanes32ByID[active.id] {
                            let eff32 = AppModel.effectiveMask32Plane(from: raw32, excludedCellIDs: active.excludedCellIDs)
                            return (active.id, eff32.toUInt16TIFFPlane())
                        }
                        return (active.id, active.effectivePlane())
                    }()

                    var restoredSpots: [(run: SpotiflowRun, record: SavedSpotLayerRecord, csvURL: URL)] = []
                    var prebuiltSpotSpatialIndices: [String: SpotiflowSpatialIndex] = [:]
                    let initialMaskPlane = precomputedActiveMaskEffectivePlane?.plane ?? restoredMasks.first?.effectivePlane()
                    if let spotRecs = session.spotLayerRecords {
                        for rec in spotRecs {
                            if Task.isCancelled { throw CancellationError() }
                            guard let rel = rec.relativePath else { continue }
                            let csvURL = url.appendingPathComponent(rel)
                            guard FileManager.default.fileExists(atPath: csvURL.path),
                                  let ds = SpotiflowReader.load(
                                    csvURLs: [csvURL],
                                    channels: [],
                                    maskPlane: initialMaskPlane,
                                    width: max(1, initialMaskPlane?.width ?? 1_000_000),
                                    height: max(1, initialMaskPlane?.height ?? 1_000_000)
                                  ) else { continue }
                            let run = SpotiflowRun(
                                id: rec.id,
                                name: rec.name,
                                modelName: rec.modelName ?? ds.modelName,
                                directory: csvURL.deletingLastPathComponent(),
                                dataset: ds
                            )
                            restoredSpots.append((run: run, record: rec, csvURL: csvURL))
                            if !ds.spots.isEmpty {
                                prebuiltSpotSpatialIndices[run.id] = SpotiflowSpatialIndex(spots: ds.spots, cellSize: 32.0)
                            }
                        }
                    }

                    let spatialURL: URL? = {
                        if let spPath = session.spatialBundlePath, FileManager.default.fileExists(atPath: spPath) {
                            return URL(fileURLWithPath: spPath)
                        }
                        return nil
                    }()
                    let primaryURLs = loadedPkg.primaryURLs
                        .filter { FileManager.default.fileExists(atPath: $0.path) }

                    return DecodedProjectPayload(
                        session: session,
                        restoredMasks: restoredMasks,
                        restoredMaskPlanes32ByID: restoredPlanes32ByID,
                        precomputedActiveMaskEffectivePlane: precomputedActiveMaskEffectivePlane,
                        restoredSpots: restoredSpots,
                        prebuiltSpotSpatialIndices: prebuiltSpotSpatialIndices,
                        warnings: warnings,
                        spatialURL: spatialURL,
                        primaryURLs: primaryURLs
                    )
                }
            }
            let result = await withTaskCancellationHandler {
                await workTask.value
            } onCancel: {
                workTask.cancel()
            }

            await MainActor.run {
                guard let self, self.loadToken == token, !Task.isCancelled else { return }
                switch result {
                case .failure(let error):
                    self.endProjectSessionLoading()
                    if error is CancellationError { return }
                    self.errorMessage = "Could not open project: \(error.localizedDescription)"
                case .success(let payload):
                    let session = payload.session
                    let restore = PendingProjectRestore(
                        session: session,
                        projectURL: url,
                        restoredMasks: payload.restoredMasks,
                        restoredSpots: payload.restoredSpots,
                        restoredMaskPlanes32ByID: payload.restoredMaskPlanes32ByID,
                        precomputedActiveMaskEffectivePlane: payload.precomputedActiveMaskEffectivePlane,
                        prebuiltSpotSpatialIndices: payload.prebuiltSpotSpatialIndices,
                        warnings: payload.warnings
                    )
                    if let spURL = payload.spatialURL {
                        self.pendingProjectRestore = restore
                        self.openSpatialBundle(at: spURL, autoOpenWorkbench: false)
                    } else {
                        guard !payload.primaryURLs.isEmpty else {
                            self.endProjectSessionLoading()
                            self.errorMessage = "Image files referenced by \(url.lastPathComponent) were not found on disk."
                            return
                        }
                        self.pendingProjectRestore = restore
                        self.reload(urls: payload.primaryURLs)
                    }
                    let detail = "\(session.managedROIs.count) ROIs · \(payload.restoredMasks.count) mask\(payload.restoredMasks.count == 1 ? "" : "s")\(session.embeddedPrimaryRelativePath != nil ? " · Embedded" : "")"
                    RecentItemsStore.recordProject(url: url, detail: detail, projects: &self.recentProjects)
                    let warnSuffix = payload.warnings.first.map { " · Warning: \($0)" } ?? ""
                    self.flashStatus("Restoring project \(url.lastPathComponent) (\(detail))…\(warnSuffix)")
                }
            }
        }
    }
}

// MARK: - Save Image / Dataset Panel Accessory Controller

private enum SaveDatasetOutcome: Sendable {
    case tiff(dest: URL, stem: String, savedMaskURLs: [UUID: URL], summary: String)
    case project(dest: URL, detail: String)
    case splitFolder(dest: URL, channelURLs: [URL], savedMaskURLs: [UUID: URL], summary: String)
}

private enum SaveDatasetFormat: Int, CaseIterable {
    case multiChannelTIFF = 0
    case fieldglassProject = 1
    case splitPerChannelFolder = 2
}

@MainActor
private final class SaveDatasetAccessoryController: NSObject {
    let view: NSView
    private weak var panel: NSSavePanel?
    private let formatPopup: NSPopUpButton
    private let companionCheckbox: NSButton
    private let subtitleLabel: NSTextField
    private let companionDetailText: String

    var selectedFormat: SaveDatasetFormat {
        SaveDatasetFormat(rawValue: formatPopup.indexOfSelectedItem) ?? .multiChannelTIFF
    }

    var saveCompanions: Bool {
        companionCheckbox.state == .on
    }

    init(
        panel: NSSavePanel,
        defaultCompanionsOn: Bool,
        channelCount: Int,
        maskCount: Int,
        roiCount: Int,
        spotLayerCount: Int
    ) {
        self.panel = panel
        self.view = NSView(frame: NSRect(x: 0, y: 0, width: 540, height: 84))

        var extras: [String] = ["display recipe"]
        if maskCount > 0 { extras.append("\(maskCount) mask\(maskCount == 1 ? "" : "s")") }
        if roiCount > 0 { extras.append("\(roiCount) ROI\(roiCount == 1 ? "" : "s")") }
        if spotLayerCount > 0 { extras.append("\(spotLayerCount) spot layer\(spotLayerCount == 1 ? "" : "s")") }
        self.companionDetailText = extras.joined(separator: ", ")

        let formatLabel = NSTextField(labelWithString: "Format:")
        formatLabel.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        formatLabel.alignment = .right
        formatLabel.frame = NSRect(x: 8, y: 54, width: 58, height: 20)

        let popup = NSPopUpButton(frame: NSRect(x: 72, y: 51, width: 456, height: 26), pullsDown: false)
        popup.addItems(withTitles: [
            "16-bit Multi-Channel TIFF (.tif) — Lossless · Fieldglass & Fiji native",
            "Fieldglass Project (.fgproject) — Self-contained package (image + all layers)",
            "Split Per-Channel 16-bit TIFFs (Folder) — \(channelCount) TIFF\(channelCount == 1 ? "" : "s") + masks & RoiSet.zip"
        ])
        popup.selectItem(at: 0)
        self.formatPopup = popup

        let checkbox = NSButton(
            checkboxWithTitle: "Save companion masks, ROIs, spots & display recipe beside TIFF",
            target: nil,
            action: nil
        )
        checkbox.state = defaultCompanionsOn ? .on : .off
        checkbox.font = NSFont.systemFont(ofSize: 12)
        checkbox.frame = NSRect(x: 72, y: 26, width: 456, height: 20)
        self.companionCheckbox = checkbox

        let note = NSTextField(labelWithString: "")
        note.font = NSFont.systemFont(ofSize: 11)
        note.textColor = NSColor.secondaryLabelColor
        note.frame = NSRect(x: 90, y: 5, width: 438, height: 16)
        self.subtitleLabel = note

        super.init()

        popup.target = self
        popup.action = #selector(formatChanged)

        view.addSubview(formatLabel)
        view.addSubview(popup)
        view.addSubview(checkbox)
        view.addSubview(note)

        updateUIForSelectedFormat(updatePanelName: false)
    }

    @objc private func formatChanged() {
        updateUIForSelectedFormat(updatePanelName: true)
    }

    private func updateUIForSelectedFormat(updatePanelName: Bool) {
        let fmt = selectedFormat
        switch fmt {
        case .multiChannelTIFF:
            companionCheckbox.title = "Save companion masks, ROIs, spots & display recipe beside TIFF"
            companionCheckbox.isEnabled = true
            subtitleLabel.stringValue = "Writes lossless 16-bit calibrated TIFF (\(companionDetailText))."
            if updatePanelName, let panel {
                panel.allowedContentTypes = [.tiff]
                panel.allowsOtherFileTypes = false
                let stem = stripKnownDatasetExtension(panel.nameFieldStringValue)
                panel.nameFieldStringValue = "\(stem).tif"
            }
        case .fieldglassProject:
            companionCheckbox.title = "Embed 16-bit image, masks, ROIs, spots & display recipe in package"
            companionCheckbox.state = .on
            companionCheckbox.isEnabled = false
            subtitleLabel.stringValue = "Single portable .fgproject bundle containing \(companionDetailText)."
            if updatePanelName, let panel {
                panel.allowedContentTypes = [UTType(filenameExtension: "fgproject") ?? .package]
                panel.allowsOtherFileTypes = false
                let stem = stripKnownDatasetExtension(panel.nameFieldStringValue)
                panel.nameFieldStringValue = "\(stem).fgproject"
            }
        case .splitPerChannelFolder:
            companionCheckbox.title = "Save companion masks, RoiSet.zip, spots & display recipe in folder"
            companionCheckbox.isEnabled = true
            subtitleLabel.stringValue = "Creates folder with per-channel 16-bit TIFFs ready for DIPS, Cellpose, or Fiji."
            if updatePanelName, let panel {
                panel.allowedContentTypes = []
                panel.allowsOtherFileTypes = true
                let stem = stripKnownDatasetExtension(panel.nameFieldStringValue)
                panel.nameFieldStringValue = stem
            }
        }
    }

    private func stripKnownDatasetExtension(_ name: String) -> String {
        let lower = name.lowercased()
        for ext in [".fgproject", ".tiff", ".tif"] {
            if lower.hasSuffix(ext) {
                let stripped = String(name.dropLast(ext.count))
                return stripped.isEmpty ? "Fieldglass_Dataset" : stripped
            }
        }
        return name.isEmpty ? "Fieldglass_Dataset" : name
    }
}
