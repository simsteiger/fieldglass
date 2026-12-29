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
    var lockedDragTileIndex: Int?
    var lastHitTestedTileIndex: Int?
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

/// Off-main classification result for smart drag-and-drop companion routing (GeoJSON ROIs, Spot CSV/TSV, Mask TIFFs).
private struct DroppedCompanionClassification: Sendable {
    var decodedROIs: [ImageJROI] = []
    var roiSourceFiles: [URL] = []
    var roiErrors: [String] = []
    var spotTableFiles: [URL] = []
    var nonSpotTableFiles: [URL] = []
    var matchedMaskTIFFs: [URL] = []
    var mismatchedMaskTIFFs: [(url: URL, width: Int, height: Int)] = []
    var otherFiles: [URL] = []
    var updatedLUTs: [FijiLUT]? = nil
}

// MARK: - AppModel Native Explorative Analysis Suite (Unified Regions/ROIs, GPU Threshold, Colocalization, Pixel Matrix)

extension AppModel {

    // MARK: Unified Drop Router (.lut, .roi, RoiSet.zip, .geojson, Spot CSV/TSV, Mask TIFF, .fgproject, Images)

    private nonisolated static func isDroppedMaskTIFFCandidate(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        guard ext == "tif" || ext == "tiff" else { return false }
        let parentDir = url.deletingLastPathComponent().lastPathComponent.lowercased()
        if parentDir == "_masks" || parentDir == "_fieldglass_masks" || parentDir == "_detect" {
            return true
        }
        let stem = url.deletingPathExtension().lastPathComponent.lowercased()
        return stem.hasSuffix("_mask")
            || stem.hasSuffix("_masks")
            || stem.hasSuffix("_cp_masks")
            || stem.hasSuffix("_seg")
            || stem.hasSuffix("_seg_mask")
            || stem.hasSuffix("_labels")
            || stem.contains("_labels_")
            || stem.hasSuffix("_label")
    }

    private nonisolated static func inferDroppedMaskLayerSource(for url: URL) -> MaskLayerSource {
        let lower = url.lastPathComponent.lowercased()
        if lower.contains("cpsam") { return .cellposeSAM }
        if lower.contains("cp_masks") || lower.contains("cellpose") || lower.contains("cyto") || lower.contains("nuclei") {
            return .cellpose
        }
        if lower.contains("thresh") { return .threshold }
        return .imported
    }

    private nonisolated static func sniffSpotTableCSVOrTSV(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let chunk = (try? handle.read(upToCount: 16_384)) ?? Data()
        guard !chunk.isEmpty else { return false }
        let prefix = String(decoding: chunk, as: UTF8.self)
        guard let firstLine = prefix
            .split(whereSeparator: \.isNewline)
            .map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) })
            .first(where: { !$0.isEmpty && !$0.hasPrefix("#") }) else {
            return false
        }
        let delimiter: Character = {
            if firstLine.contains(",") { return "," }
            if firstLine.contains("\t") { return "\t" }
            if firstLine.contains(";") { return ";" }
            return ","
        }()
        let cols = firstLine.split(separator: delimiter, omittingEmptySubsequences: false).enumerated().map { idx, raw -> String in
            var s = String(raw).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            if idx == 0 && s.hasPrefix("\u{FEFF}") {
                s.removeFirst()
            }
            return s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        let colSet = Set(cols)
        guard !colSet.isEmpty else { return false }
        // Reject ROI coordinate vertex tables, mask object stats tables, and landmark tables
        if colSet.contains("vertex_index") && (colSet.contains("roi_id") || colSet.contains("roi_name")) {
            return false
        }
        if colSet.contains("object_id") && colSet.contains("mask_layer") {
            return false
        }
        if colSet.contains("fixed_x") || colSet.contains("moving_x") {
            return false
        }
        let xCols: Set<String> = ["x", "x_px", "x_coord", "col", "pos_x", "position_x", "x_pos", "spot_x"]
        let yCols: Set<String> = ["y", "y_px", "y_coord", "row", "pos_y", "position_y", "y_pos", "spot_y"]
        if !colSet.isDisjoint(with: xCols) && !colSet.isDisjoint(with: yCols) {
            return true
        }
        if (colSet.contains("axis-0") || colSet.contains("axis_0"))
            && (colSet.contains("axis-1") || colSet.contains("axis_1")) {
            return true
        }
        if colSet.contains("spot_id") && colSet.contains("centroid_x") && colSet.contains("centroid_y") {
            return true
        }
        return false
    }

    func handleDroppedURLs(_ urls: [URL]) {
        let files = urls.filter(\.isFileURL)
        guard !files.isEmpty else { return }
        if files.count == 1, files[0].pathExtension.lowercased() == "fgproject" {
            let projectURL = files[0]
            confirmDiscardUnsavedWorkIfNeeded { [weak self] in
                self?.openProjectSession(from: projectURL)
            }
            return
        }
        let lutFiles = files.filter { $0.pathExtension.lowercased() == "lut" }
        let roiFiles = files.filter {
            let ext = $0.pathExtension.lowercased()
            return ext == "roi" || (ext == "zip" && $0.lastPathComponent.localizedCaseInsensitiveContains("roi"))
        }
        let geoJSONExtFiles = files.filter { $0.pathExtension.lowercased() == "geojson" }
        let remaining = files.filter {
            !lutFiles.contains($0) && !roiFiles.contains($0) && !geoJSONExtFiles.contains($0)
        }

        let openBundle = bundle
        let isOpenFluorescence = (openBundle != nil && openBundle?.isLabelMask != true)
        let optionHeld = NSEvent.modifierFlags.contains(.option)

        let needsCompanionSniff: Bool = !geoJSONExtFiles.isEmpty || (isOpenFluorescence && remaining.contains { url in
            let ext = url.pathExtension.lowercased()
            if ext == "json" || ext == "csv" || ext == "tsv" { return true }
            if !optionHeld && Self.isDroppedMaskTIFFCandidate(url) { return true }
            return false
        })

        if needsCompanionSniff {
            let startLoadToken = loadToken
            let expectedW = openBundle?.width ?? 0
            let expectedH = openBundle?.height ?? 0
            Task { [weak self] in
                let result = await Task.detached(priority: .userInitiated) { () -> DroppedCompanionClassification in
                    var out = DroppedCompanionClassification()
                    for roiURL in roiFiles {
                        do {
                            let loaded = try ImageJROICodec.load(from: roiURL)
                            out.decodedROIs.append(contentsOf: loaded)
                            out.roiSourceFiles.append(roiURL)
                        } catch {
                            out.roiErrors.append(error.localizedDescription)
                        }
                    }
                    for geoURL in geoJSONExtFiles {
                        do {
                            let loaded = try ROICoordinateExporter.importGeoJSON(from: geoURL)
                            out.decodedROIs.append(contentsOf: loaded)
                            out.roiSourceFiles.append(geoURL)
                        } catch {
                            out.roiErrors.append(error.localizedDescription)
                        }
                    }
                    for url in remaining {
                        let ext = url.pathExtension.lowercased()
                        if isOpenFluorescence && ext == "json" {
                            let fsz = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                            if fsz <= 50_000_000,
                               let data = try? Data(contentsOf: url),
                               ROICoordinateExporter.looksLikeGeoJSON(data) {
                                do {
                                    let loaded = try ROICoordinateExporter.parseGeoJSON(data)
                                    out.decodedROIs.append(contentsOf: loaded)
                                    out.roiSourceFiles.append(url)
                                } catch {
                                    out.roiErrors.append(error.localizedDescription)
                                }
                                continue
                            }
                            out.otherFiles.append(url)
                        } else if isOpenFluorescence && (ext == "csv" || ext == "tsv") {
                            if AppModel.sniffSpotTableCSVOrTSV(url) {
                                out.spotTableFiles.append(url)
                            } else {
                                out.nonSpotTableFiles.append(url)
                            }
                        } else if isOpenFluorescence && !optionHeld && AppModel.isDroppedMaskTIFFCandidate(url) {
                            if let dims = try? TIFFReader.readFirstPageDimensions(url: url) {
                                if dims.width == expectedW && dims.height == expectedH {
                                    out.matchedMaskTIFFs.append(url)
                                } else {
                                    out.mismatchedMaskTIFFs.append((url, dims.width, dims.height))
                                }
                            } else {
                                out.otherFiles.append(url)
                            }
                        } else {
                            out.otherFiles.append(url)
                        }
                    }
                    if !out.otherFiles.isEmpty && !lutFiles.isEmpty {
                        for lutURL in lutFiles {
                            _ = try? FijiLUTLibrary.installUserLUT(from: lutURL)
                        }
                        out.updatedLUTs = FijiLUTLibrary.installedLUTs()
                    }
                    return out
                }.value

                await MainActor.run {
                    guard let self, self.loadToken == startLoadToken else { return }
                    if !result.otherFiles.isEmpty {
                        let nextFiles = result.otherFiles
                        let updatedLUTs = result.updatedLUTs
                        let decodedROIs = result.decodedROIs
                        self.confirmDiscardUnsavedWorkIfNeeded { [weak self] in
                            guard let self else { return }
                            if lutFiles.isEmpty && decodedROIs.isEmpty {
                                self.reload(urls: nextFiles)
                                return
                            }
                            if let updatedLUTs {
                                LUTGradientCache.invalidate()
                                self.installedFijiLUTs = updatedLUTs
                                self.pendingDroppedLUTs = lutFiles
                            }
                            if !decodedROIs.isEmpty {
                                self.pendingRestoredROIs = decodedROIs
                            }
                            self.reload(urls: nextFiles)
                        }
                        return
                    }

                    // Pure companion drop onto open stack (or staged ROIs when idle)
                    for (offset, lutURL) in lutFiles.enumerated() {
                        self.installAndApplyFijiLUT(from: lutURL, channelIndex: offset)
                    }

                    var handledAny = !lutFiles.isEmpty

                    if !result.decodedROIs.isEmpty {
                        handledAny = true
                        let label = result.roiSourceFiles.count == 1
                            ? result.roiSourceFiles[0].lastPathComponent
                            : "\(result.roiSourceFiles.count) files"
                        if self.bundle == nil {
                            var staged = self.pendingRestoredROIs ?? []
                            staged.append(contentsOf: result.decodedROIs)
                            self.pendingRestoredROIs = staged
                            self.flashStatus("Staged \(result.decodedROIs.count) ROI\(result.decodedROIs.count == 1 ? "" : "s") from \(label) — open an image to attach them")
                        } else {
                            let undoName = roiFiles.isEmpty ? "Import GeoJSON ROIs" : "Import ROIs"
                            self.recordUndo(undoName)
                            self.spotROIRect = nil
                            self.managedROIs.append(contentsOf: result.decodedROIs)
                            self.selectedROIID = result.decodedROIs.first?.id
                            self.selectedROIIDs = result.decodedROIs.first.map { [$0.id] } ?? []
                            self.showManagedROIs = true
                            self.bumpROIGeometryRevision()
                            self.measureManagedROIs()
                            self.scheduleAutoSaveSidecarIfEnabled()
                            self.flashStatus("Imported \(result.decodedROIs.count) ROI\(result.decodedROIs.count == 1 ? "" : "s") from \(label)")
                            self.requestRedraw()
                        }
                    }

                    if !result.spotTableFiles.isEmpty {
                        handledAny = true
                        if result.spotTableFiles.count == 1 {
                            self.loadSpotiflowCSV(from: result.spotTableFiles[0])
                        } else {
                            self.loadSpotiflowCSV(from: result.spotTableFiles)
                        }
                    }

                    if !result.matchedMaskTIFFs.isEmpty {
                        handledAny = true
                        for maskURL in result.matchedMaskTIFFs {
                            let maskFile = maskURL.lastPathComponent
                            let inferredSource = Self.inferDroppedMaskLayerSource(for: maskURL)
                            self.attachMaskOverlay(
                                from: maskURL,
                                mode: .addNewLayer,
                                source: inferredSource,
                                expectedLoadToken: startLoadToken,
                                onResult: { [weak self] ok in
                                    if ok {
                                        self?.flashStatus("Attached mask layer from \(maskFile) (⌥-drop to open standalone)")
                                    }
                                }
                            )
                        }
                    }

                    if let mismatch = result.mismatchedMaskTIFFs.first {
                        self.flashStatus("Mask “\(mismatch.url.lastPathComponent)” (\(mismatch.width)×\(mismatch.height)) doesn't match image (\(expectedW)×\(expectedH)) — hold ⌥ while dropping to open standalone")
                    } else if !handledAny {
                        if let badTable = result.nonSpotTableFiles.first {
                            self.flashStatus("Skipped “\(badTable.lastPathComponent)” — no spot coordinate columns (x/y, x_px/y_px, axis-0/axis-1, POSITION_X) found")
                        } else if let err = result.roiErrors.first {
                            self.errorMessage = "ROI import failed: \(err)"
                        } else if let src = result.roiSourceFiles.first {
                            self.flashStatus("No ROIs found in \(src.lastPathComponent)")
                        }
                    }
                }
            }
            return
        }

        if !remaining.isEmpty {
            confirmDiscardUnsavedWorkIfNeeded { [weak self] in
                guard let self else { return }
                if lutFiles.isEmpty && roiFiles.isEmpty {
                    self.reload(urls: remaining)
                    return
                }
                // Show wait indicator immediately on frame 0, then install dropped `.lut` / decode `.roi`/`.zip` off `@MainActor`.
                let firstTarget = remaining[0]
                let startLoadToken = self.loadToken
                self.beginImmediateLoadingFeedback(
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
            isCellCounterMode = false
            cancelActiveROIDraw()
            roiDrawTool = .none
            return
        }
        if tool != .multiPoint {
            isCellCounterMode = false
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
        if isCellCounterMode {
            _ = removeLastCellCounterPoint()
            return true
        }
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
        let ox = CGFloat((tile.rect.minX + viewOrigin.x) / s)
        let oy = CGFloat((tile.rect.minY + viewOrigin.y) / s)
        let pxScale = CGFloat(scale / s)
        let clickPt = CGPoint(x: device.x / s, y: device.y / s)
        return (clickPt, tileRectPt, ox, oy, pxScale)
    }

    /// Undoable global visibility toggle for Managed ROIs.
    func setShowManagedROIs(_ visible: Bool) {
        guard visible != showManagedROIs else { return }
        let hadVisibleBG = managedROIs.contains(where: { $0.isBackground && $0.isVisible })
        recordUndo(visible ? "Show Managed ROIs" : "Hide Managed ROIs")
        showManagedROIs = visible
        if visible && !managedROIs.isEmpty && !managedROIs.contains(where: \.isVisible) {
            for idx in managedROIs.indices {
                managedROIs[idx].isVisible = true
            }
        }
        if !visible {
            hoveredROIID = nil
        }
        let hasVisibleBGNow = managedROIs.contains(where: { $0.isBackground && $0.isVisible })
        if hadVisibleBG != hasVisibleBGNow {
            refreshAfterBackgroundROIChange()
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
            guard !roi.isCellCounter else { continue }
            let isSel = selSet.contains(roi.id)
            let isHover = (roi.id == hoveredROIID)
            guard !manyROIs || isSel || isHover || roi.isBackground else { continue }
            let labelString = roi.isBackground ? "BG · \(roi.name)" : roi.name
            let estW = max(28.0, CGFloat(labelString.count) * 5.9 + 10.0)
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

    /// Resolves a whole-canvas device pixel point relative to a locked Split Grid tile origin so
    /// dragging or resizing an ROI/Crop Box stays continuous even when the pointer crosses tile dividers.
    func imagePoint(fromDevice device: CGPoint, lockedTile: Int?) -> CGPoint {
        guard let tile = lockedTile else { return imagePoint(fromDevice: device) }
        let origin = tileOrigin(tile)
        let local = CGPoint(x: device.x - origin.x, y: device.y - origin.y)
        let o = viewOrigin
        guard scale > 0 else { return .zero }
        return CGPoint(x: Double(local.x - o.x) / scale, y: Double(local.y - o.y) / scale)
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
        let tile = localize(device).tile ?? 0
        state.lockedDragTileIndex = tile
        state.draggingROISnapshots = managedROIs.filter { groupIDs.contains($0.id) }.map { ($0.id, $0) }
        state.draggingSpotROIInitialRect = spotROIRect
        state.activeUndoActionName = nil

        draggingROIID = id
        draggingROIStartDevicePt = device
        draggingROIStartImagePt = imagePoint(fromDevice: device, lockedTile: tile)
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

        let curPt = imagePoint(fromDevice: device, lockedTile: state.lockedDragTileIndex)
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
        state.lockedDragTileIndex = nil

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
        if let best {
            roiInteraction.lastHitTestedTileIndex = localize(device).tile
            return (roi.id, best.0)
        }
        return nil
    }

    func beginResizingManagedROI(_ id: UUID, corner: ROICornerHandle, atDevice device: CGPoint? = nil) {
        guard let roi = managedROIs.first(where: { $0.id == id }) else { return }
        selectedROIID = id
        if !selectedROIIDs.contains(id) {
            selectedROIIDs = [id]
        }
        let state = roiInteraction
        state.lockedDragTileIndex = device.flatMap { localize($0).tile }
            ?? state.lastHitTestedTileIndex
            ?? hoveredGridTileIndex
            ?? 0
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
        let rawPt = imagePoint(fromDevice: device, lockedTile: state.lockedDragTileIndex)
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
            let anchorX: Double = min(max(0.0, (corner == .topLeft || corner == .bottomLeft) ? Double(anchor.maxX) : Double(anchor.minX)), imageWidth)
            let anchorY: Double = min(max(0.0, (corner == .topLeft || corner == .topRight) ? Double(anchor.maxY) : Double(anchor.minY)), imageHeight)
            let dx = px - anchorX
            let dy = py - anchorY
            var signX: Double = dx >= 0 ? 1.0 : -1.0
            var signY: Double = dy >= 0 ? 1.0 : -1.0
            var availX = signX > 0 ? (imageWidth - anchorX) : anchorX
            var availY = signY > 0 ? (imageHeight - anchorY) : anchorY
            if availX < minDim {
                signX = -signX
                availX = signX > 0 ? (imageWidth - anchorX) : anchorX
            }
            if availY < minDim {
                signY = -signY
                availY = signY > 0 ? (imageHeight - anchorY) : anchorY
            }
            let desired = max(abs(dx), abs(dy))
            let maxAvail = max(0.0, min(availX, availY))
            let effectiveMin = min(minDim, maxAvail)
            let side = min(max(effectiveMin, desired), maxAvail)
            let endX = min(max(0.0, anchorX + signX * side), imageWidth)
            let endY = min(max(0.0, anchorY + signY * side), imageHeight)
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
        x0 = min(max(0.0, x0), imageWidth)
        x1 = min(max(x0, x1), imageWidth)
        y0 = min(max(0.0, y0), imageHeight)
        y1 = min(max(y0, y1), imageHeight)
        return CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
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
        state.lockedDragTileIndex = nil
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
        if let best {
            roiInteraction.lastHitTestedTileIndex = localize(device).tile
            return best.0
        }
        return nil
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
        let ip = imagePoint(fromDevice: p, lockedTile: roiInteraction.lockedDragTileIndex)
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
        let lockedTile = roiInteraction.lockedDragTileIndex
        let ip = imagePoint(fromDevice: p, lockedTile: lockedTile)
        let rawEnd = CGPoint(x: min(max(ip.x, 0), Double(b.width)), y: min(max(ip.y, 0), Double(b.height)))
        let end = constrainedROIDragEnd(rawEnd, from: start, tool: .rectangle, constrainSquare: true)
        let resolvedTile = lockedTile ?? localize(p).tile ?? 0
        let tileOriginPt = tileOrigin(resolvedTile)
        let o = viewOrigin
        let constrainedDevice = CGPoint(
            x: tileOriginPt.x + o.x + end.x * scale,
            y: tileOriginPt.y + o.y + end.y * scale
        )
        spotROIEnd(device: constrainedDevice)
    }

    func beginResizingSpotROI(corner: ROICornerHandle, atDevice device: CGPoint? = nil) {
        guard let r = spotROIRect else { return }
        let state = roiInteraction
        state.lockedDragTileIndex = device.flatMap { localize($0).tile }
            ?? state.lastHitTestedTileIndex
            ?? hoveredGridTileIndex
            ?? 0
        state.resizingSpotROICorner = corner
        state.draggingSpotROIInitialRect = r
        state.draggingSpotROIDidMutate = false
        state.activeUndoActionName = nil
        requestRedraw()
    }

    func resizeSpotROI(toDevice device: CGPoint, constrainSquare: Bool = false) {
        guard spotROIRect != nil else { return }
        let state = roiInteraction
        guard let corner = state.resizingSpotROICorner,
              let anchor = state.draggingSpotROIInitialRect,
              let b = bundle else { return }
        if !state.draggingSpotROIDidMutate {
            recordUndo("Resize Crop Box")
            state.activeUndoActionName = "Resize Crop Box"
            state.draggingSpotROIDidMutate = true
        }
        let rawPt = imagePoint(fromDevice: device, lockedTile: state.lockedDragTileIndex)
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
        state.lockedDragTileIndex = nil
        if didMutate {
            if managedROIs.isEmpty { measureManagedROIs() }
            if analysisScope == .quickCrop { thresholdPrefixCache = nil }
            requestRedraw()
        }
    }

    func beginDraggingSpotROI(atDevice device: CGPoint) {
        guard let r = spotROIRect else { return }
        let state = roiInteraction
        let tile = localize(device).tile ?? 0
        state.lockedDragTileIndex = tile
        state.isDraggingSpotROI = true
        state.draggingSpotROIStartDevicePt = device
        state.draggingSpotROIStartImagePt = imagePoint(fromDevice: device, lockedTile: tile)
        state.draggingSpotROIInitialRect = r
        state.draggingSpotROIDidMutate = false
        state.activeUndoActionName = nil
        requestRedraw()
    }

    func dragSpotROI(toDevice device: CGPoint) {
        guard spotROIRect != nil else { return }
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
        let curPt = imagePoint(fromDevice: device, lockedTile: state.lockedDragTileIndex)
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
        state.lockedDragTileIndex = nil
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
            state.lockedDragTileIndex = nil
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
            state.lockedDragTileIndex = nil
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
            state.lockedDragTileIndex = nil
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
        let affectedBackground = managedROIs.contains { ids.contains($0.id) && $0.isBackground }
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
        if affectedBackground {
            refreshAfterBackgroundROIChange()
        }
        scheduleAutoSaveSidecarIfEnabled()
        requestRedraw()
        flashStatus("Deleted \(ids.count) ROI\(ids.count == 1 ? "" : "s") (⌘Z to undo)")
    }

    func setSelectedROIsVisible(_ visible: Bool) {
        let ids = effectiveSelectedROIIDs
        guard !ids.isEmpty else { return }
        let affectedBackground = managedROIs.contains { ids.contains($0.id) && $0.isBackground }
        recordUndo(visible ? "Show ROIs" : "Hide ROIs")
        for i in managedROIs.indices where ids.contains(managedROIs[i].id) {
            managedROIs[i].isVisible = visible
        }
        bumpROIGeometryRevision()
        if affectedBackground {
            refreshAfterBackgroundROIChange()
        }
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

    private func syncROIMeasurementFlag(for roiID: UUID, isFlagged: Bool) {
        for mi in roiMeasurements.indices where roiMeasurements[mi].roiID == roiID {
            let old = roiMeasurements[mi]
            guard old.isFlagged != isFlagged else { continue }
            roiMeasurements[mi] = ROIMeasurementResult(
                id: old.id,
                roiID: old.roiID,
                roiName: old.roiName,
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
                isFlagged: isFlagged,
                partnerTransformSummary: old.partnerTransformSummary,
                isBackground: old.isBackground
            )
        }
    }

    func toggleFlagManagedROI(_ id: UUID) {
        guard let i = managedROIs.firstIndex(where: { $0.id == id }) else { return }
        recordUndo(managedROIs[i].isFlagged ? "Unflag ROI" : "Flag ROI")
        managedROIs[i].isFlagged.toggle()
        syncROIMeasurementFlag(for: id, isFlagged: managedROIs[i].isFlagged)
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
            syncROIMeasurementFlag(for: managedROIs[i].id, isFlagged: flagged)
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
        let affectedBackground = managedROIs.contains { $0.isFlagged && $0.isVisible && $0.isBackground }
        recordUndo("Hide Flagged ROIs")
        for i in managedROIs.indices where managedROIs[i].isFlagged {
            managedROIs[i].isVisible = false
        }
        bumpROIGeometryRevision()
        if affectedBackground {
            refreshAfterBackgroundROIChange()
        }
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
        let maskPlanes32ByID: [UUID: MaskPlane]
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
            if (try? HeadlessExporter.writeRaw16BitTIFF(bundle: croppedBundle, to: stagedURL, showRaw: false, preserveAllChannels: true)) != nil {
                resolvedDir = stageDir
                resolvedURLs = [stagedURL]
                stagedURLForMasks = stagedURL
                resolvedChannels = croppedBundle.channels.map { c in
                    let stagedPlane = TIFFPlane(url: stagedURL, metadata: c.plane.metadata, pixels: c.plane.pixels)
                    return LoadedChannel(
                        id: c.id, index: c.index, label: c.label, wavelengthNm: c.wavelengthNm,
                        plane: stagedPlane, stats: c.stats,
                        rawSiblingURL: c.rawSiblingURL, rawPlane: c.rawPlane, display: c.display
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

        // Crop every loaded mask layer (including 32-bit label planes >65,535 cells, applying exclusions cleanly).
        var croppedMasks: [SegmentationMaskLayer] = []
        var croppedMaskPlanes32ByID: [UUID: MaskPlane] = [:]
        var activeCroppedMaskIdx = 0
        var customColorIndices = Set<Int>()
        let activeSourceID = activeMaskLayer?.id
        for layer in maskLayers where layer.plane.width == b.width && layer.plane.height == b.height {
            let maskURL = stagedURLForMasks ?? resolvedDir.appendingPathComponent("crop_mask.tif")
            let subMeta = TIFFMetadata(
                width: cw, height: ch, bitsPerSample: 16, samplesPerPixel: 1,
                compression: 1, photometricInterpretation: 1, isBigEndian: false,
                ifdOffset: 0, imageDescription: nil,
                physicalSizeXUm: b.physicalSizeXUm, physicalSizeYUm: b.physicalSizeYUm
            )
            let subPlane: TIFFPlane
            let count: Int
            var cropped32: MaskPlane? = nil
            if let eff32 = effectiveMask32Plane(for: layer),
               eff32.width == b.width, eff32.height == b.height,
               eff32.labels.count >= b.width * b.height {
                var sub32 = [UInt32](repeating: 0, count: cw * ch)
                eff32.labels.withUnsafeBufferPointer { src in
                    sub32.withUnsafeMutableBufferPointer { dst in
                        guard let s = src.baseAddress, let d = dst.baseAddress else { return }
                        for y in 0..<ch {
                            let sOff = (oy + y) * b.width + ox
                            let dOff = y * cw
                            d.advanced(by: dOff).update(from: s.advanced(by: sOff), count: cw)
                        }
                    }
                }
                let m32 = MaskPlane(url: maskURL, width: cw, height: ch, labels: sub32, sourceFormat: eff32.sourceFormat)
                cropped32 = m32
                count = m32.uniqueCellCount
                subPlane = m32.toUInt16TIFFPlane()
            } else {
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
                count = DIPSInspector.countUniqueLabels(in: sub)
                subPlane = TIFFPlane(url: maskURL, metadata: subMeta, pixels: sub)
            }
            let newIdx = croppedMasks.count
            if layer.id == activeSourceID { activeCroppedMaskIdx = newIdx }
            if customColoredMaskLayerIDs.contains(layer.id) { customColorIndices.insert(newIdx) }
            let presentCropIDs: Set<UInt32> = {
                guard !layer.cellClasses.isEmpty || !layer.predictedCellIDs.isEmpty || !layer.predictedCellConfidences.isEmpty else {
                    return []
                }
                var present = Set<UInt32>()
                if let cropped32 {
                    for v in cropped32.labels where v > 0 { present.insert(v) }
                } else {
                    for v in subPlane.pixels where v > 0 { present.insert(UInt32(v)) }
                }
                return present
            }()
            let croppedClasses = layer.cellClasses.filter { presentCropIDs.contains($0.key) && !layer.excludedCellIDs.contains($0.key) }
            let croppedPredictedIDs = layer.predictedCellIDs.filter { croppedClasses[$0] != nil }
            let croppedPredictedConfidences = layer.predictedCellConfidences.filter { croppedPredictedIDs.contains($0.key) }
            let croppedLayer = SegmentationMaskLayer(
                name: layer.name,
                source: layer.source,
                url: nil,
                plane: subPlane,
                objectCount: count,
                isVisible: layer.isVisible,
                colorARGB: layer.colorARGB,
                roiScopeLabel: title,
                modelLabel: layer.modelLabel,
                cellClasses: croppedClasses,
                predictedCellIDs: croppedPredictedIDs,
                predictedCellConfidences: croppedPredictedConfidences
            )
            if let cropped32 {
                croppedMaskPlanes32ByID[croppedLayer.id] = cropped32
            }
            croppedMasks.append(croppedLayer)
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
                isFlagged: roi.isFlagged,
                isBackground: roi.isBackground,
                counterClass: roi.counterClass,
                counterClassName: roi.counterClassName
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
            var spotsPerCell: [UInt32: [Int: Int]] = [:]
            var totalSpotsPerCell: [UInt32: Int] = [:]
            for sp in localSpots {
                byLabel[sp.channelLabel, default: []].append(sp)
                if let cid = sp.cellID, cid > 0 {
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
            maskPlanes32ByID: croppedMaskPlanes32ByID,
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
            hiddenSpotChannels: hiddenSpotChannels,
            maskPlanes32ByID: snap.maskPlanes32ByID,
            showRaw: showRaw && snap.bundle.hasAnyRawSibling,
            hasManualCalibrationOverride: hasManualCalibrationOverride,
            manualCalibrationZUm: hasManualCalibrationOverride ? effectivePhysicalSizeZUm : nil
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
        let projectSpotRuns: [(run: SpotiflowRun, displayName: String, isVisible: Bool, colorARGB: UInt32)]
        let cropMaskPlanes32ByID: [UUID: MaskPlane]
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
            projectSpotRuns = snap.spotRunMeta
            cropMaskPlanes32ByID = snap.maskPlanes32ByID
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
            projectSpotRuns = rawSpotiflowRuns.map { run in
                (run: run, displayName: spotLayerDisplayName(run), isVisible: isSpotLayerVisible(run.id), colorARGB: spotLayerColorARGB(run))
            }
            cropMaskPlanes32ByID = [:]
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
        let activeWindowProjectSession: FieldglassProjectSession? = isSavingActiveWindow ? buildProjectSession() : nil
        let manualCalXYCopy = hasManualCalibrationOverride ? targetBundle.physicalSizeXUm : nil
        let manualCalZCopy = hasManualCalibrationOverride ? effectivePhysicalSizeZUm : nil
        let calExplicitlyClearedCopy = (hasManualCalibrationOverride && targetBundle.physicalSizeXUm == nil)
        let removedSpotIDsCopy = (isSavingActiveWindow && !removedSpotLayerIDs.isEmpty) ? Array(removedSpotLayerIDs).sorted() : nil
        let savedMaskEditGens = Dictionary(
            targetMasks.map { ($0.id, maskLayerEditGenerations[$0.id] ?? 0) },
            uniquingKeysWith: { _, latest in latest }
        )
        let rawPlanes32Snapshot = isSavingActiveWindow ? resolvedRawMaskPlanes32ByID() : cropMaskPlanes32ByID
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
                                    try AppModel.writeRawLabelTIFF(
                                        for: layer,
                                        mask32: rawPlanes32Snapshot[layer.id],
                                        physicalSizeXUm: targetBundle.hasValidCalibration ? targetBundle.physicalSizeXUm : nil,
                                        physicalSizeYUm: targetBundle.hasValidCalibration ? targetBundle.effectivePhysicalSizeYUm : nil,
                                        to: maskURL
                                    )
                                    try AppModel.writeMaskCurationSidecarThrowing(
                                        excludedCellIDs: layer.excludedCellIDs,
                                        flaggedCellIDs: layer.flaggedCellIDs,
                                        cellClasses: layer.cellClasses,
                                        predictedCellIDs: layer.predictedCellIDs,
                                        predictedCellConfidences: layer.predictedCellConfidences,
                                        forMaskURL: maskURL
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
                        let session = activeWindowProjectSession ?? FieldglassProjectSession(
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
                            removedSpotLayerIDs: removedSpotIDsCopy,
                            manualCalibrationXYUm: manualCalXYCopy,
                            manualCalibrationZUm: manualCalZCopy,
                            channelCalibrations: targetBundle.channels.map(\.plane.metadata.intensityCalibration),
                            calibrationExplicitlyCleared: calExplicitlyClearedCopy,
                            spotExclusionIDScheme: FieldglassProjectSession.currentSpotExclusionIDScheme
                        )
                        try FieldglassProjectSession.savePackage(
                            session: session,
                            primaryBundle: targetBundle,
                            partnerBundle: partnerForProject,
                            maskLayers: targetMasks,
                            maskPlanes32ByID: rawPlanes32Snapshot,
                            spotRuns: projectSpotRuns,
                            embedImageData: true,
                            to: dest
                        )
                        var parts = [
                            "\(targetBundle.channels.count) ch",
                            "\(targetROIs.count) ROIs",
                            "\(targetMasks.count) mask\(targetMasks.count == 1 ? "" : "s")",
                        ]
                        if !projectSpotRuns.isEmpty {
                            parts.append("\(projectSpotRuns.count) spot layer\(projectSpotRuns.count == 1 ? "" : "s")")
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
                                    try AppModel.writeRawLabelTIFF(
                                        for: layer,
                                        mask32: rawPlanes32Snapshot[layer.id],
                                        physicalSizeXUm: targetBundle.hasValidCalibration ? targetBundle.physicalSizeXUm : nil,
                                        physicalSizeYUm: targetBundle.hasValidCalibration ? targetBundle.effectivePhysicalSizeYUm : nil,
                                        to: maskURL
                                    )
                                    try AppModel.writeMaskCurationSidecarThrowing(
                                        excludedCellIDs: layer.excludedCellIDs,
                                        flaggedCellIDs: layer.flaggedCellIDs,
                                        cellClasses: layer.cellClasses,
                                        predictedCellIDs: layer.predictedCellIDs,
                                        predictedCellConfidences: layer.predictedCellConfidences,
                                        forMaskURL: maskURL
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
                                    if (self.maskLayerEditGenerations[id] ?? 0) == (savedMaskEditGens[id] ?? 0) {
                                        self.dirtyMaskLayerIDs.remove(id)
                                    }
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
                            for id in savedMaskIDs where (self.maskLayerEditGenerations[id] ?? 0) == (savedMaskEditGens[id] ?? 0) {
                                self.dirtyMaskLayerIDs.remove(id)
                            }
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
                                    if (self.maskLayerEditGenerations[id] ?? 0) == (savedMaskEditGens[id] ?? 0) {
                                        self.dirtyMaskLayerIDs.remove(id)
                                    }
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
        let closeRadiusImg = 12.0 / pxScale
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
            } else if clickCount >= 2,
                      activePolygonPoints.count >= 3,
                      let last = activePolygonPoints.last,
                      hypot(imgPt.x - last.x, imgPt.y - last.y) <= max(dupRadiusImg, 4.0 / pxScale) {
                commitActivePolygonROI()
            } else if let last = activePolygonPoints.last,
                      hypot(imgPt.x - last.x, imgPt.y - last.y) <= dupRadiusImg {
                // Skip duplicate vertex on clickCount == 1 (or <3-vertex double-click) right on top of the last vertex.
                break
            } else {
                activePolygonPoints.append(imgPt)
            }
        case .multiPoint:
            if isCellCounterMode {
                if cellCounterTarget == .masks {
                    classifyMaskCell(at: imgPt)
                } else {
                    addCellCounterPoint(at: imgPt)
                }
            } else if clickCount >= 2, let last = activeMultiPoints.last,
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
        let removedROI = managedROIs.first(where: { $0.id == id })
        let name = removedROI?.name ?? "ROI"
        let wasBackground = removedROI?.isBackground == true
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
        if wasBackground {
            refreshAfterBackgroundROIChange()
        }
        scheduleAutoSaveSidecarIfEnabled()
        requestRedraw()
    }

    func clearAllManagedROIs() {
        let hadBackground = hasBackgroundROI
        if !managedROIs.isEmpty { recordUndo("Clear All ROIs") }
        managedROIs.removeAll()
        roiSidecarLoadFailed = false
        selectedROIID = nil
        selectedROIIDs.removeAll()
        if case .roi = analysisScope { setAnalysisScope(.fullImage) }
        roiMeasurements.removeAll()
        cancelActiveROIDraw()
        bumpROIGeometryRevision()
        if hadBackground {
            refreshAfterBackgroundROIChange()
        }
        scheduleAutoSaveSidecarIfEnabled()
        requestRedraw()
    }

    // MARK: 1-Click Background ROI & Live CTCF

    private static let backgroundROISlateARGB: UInt32 = 0xFF94A3B8

    /// Shared refresh pipeline whenever the visible background ROI set changes (toggle, delete,
    /// visibility toggle, hide flagged, or undo/redo) so ROI CTCF and Mask Object CTCF never go stale.
    func refreshAfterBackgroundROIChange(forceMaskStatsRefresh: Bool = false) {
        measureManagedROIs()
        let hadMaskStats = forceMaskStatsRefresh || (lastMaskStats != nil)
        lastMaskStats = nil
        lastMaskStatsFingerprint = nil
        if showMaskManager || hadMaskStats, activeMaskLayer != nil || bundle?.hasMaskOverlay == true {
            extractActiveMaskStats()
        }
    }

    /// Marks or unmarks an ROI as a Background reference region, automatically computing per-channel
    /// background means & CTCF across both ROI measurements and Segmentation Mask Object statistics.
    func toggleROIBackground(_ roiID: UUID) {
        guard let idx = managedROIs.firstIndex(where: { $0.id == roiID }) else { return }
        let roi = managedROIs[idx]
        if !roi.isBackground && (!roi.type.isClosedArea || roi.isCellCounter) {
            flashStatus("Only closed-area ROIs (Rectangle, Oval, Polygon) can be marked as Background (BG)")
            return
        }
        recordUndo("Toggle Background ROI")
        managedROIs[idx].isBackground.toggle()
        let isNowBG = managedROIs[idx].isBackground
        if isNowBG {
            managedROIs[idx].strokeColorARGB = Self.backgroundROISlateARGB
        } else if managedROIs[idx].strokeColorARGB == Self.backgroundROISlateARGB {
            managedROIs[idx].strokeColorARGB = Self.roiPaletteARGB[idx % 2]
        }
        bumpROIGeometryRevision()
        refreshAfterBackgroundROIChange()
        scheduleAutoSaveSidecarIfEnabled()
        requestRedraw()
        if isNowBG {
            flashStatus("Background ROI set — CTCF enabled")
        } else if !hasBackgroundROI {
            flashStatus("Background ROI cleared")
        } else {
            flashStatus("Removed \(managedROIs[idx].name) from background")
        }
    }

    // MARK: Multi-Class Cell Counter (1–8 Classes)

    func counterClassName(for cls: Int) -> String {
        let clamped = min(max(cls, 1), 8)
        if let custom = counterClassNames[clamped]?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty {
            return custom
        }
        return CellCounterClassSummary.defaultClassName(forClass: clamped)
    }

    func setCounterClassName(_ name: String, for cls: Int) {
        let clamped = min(max(cls, 1), 8)
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolved = trimmed.isEmpty ? CellCounterClassSummary.defaultClassName(forClass: clamped) : trimmed
        let currentName = counterClassName(for: clamped)
        let matchingIndices = managedROIs.indices.filter { managedROIs[$0].counterClass == clamped }
        let roiNeedsUpdate = matchingIndices.contains {
            managedROIs[$0].counterClassName != resolved || managedROIs[$0].name != resolved
        }
        guard currentName != resolved || roiNeedsUpdate else { return }
        recordUndo("Rename Counter Class \(clamped)")
        counterClassNames[clamped] = resolved
        if !matchingIndices.isEmpty {
            for i in matchingIndices {
                managedROIs[i].counterClassName = resolved
                managedROIs[i].name = resolved
            }
            bumpROIGeometryRevision()
            measureManagedROIs()
            scheduleAutoSaveSidecarIfEnabled()
            requestRedraw()
        }
        if activeMaskLayer?.cellClasses.values.contains(clamped) == true
            || maskLayers.contains(where: { $0.cellClasses.values.contains(clamped) }) {
            if let active = activeMaskLayer {
                syncLastMaskStatsPhenotypeAnnotationsIfMatching(layer: active)
            }
            bumpMaskLayerVersion()
            requestRedraw()
        }
    }

    func setCellCounterMode(_ enabled: Bool) {
        guard isCellCounterMode != enabled else {
            if enabled && roiDrawTool != .multiPoint {
                roiDrawTool = .multiPoint
                if cellCounterTarget == .masks {
                    showMasks = true
                } else {
                    showManagedROIs = true
                }
                requestRedraw()
            }
            return
        }
        if enabled {
            guard bundle != nil else { return }
            if splitGrid {
                toggleSplitGrid()
            }
            cancelActiveROIDraw()
            exitAllInteractiveModes(keeping: "roi")
            if compareMode == .wipe { setCompare(.off) }
            syncMaskLayersFromBundle()
            isCellCounterMode = true
            roiDrawTool = .multiPoint
            if let active = activeMaskLayer {
                cellCounterTarget = .masks
                showMasks = true
                if let idx = maskLayers.firstIndex(where: { $0.id == active.id }), !maskLayers[idx].isVisible {
                    maskLayers[idx].isVisible = true
                    bumpMaskLayerVersion()
                }
                flashStatus("Cell Counter (Cell Masks) · Press 1–8 to pick class, click cells to classify")
            } else {
                cellCounterTarget = .points
                showManagedROIs = true
                flashStatus("Cell Counter (Points) · Press 1–8 to pick class, click canvas to count")
            }
        } else {
            isCellCounterMode = false
            if roiDrawTool == .multiPoint {
                cancelActiveROIDraw()
                roiDrawTool = .none
            }
            flashStatus("Cell Counter exited")
        }
        requestRedraw()
    }

    func setCellCounterTarget(_ target: CellCounterTarget) {
        switch target {
        case .masks:
            syncMaskLayersFromBundle()
            guard let active = activeMaskLayer else {
                cellCounterTarget = .points
                flashStatus("No mask layer loaded — counting in Points mode")
                requestRedraw()
                return
            }
            cellCounterTarget = .masks
            showMasks = true
            if let idx = maskLayers.firstIndex(where: { $0.id == active.id }), !maskLayers[idx].isVisible {
                maskLayers[idx].isVisible = true
                bumpMaskLayerVersion()
            }
            flashStatus("Cell Counter: Cell Masks — click segmented cells to classify")
            requestRedraw()
        case .points:
            cellCounterTarget = .points
            showManagedROIs = true
            flashStatus("Cell Counter: Points — click anywhere on canvas to place markers")
            requestRedraw()
        }
    }

    func setActiveCounterClass(_ cls: Int) {
        let clamped = min(max(cls, 1), 8)
        activeCounterClass = clamped
        if cellCounterTarget == .points {
            if let existing = managedROIs.first(where: { $0.counterClass == clamped }) {
                selectedROIID = existing.id
                selectedROIIDs = [existing.id]
            } else {
                selectedROIID = nil
                selectedROIIDs = []
            }
        }
        flashStatus("Counter Class \(clamped): \(counterClassName(for: clamped))")
        requestRedraw()
    }

    func classifyMaskCell(at imagePt: CGPoint) {
        syncMaskLayersFromBundle()
        guard let activeID = activeMaskLayer?.id,
              let idx = maskLayers.firstIndex(where: { $0.id == activeID }) else {
            flashStatus("No active mask layer — switch to Points mode")
            return
        }
        let layer = maskLayers[idx]
        let px = Int(imagePt.x.rounded())
        let py = Int(imagePt.y.rounded())
        let cid: UInt32 = {
            if let eff32 = effectiveMask32Plane(for: layer) {
                guard px >= 0, py >= 0, px < eff32.width, py < eff32.height else { return 0 }
                let v = eff32.labels[py * eff32.width + px]
                return (v > 0 && !layer.excludedCellIDs.contains(v)) ? v : 0
            }
            let eff16 = cachedEffectiveMask16Plane(for: layer)
            guard px >= 0, py >= 0, px < eff16.width, py < eff16.height else { return 0 }
            let v = UInt32(eff16.pixels[py * eff16.width + px])
            return (v > 0 && !layer.excludedCellIDs.contains(v)) ? v : 0
        }()
        guard cid > 0 else {
            flashStatus("Click inside a cell mask to classify — or switch to Points")
            return
        }
        let cls = min(max(activeCounterClass, 1), 8)
        let label = counterClassName(for: cls)
        let prev = maskLayers[idx].cellClasses[cid]
        let wasPredicted = (prev != nil) && maskLayers[idx].predictedCellIDs.contains(cid)
        let prevConf = wasPredicted ? maskLayers[idx].predictedCellConfidences[cid] : nil
        let prevPred = wasPredicted ? cellPredictionsByLayer[activeID]?[cid] : nil
        if wasPredicted {
            recordUndo(prev == cls ? "Confirm Cell #\(cid) as \(label)" : "Classify Cell #\(cid) as \(label)")
            maskLayers[idx].cellClasses[cid] = cls
            prunePhenotypePredictions(forLayerID: activeID, cellIDs: [cid])
            if let cur = phenotypeCursorByLayer[activeID], cur > 0 {
                phenotypeCursorByLayer[activeID] = cur - 1
            }
            if prev == cls {
                flashStatus("Confirmed Cell #\(cid) as \(label) (manual training example)")
            } else {
                flashStatus("Cell #\(cid) → \(label) (Class \(cls) · manual)")
            }
        } else {
            recordUndo(prev == cls ? "Unclassify Cell #\(cid)" : "Classify Cell #\(cid) as \(label)")
            if prev == cls {
                maskLayers[idx].cellClasses.removeValue(forKey: cid)
                flashStatus("Cleared \(label) from Cell #\(cid)")
            } else {
                maskLayers[idx].cellClasses[cid] = cls
                flashStatus("Cell #\(cid) → \(label) (Class \(cls))")
            }
            prunePhenotypePredictions(forLayerID: activeID, cellIDs: [cid])
        }
        cellCounterMaskHistory.append(CellCounterMaskHistoryEntry(
            layerID: activeID,
            cellID: cid,
            previousClass: prev,
            previousWasPredicted: wasPredicted,
            previousConfidence: prevConf,
            previousPrediction: prevPred
        ))
        if cellCounterMaskHistory.count > 500 {
            cellCounterMaskHistory.removeFirst(cellCounterMaskHistory.count - 500)
        }
        bumpCellCounterMaskHistoryVersion()
        syncLastMaskStatsPhenotypeAnnotationsIfMatching(layer: maskLayers[idx])
        maskLayerEditGenerations[activeID, default: 0] &+= 1
        bumpMaskLayerVersion()
        scheduleAutoSaveSidecarIfEnabled()
        requestRedraw()
    }

    func addCellCounterPoint(at imagePt: CGPoint) {
        let cls = min(max(activeCounterClass, 1), 8)
        let label = counterClassName(for: cls)
        recordUndo("Count \(label)")
        spotROIRect = nil
        showManagedROIs = true
        if let idx = managedROIs.firstIndex(where: { $0.counterClass == cls && $0.type == .point }) {
            managedROIs[idx].points.append(imagePt)
            managedROIs[idx].bounds = ImageJROI.boundingBox(of: managedROIs[idx].points)
            managedROIs[idx].isVisible = true
            selectedROIID = managedROIs[idx].id
            selectedROIIDs = [managedROIs[idx].id]
        } else {
            let roi = ImageJROI.cellCounter(
                classIndex: cls,
                name: label,
                points: [imagePt],
                colorARGB: CellCounterClassSummary.defaultColorARGB(forClass: cls)
            )
            managedROIs.append(roi)
            selectedROIID = roi.id
            selectedROIIDs = [roi.id]
        }
        bumpROIGeometryRevision()
        measureManagedROIs()
        scheduleAutoSaveSidecarIfEnabled()
        requestRedraw()
    }

    @discardableResult
    func removeLastCellCounterPoint(forClass cls: Int? = nil) -> Bool {
        if cellCounterTarget == .masks {
            guard let activeID = activeMaskLayer?.id,
                  let idx = maskLayers.firstIndex(where: { $0.id == activeID }) else { return false }
            if cls == nil,
               let histIdx = cellCounterMaskHistory.lastIndex(where: { $0.layerID == activeID }) {
                let entry = cellCounterMaskHistory.remove(at: histIdx)
                bumpCellCounterMaskHistoryVersion()
                recordUndo("Undo Cell Classification")
                if let prev = entry.previousClass {
                    maskLayers[idx].cellClasses[entry.cellID] = prev
                    if entry.previousWasPredicted {
                        maskLayers[idx].predictedCellIDs.insert(entry.cellID)
                        if let conf = entry.previousConfidence, conf.isFinite {
                            maskLayers[idx].predictedCellConfidences[entry.cellID] = conf
                        }
                        if let pred = entry.previousPrediction {
                            var layerPreds = cellPredictionsByLayer[activeID] ?? [:]
                            layerPreds[entry.cellID] = pred
                            cellPredictionsByLayer[activeID] = layerPreds
                        }
                    } else {
                        prunePhenotypePredictions(forLayerID: activeID, cellIDs: [entry.cellID])
                    }
                } else {
                    maskLayers[idx].cellClasses.removeValue(forKey: entry.cellID)
                    prunePhenotypePredictions(forLayerID: activeID, cellIDs: [entry.cellID])
                }
                syncLastMaskStatsPhenotypeAnnotationsIfMatching(layer: maskLayers[idx])
                maskLayerEditGenerations[activeID, default: 0] &+= 1
                bumpMaskLayerVersion()
                scheduleAutoSaveSidecarIfEnabled()
                flashStatus("Undid classification on Cell #\(entry.cellID)")
                requestRedraw()
                return true
            }
            let targetClass = min(max(cls ?? activeCounterClass, 1), 8)
            let excluded = maskLayers[idx].excludedCellIDs
            let matchingTargetID = maskLayers[idx].cellClasses
                .filter { $0.value == targetClass && !excluded.contains($0.key) }
                .keys
                .max()
            let fallbackID: UInt32? = (cls == nil && matchingTargetID == nil)
                ? maskLayers[idx].cellClasses.filter { !excluded.contains($0.key) }.keys.max()
                : nil
            guard let removeID = matchingTargetID ?? fallbackID else { return false }
            let removedCls = maskLayers[idx].cellClasses[removeID] ?? targetClass
            let label = counterClassName(for: removedCls)
            recordUndo("Unclassify Cell #\(removeID)")
            maskLayers[idx].cellClasses.removeValue(forKey: removeID)
            prunePhenotypePredictions(forLayerID: activeID, cellIDs: [removeID])
            pruneCellCounterMaskHistory { $0.layerID == activeID && $0.cellID == removeID }
            syncLastMaskStatsPhenotypeAnnotationsIfMatching(layer: maskLayers[idx])
            maskLayerEditGenerations[activeID, default: 0] &+= 1
            bumpMaskLayerVersion()
            scheduleAutoSaveSidecarIfEnabled()
            flashStatus("Cleared \(label) from Cell #\(removeID)")
            requestRedraw()
            return true
        }

        let targetClass = min(max(cls ?? activeCounterClass, 1), 8)
        guard let idx = managedROIs.lastIndex(where: {
            $0.counterClass == targetClass && $0.type == .point && !$0.points.isEmpty
        }) else { return false }
        let label = counterClassName(for: targetClass)
        recordUndo("Remove Last \(label) Count")
        managedROIs[idx].points.removeLast()
        if managedROIs[idx].points.isEmpty {
            let removedID = managedROIs[idx].id
            managedROIs.remove(at: idx)
            selectedROIIDs.remove(removedID)
            if selectedROIID == removedID { selectedROIID = nil }
            roiMeasurements.removeAll { $0.roiID == removedID }
        } else {
            managedROIs[idx].bounds = ImageJROI.boundingBox(of: managedROIs[idx].points)
        }
        bumpROIGeometryRevision()
        measureManagedROIs()
        scheduleAutoSaveSidecarIfEnabled()
        requestRedraw()
        return true
    }

    func clearCellCounter(forClass cls: Int? = nil) {
        if cellCounterTarget == .masks {
            syncMaskLayersFromBundle()
            guard let activeID = activeMaskLayer?.id,
                  let idx = maskLayers.firstIndex(where: { $0.id == activeID }) else { return }
            if let cls {
                let targetClass = min(max(cls, 1), 8)
                let matchingIDs = Set(maskLayers[idx].cellClasses.compactMap { $0.value == targetClass ? $0.key : nil })
                guard !matchingIDs.isEmpty else { return }
                let label = counterClassName(for: targetClass)
                recordUndo("Clear \(label) Cell Classifications")
                for cid in matchingIDs {
                    maskLayers[idx].cellClasses.removeValue(forKey: cid)
                }
                prunePhenotypePredictions(forLayerID: activeID, cellIDs: matchingIDs)
                pruneCellCounterMaskHistory { $0.layerID == activeID && matchingIDs.contains($0.cellID) }
                syncLastMaskStatsPhenotypeAnnotationsIfMatching(layer: maskLayers[idx])
                maskLayerEditGenerations[activeID, default: 0] &+= 1
                bumpMaskLayerVersion()
                scheduleAutoSaveSidecarIfEnabled()
                flashStatus("Cleared \(label) from \(matchingIDs.count) cell\(matchingIDs.count == 1 ? "" : "s")")
                requestRedraw()
            } else {
                let count = maskLayers[idx].cellClasses.count
                guard count > 0 else { return }
                recordUndo("Clear All Cell Classifications")
                maskLayers[idx].cellClasses.removeAll()
                clearPhenotypeState(forLayerID: activeID)
                pruneCellCounterMaskHistory { $0.layerID == activeID }
                syncLastMaskStatsPhenotypeAnnotationsIfMatching(layer: maskLayers[idx])
                maskLayerEditGenerations[activeID, default: 0] &+= 1
                bumpMaskLayerVersion()
                scheduleAutoSaveSidecarIfEnabled()
                flashStatus("Cleared all cell classifications (\(count) cell\(count == 1 ? "" : "s"))")
                requestRedraw()
            }
            return
        }

        if let cls {
            let targetClass = min(max(cls, 1), 8)
            let matchingIDs = Set(managedROIs.filter { $0.counterClass == targetClass }.map(\.id))
            guard !matchingIDs.isEmpty else { return }
            let label = counterClassName(for: targetClass)
            recordUndo("Clear \(label) Counts")
            managedROIs.removeAll { matchingIDs.contains($0.id) }
            selectedROIIDs.subtract(matchingIDs)
            if let sel = selectedROIID, matchingIDs.contains(sel) { selectedROIID = nil }
            roiMeasurements.removeAll { matchingIDs.contains($0.roiID) }
            bumpROIGeometryRevision()
            measureManagedROIs()
            scheduleAutoSaveSidecarIfEnabled()
            flashStatus("Cleared \(label) counts")
            requestRedraw()
        } else {
            let matchingIDs = Set(managedROIs.filter(\.isCellCounter).map(\.id))
            guard !matchingIDs.isEmpty else { return }
            recordUndo("Clear All Cell Counts")
            managedROIs.removeAll { matchingIDs.contains($0.id) }
            selectedROIIDs.subtract(matchingIDs)
            if let sel = selectedROIID, matchingIDs.contains(sel) { selectedROIID = nil }
            roiMeasurements.removeAll { matchingIDs.contains($0.roiID) }
            bumpROIGeometryRevision()
            measureManagedROIs()
            scheduleAutoSaveSidecarIfEnabled()
            flashStatus("Cleared all cell counter marks")
            requestRedraw()
        }
    }

    // MARK: Interactive Cell Phenotyping (Random Forest Active Learning)

    func manualCellClasses(for layer: SegmentationMaskLayer) -> [UInt32: Int] {
        layer.manualCellClasses
    }

    var manualCellLabelCountOnActiveLayer: Int {
        guard let layer = activeMaskLayer else { return 0 }
        return manualCellClasses(for: layer).count
    }

    var predictedCellCountOnActiveLayer: Int {
        guard let layer = activeMaskLayer, !layer.predictedCellIDs.isEmpty else { return 0 }
        let excluded = layer.excludedCellIDs
        var count = 0
        for cid in layer.predictedCellIDs where !excluded.contains(cid) && layer.cellClasses[cid] != nil {
            count += 1
        }
        return count
    }

    var lastActivePhenotypeResult: CellPhenotypeClassificationResult? {
        guard let layer = activeMaskLayer else { return nil }
        return lastPhenotypeResultByLayer[layer.id]
    }

    var canRunCellPhenotypePrediction: Bool {
        guard bundle != nil,
              !isRunningPhenotypePrediction,
              let layer = activeMaskLayer else { return false }
        let manual = manualCellClasses(for: layer)
        var countsByClass: [Int: Int] = [:]
        for cls in manual.values {
            countsByClass[cls, default: 0] += 1
        }
        guard countsByClass.count >= 2 else { return false }
        return countsByClass.values.allSatisfy { $0 >= 2 }
    }

    var cellPhenotypeTrainingHint: String {
        if isRunningPhenotypePrediction {
            return "Training Random Forest & predicting cells…"
        }
        guard let layer = activeMaskLayer else {
            return "Load a segmentation mask to classify cells"
        }
        let manual = manualCellClasses(for: layer)
        var countsByClass: [Int: Int] = [:]
        for cls in manual.values {
            countsByClass[cls, default: 0] += 1
        }
        if countsByClass.isEmpty {
            return "Label ≥2 cells in ≥2 classes to train"
        }
        if countsByClass.count == 1, let (cls, cnt) = countsByClass.first {
            return "\(cnt) \(counterClassName(for: cls)) labeled — label ≥2 cells in a 2nd class"
        }
        let underSampled = countsByClass.filter { $0.value < 2 }.keys.sorted()
        if !underSampled.isEmpty {
            let names = underSampled.map { counterClassName(for: $0) }.joined(separator: ", ")
            return "Label ≥2 cells in \(names) to train"
        }
        return "Ready: \(Fmt.grouped(manual.count)) manual cells across \(countsByClass.count) classes"
    }

    func cellPrediction(for cellID: UInt32) -> CellPhenotypePrediction? {
        guard let layer = activeMaskLayer,
              !layer.excludedCellIDs.contains(cellID),
              let cls = layer.cellClasses[cellID],
              (1...8).contains(cls),
              layer.predictedCellIDs.contains(cellID) else { return nil }
        if let rich = cellPredictionsByLayer[layer.id]?[cellID], rich.predictedClass == cls {
            return rich
        }
        if let rawConf = layer.predictedCellConfidences[cellID], rawConf.isFinite {
            let conf = min(1.0, max(0.0, rawConf))
            return CellPhenotypePrediction(
                cellID: cellID,
                predictedClass: cls,
                confidence: conf,
                uncertainty: max(0.0, min(1.0, 1.0 - conf)),
                classProbabilities: [cls: conf]
            )
        }
        return nil
    }

    func isPredictedCellClass(_ cellID: UInt32) -> Bool {
        activeMaskLayer.map {
            !$0.excludedCellIDs.contains(cellID)
                && $0.cellClasses[cellID] != nil
                && $0.predictedCellIDs.contains(cellID)
        } == true
    }

    func prunePhenotypePredictions(forLayerID layerID: UUID, cellIDs: Set<UInt32>) {
        guard !cellIDs.isEmpty else { return }
        if let idx = maskLayers.firstIndex(where: { $0.id == layerID }) {
            maskLayers[idx].predictedCellIDs.subtract(cellIDs)
            for cid in cellIDs {
                maskLayers[idx].predictedCellConfidences.removeValue(forKey: cid)
            }
        }
        if var preds = cellPredictionsByLayer[layerID] {
            for cid in cellIDs {
                preds.removeValue(forKey: cid)
            }
            if preds.isEmpty {
                cellPredictionsByLayer.removeValue(forKey: layerID)
            } else {
                cellPredictionsByLayer[layerID] = preds
            }
        }
    }

    func clearPhenotypeState(forLayerID layerID: UUID) {
        if let idx = maskLayers.firstIndex(where: { $0.id == layerID }) {
            maskLayers[idx].predictedCellIDs.removeAll()
            maskLayers[idx].predictedCellConfidences.removeAll()
        }
        cellPredictionsByLayer.removeValue(forKey: layerID)
        lastPhenotypeResultByLayer.removeValue(forKey: layerID)
        phenotypeCursorByLayer.removeValue(forKey: layerID)
    }

    func syncingPhenotypeAnnotations(
        in summary: MaskStatsSummary,
        for layer: SegmentationMaskLayer
    ) -> MaskStatsSummary {
        let classes = layer.cellClasses
        let flagged = layer.flaggedCellIDs
        let predicted = layer.predictedCellIDs
        let predConfs = layer.predictedCellConfidences
        let predsByID = cellPredictionsByLayer[layer.id] ?? [:]
        let updated = summary.objects.map { obj -> MaskObjectStat in
            let resolvedClass = classes[obj.id].map { counterClassName(for: $0) }
            let isFlag = flagged.contains(obj.id)
            let isPred = (resolvedClass != nil) && predicted.contains(obj.id)
            let conf: Double? = isPred ? (predsByID[obj.id]?.confidence ?? predConfs[obj.id]) : nil
            if resolvedClass == obj.cellClass,
               isFlag == obj.isFlagged,
               isPred == obj.isPredictedClass,
               conf == obj.cellClassConfidence {
                return obj
            }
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
                isFlagged: isFlag,
                perimeterUm: obj.perimeterUm,
                cellClass: resolvedClass,
                touchesBorder: obj.touchesBorder,
                isPredictedClass: isPred,
                cellClassConfidence: conf
            )
        }
        return MaskStatsSummary(
            layerName: summary.layerName,
            scopeLabel: summary.scopeLabel,
            objectCount: summary.objectCount,
            totalAreaPx: summary.totalAreaPx,
            totalAreaUm2: summary.totalAreaUm2,
            objects: updated,
            channelLabels: summary.channelLabels,
            elapsedMs: summary.elapsedMs
        )
    }

    func syncLastMaskStatsPhenotypeAnnotationsIfMatching(layer: SegmentationMaskLayer) {
        guard let stats = lastMaskStats, stats.layerName == layer.name else { return }
        lastMaskStats = syncingPhenotypeAnnotations(in: stats, for: layer)
        if let b = bundle {
            let spotsForFP = effectiveSpotiflow != nil ? filteredSpotiflowSpots(ignoringImageSync: true) : []
            lastMaskStatsFingerprint = currentMaskStatsFingerprint(for: layer, bundle: b, spots: spotsForFP)
        }
    }

    func predictCellPhenotypes() {
        syncMaskLayersFromBundle()
        guard let b = bundle, let layer = activeMaskLayer else {
            flashStatus("Load a segmentation mask layer first")
            return
        }
        guard !isRunningPhenotypePrediction else { return }
        if isDepthColorProjectionActive {
            warnDepthColorQuantificationBlocked()
            return
        }

        let snapManualLabels = layer.manualCellClasses
        var countsByClass: [Int: Int] = [:]
        for cls in snapManualLabels.values {
            countsByClass[cls, default: 0] += 1
        }
        if countsByClass.count < 2 {
            flashStatus(countsByClass.isEmpty
                ? "Label at least 2 cells in 2 different classes first (click cells on canvas)"
                : "Label at least 2 cells in a second class before predicting")
            return
        }
        if let underClass = countsByClass.keys.sorted().first(where: { (countsByClass[$0] ?? 0) < 2 }) {
            let clsName = counterClassName(for: underClass)
            flashStatus("Class “\(clsName)” has only 1 manual cell — label at least 2 cells per class")
            return
        }

        if layer.hasUnverifiedLegacyCellClasses {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Verify Legacy Cell Labels Before Training"
            alert.informativeText = "“\(layer.name)” was loaded from an older file saved before Fieldglass tracked manual vs. predicted cell provenance. If it contains previously predicted cells, training on them would reinforce earlier model outputs.\n\nConfirm only if these labels are genuine manual ground truth."
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Trust as Manual & Train")
            guard alert.runModal() == .alertSecondButtonReturn else {
                flashStatus("Training cancelled — review legacy labels in “\(layer.name)” first")
                return
            }
            if let lIdx = maskLayers.firstIndex(where: { $0.id == layer.id }) {
                maskLayers[lIdx].hasUnverifiedLegacyCellClasses = false
            }
        }

        let snapToken = loadToken
        phenotypeRequestToken &+= 1
        let reqToken = phenotypeRequestToken
        let snapPixelGen = imagePixelGeneration
        let snapObjectCount = layer.objectCount
        let snapLayerVersion = maskLayerVersionToken
        let layerID = layer.id
        let layerName = layer.name
        let rawFlag = showRaw
        let excludedIDs = layer.excludedCellIDs
        let flaggedIDs = layer.flaggedCellIDs
        var snapClassNames = counterClassNames
        for cls in countsByClass.keys where snapClassNames[cls]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
            snapClassNames[cls] = counterClassName(for: cls)
        }
        let classNamesForTrain = snapClassNames
        let spots = effectiveSpotiflow != nil ? filteredSpotiflowSpots(ignoringImageSync: true) : nil
        let bgMeans: [Int: Double]? = hasBackgroundROI ? backgroundMeanByChannel : nil
        let maskPlane32: MaskPlane? = rawMask32Plane(for: layer) ?? (maskLayers.isEmpty ? activeMask32Plane(for: b) : nil)
        let maskPlane: TIFFPlane = layer.plane
        let cachedStats = freshFullImageMaskStats(for: layer, bundle: b, spots: spots ?? [])

        isRunningPhenotypePrediction = true

        Task(priority: .userInitiated) { [weak self] in
            do {
                let (stats, res) = try await Task.detached(priority: .userInitiated) { () throws -> (MaskStatsSummary, CellPhenotypeClassificationResult) in
                    let extractedStats: MaskStatsSummary
                    if let cachedStats {
                        extractedStats = cachedStats
                    } else if let maskPlane32 {
                        extractedStats = MaskStatsEngine.extract(
                            maskPlane32: maskPlane32,
                            layerName: layerName,
                            bundle: b,
                            showRaw: rawFlag,
                            scopeROIs: [],
                            scopeLabel: "Full Image",
                            spots: spots,
                            excludedIDs: excludedIDs,
                            flaggedIDs: flaggedIDs,
                            backgroundMeanByChannel: bgMeans,
                            cellClasses: snapManualLabels,
                            counterClassNames: classNamesForTrain
                        )
                    } else {
                        extractedStats = MaskStatsEngine.extract(
                            maskPlane: maskPlane,
                            layerName: layerName,
                            bundle: b,
                            showRaw: rawFlag,
                            scopeROIs: [],
                            scopeLabel: "Full Image",
                            spots: spots,
                            excludedIDs: excludedIDs,
                            flaggedIDs: flaggedIDs,
                            backgroundMeanByChannel: bgMeans,
                            cellClasses: snapManualLabels,
                            counterClassNames: classNamesForTrain
                        )
                    }
                    let predictionResult = try CellPhenotypeClassifier.trainAndPredict(
                        summary: extractedStats,
                        manualLabels: snapManualLabels,
                        classNames: classNamesForTrain
                    )
                    return (extractedStats, predictionResult)
                }.value

                guard let self, self.loadToken == snapToken, self.phenotypeRequestToken == reqToken else { return }
                self.isRunningPhenotypePrediction = false
                guard self.imagePixelGeneration == snapPixelGen,
                      self.maskLayerVersionToken == snapLayerVersion,
                      let idx = self.maskLayers.firstIndex(where: { $0.id == layerID }),
                      self.maskLayers[idx].objectCount == snapObjectCount,
                      self.maskLayers[idx].manualCellClasses == snapManualLabels else { return }

                self.recordUndo("Predict Cell Phenotypes")
                let protectedManual = Set(snapManualLabels.keys).union(self.maskLayers[idx].manualCellClasses.keys)
                let oldPredicted = self.maskLayers[idx].predictedCellIDs
                for oldCID in oldPredicted where !protectedManual.contains(oldCID) {
                    self.maskLayers[idx].cellClasses.removeValue(forKey: oldCID)
                }

                var newPredictedIDs = Set<UInt32>()
                newPredictedIDs.reserveCapacity(res.predictionsByCellID.count)
                var filteredPredictions: [UInt32: CellPhenotypePrediction] = [:]
                filteredPredictions.reserveCapacity(res.predictionsByCellID.count)
                let currentExcluded = self.maskLayers[idx].excludedCellIDs
                for (cid, pred) in res.predictionsByCellID {
                    guard !protectedManual.contains(cid), !currentExcluded.contains(cid) else { continue }
                    self.maskLayers[idx].cellClasses[cid] = pred.predictedClass
                    newPredictedIDs.insert(cid)
                    filteredPredictions[cid] = pred
                }

                self.maskLayers[idx].predictedCellIDs = newPredictedIDs
                self.maskLayers[idx].predictedCellConfidences = filteredPredictions.mapValues(\.confidence)
                self.cellPredictionsByLayer[layerID] = filteredPredictions
                self.lastPhenotypeResultByLayer[layerID] = res
                if let trainedModel = res.trainedModel {
                    self.lastTrainedPhenotypeModel = trainedModel
                }
                self.phenotypeCursorByLayer[layerID] = 0
                self.showMasks = true
                self.maskLayers[idx].isVisible = true

                self.maskStatsScope = .fullImage
                self.lastMaskStats = self.syncingPhenotypeAnnotations(in: stats, for: self.maskLayers[idx])
                if let currentBundle = self.bundle {
                    self.lastMaskStatsFingerprint = self.currentMaskStatsFingerprint(for: self.maskLayers[idx], bundle: currentBundle)
                }

                self.commitMaskLayerMutation(
                    layerID: layerID,
                    invalidateEffectiveCache: false,
                    clearStats: false,
                    scheduleAutoSave: true
                )

                var toastParts: [String] = [
                    "Predicted \(Fmt.grouped(newPredictedIDs.count)) cell\(newPredictedIDs.count == 1 ? "" : "s")"
                ]
                if let oob = res.oobAccuracy {
                    toastParts.append("\(Int((oob * 100).rounded()))% OOB")
                }
                let topNames = res.topFeatures.prefix(2).map(\.name)
                if !topNames.isEmpty {
                    toastParts.append("top: \(topNames.joined(separator: ", "))")
                }
                self.flashStatus(toastParts.joined(separator: " · "))
            } catch {
                guard let self, self.loadToken == snapToken, self.phenotypeRequestToken == reqToken else { return }
                self.isRunningPhenotypePrediction = false
                self.flashStatus(error.localizedDescription)
            }
        }
    }

    func jumpToNextUncertainCell() {
        syncMaskLayersFromBundle()
        guard let b = bundle, let layer = activeMaskLayer else {
            flashStatus("No remaining uncertain predicted cells — click Predict All to refresh")
            return
        }
        let layerID = layer.id
        let predictedSet = layer.predictedCellIDs
        let excluded = layer.excludedCellIDs
        let orderedCandidates: [UInt32] = {
            if let cachedOrder = lastPhenotypeResultByLayer[layerID]?.uncertainCellOrder, !cachedOrder.isEmpty {
                return cachedOrder
            }
            return predictedSet.sorted { lhs, rhs in
                let cl = layer.predictedCellConfidences[lhs] ?? 1.0
                let cr = layer.predictedCellConfidences[rhs] ?? 1.0
                if abs(cl - cr) > 1e-9 { return cl < cr }
                return lhs < rhs
            }
        }()
        let remaining: [UInt32] = orderedCandidates.filter { cid in
            predictedSet.contains(cid) && !excluded.contains(cid) && layer.cellClasses[cid] != nil
        }
        guard !remaining.isEmpty else {
            flashStatus("No remaining uncertain predicted cells — click Predict All to refresh")
            return
        }

        let currentSelected = selectedCellID32 ?? selectedCellID.map(UInt32.init)
        let chosenIdx: Int
        if let sel = currentSelected, let selIdx = remaining.firstIndex(of: sel) {
            chosenIdx = (selIdx + 1) % remaining.count
        } else {
            let cursor = phenotypeCursorByLayer[layerID] ?? 0
            chosenIdx = ((cursor % remaining.count) + remaining.count) % remaining.count
        }
        let cid = remaining[chosenIdx]
        phenotypeCursorByLayer[layerID] = (chosenIdx + 1) % remaining.count

        if let idx = maskLayers.firstIndex(where: { $0.id == layerID }), !maskLayers[idx].isVisible {
            maskLayers[idx].isVisible = true
            bumpMaskLayerVersion()
        }

        if let stats = lastMaskStats,
           stats.layerName == layer.name,
           let obj = stats.objects.first(where: { $0.id == cid }) {
            zoomToMaskObject(obj)
        } else {
            setSelectedCell(id32: cid)
            var minX = Int.max
            var minY = Int.max
            var maxX = Int.min
            var maxY = Int.min
            var sumX = 0.0
            var sumY = 0.0
            var pxCount = 0
            if let eff32 = activeMask32Plane(for: b) ?? effectiveMask32Plane(for: layer) {
                let w = eff32.width
                let h = eff32.height
                eff32.labels.withUnsafeBufferPointer { buf in
                    guard let ptr = buf.baseAddress else { return }
                    for y in 0..<h {
                        let row = y * w
                        for x in 0..<w where ptr[row + x] == cid {
                            if x < minX { minX = x }
                            if x > maxX { maxX = x }
                            if y < minY { minY = y }
                            if y > maxY { maxY = y }
                            sumX += Double(x)
                            sumY += Double(y)
                            pxCount += 1
                        }
                    }
                }
            } else if cid <= UInt32(UInt16.max) {
                let target16 = UInt16(cid)
                let eff16 = cachedEffectiveMask16Plane(for: layer)
                let w = eff16.width
                let h = eff16.height
                eff16.pixels.withUnsafeBufferPointer { buf in
                    guard let ptr = buf.baseAddress else { return }
                    for y in 0..<h {
                        let row = y * w
                        for x in 0..<w where ptr[row + x] == target16 {
                            if x < minX { minX = x }
                            if x > maxX { maxX = x }
                            if y < minY { minY = y }
                            if y > maxY { maxY = y }
                            sumX += Double(x)
                            sumY += Double(y)
                            pxCount += 1
                        }
                    }
                }
            }
            if pxCount > 0 {
                let cx = sumX / Double(pxCount)
                let cy = sumY / Double(pxCount)
                let bw = Double(max(1, maxX - minX + 1))
                let bh = Double(max(1, maxY - minY + 1))
                let pad = max(24.0, max(bw, bh) * 0.9)
                let targetW = max(48.0, bw + pad * 2)
                let targetH = max(48.0, bh + pad * 2)
                let vp = contentPixelSize
                if vp.width > 0 && vp.height > 0 {
                    let newScale = min(16.0, max(0.5, min(Double(vp.width) / targetW, Double(vp.height) / targetH)))
                    focus(onImage: CGPoint(x: cx, y: cy), atScale: newScale)
                } else {
                    focus(onImage: CGPoint(x: cx, y: cy), atScale: max(scale, 2.0))
                }
            }
            if !showMasks { showMasks = true }
            requestRedraw()
        }

        if let pred = cellPrediction(for: cid) {
            let className = counterClassName(for: pred.predictedClass)
            let pct = Int((pred.confidence * 100).rounded())
            flashStatus("Uncertain Cell #\(cid) · predicted \(className) (\(pct)%) — click 1–8 to confirm or relabel")
        } else {
            let className = layer.cellClasses[cid].map { counterClassName(for: $0) } ?? "Unclassified"
            flashStatus("Uncertain Cell #\(cid) · predicted \(className) — click 1–8 to confirm or relabel")
        }
    }

    func clearPredictedCellClasses() {
        syncMaskLayersFromBundle()
        guard let activeID = activeMaskLayer?.id,
              let idx = maskLayers.firstIndex(where: { $0.id == activeID }) else { return }
        let predictedSet = maskLayers[idx].predictedCellIDs
        let actualPredictedIDs = predictedSet.filter { maskLayers[idx].cellClasses[$0] != nil }
        let hasLayerProvenance = !predictedSet.isEmpty || !maskLayers[idx].predictedCellConfidences.isEmpty
        let hasMetadata = hasLayerProvenance
            || cellPredictionsByLayer[activeID] != nil
            || lastPhenotypeResultByLayer[activeID] != nil
        guard !actualPredictedIDs.isEmpty || hasMetadata else { return }

        phenotypeRequestToken &+= 1
        isRunningPhenotypePrediction = false

        if !actualPredictedIDs.isEmpty || hasLayerProvenance {
            recordUndo("Clear Predicted Classes")
            for cid in actualPredictedIDs {
                maskLayers[idx].cellClasses.removeValue(forKey: cid)
            }
        }
        clearPhenotypeState(forLayerID: activeID)
        let remainingManual = manualCellClasses(for: maskLayers[idx]).count
        syncLastMaskStatsPhenotypeAnnotationsIfMatching(layer: maskLayers[idx])
        commitMaskLayerMutation(
            layerID: activeID,
            invalidateEffectiveCache: false,
            clearStats: false,
            scheduleAutoSave: true
        )
        let clearedCount = actualPredictedIDs.count
        flashStatus("Cleared \(Fmt.grouped(clearedCount)) predicted class\(clearedCount == 1 ? "" : "es") (kept \(Fmt.grouped(remainingManual)) manual label\(remainingManual == 1 ? "" : "s"))")
    }

    // MARK: Portable Cell Phenotype Classifier (.fgclassifier.json) Save, Load & Apply

    func saveCellPhenotypeModel() {
        guard let model = lastActivePhenotypeResult?.trainedModel ?? lastTrainedPhenotypeModel else {
            flashStatus("Train or load a cell phenotype classifier first")
            return
        }
        let stem: String = {
            if let b = bundle {
                if let first = b.sourceURLs.first ?? b.channels.first?.plane.url {
                    let s = DIPSInspector.tiffStem(of: first)
                    if !s.isEmpty { return s }
                }
                let base = (b.title as NSString).deletingPathExtension
                if !base.isEmpty { return base }
            }
            return "Fieldglass"
        }()
        let panel = NSSavePanel()
        panel.title = "Save Cell Phenotype Classifier"
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "\(stem)_cell_classifier.fgclassifier.json"
        if let dir = bundle?.sourceDirectory {
            panel.directoryURL = dir
        }
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        do {
            try model.save(to: dest)
            lastTrainedPhenotypeModel = model
            flashStatus("Saved classifier (\(model.trainedClasses.count) classes, \(model.trainingCount) training cells) → \(dest.lastPathComponent)")
        } catch {
            errorMessage = "Could not save classifier: \(error.localizedDescription)"
        }
    }

    func loadAndApplyCellPhenotypeModel() {
        syncMaskLayersFromBundle()
        guard bundle != nil, activeMaskLayer != nil else {
            flashStatus("Load a segmentation mask layer first")
            return
        }
        guard !isRunningPhenotypePrediction else { return }
        let panel = NSOpenPanel()
        panel.title = "Load & Apply Cell Phenotype Classifier (.fgclassifier.json)"
        panel.prompt = "Load & Apply"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.json]
        if let dir = bundle?.sourceDirectory {
            panel.directoryURL = dir
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let snapToken = loadToken
        Task(priority: .userInitiated) { [weak self] in
            do {
                let loaded = try await Task.detached(priority: .userInitiated) {
                    try TrainedCellPhenotypeModel.load(from: url)
                }.value
                guard let self, self.loadToken == snapToken else { return }
                self.lastTrainedPhenotypeModel = loaded
                self.applyCellPhenotypeModel(loaded, sourceLabel: url.lastPathComponent)
            } catch {
                guard let self, self.loadToken == snapToken else { return }
                self.errorMessage = "Could not load classifier “\(url.lastPathComponent)”: \(error.localizedDescription)"
            }
        }
    }

    func applyCellPhenotypeModel(_ trainedModel: TrainedCellPhenotypeModel, sourceLabel: String? = nil) {
        syncMaskLayersFromBundle()
        guard let b = bundle, let layer = activeMaskLayer else {
            flashStatus("Load a segmentation mask layer first")
            return
        }
        guard !isRunningPhenotypePrediction else { return }
        if isDepthColorProjectionActive {
            warnDepthColorQuantificationBlocked()
            return
        }

        // Guard against silent biological mislabeling when existing custom class names differ from the classifier's classes.
        let classConflicts = CellPhenotypeClassifier.detectClassNameConflicts(
            model: trainedModel,
            localClassNames: counterClassNames,
            defaultClassNames: Self.defaultCounterClassNames
        )
        var adoptModelClassNamesForConflict = false
        var conflictingManualClassIDs = Set<Int>()
        if !classConflicts.isEmpty {
            let conflictIDs = Set(classConflicts.map(\.classID))
            let manualUsingConflicts = layer.manualCellClasses.values.filter { conflictIDs.contains($0) }
            let lines = classConflicts.map { c in
                "• Class \(c.classID): current “\(c.localName)” vs classifier “\(c.modelName)”"
            }.joined(separator: "\n")
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Classifier Class Names Conflict With Current Project"
            if manualUsingConflicts.isEmpty {
                alert.informativeText = "\(lines)\n\nAdopting the classifier’s class names ensures predicted cells carry their trained biological labels."
                alert.addButton(withTitle: "Cancel")
                alert.addButton(withTitle: "Use Classifier Names & Apply")
            } else {
                alert.informativeText = "\(lines)\n\n\(Fmt.grouped(manualUsingConflicts.count)) manual cell label\(manualUsingConflicts.count == 1 ? "" : "s") on “\(layer.name)” currently use conflicting class IDs. Continuing will clear those conflicting manual labels and adopt the classifier’s class names (⌘Z to undo)."
                alert.addButton(withTitle: "Cancel")
                alert.addButton(withTitle: "Replace Conflicting Labels & Apply")
                conflictingManualClassIDs = conflictIDs
            }
            guard alert.runModal() == .alertSecondButtonReturn else {
                flashStatus("Cancelled applying classifier due to class-name conflict")
                return
            }
            adoptModelClassNamesForConflict = true
        }

        let snapToken = loadToken
        phenotypeRequestToken &+= 1
        let reqToken = phenotypeRequestToken
        let snapPixelGen = imagePixelGeneration
        let snapObjectCount = layer.objectCount
        let snapManualLabels: [UInt32: Int] = conflictingManualClassIDs.isEmpty
            ? layer.manualCellClasses
            : layer.manualCellClasses.filter { !conflictingManualClassIDs.contains($0.value) }
        let snapRawManualLabels = layer.manualCellClasses
        let snapLayerVersion = maskLayerVersionToken
        let layerID = layer.id
        let layerName = layer.name
        let rawFlag = showRaw
        let excludedIDs = layer.excludedCellIDs
        let flaggedIDs = layer.flaggedCellIDs
        let counterNamesSnap = counterClassNames
        let spots = effectiveSpotiflow != nil ? filteredSpotiflowSpots(ignoringImageSync: true) : nil
        let bgMeans: [Int: Double]? = hasBackgroundROI ? backgroundMeanByChannel : nil
        let maskPlane32: MaskPlane? = rawMask32Plane(for: layer) ?? (maskLayers.isEmpty ? activeMask32Plane(for: b) : nil)
        let maskPlane: TIFFPlane = layer.plane
        let cachedStats = freshFullImageMaskStats(for: layer, bundle: b, spots: spots ?? [])

        lastTrainedPhenotypeModel = trainedModel
        isRunningPhenotypePrediction = true

        Task(priority: .userInitiated) { [weak self] in
            do {
                let (extractedStats, compatReport) = await Task.detached(priority: .userInitiated) { () -> (MaskStatsSummary, CellPhenotypeClassifier.ModelCompatibilityReport) in
                    let stats: MaskStatsSummary
                    if let cachedStats {
                        stats = cachedStats
                    } else if let maskPlane32 {
                        stats = MaskStatsEngine.extract(
                            maskPlane32: maskPlane32,
                            layerName: layerName,
                            bundle: b,
                            showRaw: rawFlag,
                            scopeROIs: [],
                            scopeLabel: "Full Image",
                            spots: spots,
                            excludedIDs: excludedIDs,
                            flaggedIDs: flaggedIDs,
                            backgroundMeanByChannel: bgMeans,
                            cellClasses: snapManualLabels,
                            counterClassNames: counterNamesSnap
                        )
                    } else {
                        stats = MaskStatsEngine.extract(
                            maskPlane: maskPlane,
                            layerName: layerName,
                            bundle: b,
                            showRaw: rawFlag,
                            scopeROIs: [],
                            scopeLabel: "Full Image",
                            spots: spots,
                            excludedIDs: excludedIDs,
                            flaggedIDs: flaggedIDs,
                            backgroundMeanByChannel: bgMeans,
                            cellClasses: snapManualLabels,
                            counterClassNames: counterNamesSnap
                        )
                    }
                    let report = CellPhenotypeClassifier.inspectCompatibility(
                        using: trainedModel,
                        summary: stats,
                        allowWavelengthFallback: true
                    )
                    return (stats, report)
                }.value

                guard let self, self.loadToken == snapToken, self.phenotypeRequestToken == reqToken else { return }
                guard self.imagePixelGeneration == snapPixelGen,
                      self.maskLayerVersionToken == snapLayerVersion,
                      let checkIdx = self.maskLayers.firstIndex(where: { $0.id == layerID }),
                      self.maskLayers[checkIdx].objectCount == snapObjectCount,
                      self.maskLayers[checkIdx].manualCellClasses == snapRawManualLabels else {
                    self.isRunningPhenotypePrediction = false
                    return
                }

                if !compatReport.isCompatible {
                    self.isRunningPhenotypePrediction = false
                    let err = CellPhenotypeClassifierError.incompatibleFeatures(missingFeatures: compatReport.missingRequiredFeatures)
                    self.flashStatus(err.localizedDescription)
                    return
                }

                // Require explicit channel-identity confirmation whenever wavelength-only fallback maps generic↔named channels.
                var allowWavelengthFallback = false
                if !compatReport.wavelengthFallbackChannels.isEmpty {
                    let pairLines = compatReport.wavelengthFallbackChannels.map { pair in
                        "• \(pair.modelChannel)  →  \(pair.targetChannel) (\(pair.wavelengthNm) nm)"
                    }.joined(separator: "\n")
                    let alert = NSAlert()
                    alert.alertStyle = .informational
                    alert.messageText = "Confirm Channel Mapping for Classifier"
                    alert.informativeText = "Channel names differ between the trained classifier and this image. Confirm that these matched wavelengths represent the same biological channels before predicting:\n\n\(pairLines)"
                    alert.addButton(withTitle: "Cancel")
                    alert.addButton(withTitle: "Confirm & Predict")
                    guard alert.runModal() == .alertSecondButtonReturn else {
                        self.isRunningPhenotypePrediction = false
                        self.flashStatus("Cancelled classifier prediction — channel mapping not confirmed")
                        return
                    }
                    allowWavelengthFallback = true
                }

                let res = try await Task.detached(priority: .userInitiated) {
                    try CellPhenotypeClassifier.predict(
                        using: trainedModel,
                        summary: extractedStats,
                        manualLabels: snapManualLabels,
                        allowWavelengthFallback: allowWavelengthFallback
                    )
                }.value
                let stats = extractedStats

                guard self.loadToken == snapToken, self.phenotypeRequestToken == reqToken else { return }
                self.isRunningPhenotypePrediction = false
                guard self.imagePixelGeneration == snapPixelGen,
                      self.maskLayerVersionToken == snapLayerVersion,
                      let idx = self.maskLayers.firstIndex(where: { $0.id == layerID }),
                      self.maskLayers[idx].objectCount == snapObjectCount,
                      self.maskLayers[idx].manualCellClasses == snapRawManualLabels else { return }

                self.recordUndo("Apply Cell Phenotype Model")

                if !conflictingManualClassIDs.isEmpty {
                    let existingPredicted = self.maskLayers[idx].predictedCellIDs
                    let toClear = self.maskLayers[idx].cellClasses.compactMap { (cid, cls) -> UInt32? in
                        (!existingPredicted.contains(cid) && conflictingManualClassIDs.contains(cls)) ? cid : nil
                    }
                    for cid in toClear {
                        self.maskLayers[idx].cellClasses.removeValue(forKey: cid)
                    }
                }

                for (cls, modelName) in trainedModel.classNames where (1...8).contains(cls) {
                    let trimmedModelName = modelName.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmedModelName.isEmpty else { continue }
                    let current = self.counterClassNames[cls]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let isDefaultSlotName = current.isEmpty
                        || current == CellCounterClassSummary.defaultClassName(forClass: cls)
                        || current == Self.defaultCounterClassNames[cls]
                    if isDefaultSlotName || adoptModelClassNamesForConflict {
                        self.counterClassNames[cls] = trimmedModelName
                    }
                }

                let protectedManual = Set(snapManualLabels.keys).union(self.maskLayers[idx].manualCellClasses.keys)
                let oldPredicted = self.maskLayers[idx].predictedCellIDs
                for oldCID in oldPredicted where !protectedManual.contains(oldCID) {
                    self.maskLayers[idx].cellClasses.removeValue(forKey: oldCID)
                }

                var newPredictedIDs = Set<UInt32>()
                newPredictedIDs.reserveCapacity(res.predictionsByCellID.count)
                var filteredPredictions: [UInt32: CellPhenotypePrediction] = [:]
                filteredPredictions.reserveCapacity(res.predictionsByCellID.count)
                let currentExcluded = self.maskLayers[idx].excludedCellIDs
                for (cid, pred) in res.predictionsByCellID {
                    guard !protectedManual.contains(cid), !currentExcluded.contains(cid) else { continue }
                    self.maskLayers[idx].cellClasses[cid] = pred.predictedClass
                    newPredictedIDs.insert(cid)
                    filteredPredictions[cid] = pred
                }

                self.maskLayers[idx].predictedCellIDs = newPredictedIDs
                self.maskLayers[idx].predictedCellConfidences = filteredPredictions.mapValues(\.confidence)
                self.cellPredictionsByLayer[layerID] = filteredPredictions
                self.lastPhenotypeResultByLayer[layerID] = res
                self.phenotypeCursorByLayer[layerID] = 0
                self.showMasks = true
                self.maskLayers[idx].isVisible = true

                self.maskStatsScope = .fullImage
                self.lastMaskStats = self.syncingPhenotypeAnnotations(in: stats, for: self.maskLayers[idx])
                if let currentBundle = self.bundle {
                    self.lastMaskStatsFingerprint = self.currentMaskStatsFingerprint(for: self.maskLayers[idx], bundle: currentBundle)
                }

                self.commitMaskLayerMutation(
                    layerID: layerID,
                    invalidateEffectiveCache: false,
                    clearStats: false,
                    scheduleAutoSave: true
                )

                let label = sourceLabel ?? "classifier"
                self.flashStatus("Applied \(label) → predicted \(Fmt.grouped(newPredictedIDs.count)) cell\(newPredictedIDs.count == 1 ? "" : "s")")
            } catch {
                guard let self, self.loadToken == snapToken, self.phenotypeRequestToken == reqToken else { return }
                self.isRunningPhenotypePrediction = false
                self.flashStatus(error.localizedDescription)
            }
        }
    }

    // MARK: Best-Focus Z-Slice (Tenengrad Sharpness Focus Curve)

    func computeFocusCurveAndJumpToBestZ(channelIndex: Int? = nil, jumpToBest: Bool = true) {
        guard let b = bundle, let dims = b.stackDimensions, dims.sizeZ >= 2 else {
            flashStatus("Best-Focus Z requires a multi-Z stack")
            return
        }
        let targetChannel: Int = {
            if let explicit = channelIndex, b.channels.indices.contains(explicit) {
                return explicit
            }
            if let selID = selectedChannelID,
               let selIdx = b.channels.firstIndex(where: { $0.id == selID && $0.display.isVisible }) {
                return selIdx
            }
            if let firstVis = b.channels.firstIndex(where: { $0.display.isVisible }) {
                return firstVis
            }
            return 0
        }()
        let tIndex = displayT
        let sizeZ = dims.sizeZ
        let startLoadToken = loadToken
        focusCurveTask?.cancel()
        focusCurveToken &+= 1
        let reqToken = focusCurveToken
        isComputingFocusCurve = true

        focusCurveTask = Task { [weak self] in
            let workTask = Task.detached(priority: .userInitiated) {
                await ImageQCEngine.computeFocusCurve(bundle: b, channelIndex: targetChannel, tIndex: tIndex)
            }
            let result = await withTaskCancellationHandler {
                await workTask.value
            } onCancel: {
                workTask.cancel()
            }
            await MainActor.run {
                guard !Task.isCancelled, let self,
                      self.loadToken == startLoadToken,
                      self.focusCurveToken == reqToken else { return }
                self.isComputingFocusCurve = false
                self.focusCurveTask = nil
                self.cachedFocusCurve = result
                guard let res = result else {
                    self.flashStatus("Could not compute focus curve for this stack")
                    return
                }
                if jumpToBest {
                    self.setZ(res.bestZIndex)
                    self.flashStatus("Best focus: Z \(res.bestZIndex + 1)/\(sizeZ)")
                } else {
                    self.flashStatus("Focus peak: Z \(res.bestZIndex + 1)/\(sizeZ)")
                }
            }
        }
    }

    func renameManagedROI(_ id: UUID, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let i = managedROIs.firstIndex(where: { $0.id == id }) else { return }
        guard managedROIs[i].name != trimmed else { return }
        recordUndo("Rename ROI")
        managedROIs[i].name = trimmed
        if let cls = managedROIs[i].counterClass {
            let clamped = min(max(cls, 1), 8)
            managedROIs[i].counterClassName = trimmed
            counterClassNames[clamped] = trimmed
        }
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
                isFlagged: old.isFlagged,
                partnerTransformSummary: old.partnerTransformSummary,
                isBackground: old.isBackground
            )
        }
        bumpROIGeometryRevision()
        scheduleAutoSaveSidecarIfEnabled()
        requestRedraw()
    }

    func toggleManagedROIVisibility(_ id: UUID) {
        guard let i = managedROIs.firstIndex(where: { $0.id == id }) else { return }
        let effectivelyVisible = showManagedROIs && managedROIs[i].isVisible
        let hadVisibleBG = managedROIs.contains(where: { $0.isBackground && $0.isVisible })
        let isBG = managedROIs[i].isBackground
        recordUndo(effectivelyVisible ? "Hide ROI" : "Show ROI")
        if !showManagedROIs {
            // Global ROIs are off, so every ROI appears hidden; clicking one ROI's eye solo-reveals ONLY that ROI.
            for idx in managedROIs.indices {
                managedROIs[idx].isVisible = (idx == i)
            }
            showManagedROIs = true
        } else {
            managedROIs[i].isVisible.toggle()
            if !managedROIs.contains(where: \.isVisible) {
                showManagedROIs = false
            }
        }
        bumpROIGeometryRevision()
        let hasVisibleBGNow = managedROIs.contains(where: { $0.isBackground && $0.isVisible })
        if isBG || hadVisibleBG != hasVisibleBGNow {
            refreshAfterBackgroundROIChange()
        }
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

        guard let b = bundle else {
            setROIMeasurements([], fingerprint: nil)
            return
        }
        if isDepthColorProjectionActive {
            warnDepthColorQuantificationBlocked()
            setROIMeasurements([], fingerprint: nil)
            return
        }
        let rois = effectiveExportROIs()
        guard !rois.isEmpty else {
            setROIMeasurements([], fingerprint: nil)
            return
        }

        let totalROIPixelArea: Double = rois.reduce(0.0) { acc, roi in
            acc + max(1.0, Double(roi.bounds.width)) * max(1.0, Double(roi.bounds.height))
        }
        let totalSpots = effectiveSpotiflow?.totalCount ?? 0

        let snapPartner = compareBundle
        let snapPartnerTransform = activePartnerSamplingTransform
        let snapPartnerSummary: String? = snapPartner != nil ? snapPartnerTransform.summaryDescription : nil
        let snapShowRaw = showRaw
        let snapImagePixelGen = imagePixelGeneration
        let snapActiveLayer = activeMaskLayer
        let snapSpots: [SpotiflowSpot]? = effectiveSpotiflow != nil ? filteredSpotiflowSpots(ignoringImageSync: true) : nil
        let snapSpotProbThreshold = spotProbThreshold
        let snapSpotCurationVersion = spotCurationVersion
        let snapSpotChannelThresholds = spotChannelThresholds
        let snapPxX = b.hasValidCalibration ? b.physicalSizeXUm : nil
        let snapPxY = b.hasValidCalibration ? b.effectivePhysicalSizeYUm : nil
        let snapActiveMaskFP: String? = snapActiveLayer.map {
            DataStatsExporter.maskStatsFingerprint(
                for: $0,
                bundle: b,
                showRaw: snapShowRaw,
                spots: snapSpots ?? [],
                imagePixelGeneration: snapImagePixelGen,
                physicalSizeXUm: snapPxX,
                physicalSizeYUm: snapPxY,
                spotCurationVersion: snapSpotCurationVersion,
                spotChannelThresholds: snapSpotChannelThresholds,
                partnerTransformSummary: snapPartnerSummary
            )
        }
        let measuredFP = DataStatsExporter.roiMeasurementsFingerprint(
            rois: rois,
            imagePixelGeneration: snapImagePixelGen,
            showRaw: snapShowRaw,
            maskFingerprint: snapActiveMaskFP,
            spotCount: snapSpots?.count ?? 0,
            spotThreshold: snapSpotProbThreshold,
            physicalSizeXUm: snapPxX,
            physicalSizeYUm: snapPxY,
            spotCurationVersion: snapSpotCurationVersion,
            spotChannelThresholds: snapSpotChannelThresholds,
            partnerTransformSummary: snapPartnerSummary
        )

        // Run synchronously for small ROIs + modest spot counts (instant & deterministic for unit/GUI self-tests);
        // offload multi-megapixel ROIs or large (>5k) spot clouds to Task.detached guarded by roiMeasureToken + loadToken.
        if totalROIPixelArea <= 200_000 && totalSpots <= 5_000 {
            let activePlane16 = snapActiveLayer?.effectivePlane()
                ?? (b.isLabelMask ? b.channels.first?.plane : b.maskPlane)
            let activeMask32 = activeMask32Plane(for: b)
            let measured = ROIMeasurementEngine.measure(
                rois: rois,
                in: b,
                partner: snapPartner,
                showRaw: snapShowRaw,
                maskPlane: activePlane16,
                mask32: activeMask32,
                spots: snapSpots,
                partnerTransform: snapPartnerTransform
            )
            setROIMeasurements(measured, fingerprint: measuredFP)
            return
        }

        // Immediately clear potentially stale measurements before launching async recompute so Export Studio
        // can never export stale cached numbers under a fresh fingerprint during in-flight async work.
        setROIMeasurements([], fingerprint: nil)

        let snapLoadToken = loadToken
        let snapRawMask32: MaskPlane? = snapActiveLayer.flatMap { rawMask32Plane(for: $0) }
        let snapFallbackMask16: TIFFPlane? = b.isLabelMask ? b.channels.first?.plane : b.maskPlane
        let snapSpatialMaskA: MaskPlane? = (snapActiveLayer == nil && showDualMaskOverlay) ? spatialMaskA : nil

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
                    spots: snapSpots,
                    partnerTransform: snapPartnerTransform
                )
            }.value
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, self.roiMeasureToken == myToken, self.loadToken == snapLoadToken else { return }
                self.setROIMeasurements(measured, fingerprint: measuredFP)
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

    /// Builds a lossless 32-bit connected-component label mask (supporting >65,535 objects with zero ID saturation)
    /// plus a 16-bit display/legacy mirror plane from the current threshold range and particle filters,
    /// honoring exact Polygon/Oval/Freehand ROI shapes when scoped to a non-rectangular ROI.
    private func buildThresholdLabelPlane(
        minAreaPx: Int = 8,
        maxAreaPx: Int = Int.max,
        excludeEdges: Bool = false
    ) -> (plane: TIFFPlane, mask32: MaskPlane?, keptObjects: Int, channelLabel: String)? {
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
        var labels32 = [UInt32](repeating: 0, count: w * h)
        var nextLabel: UInt32 = 1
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
                        for idx in component { labels32[idx] = lbl }
                        keptObjects += 1
                        if nextLabel < UInt32.max { nextLabel &+= 1 }
                    }
                }
            }
        }

        let maskURL = b.sourceDirectory.appendingPathComponent("\(b.title)_threshold_mask.tif")
        if keptObjects > Int(UInt16.max) {
            let mask32 = MaskPlane(url: maskURL, width: w, height: h, labels: labels32, sourceFormat: "threshold-uint32")
            return (mask32.toUInt16TIFFPlane(), mask32, keptObjects, ch.label)
        }
        let labels16 = labels32.map { UInt16(truncatingIfNeeded: $0) }
        let maskMeta = TIFFMetadata(width: w, height: h, bitsPerSample: 16, samplesPerPixel: 1,
                                    compression: 1, photometricInterpretation: 1, isBigEndian: false,
                                    ifdOffset: 0, imageDescription: nil)
        return (TIFFPlane(url: maskURL, metadata: maskMeta, pixels: labels16), nil, keptObjects, ch.label)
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
            mode: .addNewLayer,
            mask32: built.mask32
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
            if let m32 = built.mask32 {
                try Self.writeUint32LabelTIFF(
                    labels: m32.labels,
                    width: m32.width,
                    height: m32.height,
                    physicalSizeXUm: b.hasValidCalibration ? b.physicalSizeXUm : nil,
                    physicalSizeYUm: b.hasValidCalibration ? b.effectivePhysicalSizeYUm : nil,
                    to: dest
                )
            } else {
                try Self.writeUint16LabelTIFF(
                    plane: built.plane,
                    physicalSizeXUm: b.hasValidCalibration ? b.physicalSizeXUm : nil,
                    physicalSizeYUm: b.hasValidCalibration ? b.effectivePhysicalSizeYUm : nil,
                    to: dest
                )
            }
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
            let loaded: Result<(TIFFPlane, Int, MaskPlane?, Set<UInt32>, Set<UInt32>, [UInt32: Int], Set<UInt32>, [UInt32: Double], Bool), Error> = await Task.detached(priority: .userInitiated) {
                let curation = AppModel.loadMaskCurationSidecar(forMaskURL: maskURL)
                do {
                    // Decode raw integer label IDs via `readMaskUInt32` FIRST so 8-bit masks never undergo ×257 scaling!
                    let mask32 = try TIFFReader.readMaskUInt32(url: maskURL)
                    let plane = mask32.toUInt16TIFFPlane()
                    let preserved32: MaskPlane? = mask32.maxLabelID > UInt32(UInt16.max) ? mask32 : nil
                    return .success((plane, mask32.uniqueCellCount, preserved32, curation.excluded, curation.flagged, curation.cellClasses, curation.predictedCellIDs, curation.predictedCellConfidences, curation.hasUnverifiedLegacyCellClasses))
                } catch let maskErr {
                    if let plane = try? TIFFReader.read(url: maskURL) {
                        return .success((plane, DIPSInspector.countUniqueLabels(in: plane.pixels), nil, curation.excluded, curation.flagged, curation.cellClasses, curation.predictedCellIDs, curation.predictedCellConfidences, curation.hasUnverifiedLegacyCellClasses))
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
                let excludedIDs: Set<UInt32>
                let flaggedIDs: Set<UInt32>
                let cellClasses: [UInt32: Int]
                let predictedCellIDs: Set<UInt32>
                let predictedCellConfidences: [UInt32: Double]
                let hasUnverifiedLegacyCellClasses: Bool
                switch loaded {
                case .success(let payload):
                    plane = payload.0
                    cells = payload.1
                    mask32 = payload.2
                    excludedIDs = payload.3
                    flaggedIDs = payload.4
                    cellClasses = payload.5
                    predictedCellIDs = payload.6
                    predictedCellConfidences = payload.7
                    hasUnverifiedLegacyCellClasses = payload.8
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
                    mask32: mask32,
                    excludedCellIDs: excludedIDs,
                    flaggedCellIDs: flaggedIDs,
                    cellClasses: cellClasses,
                    predictedCellIDs: predictedCellIDs,
                    predictedCellConfidences: predictedCellConfidences,
                    hasUnverifiedLegacyCellClasses: hasUnverifiedLegacyCellClasses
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

    func pinPixelMatrix(at coord: PixelCoord, isPartner: Bool = false, isRawWipe: Bool = false) {
        showPixelMatrix = true
        let usePartner = isPartner && (compareBundle != nil)
        pinnedPixelMatrixIsPartner = usePartner
        pinnedPixelMatrixIsRawWipe = !usePartner && isRawWipe
        pinnedPixelMatrixCoord = coord
        let sourceDesc = usePartner ? "partner " : (pinnedPixelMatrixIsRawWipe ? "raw " : "")
        flashStatus("Pinned 9×9 \(sourceDesc)uint16 matrix at (\(coord.x), \(coord.y))")
    }

    // MARK: Thoughtful Context-Sensitive Right-Click Menu on Canvas

    func buildCanvasContextMenu(atDevice device: CGPoint) -> NSMenu? {
        guard let b = bundle else { return nil }
        let menu = NSMenu(title: "Canvas Context")
        menu.autoenablesItems = false
        let target = CanvasMenuActionTarget()
        objc_setAssociatedObject(menu, &canvasMenuTargetAssocKey, target, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)

        let loc = localize(device)
        let tiles = renderTiles
        let validTileIndex: Int? = loc.tile.flatMap { tiles.indices.contains($0) ? $0 : nil }
        let clickedTile: RenderTile? = validTileIndex.map { tiles[$0] }
        let isPartnerTile = (clickedTile?.source == .partner)
        let imgPt: CGPoint? = validTileIndex != nil ? imagePoint(fromDevice: device) : nil
        let isWipeLeftHalf: Bool = {
            guard gpuCompareCode == 1, viewportPixelSize.width > 0 else { return false }
            let wipeX = (wipePosition * Double(viewportPixelSize.width)).rounded(.down) + 0.5
            return Double(device.x) < wipeX
        }()
        let isRightClickRawWipe = !isPartnerTile && isWipeLeftHalf && compareBundle == nil && compareSource == .rawSibling
        let pixelCoord: PixelCoord? = {
            guard !isPartnerTile, let imgPt else { return nil }
            let ix = Int(imgPt.x.rounded(.down))
            let iy = Int(imgPt.y.rounded(.down))
            return (ix >= 0 && iy >= 0 && ix < b.width && iy < b.height) ? PixelCoord(x: ix, y: iy) : nil
        }()
        let partnerPixelInfo: (coord: PixelCoord, samples: [(label: String, value: UInt16)])? = {
            guard isPartnerTile, let imgPt, let pb = compareBundle else { return nil }
            let mapped = partnerCanvasToMovingPoint(imgPt)
            let px = Int(mapped.x.rounded(.down))
            let py = Int(mapped.y.rounded(.down))
            guard px >= 0, py >= 0, px < pb.width, py < pb.height else { return nil }
            let partnerSamples = pb.channels.map { ch in
                (label: ch.label, value: ch.plane.sample(x: px, y: py) ?? 0)
            }
            return (PixelCoord(x: px, y: py), partnerSamples)
        }()

        // QuickView HUD: expose ONLY QuickView-supported actions (never ROI/Crop draw traps or dead workbench buttons!)
        if isQuickView {
            if let pInfo = partnerPixelInfo {
                let partnerTag = arbitraryPartnerLabel ?? compareBundle?.title ?? "Partner"
                let readout = pInfo.samples.prefix(4).map { "\($0.label): \($0.value)" }.joined(separator: " · ")
                let header = NSMenuItem(title: "\(partnerTag) (\(pInfo.coord.x), \(pInfo.coord.y))  \(readout)", action: nil, keyEquivalent: "")
                header.isEnabled = false
                menu.addItem(header)
                menu.addItem(.separator())
                menu.addItem(target.makeItem(title: "Copy Raw 16-bit Partner Pixel Values", symbol: "doc.on.doc") { [weak self] in
                    guard let self else { return }
                    let text = "(\(pInfo.coord.x), \(pInfo.coord.y))\t" + pInfo.samples.map { "\($0.label)=\($0.value)" }.joined(separator: "\t")
                    ClipboardAndSaveHelper.copyText(
                        text,
                        status: "Copied raw 16-bit partner values at (\(pInfo.coord.x), \(pInfo.coord.y))",
                        model: self
                    )
                })
            } else if let p = pixelCoord {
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
        if !isPartnerTile, let imgPt, let crop = spotROIRect, crop.width >= Self.minROISizePx, crop.height >= Self.minROISizePx, crop.contains(imgPt) {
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
                menu.addItem(target.makeItem(title: "Investigate Spotiflow Spots in Crop", symbol: "dot.scope") { [weak self] in self?.openSpotsForActiveRegion() })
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
                guard let umX = b.physicalSizeXUm, umX > 0 else { return "" }
                let resolvedY = b.effectivePhysicalSizeYUm ?? umX
                let umY = (resolvedY.isFinite && resolvedY > 0) ? resolvedY : umX
                return String(format: " · %.1f×%.1f µm", Double(roi.bounds.width) * umX, Double(roi.bounds.height) * umY)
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
            if roi.isBackground || (roi.type.isClosedArea && !roi.isCellCounter) {
                menu.addItem(target.makeItem(title: roi.isBackground ? "Unmark Background ROI" : "Set as Background ROI (CTCF)", symbol: roi.isBackground ? "circle.slash" : "circle.dashed") { [weak self] in self?.toggleROIBackground(roiID) })
            }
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
                    menu.addItem(target.makeItem(title: "Investigate Spotiflow Spots in ROI", symbol: "dot.scope") { [weak self] in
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
                    self?.setSelectedCell(id32: cid)
                    self?.openSpotiflowInvestigator(scope: .cell(cid))
                })
                menu.addItem(target.makeItem(title: "Promote Cell #\(cid) → Managed ROI", symbol: "selection.pin.in.out") { [weak self] in
                    self?.promoteMaskCellToROI(cellID: cid)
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
        if !isPartnerTile, canSelectCells, let p = pixelCoord {
            let activeM32 = showDualMaskOverlay ? spatialMaskA : activeMask32Plane(for: b)
            var hitMask32: MaskPlane? = activeM32
            var hitCell32: UInt32? = nil
            var isMaskBOnlyHit = false
            if showDualMaskOverlay {
                if let mA = spatialMaskA, let lbl = mA.label(x: p.x, y: p.y), lbl > 0 {
                    hitCell32 = lbl
                    hitMask32 = mA
                } else if let mB = spatialMaskB, let lbl = mB.label(x: p.x, y: p.y), lbl > 0 {
                    hitCell32 = lbl
                    hitMask32 = mB
                    isMaskBOnlyHit = true
                }
            } else if let m32 = activeM32 {
                if let lbl = m32.label(x: p.x, y: p.y), lbl > 0 {
                    hitCell32 = lbl
                }
            } else if let lbl32 = labelID32(at: p), lbl32 > 0 {
                hitCell32 = lbl32
            }

            if let cid = hitCell32 {
                let header = NSMenuItem(
                    title: "Segmented Cell #\(cid)\(isMaskBOnlyHit ? " (Mask B)" : "")  (\(p.x), \(p.y))",
                    action: nil,
                    keyEquivalent: ""
                )
                header.isEnabled = false
                menu.addItem(header)
                menu.addItem(.separator())
                menu.addItem(target.makeItem(title: "Select & Inspect Cell #\(cid)", symbol: "scope") { [weak self] in
                    self?.selectCell(atDevice: device)
                })
                let canCurateCell = !isMaskBOnlyHit && (hitMask32 == nil || !maskLayers.isEmpty)
                if canCurateCell {
                    menu.addItem(target.makeItem(
                        title: isMaskCellFlagged(cid) ? "Unflag Cell #\(cid)" : "Flag Cell #\(cid)",
                        symbol: isMaskCellFlagged(cid) ? "flag.slash" : "flag"
                    ) { [weak self] in
                        self?.toggleFlagMaskCell(cid)
                    })
                    if activeMaskFlaggedCount > 0 {
                        menu.addItem(target.makeItem(
                            title: isHighlightingFlaggedCells
                                ? "Clear Flagged Highlight"
                                : "Highlight All Flagged Cells (\(activeMaskFlaggedCount))",
                            symbol: isHighlightingFlaggedCells ? "flag.slash.circle" : "flag.circle.fill"
                        ) { [weak self] in
                            self?.toggleFlaggedCellHighlight()
                        })
                    }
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
                if !isMaskBOnlyHit {
                    menu.addItem(target.makeItem(title: "Promote Cell #\(cid) → Contour ROI", symbol: "selection.pin.in.out") { [weak self] in
                        self?.promoteMaskCellToROI(cellID: cid)
                    })
                }
                let cellRect: CGRect? = {
                    if let m32 = hitMask32, m32.width == b.width, m32.height == b.height {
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
                    if !isMaskBOnlyHit,
                       let m16 = activeMaskLayer?.effectivePlane() ?? (b.isLabelMask ? b.channels.first?.plane : b.maskPlane),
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
                if !isMaskBOnlyHit, effectiveSpotiflow != nil {
                    menu.addItem(target.makeItem(title: "Investigate Spotiflow Spots in Cell #\(cid)", symbol: "dot.scope") { [weak self] in
                        self?.setSelectedCell(id32: cid)
                        self?.openSpotiflowInvestigator(scope: .cell(cid))
                    })
                }
                menu.addItem(.separator())
                menu.addItem(target.makeItem(title: "Copy Raw 16-bit Values at (\(p.x), \(p.y))", symbol: "doc.on.doc") { [weak self] in
                    self?.copyPixelValues(at: p)
                })
                menu.addItem(target.makeItem(title: "Pin 9×9 Pixel Matrix at (\(p.x), \(p.y))", symbol: "grid") { [weak self] in
                    self?.pinPixelMatrix(at: p, isPartner: false, isRawWipe: isRightClickRawWipe)
                })
                return menu
            }
        }

        // 5. Right-clicked on Open Canvas
        if let pInfo = partnerPixelInfo {
            let partnerTag = arbitraryPartnerLabel ?? compareBundle?.title ?? "Partner"
            let readout = pInfo.samples.prefix(4).map { "\($0.label): \($0.value)" }.joined(separator: " · ")
            let header = NSMenuItem(title: "\(partnerTag) (\(pInfo.coord.x), \(pInfo.coord.y))  \(readout)", action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)
            menu.addItem(.separator())
        } else if let p = pixelCoord {
            let readout = samples(at: p).prefix(4).map { "\($0.label): \($0.value)" }.joined(separator: " · ")
            let header = NSMenuItem(title: "(\(p.x), \(p.y))  \(readout)", action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)
            menu.addItem(.separator())
        }

        if !isPartnerTile {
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
        }
        menu.addItem(target.makeItem(title: "Calibrated Ruler (R)", symbol: "ruler") { [weak self] in
            self?.toggleRulerMode()
        })

        if let pInfo = partnerPixelInfo {
            menu.addItem(.separator())
            menu.addItem(target.makeItem(title: "Copy Raw 16-bit Partner Pixel Values", symbol: "doc.on.doc") { [weak self] in
                guard let self else { return }
                let text = "(\(pInfo.coord.x), \(pInfo.coord.y))\t" + pInfo.samples.map { "\($0.label)=\($0.value)" }.joined(separator: "\t")
                ClipboardAndSaveHelper.copyText(
                    text,
                    status: "Copied raw 16-bit partner values at (\(pInfo.coord.x), \(pInfo.coord.y))",
                    model: self
                )
            })
            menu.addItem(target.makeItem(title: "Pin 9×9 Partner Pixel Matrix Here", symbol: "grid") { [weak self] in
                self?.pinPixelMatrix(at: pInfo.coord, isPartner: true, isRawWipe: false)
            })
        } else if let p = pixelCoord {
            menu.addItem(.separator())
            menu.addItem(target.makeItem(title: "Copy Raw 16-bit Pixel Values", symbol: "doc.on.doc") { [weak self] in
                self?.copyPixelValues(at: p)
            })
            menu.addItem(target.makeItem(title: "Pin 9×9 Pixel Matrix Here", symbol: "grid") { [weak self] in
                self?.pinPixelMatrix(at: p, isPartner: false, isRawWipe: isRightClickRawWipe)
            })
        }

        if !isPartnerTile {
            menu.addItem(.separator())
            if !b.isLabelMask {
                menu.addItem(target.makeItem(title: "Run Cellpose Segmentation…", symbol: "brain.head.profile") { [weak self] in
                    self?.openCellposeForActiveRegion(restrictToROI: false)
                })
                menu.addItem(target.makeItem(title: "Run Spotiflow Spot Detection…", symbol: "dot.scope") { [weak self] in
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
        }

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
        pixelSizeYUm: Double? = nil,
        maxReportedParticles: Int = 2000
    ) -> (summary: ParticleAnalysisSummary, populationMeanIntensity: Double?) {
        if roi == nil || roi?.type == .rect {
            let full = ThresholdEngine.analyzeParticles(
                plane: plane, lower: lower, upper: upper,
                minAreaPx: minAreaPx, maxAreaPx: maxAreaPx,
                excludeEdges: excludeEdges, roi: roi?.bounds,
                physicalSizeXUm: physicalSizeXUm,
                pixelSizeYUm: pixelSizeYUm,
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
        let resolvedPxX: Double? = physicalSizeXUm.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }
        let resolvedPxY: Double? = pixelSizeYUm.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }
            ?? plane.metadata.physicalSizeYUm.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }
            ?? resolvedPxX
        let pxAreaUm2: Double? = {
            guard let sx = resolvedPxX else { return nil }
            return sx * (resolvedPxY ?? sx)
        }()
        let cal = plane.intensityCalibration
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
                    sumVal += cal.physicalValue(forUInt16: v)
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
            physicalSizeXUm: b.hasValidCalibration ? b.physicalSizeXUm : nil,
            pixelSizeYUm: b.hasValidCalibration ? b.effectivePhysicalSizeYUm : nil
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
        let physY = b.hasValidCalibration ? b.effectivePhysicalSizeYUm : nil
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
                    physicalSizeXUm: physX,
                    pixelSizeYUm: physY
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
        let sampledFromPartner: Bool
        if usePartnerB {
            guard let p = compareBundle, p.channels.indices.contains(channelB) else {
                lastColocalization = nil
                return
            }
            let chB = p.channels[channelB]
            planeB = showRaw ? (chB.rawPlane ?? chB.plane) : chB.plane
            labelB = "Partner: \(chB.label)"
            sampledFromPartner = true
        } else if b.channels.indices.contains(channelB) {
            let chB = b.channels[channelB]
            planeB = showRaw ? (chB.rawPlane ?? chB.plane) : chB.plane
            labelB = chB.label
            sampledFromPartner = false
        } else {
            return
        }

        let roi: ImageJROI? = roiID.flatMap { id in managedROIs.first(where: { $0.id == id }) } ?? resolvedAnalysisROI
        let result: ColocalizationResult?
        if sampledFromPartner {
            result = ColocalizationEngine.analyze(
                planeA: planeA, labelA: chA.label,
                planeB: planeB, labelB: labelB,
                partnerTransform: activePartnerSamplingTransform,
                roi: roi,
                manualThresholdA: manualThresholdA,
                manualThresholdB: manualThresholdB
            )
        } else {
            result = ColocalizationEngine.analyze(
                planeA: planeA, labelA: chA.label,
                planeB: planeB, labelB: labelB,
                roi: roi,
                manualThresholdA: manualThresholdA,
                manualThresholdB: manualThresholdB
            )
        }
        guard let result else {
            lastColocalization = nil
            flashStatus(sampledFromPartner
                ? "Colocalization unavailable (no overlapping partner pixels under active transform)"
                : "Colocalization requires matching pixel dimensions")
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
        let sampledFromPartner: Bool
        if usePartnerB {
            guard let p = compareBundle, p.channels.indices.contains(channelB) else {
                lastColocalization = nil
                onComplete?(nil, false)
                return
            }
            let chB = p.channels[channelB]
            planeB = showRaw ? (chB.rawPlane ?? chB.plane) : chB.plane
            labelB = "Partner: \(chB.label)"
            sampledFromPartner = true
        } else if b.channels.indices.contains(channelB) {
            let chB = b.channels[channelB]
            planeB = showRaw ? (chB.rawPlane ?? chB.plane) : chB.plane
            labelB = chB.label
            sampledFromPartner = false
        } else {
            onComplete?(nil, false)
            return
        }

        let roi: ImageJROI? = roiID.flatMap { id in managedROIs.first(where: { $0.id == id }) } ?? resolvedAnalysisROI
        let labelA = chA.label
        let partnerTransform = activePartnerSamplingTransform
        let token = loadToken
        let pxGen = imagePixelGeneration
        let dimMismatch = !sampledFromPartner && (planeA.width != planeB.width || planeA.height != planeB.height)
        colocRequestToken += 1
        let reqToken = colocRequestToken

        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                if sampledFromPartner {
                    return ColocalizationEngine.analyze(
                        planeA: planeA, labelA: labelA,
                        planeB: planeB, labelB: labelB,
                        partnerTransform: partnerTransform,
                        roi: roi,
                        manualThresholdA: manualThresholdA,
                        manualThresholdB: manualThresholdB
                    )
                }
                return ColocalizationEngine.analyze(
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
                        : (sampledFromPartner
                            ? "Colocalization unavailable (no overlapping partner pixels under active transform)"
                            : "Colocalization unavailable for the selected region (insufficient pixels)"))
                }
                onComplete?(result, false)
            }
        }
    }

    // MARK: Live 9×9 Raw uint16 Pixel Matrix Inspector (with Pin/Freeze & Copy TSV!)

    func togglePixelMatrix() {
        showPixelMatrix.toggle()
        if !showPixelMatrix {
            pinnedPixelMatrixCoord = nil
            pinnedPixelMatrixIsPartner = false
            pinnedPixelMatrixIsRawWipe = false
        }
        flashStatus(showPixelMatrix ? "9×9 Raw Pixel Matrix Inspector on" : "Pixel Matrix Inspector off")
    }

    func togglePinPixelMatrix() {
        if pinnedPixelMatrixCoord != nil {
            pinnedPixelMatrixCoord = nil
            pinnedPixelMatrixIsPartner = false
            pinnedPixelMatrixIsRawWipe = false
        } else if hoveredCursorIsPartner,
                  let pPt = hoveredPartnerImagePoint,
                  let pb = compareBundle {
            let px = Int(pPt.x.rounded(.down))
            let py = Int(pPt.y.rounded(.down))
            if px >= 0, py >= 0, px < pb.width, py < pb.height {
                pinnedPixelMatrixIsPartner = true
                pinnedPixelMatrixIsRawWipe = false
                pinnedPixelMatrixCoord = PixelCoord(x: px, y: py)
            }
        } else if let c = cursor {
            let isRawWipe = hoveredCursorIsPartner && compareBundle == nil && compareSource == .rawSibling
            pinnedPixelMatrixIsPartner = false
            pinnedPixelMatrixIsRawWipe = isRawWipe
            pinnedPixelMatrixCoord = c
        } else if let b = bundle {
            pinnedPixelMatrixIsPartner = false
            pinnedPixelMatrixIsRawWipe = false
            pinnedPixelMatrixCoord = PixelCoord(x: b.width / 2, y: b.height / 2)
        }
    }

    func pixelMatrixAroundCursor(channelIndex: Int, radius: Int = 4) -> (center: PixelCoord, rows: [[UInt16?]])? {
        let isPinned = (pinnedPixelMatrixCoord != nil)
        let usePartner = isPinned
            ? (pinnedPixelMatrixIsPartner && compareBundle != nil)
            : (hoveredCursorIsPartner && hoveredPartnerImagePoint != nil && compareBundle != nil)
        if usePartner, let pb = compareBundle, !pb.channels.isEmpty {
            let safeIdx = pb.channels.indices.contains(channelIndex) ? channelIndex : 0
            let center: PixelCoord
            if let pinned = pinnedPixelMatrixCoord {
                guard pinned.x >= 0, pinned.y >= 0, pinned.x < pb.width, pinned.y < pb.height else { return nil }
                center = pinned
            } else if let pPt = hoveredPartnerImagePoint {
                let px = Int(pPt.x.rounded(.down))
                let py = Int(pPt.y.rounded(.down))
                guard px >= 0, py >= 0, px < pb.width, py < pb.height else { return nil }
                center = PixelCoord(x: px, y: py)
            } else {
                return nil
            }
            let ch = pb.channels[safeIdx]
            let plane = showRaw ? (ch.rawPlane ?? ch.plane) : ch.plane
            var rows: [[UInt16?]] = []
            for dy in -radius...radius {
                var row: [UInt16?] = []
                for dx in -radius...radius {
                    row.append(plane.sample(x: center.x + dx, y: center.y + dy))
                }
                rows.append(row)
            }
            return (center, rows)
        }
        guard let b = bundle, b.channels.indices.contains(channelIndex) else { return nil }
        guard let c = pinnedPixelMatrixCoord ?? cursor else { return nil }
        let ch = b.channels[channelIndex]
        let useRawWipe = isPinned
            ? pinnedPixelMatrixIsRawWipe
            : (hoveredCursorIsPartner && compareBundle == nil && compareSource == .rawSibling)
        let plane = (useRawWipe || showRaw) ? (ch.rawPlane ?? ch.plane) : ch.plane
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
        if isDepthColorProjectionActive {
            warnDepthColorQuantificationBlocked()
            return
        }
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
        let regionCtx = activeRegionContext
        let selectedROI: ImageJROI? = {
            if let ctx = regionCtx, ctx.isManagedROI, let rid = ctx.roiID {
                return managedROIs.first(where: { $0.id == rid })
            }
            return nil
        }()
        let roiRect: CGRect? = selectedROI == nil ? regionCtx?.rect : nil
        let label = regionCtx.map { "ROI: \($0.title)" } ?? "Full Image"
        let token = loadToken
        isComputingTimeSeries = true
        Task { [weak self] in
            let prof = await Task.detached(priority: .userInitiated) {
                TimeSeriesAnalyzer.computeLiveTrajectory(
                    bundle: b,
                    zIndex: z,
                    isMIP: mip,
                    roiRect: roiRect,
                    roi: selectedROI,
                    scopeLabel: label
                )
            }.value
            await MainActor.run {
                guard let self, self.loadToken == token else { return }
                self.isComputingTimeSeries = false
                if let prof {
                    self.timeSeriesProfile = prof
                    self.flashStatus("Computed \(prof.frameCount)-frame intensity trajectory (\(label))")
                } else {
                    self.flashStatus("No time-series points could be extracted for the current region")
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
            removedMaskLayerPaths: removedMaskLayerPaths.isEmpty ? nil : Array(removedMaskLayerPaths).sorted(),
            manualCalibrationXYUm: hasManualCalibrationOverride ? b.physicalSizeXUm : nil,
            manualCalibrationZUm: hasManualCalibrationOverride ? effectivePhysicalSizeZUm : nil,
            excludedSpotIDsByRunID: excludedSpotIDsByRunID.isEmpty ? nil : excludedSpotIDsByRunID.mapValues { Array($0).sorted() },
            manualAddedSpotsByRunID: manualAddedSpotsByRunID.isEmpty ? nil : manualAddedSpotsByRunID,
            channelCalibrations: b.channels.map(\.plane.metadata.intensityCalibration),
            calibrationExplicitlyCleared: (hasManualCalibrationOverride && b.physicalSizeXUm == nil),
            spotExclusionIDScheme: FieldglassProjectSession.currentSpotExclusionIDScheme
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
        let savedMaskEditGens = Dictionary(
            layersSnapshot.map { ($0.id, maskLayerEditGenerations[$0.id] ?? 0) },
            uniquingKeysWith: { _, latest in latest }
        )
        let planes32Snapshot = resolvedRawMaskPlanes32ByID()
        let partnerSnapshot = compareBundle
        let spotRunsSnapshot: [(run: SpotiflowRun, displayName: String, isVisible: Bool, colorARGB: UInt32)] = rawSpotiflowRuns.map { run in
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
                        for id in savedMaskIDs where (self.maskLayerEditGenerations[id] ?? 0) == (savedMaskEditGens[id] ?? 0) {
                            self.dirtyMaskLayerIDs.remove(id)
                        }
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
        confirmDiscardUnsavedWorkIfNeeded { [weak self] in
            self?.openProjectSession(from: url)
        }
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
                                flaggedCellIDs: Set(rec.flaggedCellIDs ?? []),
                                cellClasses: rec.cellClasses ?? [:],
                                predictedCellIDs: Set(rec.predictedCellIDs ?? []),
                                predictedCellConfidences: rec.predictedCellConfidences ?? [:]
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
                                    flaggedCellIDs: Set(rec.flaggedCellIDs ?? []),
                                    cellClasses: rec.cellClasses ?? [:],
                                    predictedCellIDs: Set(rec.predictedCellIDs ?? []),
                                    predictedCellConfidences: rec.predictedCellConfidences ?? [:],
                                    hasUnverifiedLegacyCellClasses: rec.hasUnverifiedLegacyCellClasses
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
                                    flaggedCellIDs: Set(rec.flaggedCellIDs ?? []),
                                    cellClasses: rec.cellClasses ?? [:],
                                    predictedCellIDs: Set(rec.predictedCellIDs ?? []),
                                    predictedCellConfidences: rec.predictedCellConfidences ?? [:],
                                    hasUnverifiedLegacyCellClasses: rec.hasUnverifiedLegacyCellClasses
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
                    let initialMaskLayerID = precomputedActiveMaskEffectivePlane?.layerID ?? restoredMasks.first?.id
                    let initialMaskPlane = precomputedActiveMaskEffectivePlane?.plane ?? restoredMasks.first?.effectivePlane()
                    let initialMaskPlane32: MaskPlane? = initialMaskLayerID.flatMap { lid in
                        guard let raw32 = restoredPlanes32ByID[lid],
                              let layer = restoredMasks.first(where: { $0.id == lid }) else { return nil }
                        return layer.excludedCellIDs.isEmpty ? raw32 : AppModel.effectiveMask32Plane(from: raw32, excludedCellIDs: layer.excludedCellIDs)
                    }
                    if let spotRecs = session.spotLayerRecords {
                        for rec in spotRecs {
                            if Task.isCancelled { throw CancellationError() }
                            guard let rel = rec.relativePath, !rel.isEmpty else {
                                let msg = "Missing spot layer path for “\(rec.name)”."
                                if !warnings.contains(msg) { warnings.append(msg) }
                                continue
                            }
                            let csvURL = url.appendingPathComponent(rel)
                            guard FileManager.default.fileExists(atPath: csvURL.path) else {
                                let msg = "Missing spot layer “\(rec.name)” (\(csvURL.lastPathComponent))."
                                if !warnings.contains(msg) { warnings.append(msg) }
                                continue
                            }
                            // Project package `spots/*.csv` exports already store coordinates in active overview
                            // pixel space (written by `SpotiflowReader.exportFilteredCSV`), so keep 1.0 scale here.
                            guard let ds = SpotiflowReader.load(
                                csvURLs: [csvURL],
                                channels: [],
                                maskPlane: initialMaskPlane,
                                maskPlane32: initialMaskPlane32,
                                width: max(1, initialMaskPlane32?.width ?? initialMaskPlane?.width ?? 1_000_000),
                                height: max(1, initialMaskPlane32?.height ?? initialMaskPlane?.height ?? 1_000_000),
                                overviewScaleX: 1.0,
                                overviewScaleY: 1.0
                            ) else {
                                let msg = "Corrupt or unreadable spot layer “\(rec.name)” (\(csvURL.lastPathComponent))."
                                if !warnings.contains(msg) { warnings.append(msg) }
                                continue
                            }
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
                    let missingPrimaryURLs = loadedPkg.primaryURLs
                        .filter { !FileManager.default.fileExists(atPath: $0.path) }
                    if !missingPrimaryURLs.isEmpty {
                        let names = missingPrimaryURLs.prefix(3).map(\.lastPathComponent).joined(separator: ", ")
                        let extra = missingPrimaryURLs.count > 3 ? " (+\(missingPrimaryURLs.count - 3) more)" : ""
                        let msg = "Missing \(missingPrimaryURLs.count) primary channel file\(missingPrimaryURLs.count == 1 ? "" : "s"): \(names)\(extra)."
                        if !warnings.contains(msg) { warnings.append(msg) }
                    }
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
                    let warnSuffix: String = {
                        guard !payload.warnings.isEmpty else { return "" }
                        if payload.warnings.count == 1 {
                            return " · ⚠ \(payload.warnings[0])"
                        }
                        return " · ⚠ \(payload.warnings.count) warnings (\(payload.warnings[0]))"
                    }()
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
