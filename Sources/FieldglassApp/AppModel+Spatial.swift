import AppKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers
import FieldglassCore

// MARK: - Spatial Companion Workbench Types

enum SpatialWorkbenchTab: String, CaseIterable, Identifiable, Equatable, Hashable, Sendable {
    case registration = "Registration & Error"
    case segmentation = "Masks & Transcripts"
    case adjudication = "Priority & Adjudicate"

    var id: String { rawValue }

    var systemImage: String {
        switch self {
        case .registration: return "viewfinder.rectangular"
        case .segmentation: return "square.on.square.dashed"
        case .adjudication: return "list.number"
        }
    }
}

enum SpatialPointColorMode: Int, CaseIterable, Identifiable, Equatable, Hashable, Sendable {
    case gene = 0
    case stabilityTraffic = 1
    case reassignment = 2
    case stabilityViridis = 3

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .gene: return "Gene"
        case .stabilityTraffic: return "Stability"
        case .reassignment: return "Reassigned"
        case .stabilityViridis: return "Viridis S_mc"
        }
    }

    var gpuCode: UInt32 { UInt32(rawValue) }
}

enum StageListExportFormat: String, CaseIterable, Sendable {
    case csv
    case json
}

/// Independent display controls for each channel of a registered multi-channel partner image
/// (e.g. 4-channel confocal 405 DAPI / 488 γH2AX / 561 PML / 637 ALT-FISH overlaid on Xenium).
struct PartnerChannelState: Identifiable, Sendable, Equatable {
    let id: Int
    var label: String
    var wavelengthNm: Int?
    var blackPoint: UInt16
    var whitePoint: UInt16
    var gamma: Float
    var tint: ChannelTint
    var lut: ChannelLUT
    var opacity: Float
    var isVisible: Bool
    var customLUTName: String? = nil
    var customLUTPath: String? = nil
}

// MARK: - AppModel Spatial Companion Extension

extension AppModel {
    /// True only when an explicit partner image (`⌘D`) or `.fgspatial` companion bundle is active.
    /// Single-image darkroom stays completely uncluttered when this is false!
    var hasSpatialCompanionContext: Bool {
        spatialBundle != nil || compareSource == .externalPartner
    }

    var canShowDualMask: Bool {
        spatialMaskA != nil && spatialMaskB != nil && !splitGrid
    }

    var canShowErrorHeatmap: Bool {
        spatialBundle?.errorMap != nil && !splitGrid
    }

    var canShowSpatialPoints: Bool {
        (spatialBundle?.points?.pointCount ?? 0) > 0 && !splitGrid
    }

    var activeSelectedCellID32: UInt32 {
        selectedCellID32 ?? selectedCellID.map(UInt32.init) ?? 0
    }

    var showSpatialWorkbench: Bool {
        get { openWorkbenchWindows.contains(.spatialCompanion) }
        set {
            if newValue {
                presentSheet(.spatialCompanion(activeSpatialTab))
            } else {
                closeSubwindow(.spatialCompanion)
            }
        }
    }

    func resetSpatialState() {
        spatialLoadToken += 1
        spatialMaskAToken += 1
        spatialMaskBToken += 1
        spatialBundle = nil
        spatialGeneration += 1
        showSpatialPoints = false
        spatialPointColorMode = .gene
        spatialPointRadiusPx = 3.2
        spatialPointOpacity = 0.88
        spatialMinQV = 0.0
        spatialMinStability = 0.0
        spatialMaxStability = 1.0
        spatialOnlyReassigned = false
        spatialOnlyZConflict = false
        spatialHiddenGeneIDs = []
        spatialGeneFilterGeneration += 1
        showDualMaskOverlay = false
        spatialMaskA = nil
        spatialMaskB = nil
        spatialMaskAId = nil
        spatialMaskBId = nil
        spatialMaskGeneration += 1
        showRegistrationErrorHeatmap = false
        registrationErrorOpacity = 0.48
        registrationErrorMaxUm = 2.0
        arbitraryPartnerURL = nil
        arbitraryPartnerLabel = nil
        selectedPriorityROIID = nil
        selectedSpatialCellForensics = nil
        withImplicitUndoSuppressed {
            partnerNudge = .identity
        }
        bigWarpLandmarks = []
        isPlacingLandmark = false
        showBigWarpLandmarks = false
        pendingFixedPoint = nil
        partnerChannelStates = []
        partnerOverlayOpacity = 0.85
        lastAffineFit = nil
        isRefittingRegistration = false
        lastRefitStatus = nil
        showPartnerBlink = false
    }

    // MARK: - Arbitrary 2-File Compare (File › Compare Partner Image… ⌘D)

    func presentComparePartnerPanel() {
        guard bundle != nil else {
            flashStatus("Open a primary image first before comparing a partner image")
            return
        }
        let panel = NSOpenPanel()
        panel.title = "Compare Partner Image"
        panel.message = "Choose any same-dimension TIFF, OME-TIFF, or Imaris .ims partner image for Wipe / Residual / Anaglyph compare"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [UTType.tiff, UTType(filenameExtension: "ims")].compactMap { $0 }
        if let dir = bundle?.sourceDirectory { panel.directoryURL = dir }
        if panel.runModal() == .OK, let url = panel.url {
            loadExternalPartnerImage(url: url, defaultMode: .anaglyph)
        }
    }

    /// Loads any arbitrary second image file (no DIPS conventions required) for GPU Wipe / Residual / Anaglyph compare.
    func loadExternalPartnerImage(url: URL, label: String? = nil, defaultMode: StageCompareMode = .wipe) {
        guard let primary = bundle else {
            errorMessage = "Open a primary image before loading a partner image."
            return
        }
        if splitGrid { toggleSplitGrid() }
        stopCine()
        compareToken += 1
        let token = compareToken
        isCompareLoading = true
        let targetW = primary.width
        let targetH = primary.height
        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) { () -> Result<ChannelBundle, any Error> in
                Result { try SpatialCompanionLoader.loadPartnerChannels(at: url, manifest: nil) }
            }.value
            guard let self, token == self.compareToken else { return }
            self.isCompareLoading = false
            switch result {
            case .success(let loaded):
                guard loaded.width == targetW && loaded.height == targetH else {
                    self.errorMessage = "Partner image “\(url.lastPathComponent)” is \(loaded.width)×\(loaded.height), expected \(targetW)×\(targetH)."
                    self.requestRedraw()
                    return
                }
                self.compareBundle = loaded
                self.compareSource = .externalPartner
                self.arbitraryPartnerURL = url
                self.arbitraryPartnerLabel = label ?? DIPSInspector.tiffStem(of: url)
                self.showPartnerBlink = false
                self.preSoloPartnerVisibility = nil
                self.withImplicitUndoSuppressed {
                    self.partnerNudge = .identity
                }
                self.initPartnerChannelStates(from: loaded, manifest: self.spatialBundle?.manifest)
                self.compareMode = defaultMode
                if self.isSimpleMode {
                    self.setWorkspaceMode(.advanced, userInitiated: false)
                }
                self.compareGeneration += 1
                if !self.managedROIs.isEmpty { self.measureManagedROIs() }
                self.bumpDisplayRevision()
                self.flashStatus("Comparing with \(self.arbitraryPartnerLabel ?? url.lastPathComponent) (\(loaded.channels.count) ch)")
                self.requestRedraw()
            case .failure(let error):
                self.errorMessage = "Failed to load partner image: \(error.localizedDescription)"
                self.requestRedraw()
            }
        }
    }

    func clearExternalPartnerCompare() {
        compareToken += 1
        compareMode = .off
        compareBundle = nil
        compareSource = nil
        arbitraryPartnerURL = nil
        arbitraryPartnerLabel = nil
        partnerChannelStates = []
        withImplicitUndoSuppressed {
            partnerNudge = .identity
        }
        showPartnerBlink = false
        isCompareLoading = false
        compareGeneration += 1
        if !managedROIs.isEmpty { measureManagedROIs() }
        bumpDisplayRevision()
        requestRedraw()
    }

    // MARK: - Open fieldglass-spatial/v1 Bundle (*.fgspatial)

    func presentOpenSpatialBundlePanel() {
        let panel = NSOpenPanel()
        panel.title = "Open Spatial Companion Bundle (.fgspatial)"
        panel.message = "Choose a .fgspatial companion bundle folder exported by dips-spatial"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            openSpatialBundle(at: url, autoOpenWorkbench: false)
        }
    }

    /// Loads a `.fgspatial` companion bundle with zero-copy `mmap` points, dual `UInt32` masks,
    /// float32 registration error map, priority ROIs, and optional primary + partner microscopy images.
    /// Defaults to darkroom-first open (`autoOpenWorkbench = false`, Split-Wipe active when partner exists,
    /// RNA transcript cloud off at overview zoom so the fluorescence canvas stays crisp and uncluttered).
    func openSpatialBundle(at bundleURL: URL, autoOpenWorkbench: Bool = false, isFolderStep: Bool = false) {
        beginSpatialBundleLoading(title: bundleURL.lastPathComponent, preserveFolderStep: isFolderStep)
        spatialLoadToken += 1
        let token = spatialLoadToken

        struct LoadedSpatialPayload: Sendable {
            let spatial: SpatialBundle
            let primary: ChannelBundle
            let partner: ChannelBundle?
            let partnerWarning: String?
        }

        loadTask = Task { [weak self] in
            let workTask = Task.detached(priority: .userInitiated) { () -> Result<LoadedSpatialPayload, any Error> in
                if Task.isCancelled { return .failure(CancellationError()) }
                return Result {
                    let spatial = try SpatialCompanionLoader.loadBundle(at: bundleURL)
                    if Task.isCancelled { throw CancellationError() }
                    var primary: ChannelBundle
                    if let pURL = spatial.primaryImageURL, FileManager.default.fileExists(atPath: pURL.path) {
                        primary = try SpatialCompanionLoader.loadPrimaryChannels(at: pURL, manifest: spatial.manifest)
                    } else {
                        primary = Self.makeSyntheticCanvasBundle(for: spatial)
                    }
                    if let stitchURL = spatial.stitchingMetadataURL,
                       FileManager.default.fileExists(atPath: stitchURL.path),
                       let stitchOv = DIPSPipeline.readStitchOverlay(
                           fromMetadataURL: stitchURL,
                           imageWidth: primary.width,
                           imageHeight: primary.height,
                           includePreStitchSources: false
                       ) {
                        primary = ChannelBundle(
                            title: primary.title,
                            sourceDirectory: primary.sourceDirectory,
                            width: primary.width,
                            height: primary.height,
                            channels: primary.channels,
                            isStandardRGB: primary.isStandardRGB,
                            physicalSizeXUm: primary.physicalSizeXUm,
                            physicalSizeYUm: primary.physicalSizeYUm,
                            fileFormat: primary.fileFormat,
                            isLabelMask: primary.isLabelMask,
                            maskURL: primary.maskURL,
                            maskPlane: primary.maskPlane,
                            maskCellCount: primary.maskCellCount,
                            stackDimensions: primary.stackDimensions,
                            sourceURLs: primary.sourceURLs,
                            dipsStages: primary.dipsStages,
                            dipsInfo: primary.dipsInfo,
                            dipsOverview: primary.dipsOverview,
                            stitchOverlay: stitchOv,
                            cellTable: primary.cellTable,
                            spotiflow: primary.spotiflow,
                            spotiflowRuns: primary.spotiflowRuns,
                            overviewDownsampleFactor: primary.overviewDownsampleFactor,
                            originalWidth: primary.originalWidth,
                            originalHeight: primary.originalHeight
                        )
                    }
                    if Task.isCancelled { throw CancellationError() }
                    var partner: ChannelBundle?
                    var partnerWarning: String?
                    if let qURL = spatial.partnerImageURL {
                        if FileManager.default.fileExists(atPath: qURL.path) {
                            do {
                                let loadedPartner = try SpatialCompanionLoader.loadPartnerChannels(at: qURL, manifest: spatial.manifest)
                                if loadedPartner.width == primary.width && loadedPartner.height == primary.height {
                                    partner = loadedPartner
                                } else {
                                    partnerWarning = "Partner image “\(qURL.lastPathComponent)” is \(loadedPartner.width)×\(loadedPartner.height), expected \(primary.width)×\(primary.height) — skipped partner overlay"
                                }
                            } catch {
                                partnerWarning = "Could not decode partner image “\(qURL.lastPathComponent)”: \(error.localizedDescription)"
                            }
                        } else {
                            partnerWarning = "Partner image “\(qURL.lastPathComponent)” is missing from the .fgspatial bundle"
                        }
                    }
                    return LoadedSpatialPayload(spatial: spatial, primary: primary, partner: partner, partnerWarning: partnerWarning)
                }
            }
            let result = await withTaskCancellationHandler {
                await workTask.value
            } onCancel: {
                workTask.cancel()
            }

            guard !Task.isCancelled, let self, token == self.spatialLoadToken else { return }
            switch result {
            case .failure(let error):
                if error is CancellationError { return }
                self.failSpatialBundleLoading("Could not open spatial bundle: \(error.localizedDescription)")
            case .success(let payload):
                self.previousFolderIndexBeforeStep = nil
                let savedProjectRestore = self.pendingProjectRestore
                self.pendingProjectRestore = nil
                self.installSpatialPrimaryBundle(payload.primary, windowTitle: payload.spatial.manifest.studyName)
                if self.pendingOpenWithSeams {
                    if payload.primary.stitchOverlay != nil {
                        self.showStitchSeams = true
                    }
                    self.pendingOpenWithSeams = false
                }
                self.spatialBundle = payload.spatial
                self.spatialMaskA = payload.spatial.maskA
                self.spatialMaskB = payload.spatial.maskB
                self.spatialMaskAId = payload.spatial.maskAId
                self.spatialMaskBId = payload.spatial.maskBId
                // Darkroom-first clean open: if a registered partner image exists, open unobstructed into Split-Wipe
                // (masks & 280k RNA stay 1-click away in the top ribbon / sidebar so nuclei shine immediately!).
                self.showDualMaskOverlay = (payload.partner == nil && payload.spatial.maskA != nil && payload.spatial.maskB != nil)
                self.showSpatialPoints = false
                self.spatialHiddenGeneIDs = []
                if let em = payload.spatial.errorMap {
                    self.registrationErrorMaxUm = max(0.5, min(25.0, em.p95ErrorUm > 0.05 ? em.p95ErrorUm * 1.25 : 2.0))
                }
                if let partner = payload.partner {
                    self.compareBundle = partner
                    self.compareSource = .externalPartner
                    self.arbitraryPartnerURL = payload.spatial.partnerImageURL
                    self.arbitraryPartnerLabel = payload.spatial.manifest.partnerLabel ?? partner.title
                    self.initPartnerChannelStates(from: partner, manifest: payload.spatial.manifest)
                    if payload.primary.channels.count >= 2 && partner.channels.count >= 2 {
                        // Automatically separate all Primary + Partner colors so 4+4 multiplex stacks have zero collisions!
                        self.assignSmartCrossModalityColors(silent: true)
                    }
                    self.showPartnerBlink = false
                    self.preSoloPartnerVisibility = nil
                    self.splitGridScope = .both
                    // Open directly into Split-Wipe with independent partner contrast windowing.
                    self.compareMode = .wipe
                    self.compareGeneration += 1
                }
                withImplicitUndoSuppressed {
                    self.partnerNudge = payload.spatial.registration?.manualNudge ?? .identity
                }
                self.bigWarpLandmarks = payload.spatial.bigWarpLandmarks
                self.isPlacingLandmark = false
                self.showBigWarpLandmarks = false
                self.pendingFixedPoint = nil
                self.lastRefitStatus = nil
                self.recomputeLandmarkAffineFit()
                self.recordRecentOpen(urls: [bundleURL], bundle: payload.primary)
                self.spatialGeneration += 1
                self.spatialMaskGeneration += 1
                self.spatialGeneFilterGeneration += 1
                self.resolveWorkspaceModeIfAuto()
                if let pr = savedProjectRestore {
                    self.applyProjectRestore(pr, isSpatialBundle: true)
                } else {
                    self.applyPendingSchemeActions()
                    self.requestRedraw()
                    if let warning = payload.partnerWarning {
                        self.flashStatus(warning)
                    } else {
                        let ptCount = payload.spatial.points?.pointCount ?? 0
                        self.flashStatus("Loaded \(payload.spatial.manifest.studyName) · \(Fmt.grouped(ptCount)) transcripts · \(payload.spatial.maskDescriptors.count) masks")
                    }
                }
                if autoOpenWorkbench {
                    self.openSpatialWorkbench(tab: .registration)
                }
            }
        }
    }

    private nonisolated static func makeSyntheticCanvasBundle(for spatial: SpatialBundle) -> ChannelBundle {
        let w = max(1, spatial.manifest.widthPx)
        let h = max(1, spatial.manifest.heightPx)
        let pixels = [UInt16](repeating: 0, count: w * h)
        let meta = TIFFMetadata(
            width: w, height: h, bitsPerSample: 16, samplesPerPixel: 1,
            compression: 1, photometricInterpretation: 1, isBigEndian: false,
            ifdOffset: UInt64(0), imageDescription: nil,
            physicalSizeXUm: spatial.manifest.pixelSizeUm,
            physicalSizeYUm: spatial.manifest.pixelSizeUm,
            fileFormat: "FGSPATIAL"
        )
        let plane = TIFFPlane(url: spatial.bundleURL, metadata: meta, pixels: pixels)
        let stats = HistogramMath.computeStats(pixels: pixels)
        let ch = LoadedChannel(
            index: 0,
            label: spatial.manifest.primaryLabel ?? "Canvas",
            wavelengthNm: 405,
            plane: plane,
            stats: stats,
            rawSiblingURL: nil,
            rawPlane: nil,
            display: ChannelDisplaySettings(blackPoint: 0, whitePoint: 65535, gamma: 1.0, tint: .gray, lut: .grayscale, isVisible: true)
        )
        return ChannelBundle(
            title: spatial.manifest.studyName,
            sourceDirectory: spatial.bundleURL,
            width: w,
            height: h,
            channels: [ch],
            physicalSizeXUm: spatial.manifest.pixelSizeUm,
            physicalSizeYUm: spatial.manifest.pixelSizeUm,
            fileFormat: "FGSPATIAL",
            sourceURLs: [spatial.bundleURL]
        )
    }

    // MARK: - Spatial Mask Selection & Overlay Toggles

    func selectSpatialMaskA(id: String?) {
        guard let sb = spatialBundle else { return }
        guard id != spatialMaskAId else { return }
        spatialMaskAId = id
        spatialMaskAToken += 1
        guard let id, let desc = sb.maskDescriptors.first(where: { $0.id == id }) else {
            let oldURL = spatialMaskA?.url.standardizedFileURL
            let staleIDs = Set(
                maskLayers
                    .filter { layer in
                        (layer.name == "Spatial Mask A" && (layer.source == .spatial || layer.source == .dips))
                            || (oldURL != nil && layer.url?.standardizedFileURL == oldURL)
                    }
                    .map(\.id)
            )
            let removedActive = activeMaskLayerID.map { staleIDs.contains($0) } ?? false
            let removedBundleSource = bundleMaskSourceLayerID.map { staleIDs.contains($0) } ?? false
            if !staleIDs.isEmpty {
                maskLayers.removeAll { staleIDs.contains($0.id) }
                for lid in staleIDs {
                    maskPlanes32ByID.removeValue(forKey: lid)
                    effectiveMask32Cache.removeValue(forKey: lid)
                    dirtyMaskLayerIDs.remove(lid)
                    customColoredMaskLayerIDs.remove(lid)
                }
            }
            if let oldURL {
                for (layerID, plane32) in maskPlanes32ByID where plane32.url.standardizedFileURL == oldURL {
                    maskPlanes32ByID.removeValue(forKey: layerID)
                    effectiveMask32Cache.removeValue(forKey: layerID)
                }
            }
            effectiveMask32Cache.removeAll()
            lastMaskStats = nil
            lastMaskStatsFingerprint = nil
            spatialMaskA = nil
            showDualMaskOverlay = false
            if removedActive || removedBundleSource || (maskLayers.isEmpty && bundle?.maskPlane != nil) {
                if let next = maskLayers.first(where: \.isVisible) ?? maskLayers.first {
                    selectMaskLayer(next.id)
                } else {
                    activeMaskLayerID = nil
                    clearMaskPlane()
                }
            } else {
                setSelectedCell(id32: nil)
                rebindSpotCellIDsToActiveMask()
            }
            spatialMaskGeneration += 1
            bumpMaskLayerVersion()
            requestRedraw()
            return
        }
        loadSpatialMask(descriptor: desc, bundleURL: sb.bundleURL, fallbackW: sb.manifest.widthPx, fallbackH: sb.manifest.heightPx, isA: true)
    }

    func selectSpatialMaskB(id: String?) {
        guard let sb = spatialBundle else { return }
        guard id != spatialMaskBId else { return }
        spatialMaskBId = id
        spatialMaskBToken += 1
        guard let id, let desc = sb.maskDescriptors.first(where: { $0.id == id }) else {
            if let oldURL = spatialMaskB?.url.standardizedFileURL {
                for (layerID, plane32) in maskPlanes32ByID where plane32.url.standardizedFileURL == oldURL {
                    maskPlanes32ByID.removeValue(forKey: layerID)
                    effectiveMask32Cache.removeValue(forKey: layerID)
                }
            }
            spatialMaskB = nil
            showDualMaskOverlay = false
            spatialMaskGeneration += 1
            bumpMaskLayerVersion()
            requestRedraw()
            return
        }
        loadSpatialMask(descriptor: desc, bundleURL: sb.bundleURL, fallbackW: sb.manifest.widthPx, fallbackH: sb.manifest.heightPx, isA: false)
    }

    private func loadSpatialMask(descriptor: SpatialMaskDescriptor, bundleURL: URL, fallbackW: Int, fallbackH: Int, isA: Bool) {
        let token: Int
        if isA {
            spatialMaskAToken += 1
            token = spatialMaskAToken
        } else {
            spatialMaskBToken += 1
            token = spatialMaskBToken
        }
        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                Result { try SpatialCompanionLoader.loadMask(descriptor, bundleURL: bundleURL, fallbackWidth: fallbackW, fallbackHeight: fallbackH) }
            }.value
            guard let self else { return }
            let isCurrent = isA ? (token == self.spatialMaskAToken) : (token == self.spatialMaskBToken)
            guard isCurrent else { return }
            switch result {
            case .success(let mask):
                if isA {
                    self.spatialMaskA = mask
                    self.lastMaskStats = nil
                    self.lastMaskStatsFingerprint = nil
                    if let idx = self.maskLayers.firstIndex(where: { $0.name == "Spatial Mask A" && ($0.source == .spatial || $0.source == .dips) }) {
                        let layerID = self.maskLayers[idx].id
                        let plane16 = mask.toUInt16TIFFPlane()
                        self.maskLayers[idx].url = mask.url
                        self.maskLayers[idx].plane = plane16
                        self.maskLayers[idx].objectCount = mask.uniqueCellCount
                        self.maskLayers[idx].excludedCellIDs = []
                        self.maskLayers[idx].flaggedCellIDs = []
                        self.dirtyMaskLayerIDs.remove(layerID)
                        self.maskPlanes32ByID[layerID] = mask
                        self.effectiveMask32Cache.removeValue(forKey: layerID)
                        if self.activeMaskLayerID == layerID {
                            self.attachMaskPlane(
                                plane16,
                                url: mask.url,
                                cellCount: mask.uniqueCellCount,
                                sourceLayerID: layerID,
                                forceShowMasks: self.showMasks
                            )
                            self.rebindSpotCellIDsToActiveMask()
                            if self.showMaskManager { self.extractActiveMaskStats() }
                        }
                    } else {
                        self.effectiveMask32Cache.removeAll()
                    }
                    self.setSelectedCell(id32: nil)
                } else {
                    self.spatialMaskB = mask
                    if self.spatialMaskA != nil { self.showDualMaskOverlay = true }
                }
                self.spatialMaskGeneration += 1
                self.bumpMaskLayerVersion()
                self.requestRedraw()
            case .failure(let error):
                self.errorMessage = "Could not load mask “\(descriptor.label)”: \(error.localizedDescription)"
            }
        }
    }

    func toggleDualMaskOverlay() {
        guard canShowDualMask else {
            flashStatus("Dual-Mask overlay needs both Mask A and Mask B loaded")
            return
        }
        showDualMaskOverlay.toggle()
        requestRedraw()
    }

    func toggleRegistrationErrorHeatmap() {
        guard canShowErrorHeatmap else {
            flashStatus("No registration error heatmap available for this dataset")
            return
        }
        showRegistrationErrorHeatmap.toggle()
        requestRedraw()
    }

    func toggleSpatialPoints() {
        guard canShowSpatialPoints else {
            flashStatus("No spatial transcript point cloud loaded")
            return
        }
        showSpatialPoints.toggle()
        requestRedraw()
    }

    func toggleSpatialGene(id: UInt16) {
        if spatialHiddenGeneIDs.contains(id) {
            spatialHiddenGeneIDs.remove(id)
        } else {
            spatialHiddenGeneIDs.insert(id)
        }
        spatialGeneFilterGeneration += 1
        requestRedraw()
    }

    func setAllSpatialGenesVisible(_ visible: Bool) {
        guard let sb = spatialBundle else { return }
        if visible {
            spatialHiddenGeneIDs.removeAll()
        } else {
            spatialHiddenGeneIDs = Set(sb.genes.map(\.id))
        }
        spatialGeneFilterGeneration += 1
        requestRedraw()
    }

    func openSpatialWorkbench(tab: SpatialWorkbenchTab? = nil) {
        if let tab { activeSpatialTab = tab }
        presentSheet(.spatialCompanion(activeSpatialTab))
    }

    func clearSpatialCellSelection() {
        setSelectedCell(id32: nil)
    }

    func inspectSpatialCell(at coord: PixelCoord) {
        guard let sb = spatialBundle, let b = bundle else {
            clearSpatialCellSelection()
            return
        }
        let cellA = spatialMaskA?.label(x: coord.x, y: coord.y) ?? 0
        let cellB = spatialMaskB?.label(x: coord.x, y: coord.y) ?? 0
        guard cellA > 0 || cellB > 0 else {
            clearSpatialCellSelection()
            return
        }
        let primaryID = cellA > 0 ? cellA : cellB
        selectCell32(id: primaryID)
        let labelA = sb.maskDescriptors.first(where: { $0.id == spatialMaskAId })?.label ?? "Mask A"
        let labelB = sb.maskDescriptors.first(where: { $0.id == spatialMaskBId })?.label ?? "Mask B"
        selectedSpatialCellForensics = SpatialCellForensics.analyze(
            cellA: cellA,
            cellB: cellB,
            at: coord,
            spatial: sb,
            maskALabel: labelA,
            maskBLabel: labelB,
            imageWidth: b.width,
            imageHeight: b.height
        )
    }

    // MARK: - Priority ROIs, Fly-To & Adjudications

    func flyToPriorityROI(_ roi: SpatialPriorityROI) {
        if splitGrid { toggleSplitGrid() }
        clearSpatialCellSelection()
        let r = roi.rectPx
        selectedPriorityROIID = roi.id
        if r.width >= Self.minROISizePx, r.height >= Self.minROISizePx {
            spotROIRect = CGRect(x: r.x, y: r.y, width: r.width, height: r.height)
        }
        let targetScale: Double
        if r.width > 1, r.height > 1, viewportPixelSize.width > 100, viewportPixelSize.height > 100 {
            let sx = (Double(viewportPixelSize.width) * 0.55) / r.width
            let sy = (Double(viewportPixelSize.height) * 0.55) / r.height
            targetScale = min(max(min(sx, sy), 0.25), 8.0)
        } else {
            targetScale = 2.0
        }
        focus(onImage: CGPoint(x: r.x + r.width * 0.5, y: r.y + r.height * 0.5), atScale: targetScale)
        flashStatus("ROI #\(roi.rank) (\(roi.id)) · U = \(String(format: "%.3f", roi.uScore))")
    }

    func flyToSpatialPoint(x: Double, y: Double, cellID: UInt32? = nil, scale targetScale: Double = 3.0) {
        if splitGrid { toggleSplitGrid() }
        if let cellID {
            selectCell32(id: cellID)
            if let sb = spatialBundle, let b = bundle, cellID > 0 {
                let cx = min(max(0, Int(x.rounded())), max(0, b.width - 1))
                let cy = min(max(0, Int(y.rounded())), max(0, b.height - 1))
                let coord = PixelCoord(x: cx, y: cy)
                let cellA = spatialMaskA?.label(x: coord.x, y: coord.y) ?? 0
                let cellB = spatialMaskB?.label(x: coord.x, y: coord.y) ?? 0
                if cellA > 0 || cellB > 0 {
                    inspectSpatialCell(at: coord)
                } else {
                    let labelA = sb.maskDescriptors.first(where: { $0.id == spatialMaskAId })?.label ?? "Mask A"
                    let labelB = sb.maskDescriptors.first(where: { $0.id == spatialMaskBId })?.label ?? "Mask B"
                    selectedSpatialCellForensics = SpatialCellForensics.analyze(
                        cellA: cellID,
                        cellB: 0,
                        at: coord,
                        spatial: sb,
                        maskALabel: labelA,
                        maskBLabel: labelB,
                        imageWidth: b.width,
                        imageHeight: b.height
                    )
                }
            }
        }
        focus(onImage: CGPoint(x: x, y: y), atScale: targetScale)
    }

    func recordSpatialAdjudication(
        roiID: String?,
        cellIdA: UInt32? = nil,
        cellIdB: UInt32? = nil,
        xPx: Double? = nil,
        yPx: Double? = nil,
        verdict: SpatialAdjudicationVerdict,
        note: String? = nil
    ) {
        guard var sb = spatialBundle else { return }
        let cleanedNote = note?.trimmingCharacters(in: .whitespacesAndNewlines)
        let record = SpatialAdjudicationRecord(
            roiId: roiID,
            cellIdA: cellIdA.flatMap { $0 > 0 ? $0 : nil },
            cellIdB: cellIdB.flatMap { $0 > 0 ? $0 : nil },
            xPx: xPx,
            yPx: yPx,
            verdict: verdict,
            note: (cleanedNote?.isEmpty == false) ? cleanedNote : nil
        )
        do {
            try SpatialCompanionLoader.appendAdjudication(record, to: sb.adjudicationsURL)
            sb.adjudications.append(record)
            spatialBundle = sb
            flashStatus("Recorded verdict: \(verdict.label)\(roiID.map { " (\($0))" } ?? "")")
        } catch {
            errorMessage = "Could not save adjudication: \(error.localizedDescription)"
        }
    }

    func latestAdjudication(forROI roiID: String) -> SpatialAdjudicationRecord? {
        spatialBundle?.adjudications.last { $0.roiId == roiID }
    }

    func presentExportStageListPanel(format: StageListExportFormat) {
        guard let sb = spatialBundle else { return }
        let panel = NSSavePanel()
        panel.title = "Export Microscope Stage List (\(format.rawValue.uppercased()))"
        panel.nameFieldStringValue = "\(sb.manifest.studyName)_stage_list.\(format.rawValue)"
        panel.allowedContentTypes = format == .csv ? [.commaSeparatedText] : [.json]
        guard panel.runModal() == .OK, let destURL = panel.url else { return }
        do {
            switch format {
            case .csv:
                let csv = SpatialCompanionLoader.exportStageListCSV(
                    rois: sb.priorityROIs,
                    adjudications: sb.adjudications,
                    pixelSizeUm: sb.manifest.pixelSizeUm
                )
                try csv.write(to: destURL, atomically: true, encoding: .utf8)
            case .json:
                let data = try SpatialCompanionLoader.exportStageListJSON(
                    rois: sb.priorityROIs,
                    adjudications: sb.adjudications,
                    studyName: sb.manifest.studyName,
                    pixelSizeUm: sb.manifest.pixelSizeUm
                )
                try data.write(to: destURL, options: .atomic)
            }
            flashStatus("Exported stage list to \(destURL.lastPathComponent)")
        } catch {
            errorMessage = "Stage list export failed: \(error.localizedDescription)"
        }
    }

    // MARK: - Live Cursor Provenance, 32-bit Cell Labels & Registration Error

    func pixelProvenance(at p: PixelCoord) -> DIPSPixelProvenance? {
        bundle?.stitchOverlay?.reconstructPixelProvenance(x: Double(p.x), y: Double(p.y))
    }

    func labelIDs32(at p: PixelCoord) -> (a: UInt32?, b: UInt32?) {
        if spatialMaskA != nil || spatialMaskB != nil {
            let la = spatialMaskA?.label(x: p.x, y: p.y)
            let lb = spatialMaskB?.label(x: p.x, y: p.y)
            return ((la ?? 0) > 0 ? la : nil, (lb ?? 0) > 0 ? lb : nil)
        }
        if let legacy = labelID(at: p), legacy > 0 {
            return (UInt32(legacy), nil)
        }
        return (nil, nil)
    }

    func registrationErrorUm(at p: PixelCoord) -> Float? {
        guard let b = bundle, let em = spatialBundle?.errorMap else { return nil }
        return em.errorUm(atImageX: Double(p.x), y: Double(p.y), imageWidth: b.width, imageHeight: b.height)
    }

    // MARK: - Live GPU Registration Nudge, Multi-Channel Partner Controls & BigWarp Landmarks

    /// Computes the 3×3 inverse-nudge matrix rows (`fixed_xy -> partner_src_xy`) for 60 fps Metal GPU compositing.
    func partnerNudgeMatrix3x3() -> (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>) {
        guard compareSource == .externalPartner, let b = bundle else {
            return (
                SIMD4<Float>(1, 0, 0, 0),
                SIMD4<Float>(0, 1, 0, 0),
                SIMD4<Float>(0, 0, 1, 0)
            )
        }
        return partnerNudge.inverseMatrixRows(imageWidth: Double(b.width), imageHeight: Double(b.height))
    }

    func nudgePartnerAlignment(_ mutate: (inout SpatialManualNudge) -> Void) {
        var next = partnerNudge
        mutate(&next)
        guard next != partnerNudge else { return }
        recordCoalescedUndo("Adjust Partner Alignment", window: 0.6)
        withImplicitUndoSuppressed {
            partnerNudge = next
        }
        requestRedraw()
    }

    func resetPartnerNudge() {
        guard !partnerNudge.isIdentity else { return }
        recordUndo("Reset Partner Alignment")
        withImplicitUndoSuppressed {
            partnerNudge = .identity
        }
        requestRedraw()
        flashStatus("Reset GPU registration nudge")
    }

    func savePartnerNudgeToBundle() {
        guard var sb = spatialBundle else {
            flashStatus("Open a .fgspatial bundle to save registration nudge & landmarks")
            return
        }
        do {
            try SpatialCompanionLoader.saveManualNudge(partnerNudge, toRegistrationURL: sb.registrationURL)
            if !bigWarpLandmarks.isEmpty || FileManager.default.fileExists(atPath: sb.bigWarpLandmarksURL.path) {
                try SpatialCompanionLoader.saveBigWarpLandmarks(bigWarpLandmarks, to: sb.bigWarpLandmarksURL)
            }
            if var reg = sb.registration {
                reg.manualNudge = partnerNudge
                sb.registration = reg
            }
            sb.bigWarpLandmarks = bigWarpLandmarks
            spatialBundle = sb
            flashStatus("Saved manual nudge & \(bigWarpLandmarks.count) BigWarp landmarks to bundle")
        } catch {
            errorMessage = "Could not save registration edits: \(error.localizedDescription)"
        }
    }

    /// Spacebar blink cleanly between Primary and Registered Partner full-frame with StageHUDPill feedback.
    func togglePartnerBlink() {
        guard compareSource == .externalPartner, compareBundle != nil else { return }
        if splitGrid { toggleSplitGrid() }
        stopCine()
        if compareMode != .off {
            compareMode = .off
            showPartnerBlink = true
        } else {
            showPartnerBlink.toggle()
        }
        let labels = compareLabels
        flashStageHUD(showPartnerBlink ? labels.partner : labels.current)
        requestRedraw()
    }

    // MARK: Multi-Channel Partner Controls

    func initPartnerChannelStates(from partner: ChannelBundle, manifest: SpatialManifest?) {
        let channels = Array(partner.channels.prefix(Self.maxChannels))
        partnerChannelStates = channels.enumerated().map { idx, ch in
            let nm: Int? = {
                if let list = manifest?.partnerWavelengthsNm, idx < list.count { return list[idx] }
                return ch.wavelengthNm
            }()
            let label: String = {
                if let list = manifest?.partnerChannels, idx < list.count {
                    let trimmed = list[idx].trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { return trimmed }
                }
                if channels.count == 1, let pLabel = manifest?.partnerLabel, !pLabel.isEmpty {
                    return pLabel
                }
                return ch.label
            }()
            let tint: ChannelTint = {
                if ch.plane.metadata.omeColorRGBA != nil {
                    return ch.display.tint
                }
                return SpatialCompanionLoader.fluorophoreTint(label: label, wavelengthNm: nm, fallbackIndex: idx)
            }()
            return PartnerChannelState(
                id: idx,
                label: label,
                wavelengthNm: nm,
                blackPoint: ch.display.blackPoint,
                whitePoint: ch.display.whitePoint,
                gamma: ch.display.gamma,
                tint: tint,
                lut: ch.display.lut,
                opacity: 0.85,
                isVisible: true
            )
        }
    }

    func setPartnerChannelVisible(_ index: Int, _ visible: Bool) {
        guard partnerChannelStates.indices.contains(index) else { return }
        recordUndo("Toggle Partner Ch \(index + 1)")
        preSoloPartnerVisibility = nil
        partnerChannelStates[index].isVisible = visible
        syncLockedRecipeIfNeeded()
        bumpDisplayRevision()
        requestRedraw()
    }

    func setPartnerChannelTint(_ index: Int, _ tint: ChannelTint) {
        guard partnerChannelStates.indices.contains(index) else { return }
        recordUndo("Partner Ch \(index + 1) Tint")
        partnerChannelStates[index].tint = tint
        partnerChannelStates[index].lut = .tint
        partnerChannelStates[index].customLUTName = nil
        partnerChannelStates[index].customLUTPath = nil
        bumpDisplayRevision()
        requestRedraw()
    }

    func setPartnerChannelLUT(_ index: Int, _ lut: ChannelLUT) {
        guard partnerChannelStates.indices.contains(index) else { return }
        recordUndo("Partner Ch \(index + 1) LUT")
        partnerChannelStates[index].lut = lut
        partnerChannelStates[index].customLUTName = nil
        partnerChannelStates[index].customLUTPath = nil
        bumpDisplayRevision()
        requestRedraw()
    }

    func setPartnerCustomLUT(_ index: Int, lut: FijiLUT?) {
        guard partnerChannelStates.indices.contains(index) else { return }
        recordUndo("Partner Ch \(index + 1) Fiji LUT")
        partnerChannelStates[index].customLUTName = lut?.name
        partnerChannelStates[index].customLUTPath = lut?.sourceURL?.path
        bumpDisplayRevision()
        requestRedraw()
        if let lut {
            flashStatus("Partner Ch \(index + 1) LUT: \(lut.name) (Fiji .lut)")
        }
    }

    func setPartnerChannelOpacity(_ index: Int, _ opacity: Float) {
        guard partnerChannelStates.indices.contains(index) else { return }
        recordCoalescedUndo("Partner Ch \(index + 1) Opacity")
        partnerChannelStates[index].opacity = min(max(opacity, 0.0), 1.0)
        bumpDisplayRevision()
        requestRedraw()
    }

    func setPartnerChannelWindow(_ index: Int, black: UInt16, white: UInt16) {
        guard partnerChannelStates.indices.contains(index) else { return }
        recordCoalescedUndo("Partner Ch \(index + 1) Window")
        let lo = min(black, white)
        let hi = max(white, lo &+ 1)
        partnerChannelStates[index].blackPoint = lo
        partnerChannelStates[index].whitePoint = hi
        bumpDisplayRevision()
        requestRedraw()
    }

    func autoContrastPartnerChannel(_ index: Int) {
        guard partnerChannelStates.indices.contains(index),
              let cb = compareBundle, cb.channels.indices.contains(index) else { return }
        recordUndo("Auto Partner Ch \(index + 1)")
        let s = cb.channels[index].stats
        let lo = s.p01
        let hi = max(s.p999, lo &+ 1)
        partnerChannelStates[index].blackPoint = lo
        partnerChannelStates[index].whitePoint = hi
        partnerChannelStates[index].gamma = 1.0
        bumpDisplayRevision()
        requestRedraw()
    }

    /// Background-suppressing Smart Contrast for a Partner / Confocal channel (lifts black floor above median noise).
    func smartContrastPartnerChannel(_ index: Int) {
        guard partnerChannelStates.indices.contains(index),
              let cb = compareBundle, cb.channels.indices.contains(index) else { return }
        recordUndo("Smart Partner Ch \(index + 1)")
        let s = cb.channels[index].stats
        let span = max(1.0, Double(s.p999) - Double(s.median))
        let lo = UInt16(clamping: Int((Double(s.median) + span * 0.06).rounded()))
        let hi = max(s.p999, lo &+ 1)
        partnerChannelStates[index].blackPoint = lo
        partnerChannelStates[index].whitePoint = hi
        partnerChannelStates[index].gamma = 0.85
        bumpDisplayRevision()
        requestRedraw()
    }

    func isPartnerChannelSoloed(_ index: Int) -> Bool {
        guard partnerChannelStates.count > 1, partnerChannelStates.indices.contains(index) else { return false }
        return partnerChannelStates[index].isVisible && partnerChannelStates.enumerated().allSatisfy { $0.offset == index || !$0.element.isVisible }
    }

    /// Solos a single Partner / Confocal channel; clicking again restores prior visibility.
    func soloPartnerChannel(_ index: Int) {
        guard partnerChannelStates.count > 1, partnerChannelStates.indices.contains(index) else { return }
        recordUndo("Solo Partner Ch \(index + 1)")
        if isPartnerChannelSoloed(index) {
            if let prior = preSoloPartnerVisibility, prior.count == partnerChannelStates.count {
                for i in partnerChannelStates.indices { partnerChannelStates[i].isVisible = prior[i] }
            } else {
                for i in partnerChannelStates.indices { partnerChannelStates[i].isVisible = true }
            }
            preSoloPartnerVisibility = nil
        } else {
            if preSoloPartnerVisibility == nil {
                preSoloPartnerVisibility = partnerChannelStates.map(\.isVisible)
            }
            for i in partnerChannelStates.indices { partnerChannelStates[i].isVisible = (i == index) }
        }
        syncLockedRecipeIfNeeded()
        bumpDisplayRevision()
        requestRedraw()
    }

    /// Assigns strictly non-colliding, high-separation fluorescence colors across Primary & Partner channels.
    func assignSmartCrossModalityColors(silent: Bool = false) {
        guard let b = bundle else { return }
        let pLabels = b.channels.map(\.label)
        let pNms = b.channels.map(\.wavelengthNm)
        let qLabels = partnerChannelStates.map(\.label)
        let qNms = partnerChannelStates.map(\.wavelengthNm)
        let palettes = ChannelTint.smartCrossModalityPalettes(
            primaryLabels: pLabels,
            primaryWavelengths: pNms,
            partnerLabels: qLabels,
            partnerWavelengths: qNms
        )
        if !silent {
            recordUndo("Assign Smart Colors")
        }
        mutateAllChannelDisplays { i, display in
            guard i < palettes.primary.count else { return }
            display.tint = palettes.primary[i]
            display.lut = .tint
            display.customLUTName = nil
            display.customLUTPath = nil
        }
        for j in partnerChannelStates.indices where j < palettes.partner.count {
            partnerChannelStates[j].tint = palettes.partner[j]
            partnerChannelStates[j].lut = .tint
            partnerChannelStates[j].customLUTName = nil
            partnerChannelStates[j].customLUTPath = nil
        }
        syncLockedRecipeIfNeeded()
        bumpDisplayRevision()
        requestRedraw()
        if !silent {
            flashStatus("Assigned \(pLabels.count + qLabels.count) distinct non-colliding fluorescence colors")
        }
    }

    /// 1-click cross-modality mix preset: Primary DAPI anchor + all Confocal non-DAPI markers in Overlay mode!
    func applyDAPIPlusConfocalMarkersPreset() {
        guard let b = bundle, !partnerChannelStates.isEmpty else { return }
        recordAtomicUndo("DAPI + Confocal Markers") {
            // Keep Primary DAPI (first channel or DAPI-named) visible, mute extra primary stains to prevent clutter.
            let dapiPrimaryIdx = b.channels.firstIndex(where: {
                $0.label.lowercased().contains("dapi") || $0.wavelengthNm == 405
            }) ?? 0
            for i in b.channels.indices {
                setChannelVisible(i, i == dapiPrimaryIdx)
            }
            // Mute duplicate Partner DAPI so confocal markers (γH2AX, PML, ALT-FISH) pop cleanly over Xenium DAPI.
            let partnerDapiIdx = spatialBundle?.manifest.partnerDapiChannel
                ?? partnerChannelStates.firstIndex(where: { $0.label.lowercased().contains("dapi") || $0.wavelengthNm == 405 })
            let hasMarkers = partnerChannelStates.count > 1
            for j in partnerChannelStates.indices {
                partnerChannelStates[j].isVisible = hasMarkers ? (j != partnerDapiIdx) : true
                if partnerChannelStates[j].isVisible {
                    smartContrastPartnerChannel(j)
                }
            }
        }
        preSoloPartnerVisibility = nil
        if splitGrid { toggleSplitGrid() }
        setCompare(.partnerOverlay)
        flashStatus("DAPI + Confocal Markers overlay active")
    }

    /// Restores visibility on all Primary & Partner channels.
    func showAllCrossModalityChannels() {
        recordAtomicUndo("Show All Cross-Modality Channels") {
            if let b = bundle {
                for i in b.channels.indices { setChannelVisible(i, true) }
            }
            for j in partnerChannelStates.indices { partnerChannelStates[j].isVisible = true }
        }
        preSoloPartnerVisibility = nil
        requestRedraw()
        flashStatus("All Primary & Partner channels visible")
    }

    // MARK: BigWarp Landmarks & Live Affine Preview

    func toggleBigWarpLandmarks() {
        showBigWarpLandmarks.toggle()
        requestRedraw()
    }

    func toggleLandmarkPlacement() {
        if isPlacingLandmark {
            isPlacingLandmark = false
            pendingFixedPoint = nil
            flashStatus("Exited landmark placement mode")
        } else {
            if splitGrid { toggleSplitGrid() }
            if compareMode == .wipe {
                setCompare(.anaglyph)
            }
            exitAllInteractiveModes(keeping: "landmark")
            isPlacingLandmark = true
            showBigWarpLandmarks = true
            pendingFixedPoint = nil
            flashStatus("Landmark mode: click Fixed nucleus on Primary, then Moving nucleus on Partner")
        }
        requestRedraw()
    }

    func cancelLandmarkPlacement() {
        if pendingFixedPoint != nil {
            pendingFixedPoint = nil
            flashStatus("Cancelled pending Fixed landmark point")
        } else {
            isPlacingLandmark = false
            showBigWarpLandmarks = !bigWarpLandmarks.isEmpty
            flashStatus("Exited landmark placement mode")
        }
        requestRedraw()
    }

    /// Consumes a canvas click when BigWarp landmark placement mode is active.
    func handleLandmarkClick(atDevice devicePoint: CGPoint) -> Bool {
        guard isPlacingLandmark, let b = bundle, localize(devicePoint).tile != nil else { return false }
        let ip = imagePoint(fromDevice: devicePoint)
        guard ip.x >= 0, ip.y >= 0, ip.x < Double(b.width), ip.y < Double(b.height) else { return false }
        if let fixed = pendingFixedPoint {
            // Apply inverse live GPU partner nudge so moving coordinates always live in true un-nudged partner space.
            let movingPt: CGPoint = {
                guard !partnerNudge.isIdentity else { return ip }
                let (r0, r1, _) = partnerNudge.inverseMatrixRows(imageWidth: Double(b.width), imageHeight: Double(b.height))
                let mx = Double(r0.x) * Double(ip.x) + Double(r0.y) * Double(ip.y) + Double(r0.z)
                let my = Double(r1.x) * Double(ip.x) + Double(r1.y) * Double(ip.y) + Double(r1.z)
                guard mx.isFinite && my.isFinite else { return ip }
                return CGPoint(
                    x: min(max(mx, 0), Double(b.width)),
                    y: min(max(my, 0), Double(b.height))
                )
            }()
            addLandmarkPair(fixedPx: fixed, movingPx: movingPt)
            pendingFixedPoint = nil
        } else {
            pendingFixedPoint = ip
            flashStatus(String(format: "Fixed Pt-%d set at (%.1f, %.1f) — click Moving nucleus · Esc cancels", bigWarpLandmarks.count, ip.x, ip.y))
        }
        requestRedraw()
        return true
    }

    func addLandmarkPair(fixedPx: CGPoint, movingPx: CGPoint) {
        recordUndo("Add BigWarp Landmark")
        let name = nextBigWarpLandmarkName()
        let lm = BigWarpLandmark(
            name: name,
            active: true,
            movingX: Double(movingPx.x),
            movingY: Double(movingPx.y),
            fixedX: Double(fixedPx.x),
            fixedY: Double(fixedPx.y),
            is3D: false
        )
        bigWarpLandmarks.append(lm)
        if var sb = spatialBundle {
            sb.bigWarpLandmarks = bigWarpLandmarks
            spatialBundle = sb
        }
        recomputeLandmarkAffineFit()
        requestRedraw()
        flashStatus(String(format: "Added %@ · fixed (%.1f, %.1f) ↔ moving (%.1f, %.1f)", name, fixedPx.x, fixedPx.y, movingPx.x, movingPx.y))
    }

    private func nextBigWarpLandmarkName() -> String {
        let existing = Set(bigWarpLandmarks.map(\.name))
        var idx = bigWarpLandmarks.count
        while existing.contains("Pt-\(idx)") { idx += 1 }
        return "Pt-\(idx)"
    }

    func toggleLandmark(id: UUID) {
        guard let idx = bigWarpLandmarks.firstIndex(where: { $0.id == id }) else { return }
        recordUndo("Toggle BigWarp Landmark")
        bigWarpLandmarks[idx].active.toggle()
        if var sb = spatialBundle {
            sb.bigWarpLandmarks = bigWarpLandmarks
            spatialBundle = sb
        }
        recomputeLandmarkAffineFit()
        requestRedraw()
    }

    func removeLandmark(id: UUID) {
        guard bigWarpLandmarks.contains(where: { $0.id == id }) else { return }
        recordUndo("Remove BigWarp Landmark")
        bigWarpLandmarks.removeAll { $0.id == id }
        if var sb = spatialBundle {
            sb.bigWarpLandmarks = bigWarpLandmarks
            spatialBundle = sb
        }
        recomputeLandmarkAffineFit()
        requestRedraw()
    }

    func recomputeLandmarkAffineFit() {
        let pxUm = spatialBundle?.manifest.pixelSizeUm ?? bundle?.physicalSizeXUm ?? 1.0
        lastAffineFit = BigWarpCSV.fitAffine2D(landmarks: bigWarpLandmarks, pixelSizeUm: pxUm)
    }

    func importBigWarpCSV(from url: URL) {
        do {
            let loaded = try BigWarpCSV.load(from: url)
            recordUndo("Import BigWarp Landmarks")
            bigWarpLandmarks = loaded
            pendingFixedPoint = nil
            if var sb = spatialBundle {
                sb.bigWarpLandmarks = loaded
                spatialBundle = sb
            }
            recomputeLandmarkAffineFit()
            requestRedraw()
            flashStatus("Imported \(loaded.count) BigWarp landmarks from \(url.lastPathComponent)")
        } catch {
            errorMessage = "Could not import BigWarp CSV: \(error.localizedDescription)"
        }
    }

    func exportBigWarpCSV(to url: URL) {
        do {
            try BigWarpCSV.save(bigWarpLandmarks, to: url)
            flashStatus("Exported \(bigWarpLandmarks.count) BigWarp landmarks to \(url.lastPathComponent)")
        } catch {
            errorMessage = "Could not export BigWarp CSV: \(error.localizedDescription)"
        }
    }

    func presentImportBigWarpCSVPanel() {
        let panel = NSOpenPanel()
        panel.title = "Import Fiji BigWarp Landmarks CSV"
        panel.message = "Choose a 2D (6-col) or 3D (8-col) Fiji BigWarp landmarks .csv file"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.commaSeparatedText, .plainText]
        if let dir = spatialBundle?.bundleURL ?? bundle?.sourceDirectory {
            panel.directoryURL = dir
        }
        if panel.runModal() == .OK, let url = panel.url {
            importBigWarpCSV(from: url)
        }
    }

    func presentExportBigWarpCSVPanel() {
        let panel = NSSavePanel()
        panel.title = "Export Fiji BigWarp Landmarks CSV"
        let stem = spatialBundle?.manifest.studyName ?? bundle?.title ?? "landmarks"
        panel.nameFieldStringValue = "\(stem)_bigwarp_landmarks.csv"
        panel.allowedContentTypes = [.commaSeparatedText]
        if let dir = spatialBundle?.bundleURL ?? bundle?.sourceDirectory {
            panel.directoryURL = dir
        }
        if panel.runModal() == .OK, let url = panel.url {
            exportBigWarpCSV(to: url)
        }
    }

    /// Invokes `dips-spatial register` (or `dips spatial register`) safely via `Process` (argument array,
    /// zero shell injection) using the bundle's un-warped 16-bit TIFF `images/partner_raw.tif` backup and
    /// saved BigWarp landmarks, atomically replaces `images/partner.tif` with `moving_warped.tif`, preserves
    /// existing `z_alignment` in `registration.json`, reloads `compareBundle`, resets `partnerNudge = .identity`,
    /// clears stale undo history to prevent double-warping, and reloads updated registration metrics + error map.
    func refitRegistrationViaDipsSpatial() {
        recomputeLandmarkAffineFit()
        guard let sb = spatialBundle else {
            lastRefitStatus = "Open a .fgspatial bundle to run dips-spatial re-fit"
            return
        }
        guard let primaryURL = sb.primaryImageURL, let partnerURL = sb.partnerImageURL else {
            lastRefitStatus = "Bundle is missing primary_image or partner_image for dips-spatial re-fit"
            return
        }

        // Preserve un-warped partner image once as a real 16-bit TIFF `images/partner_raw.tif` before first refit
        // so repeated refits NEVER re-warp an already-warped image and NEVER rename an HDF5 `.ims` file to `.tif`.
        let imagesDir = partnerURL.deletingLastPathComponent()
        let partnerRawURL = imagesDir.appendingPathComponent("partner_raw.tif")
        let partnerExt = partnerURL.pathExtension.lowercased()
        let isNonTIFFPartner = (partnerExt != "tif" && partnerExt != "tiff")
        let targetWarpedPartnerURL = isNonTIFFPartner
            ? imagesDir.appendingPathComponent("partner.tif")
            : partnerURL

        do {
            let fm = FileManager.default
            if !fm.fileExists(atPath: partnerRawURL.path) {
                let tmpBackup = imagesDir
                    .appendingPathComponent(".partner_raw_\(UUID().uuidString.prefix(8)).tmp.tif")
                if isNonTIFFPartner {
                    let partnerToExport: ChannelBundle
                    if let livePartner = compareBundle {
                        partnerToExport = livePartner
                    } else {
                        partnerToExport = try SpatialCompanionLoader.loadPartnerChannels(at: partnerURL, manifest: sb.manifest)
                    }
                    try HeadlessExporter.writeRaw16BitTIFF(
                        bundle: partnerToExport,
                        to: tmpBackup,
                        showRaw: false,
                        preserveAllChannels: true
                    )
                } else {
                    try fm.copyItem(at: partnerURL, to: tmpBackup)
                }
                try fm.moveItem(at: tmpBackup, to: partnerRawURL)
            }
            try SpatialCompanionLoader.saveBigWarpLandmarks(bigWarpLandmarks, to: sb.bigWarpLandmarksURL)
            try SpatialCompanionLoader.saveManualNudge(partnerNudge, toRegistrationURL: sb.registrationURL)
        } catch {
            lastRefitStatus = "Failed preparing partner backup or landmarks before re-fit: \(error.localizedDescription)"
            return
        }

        guard let command = DIPSRunner.findDipsSpatialCommand() else {
            lastRefitStatus = "dips-spatial CLI not found in PATH — live Swift affine preview updated locally"
            flashStatus(lastRefitStatus!)
            return
        }

        let landmarksURL = sb.bigWarpLandmarksURL
        let outDir = sb.bundleURL
        let pxUm = sb.manifest.pixelSizeUm
        let regURL = sb.registrationURL
        let manifest = sb.manifest
        let activeLandmarksCount = bigWarpLandmarks.filter(\.active).count
        // Snapshot existing `z_alignment` JSON bytes before refit so 2D re-registration never drops 3D axial alignment.
        let preservedZAlignmentData: Data? = {
            guard FileManager.default.fileExists(atPath: regURL.path),
                  let data = try? Data(contentsOf: regURL),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let zObj = obj["z_alignment"], !(zObj is NSNull) else { return nil }
            return try? JSONSerialization.data(withJSONObject: zObj, options: [])
        }()

        var args: [String] = command.prefixArguments + [
            "register",
            primaryURL.path,
            partnerRawURL.path,
            "--out-dir", outDir.path,
            "--bigwarp-landmarks", landmarksURL.path,
            "--fixed-px-um", String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), pxUm),
            "--moving-px-um", String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), pxUm),
        ]
        if activeLandmarksCount >= 3 {
            args.append("--landmarks-only")
        }
        if let dapiCh = manifest.partnerDapiChannel, dapiCh >= 0 {
            args.append(contentsOf: ["--moving-channel", "\(dapiCh)"])
        }

        isRefittingRegistration = true
        lastRefitStatus = "Running dips-spatial register with \(activeLandmarksCount) active landmarks\(activeLandmarksCount >= 3 ? " (--landmarks-only)" : "")…"

        struct RefitResult: Sendable {
            let exitCode: Int32
            let output: String
            let reloadedPartner: ChannelBundle?
            let updatedManifest: SpatialManifest?
            let updatedRegistration: SpatialRegistrationReport?
            let reloadedErrorMap: SpatialErrorMap?
            let replaceError: String?
        }

        let executable = command.executable
        let finalArgs = args
        Task { [weak self] in
            let outcome = await Task.detached(priority: .userInitiated) { () -> RefitResult in
                let proc = Process()
                proc.executableURL = executable
                proc.arguments = finalArgs
                let pipe = Pipe()
                proc.standardOutput = pipe
                proc.standardError = pipe
                do {
                    try proc.run()
                } catch {
                    return RefitResult(
                        exitCode: -1, output: "Launch failed: \(error.localizedDescription)",
                        reloadedPartner: nil, updatedManifest: nil, updatedRegistration: nil, reloadedErrorMap: nil, replaceError: nil
                    )
                }
                let outData = pipe.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()
                let text = String(data: outData, encoding: .utf8) ?? ""
                guard proc.terminationStatus == 0 else {
                    return RefitResult(
                        exitCode: proc.terminationStatus, output: text,
                        reloadedPartner: nil, updatedManifest: nil, updatedRegistration: nil, reloadedErrorMap: nil, replaceError: nil
                    )
                }

                let fm = FileManager.default
                let warpedURL = outDir.appendingPathComponent("moving_warped.tif")
                var replaceErr: String?
                if fm.fileExists(atPath: warpedURL.path) {
                    do {
                        let stageURL = targetWarpedPartnerURL.deletingLastPathComponent()
                            .appendingPathComponent(".partner_warped_\(UUID().uuidString.prefix(8)).tmp.tif")
                        if fm.fileExists(atPath: stageURL.path) {
                            try? fm.removeItem(at: stageURL)
                        }
                        try fm.moveItem(at: warpedURL, to: stageURL)
                        if fm.fileExists(atPath: targetWarpedPartnerURL.path) {
                            _ = try fm.replaceItemAt(targetWarpedPartnerURL, withItemAt: stageURL, backupItemName: nil, options: .usingNewMetadataOnly)
                        } else {
                            try fm.moveItem(at: stageURL, to: targetWarpedPartnerURL)
                        }
                    } catch {
                        replaceErr = error.localizedDescription
                    }
                }

                // When the original partner was non-TIFF (e.g. `.ims`), update `manifest.json` (`partner_image`)
                // so reloading the `.fgspatial` bundle points at the warped `images/partner.tif` instead of the un-warped `.ims`.
                var updatedManifest: SpatialManifest? = nil
                if isNonTIFFPartner && replaceErr == nil && fm.fileExists(atPath: targetWarpedPartnerURL.path) {
                    let manifestURL = outDir.appendingPathComponent("manifest.json")
                    if let mData = try? Data(contentsOf: manifestURL),
                       var mObj = try? JSONSerialization.jsonObject(with: mData) as? [String: Any] {
                        let stdOut = outDir.standardizedFileURL.path
                        let stdTarget = targetWarpedPartnerURL.standardizedFileURL.path
                        let prefix = stdOut.hasSuffix("/") ? stdOut : (stdOut + "/")
                        let relPath = stdTarget.hasPrefix(prefix)
                            ? String(stdTarget.dropFirst(prefix.count))
                            : targetWarpedPartnerURL.path
                        mObj["partner_image"] = relPath
                        if let encoded = try? JSONSerialization.data(withJSONObject: mObj, options: [.prettyPrinted, .sortedKeys]) {
                            try? encoded.write(to: manifestURL, options: .atomic)
                            updatedManifest = try? JSONDecoder().decode(SpatialManifest.self, from: encoded)
                        }
                    }
                }

                ChannelLoader.invalidateCaches()
                let reloadedPartner = try? SpatialCompanionLoader.loadPartnerChannels(
                    at: targetWarpedPartnerURL,
                    manifest: updatedManifest ?? manifest
                )

                // Persist clean identity manual_nudge AND preserve prior `z_alignment` in registration.json.
                try? SpatialCompanionLoader.saveManualNudge(.identity, toRegistrationURL: regURL)
                if let preservedZAlignmentData,
                   let zObj = try? JSONSerialization.jsonObject(with: preservedZAlignmentData),
                   let regData = try? Data(contentsOf: regURL),
                   var regObj = try? JSONSerialization.jsonObject(with: regData) as? [String: Any],
                   (regObj["z_alignment"] == nil || regObj["z_alignment"] is NSNull) {
                    regObj["z_alignment"] = zObj
                    if let merged = try? JSONSerialization.data(withJSONObject: regObj, options: [.prettyPrinted, .sortedKeys]) {
                        try? merged.write(to: regURL, options: .atomic)
                    }
                }
                var updatedReg: SpatialRegistrationReport?
                if let regData = try? Data(contentsOf: regURL) {
                    updatedReg = try? JSONDecoder().decode(SpatialRegistrationReport.self, from: regData)
                }

                var freshMap: SpatialErrorMap?
                let errRelPath = updatedReg?.errorMapPath ?? "registration_error_um.f32bin"
                if let errURL = SpatialCompanionLoader.resolveRelative(errRelPath, in: outDir),
                   fm.fileExists(atPath: errURL.path),
                   let ew = updatedReg?.errorMapWidth,
                   let eh = updatedReg?.errorMapHeight,
                   ew > 0, eh > 0 {
                    freshMap = try? SpatialCompanionLoader.loadErrorMap(at: errURL, width: ew, height: eh)
                }

                return RefitResult(
                    exitCode: 0,
                    output: text,
                    reloadedPartner: reloadedPartner,
                    updatedManifest: updatedManifest,
                    updatedRegistration: updatedReg,
                    reloadedErrorMap: freshMap,
                    replaceError: replaceErr
                )
            }.value

            guard let self else { return }
            self.isRefittingRegistration = false
            if outcome.exitCode == 0 {
                if let replaceErr = outcome.replaceError {
                    self.lastRefitStatus = "dips-spatial succeeded but replacing partner.tif failed: \(replaceErr)"
                    self.flashStatus(self.lastRefitStatus!)
                    return
                }
                guard let currentSB = self.spatialBundle, currentSB.bundleURL == outDir else { return }

                if let newPartner = outcome.reloadedPartner,
                   let primary = self.bundle,
                   newPartner.width == primary.width, newPartner.height == primary.height {
                    self.compareBundle = newPartner
                    self.compareSource = .externalPartner
                    self.arbitraryPartnerURL = targetWarpedPartnerURL
                    if self.partnerChannelStates.count != newPartner.channels.count {
                        self.initPartnerChannelStates(from: newPartner, manifest: currentSB.manifest)
                    }
                    self.compareGeneration += 1
                }

                withImplicitUndoSuppressed {
                    self.partnerNudge = .identity
                }
                // Establish a clean undo boundary after mutating partner.tif on disk so ⌘Z never re-applies stale pre-refit nudges.
                self.clearUndoHistory()

                let finalReg = outcome.updatedRegistration ?? currentSB.registration
                let finalErrorMap: SpatialErrorMap? = {
                    if let m = outcome.reloadedErrorMap { return m }
                    if let existing = currentSB.errorMap,
                       FileManager.default.fileExists(atPath: existing.url.path) {
                        return try? SpatialCompanionLoader.loadErrorMap(at: existing.url, width: existing.width, height: existing.height)
                    }
                    return currentSB.errorMap
                }()
                if let freshMap = finalErrorMap {
                    self.registrationErrorMaxUm = max(0.5, min(25.0, freshMap.p95ErrorUm > 0.05 ? freshMap.p95ErrorUm * 1.25 : 2.0))
                }

                self.spatialBundle = SpatialBundle(
                    bundleURL: currentSB.bundleURL,
                    manifest: outcome.updatedManifest ?? currentSB.manifest,
                    primaryImageURL: currentSB.primaryImageURL,
                    partnerImageURL: targetWarpedPartnerURL,
                    registration: finalReg,
                    errorMap: finalErrorMap,
                    maskDescriptors: currentSB.maskDescriptors,
                    maskA: currentSB.maskA,
                    maskB: currentSB.maskB,
                    maskAId: currentSB.maskAId,
                    maskBId: currentSB.maskBId,
                    maskDiff: currentSB.maskDiff,
                    genes: currentSB.genes,
                    points: currentSB.points,
                    priorityROIs: currentSB.priorityROIs,
                    adjudicationsURL: currentSB.adjudicationsURL,
                    adjudications: currentSB.adjudications,
                    registrationURL: currentSB.registrationURL,
                    bigWarpLandmarksURL: currentSB.bigWarpLandmarksURL,
                    bigWarpLandmarks: currentSB.bigWarpLandmarks,
                    stitchingMetadataURL: currentSB.stitchingMetadataURL
                )
                self.spatialGeneration += 1
                self.bumpDisplayRevision()
                if let updated = outcome.updatedRegistration {
                    let med = updated.medianErrorUm.map { String(format: "%.3f µm", $0) } ?? "—"
                    let p95 = updated.p95ErrorUm.map { String(format: "%.3f µm", $0) } ?? "—"
                    self.lastRefitStatus = "Re-fit succeeded · Median \(med) · P95 \(p95)"
                } else {
                    self.lastRefitStatus = "dips-spatial re-fit completed"
                }
                self.flashStatus(self.lastRefitStatus ?? "Re-fit complete")
                self.requestRedraw()
            } else {
                let tail = outcome.output.split(whereSeparator: \.isNewline).last.map(String.init) ?? "exit \(outcome.exitCode)"
                self.lastRefitStatus = "dips-spatial exited \(outcome.exitCode): \(tail)"
            }
        }
    }

    private nonisolated static func findDipsSpatialExecutable() -> URL? {
        DIPSRunner.findDipsSpatialExecutable()
    }
}
