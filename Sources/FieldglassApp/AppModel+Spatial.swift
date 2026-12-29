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

/// Live 60 fps Metal GPU transform mode applied to the loaded Partner image.
enum PartnerLiveWarpMode: String, CaseIterable, Identifiable, Sendable {
    case manualNudge = "Manual"
    case landmarkAffine = "Live Affine"
    case landmarkTPS = "Live TPS"
    case externalField = "bUnwarpJ Field"

    var id: String { rawValue }

    var shortLabel: String {
        switch self {
        case .manualNudge: return "Manual"
        case .landmarkAffine: return "Live Affine"
        case .landmarkTPS: return "Live TPS"
        case .externalField: return "bUnwarpJ"
        }
    }
}

/// Selectable registration backend passed to `dips-spatial register --backend <cliValue>`.
enum RegistrationBackendOption: String, CaseIterable, Identifiable, Sendable {
    case auto = "auto"
    case elasticBSpline = "bspline"
    case opticalFlow = "optical-flow"
    case bigWarpTPS = "bigwarp-tps"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .auto: return "Auto"
        case .elasticBSpline: return "Elastic B-Spline"
        case .opticalFlow: return "Optical Flow"
        case .bigWarpTPS: return "BigWarp TPS"
        }
    }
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

@MainActor
private enum SpatialHarmonizeInFlightStore {
    static var inFlightPairKeys: [ObjectIdentifier: String] = [:]
}

@MainActor
private enum SpatialRegRunSequenceStore {
    private static var latestSeqByModel: [ObjectIdentifier: Int] = [:]

    static func next(for model: AppModel) -> Int {
        let key = ObjectIdentifier(model)
        let nextSeq = (latestSeqByModel[key] ?? 0) &+ 1
        latestSeqByModel[key] = nextSeq
        return nextSeq
    }

    static func isLatest(_ seq: Int, for model: AppModel) -> Bool {
        latestSeqByModel[ObjectIdentifier(model)] == seq
    }

    /// Advances the per-model sequence without ever deleting or resetting it so cancelled
    /// in-flight runs can never collide with a subsequent run's sequence number.
    static func invalidate(for model: AppModel) {
        _ = next(for: model)
    }
}

extension AppModel {
    /// True only when an explicit partner image (`⌃⌘D`) or `.fgspatial` companion bundle is active.
    /// Single-image darkroom stays completely uncluttered when this is false!
    var hasSpatialCompanionContext: Bool {
        spatialBundle != nil || compareSource == .externalPartner
    }

    var activeRegistrationReport: SpatialRegistrationReport? {
        spatialBundle?.registration ?? standaloneRegistrationReport
    }

    var activeErrorMap: SpatialErrorMap? {
        spatialBundle?.errorMap ?? standaloneErrorMap
    }

    var isPartnerWarpFieldActive: Bool {
        guard compareSource == .externalPartner, compareBundle != nil else { return false }
        switch partnerLiveWarpMode {
        case .landmarkTPS, .externalField:
            return activeWarpField != nil
        case .manualNudge, .landmarkAffine:
            return false
        }
    }

    /// Active quantitative coordinate transform mapping Primary fixed pixels -> Partner moving pixels.
    var activePartnerSamplingTransform: PartnerSamplingTransform {
        guard compareSource == .externalPartner, compareBundle != nil else {
            return .identity
        }
        if isPartnerWarpFieldActive, let field = activeWarpField {
            let label: String = {
                switch partnerLiveWarpMode {
                case .landmarkTPS:
                    return "Live TPS (\(bigWarpLandmarks.filter(\.active).count) pts)"
                case .externalField:
                    if let name = loadedBUnwarpJURL?.lastPathComponent, !name.isEmpty {
                        return "bUnwarpJ (\(name))"
                    }
                    return field.sourceLabel
                default:
                    return field.sourceLabel
                }
            }()
            return .warpField(field, label: label)
        }
        if partnerLiveWarpMode == .landmarkAffine, let fit = lastAffineFit {
            return .affine(fit)
        }
        if partnerLiveWarpMode == .landmarkTPS, activeWarpField == nil, let fit = lastAffineFit {
            return .affine(fit)
        }
        if let b = bundle, let pb = compareBundle,
           (!partnerNudge.isIdentity || b.width != pb.width || b.height != pb.height) {
            return .manualNudge(partnerNudge)
        }
        if !partnerNudge.isIdentity {
            return .manualNudge(partnerNudge)
        }
        return .identity
    }

    /// Invalidates cached colocalization & re-measures managed/crop ROIs whenever the partner spatial transform changes.
    func invalidateQuantitativeCachesForPartnerTransformChange() {
        lastColocalization = nil
        colocRequestToken &+= 1
        if !managedROIs.isEmpty || spotROIRect != nil {
            measureManagedROIs()
        }
        bumpDisplayRevision()
    }

    private func dualMaskPairSignature(maskA: MaskPlane, maskB: MaskPlane) -> String {
        "\(maskA.url.path)|\(maskA.width)x\(maskA.height)|\(maskA.uniqueCellCount)|\(maskA.maxLabelID)::\(maskB.url.path)|\(maskB.width)x\(maskB.height)|\(maskB.uniqueCellCount)|\(maskB.maxLabelID)"
    }

    /// Harmonizes `spatialMaskB`'s cell IDs onto `spatialMaskA`'s canonical namespace via `MaskIdentityMatcher`
    /// so geometrically identical masks with permuted integer labels produce 0% false disagreement in Dual-Mask overlay.
    func refreshSpatialMaskHarmonization() {
        let selfID = ObjectIdentifier(self)
        guard let mA = spatialMaskA,
              let mB = spatialMaskB,
              mA.width == mB.width,
              mA.height == mB.height,
              mA.labels.count == mB.labels.count,
              !mA.labels.isEmpty else {
            spatialMaskHarmonizeToken += 1
            SpatialHarmonizeInFlightStore.inFlightPairKeys.removeValue(forKey: selfID)
            harmonizedSpatialMaskB = nil
            spatialMaskHarmonization = nil
            harmonizedMaskPairKey = nil
            return
        }
        let pairKey = dualMaskPairSignature(maskA: mA, maskB: mB)
        if harmonizedMaskPairKey == pairKey, harmonizedSpatialMaskB != nil {
            SpatialHarmonizeInFlightStore.inFlightPairKeys.removeValue(forKey: selfID)
            return
        }
        if SpatialHarmonizeInFlightStore.inFlightPairKeys[selfID] == pairKey {
            return
        }
        spatialMaskHarmonizeToken += 1
        let token = spatialMaskHarmonizeToken
        if mA.labels.count <= 2_000_000 {
            SpatialHarmonizeInFlightStore.inFlightPairKeys.removeValue(forKey: selfID)
            let res = MaskIdentityMatcher.harmonize(maskA: mA, maskB: mB)
            spatialMaskHarmonization = res
            harmonizedSpatialMaskB = res.harmonizedMaskB
            harmonizedMaskPairKey = pairKey
            return
        }
        SpatialHarmonizeInFlightStore.inFlightPairKeys[selfID] = pairKey
        harmonizedSpatialMaskB = nil
        spatialMaskHarmonization = nil
        harmonizedMaskPairKey = nil
        Task { [weak self] in
            let res = await Task.detached(priority: .userInitiated) {
                MaskIdentityMatcher.harmonize(maskA: mA, maskB: mB)
            }.value
            guard let self else {
                SpatialHarmonizeInFlightStore.inFlightPairKeys.removeValue(forKey: selfID)
                return
            }
            if SpatialHarmonizeInFlightStore.inFlightPairKeys[selfID] == pairKey && token == self.spatialMaskHarmonizeToken {
                SpatialHarmonizeInFlightStore.inFlightPairKeys.removeValue(forKey: selfID)
            }
            guard token == self.spatialMaskHarmonizeToken else { return }
            self.spatialMaskHarmonization = res
            self.harmonizedSpatialMaskB = res.harmonizedMaskB
            self.harmonizedMaskPairKey = pairKey
            self.spatialMaskGeneration += 1
            self.requestRedraw()
        }
    }

    /// Returns the identity-harmonized `MaskPlane` for Dual-Mask GPU upload, computing lazily if direct mutations occurred.
    func effectiveHarmonizedSpatialMaskB() -> MaskPlane? {
        guard let mA = spatialMaskA,
              let mB = spatialMaskB,
              mA.width == mB.width,
              mA.height == mB.height else {
            return spatialMaskB
        }
        let pairKey = dualMaskPairSignature(maskA: mA, maskB: mB)
        if harmonizedMaskPairKey != pairKey || harmonizedSpatialMaskB == nil {
            refreshSpatialMaskHarmonization()
        }
        return harmonizedSpatialMaskB ?? mB
    }

    var isSideBySideCompareActive: Bool {
        splitGrid && splitGridScope == .sideBySide && hasExternalPartnerChannels
    }

    var canShowDualMask: Bool {
        spatialMaskA != nil && spatialMaskB != nil && !splitGrid
    }

    var canShowErrorHeatmap: Bool {
        activeErrorMap != nil && !splitGrid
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
        harmonizedSpatialMaskB = nil
        spatialMaskHarmonization = nil
        harmonizedMaskPairKey = nil
        spatialMaskHarmonizeToken += 1
        SpatialHarmonizeInFlightStore.inFlightPairKeys.removeValue(forKey: ObjectIdentifier(self))
        SpatialRegRunSequenceStore.invalidate(for: self)
        spatialMaskAId = nil
        spatialMaskBId = nil
        spatialBundleDefaultMaskAId = nil
        spatialBundleDefaultMaskBId = nil
        spatialBundleDefaultMaskAURL = nil
        spatialBundleDefaultMaskBURL = nil
        isSpatialMaskDiffStaleForActiveSelection = false
        spatialMaskGeneration += 1
        showRegistrationErrorHeatmap = false
        registrationErrorOpacity = 0.48
        registrationErrorMaxUm = 2.0
        arbitraryPartnerURL = nil
        arbitraryPartnerLabel = nil
        setComparePartnerFolderIndex(nil)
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
        activeSpatialRegProcess?.cancel()
        activeSpatialRegProcess = nil
        activeSpatialRegTask?.cancel()
        activeSpatialRegTask = nil
        isRefittingRegistration = false
        lastRefitStatus = nil
        spatialRefitStatus = nil
        partnerLiveWarpMode = .manualNudge
        activeWarpField = nil
        loadedBUnwarpJURL = nil
        loadedBUnwarpJWarpField = nil
        warpFieldGeneration += 1
        registrationLandmarksOnly = false
        standaloneRegistrationReport = nil
        standaloneErrorMap = nil
        rawPartnerSourceURL = nil
        rawPartnerPhysicalSizeUm = nil
        showPartnerBlink = false
    }

    // MARK: - Arbitrary 2-File Compare (File › Compare Partner Image… ⌃⌘D)

    func presentComparePartnerPanel() {
        guard bundle != nil else {
            flashStatus("Open a primary image first before comparing a partner image")
            return
        }
        let panel = NSOpenPanel()
        panel.title = "Compare Partner Image"
        panel.message = "Choose any TIFF, OME-TIFF, or Imaris .ims partner image (any dimensions supported) for live GPU compare & registration"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [UTType.tiff, UTType(filenameExtension: "ims")].compactMap { $0 }
        if let dir = bundle?.sourceDirectory { panel.directoryURL = dir }
        if panel.runModal() == .OK, let url = panel.url {
            loadExternalPartnerImage(url: url, defaultMode: .anaglyph)
        }
    }

    /// Computes a clean initial scale nudge when partner pixel dimensions differ from primary:
    /// prefers exact physical pixel-size ratio (`movingPxUm / fixedPxUm`), else center-fits cleanly.
    static func autoSeedPartnerNudge(primary: ChannelBundle, partner: ChannelBundle) -> SpatialManualNudge {
        guard partner.width != primary.width || partner.height != primary.height else {
            return .identity
        }
        let seededScale: Double
        if let fUm = primary.physicalSizeXUm, fUm.isFinite, fUm > 0,
           let mUm = partner.physicalSizeXUm, mUm.isFinite, mUm > 0 {
            let ratio = mUm / fUm
            seededScale = min(max(ratio, 0.05), 20.0)
        } else {
            let sx = Double(primary.width) / Double(max(1, partner.width))
            let sy = Double(primary.height) / Double(max(1, partner.height))
            seededScale = min(max(min(sx, sy), 0.05), 20.0)
        }
        return SpatialManualNudge(dscale: seededScale)
    }

    /// Loads any arbitrary second image file (ANY dimensions, no DIPS conventions required) for live 60 fps GPU compare & registration.
    func loadExternalPartnerImage(
        url: URL,
        label: String? = nil,
        defaultMode: StageCompareMode = .wipe,
        forceAdvancedMode: Bool = true,
        activateSideBySideOnLoad: Bool = false,
        customStatusMessage: String? = nil,
        preservedNudge: SpatialManualNudge? = nil,
        preservedLandmarks: [BigWarpLandmark]? = nil
    ) {
        guard let primary = bundle else {
            errorMessage = "Open a primary image before loading a partner image."
            return
        }
        if splitGrid && !activateSideBySideOnLoad { toggleSplitGrid() }
        stopCine()
        SpatialRegRunSequenceStore.invalidate(for: self)
        activeSpatialRegProcess?.cancel()
        activeSpatialRegProcess = nil
        activeSpatialRegTask?.cancel()
        activeSpatialRegTask = nil
        isRefittingRegistration = false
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
                guard loaded.width > 0 && loaded.height > 0 else {
                    self.errorMessage = "Partner image “\(url.lastPathComponent)” has empty dimensions."
                    self.requestRedraw()
                    return
                }
                let dimsDiffer = (loaded.width != targetW || loaded.height != targetH)
                let seededNudge = preservedNudge ?? Self.autoSeedPartnerNudge(primary: primary, partner: loaded)
                let restoredLandmarks = preservedLandmarks ?? []
                SpatialRegRunSequenceStore.invalidate(for: self)
                self.activeSpatialRegProcess?.cancel()
                self.activeSpatialRegProcess = nil
                self.activeSpatialRegTask?.cancel()
                self.activeSpatialRegTask = nil
                self.isRefittingRegistration = false
                self.bigWarpLandmarks = restoredLandmarks
                self.lastAffineFit = nil
                self.isPlacingLandmark = false
                self.showBigWarpLandmarks = !restoredLandmarks.isEmpty
                self.pendingFixedPoint = nil
                self.fijiWatcher?.stop()
                self.fijiRoundTripNotice = nil
                self.compareBundle = loaded
                self.compareSource = .externalPartner
                self.arbitraryPartnerURL = url
                self.rawPartnerSourceURL = url
                self.rawPartnerPhysicalSizeUm = loaded.physicalSizeXUm
                self.arbitraryPartnerLabel = label ?? DIPSInspector.tiffStem(of: url)
                self.showPartnerBlink = false
                self.preSoloPartnerVisibility = nil
                self.partnerLiveWarpMode = .manualNudge
                self.activeWarpField = nil
                self.loadedBUnwarpJURL = nil
                self.loadedBUnwarpJWarpField = nil
                self.standaloneRegistrationReport = nil
                self.standaloneErrorMap = nil
                self.warpFieldGeneration += 1
                self.spatialGeneration += 1
                self.withImplicitUndoSuppressed {
                    self.partnerNudge = seededNudge
                }
                self.initPartnerChannelStates(from: loaded, manifest: self.spatialBundle?.manifest)
                if !restoredLandmarks.isEmpty {
                    self.recomputeLandmarkAffineFit()
                }
                self.compareMode = activateSideBySideOnLoad ? .off : defaultMode
                if forceAdvancedMode && self.isSimpleMode {
                    self.setWorkspaceMode(.advanced, userInitiated: false)
                }
                self.compareGeneration += 1
                if activateSideBySideOnLoad {
                    self.setSplitGridActive(true, scope: .sideBySide)
                }
                if !self.managedROIs.isEmpty { self.measureManagedROIs() }
                self.bumpDisplayRevision()
                if let customStatusMessage {
                    self.flashStatus(customStatusMessage)
                } else if dimsDiffer {
                    self.flashStatus("Loaded partner (\(loaded.width)×\(loaded.height) vs \(targetW)×\(targetH)) · open Spatial Workbench to auto-register or place landmarks")
                } else {
                    self.flashStatus("Comparing with \(self.arbitraryPartnerLabel ?? url.lastPathComponent) (\(loaded.channels.count) ch)")
                }
                self.requestRedraw()
            case .failure(let error):
                self.errorMessage = "Failed to load partner image: \(error.localizedDescription)"
                self.requestRedraw()
            }
        }
    }

    func clearExternalPartnerCompare() {
        compareToken += 1
        SpatialRegRunSequenceStore.invalidate(for: self)
        activeSpatialRegProcess?.cancel()
        activeSpatialRegProcess = nil
        activeSpatialRegTask?.cancel()
        activeSpatialRegTask = nil
        isRefittingRegistration = false
        setComparePartnerFolderIndex(nil)
        if splitGrid && splitGridScope == .sideBySide {
            setSplitGridActive(false, scope: .both)
        }
        compareMode = .off
        compareBundle = nil
        compareSource = nil
        arbitraryPartnerURL = nil
        arbitraryPartnerLabel = nil
        rawPartnerSourceURL = nil
        rawPartnerPhysicalSizeUm = nil
        partnerChannelStates = []
        partnerLiveWarpMode = .manualNudge
        activeWarpField = nil
        loadedBUnwarpJURL = nil
        loadedBUnwarpJWarpField = nil
        standaloneRegistrationReport = nil
        standaloneErrorMap = nil
        warpFieldGeneration += 1
        spatialGeneration += 1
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
            confirmDiscardUnsavedWorkIfNeeded(onProceed: { [weak self] in
                self?.openSpatialBundle(at: url, autoOpenWorkbench: false)
            })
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
                            maskPlane32: primary.maskPlane32,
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
                                if loadedPartner.width > 0 && loadedPartner.height > 0 {
                                    partner = loadedPartner
                                } else {
                                    partnerWarning = "Partner image “\(qURL.lastPathComponent)” has empty dimensions"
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
                self.spatialMaskAId = payload.spatial.maskA != nil ? payload.spatial.maskAId : nil
                self.spatialMaskBId = payload.spatial.maskB != nil ? payload.spatial.maskBId : nil
                self.spatialBundleDefaultMaskAId = self.spatialMaskAId
                self.spatialBundleDefaultMaskBId = self.spatialMaskBId
                self.spatialBundleDefaultMaskAURL = payload.spatial.maskA?.url.resolvingSymlinksInPath().standardizedFileURL
                self.spatialBundleDefaultMaskBURL = payload.spatial.maskB?.url.resolvingSymlinksInPath().standardizedFileURL
                self.isSpatialMaskDiffStaleForActiveSelection = false
                self.refreshSpatialMaskHarmonization()
                // Darkroom-first clean open: if a registered partner image exists, open unobstructed into Split-Wipe
                // (masks & 280k RNA stay 1-click away in the top ribbon / sidebar so nuclei shine immediately!).
                self.showDualMaskOverlay = (payload.partner == nil && payload.spatial.maskA != nil && payload.spatial.maskB != nil)
                if self.showDualMaskOverlay {
                    self.showMasks = true
                }
                self.showSpatialPoints = false
                self.spatialHiddenGeneIDs = []
                if let em = payload.spatial.errorMap {
                    self.registrationErrorMaxUm = max(0.5, min(25.0, em.p95ErrorUm > 0.05 ? em.p95ErrorUm * 1.25 : 2.0))
                }
                if let partner = payload.partner {
                    self.compareBundle = partner
                    self.compareSource = .externalPartner
                    self.arbitraryPartnerURL = payload.spatial.partnerImageURL
                    self.rawPartnerSourceURL = payload.spatial.partnerImageURL.map { pURL in
                        let raw = pURL.deletingLastPathComponent().appendingPathComponent("partner_raw.tif")
                        return FileManager.default.fileExists(atPath: raw.path) ? raw : pURL
                    }
                    self.rawPartnerPhysicalSizeUm = partner.physicalSizeXUm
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
                    if let savedNudge = payload.spatial.registration?.manualNudge {
                        self.partnerNudge = savedNudge
                    } else if let partner = payload.partner {
                        self.partnerNudge = Self.autoSeedPartnerNudge(primary: payload.primary, partner: partner)
                    } else {
                        self.partnerNudge = .identity
                    }
                }
                self.partnerLiveWarpMode = .manualNudge
                self.activeWarpField = nil
                self.loadedBUnwarpJURL = nil
                self.loadedBUnwarpJWarpField = nil
                self.standaloneRegistrationReport = nil
                self.standaloneErrorMap = nil
                self.warpFieldGeneration += 1
                self.bigWarpLandmarks = payload.spatial.bigWarpLandmarks
                self.isPlacingLandmark = false
                self.showBigWarpLandmarks = false
                self.pendingFixedPoint = nil
                self.lastRefitStatus = nil
                self.spatialRefitStatus = nil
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

    func refreshSpatialMaskDiffStaleState() {
        guard let sb = spatialBundle, sb.maskDiff != nil else {
            isSpatialMaskDiffStaleForActiveSelection = false
            return
        }
        let curAURL = spatialMaskA?.url.resolvingSymlinksInPath().standardizedFileURL
        let curBURL = spatialMaskB?.url.resolvingSymlinksInPath().standardizedFileURL
        let matchesA = (spatialMaskAId == spatialBundleDefaultMaskAId)
            && (spatialBundleDefaultMaskAURL == nil || curAURL == spatialBundleDefaultMaskAURL)
        let matchesB = (spatialMaskBId == spatialBundleDefaultMaskBId)
            && (spatialBundleDefaultMaskBURL == nil || curBURL == spatialBundleDefaultMaskBURL)
        isSpatialMaskDiffStaleForActiveSelection = !(matchesA && matchesB)
    }

    func selectSpatialMaskA(id: String?) {
        guard let sb = spatialBundle else { return }
        guard id != spatialMaskAId else { return }
        if autoSaveROIsAndMasks && hasPendingOrActiveAutoSaveWork {
            flushPendingAutoSaveSidecarIfNeeded(synchronous: true)
        }
        let previousID = spatialMaskAId
        spatialMaskAToken += 1
        guard let id, let desc = sb.maskDescriptors.first(where: { $0.id == id }) else {
            spatialMaskAId = nil
            let oldURL = spatialMaskA?.url.standardizedFileURL
            let matchingIDs = Set(
                maskLayers
                    .filter { layer in
                        (layer.name == "Spatial Mask A" && (layer.source == .spatial || layer.source == .dips))
                            || (oldURL != nil && layer.url?.standardizedFileURL == oldURL)
                    }
                    .map(\.id)
            )
            // Never silently discard dirty user-edited layers when auto-save is off or a flush did not finish;
            // detach them as standalone edited layers and only remove clean Spatial Mask A layers.
            var staleIDs = Set<UUID>()
            for lid in matchingIDs {
                if dirtyMaskLayerIDs.contains(lid),
                   let idx = maskLayers.firstIndex(where: { $0.id == lid }) {
                    let existingNames = Set(maskLayers.map(\.name))
                    let base = "Spatial Mask A (Edited)"
                    var uniqueName = base
                    if existingNames.contains(uniqueName) {
                        var n = 2
                        while existingNames.contains("\(base) #\(n)") { n += 1 }
                        uniqueName = "\(base) #\(n)"
                    }
                    if maskLayers[idx].name == "Spatial Mask A" {
                        maskLayers[idx].name = uniqueName
                    }
                    maskLayers[idx].source = .imported
                } else {
                    staleIDs.insert(lid)
                }
            }
            let removedActive = activeMaskLayerID.map { staleIDs.contains($0) } ?? false
            let removedBundleSource = bundleMaskSourceLayerID.map { staleIDs.contains($0) } ?? false
            if !staleIDs.isEmpty {
                for layer in maskLayers where staleIDs.contains(layer.id) {
                    if let u = layer.url, Self.isFieldglassGeneratedMaskURL(u) {
                        removedMaskLayerPaths.insert(u.standardizedFileURL.path)
                    }
                }
                maskLayers.removeAll { staleIDs.contains($0.id) }
                for lid in staleIDs {
                    maskPlanes32ByID.removeValue(forKey: lid)
                    effectiveMask32Cache.removeValue(forKey: lid)
                    customColoredMaskLayerIDs.remove(lid)
                }
            }
            if let oldURL {
                for (layerID, plane32) in maskPlanes32ByID
                where plane32.url.standardizedFileURL == oldURL && !dirtyMaskLayerIDs.contains(layerID) {
                    maskPlanes32ByID.removeValue(forKey: layerID)
                    effectiveMask32Cache.removeValue(forKey: layerID)
                }
            }
            effectiveMask32Cache.removeAll()
            lastMaskStats = nil
            lastMaskStatsFingerprint = nil
            spatialMaskA = nil
            refreshSpatialMaskDiffStaleState()
            refreshSpatialMaskHarmonization()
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
        spatialMaskAId = id
        refreshSpatialMaskDiffStaleState()
        loadSpatialMask(
            descriptor: desc,
            bundleURL: sb.bundleURL,
            fallbackW: sb.manifest.widthPx,
            fallbackH: sb.manifest.heightPx,
            isA: true,
            previousID: previousID
        )
    }

    func selectSpatialMaskB(id: String?) {
        guard let sb = spatialBundle else { return }
        guard id != spatialMaskBId else { return }
        let previousID = spatialMaskBId
        spatialMaskBToken += 1
        guard let id, let desc = sb.maskDescriptors.first(where: { $0.id == id }) else {
            spatialMaskBId = nil
            if let oldURL = spatialMaskB?.url.standardizedFileURL {
                for (layerID, plane32) in maskPlanes32ByID where plane32.url.standardizedFileURL == oldURL {
                    maskPlanes32ByID.removeValue(forKey: layerID)
                    effectiveMask32Cache.removeValue(forKey: layerID)
                }
            }
            spatialMaskB = nil
            refreshSpatialMaskDiffStaleState()
            refreshSpatialMaskHarmonization()
            showDualMaskOverlay = false
            spatialMaskGeneration += 1
            bumpMaskLayerVersion()
            requestRedraw()
            return
        }
        spatialMaskBId = id
        refreshSpatialMaskDiffStaleState()
        loadSpatialMask(
            descriptor: desc,
            bundleURL: sb.bundleURL,
            fallbackW: sb.manifest.widthPx,
            fallbackH: sb.manifest.heightPx,
            isA: false,
            previousID: previousID
        )
    }

    private func loadedSpatialMaskID(for mask: MaskPlane?, preferredID: String?, in bundle: SpatialBundle?) -> String? {
        guard let mask, let bundle else { return nil }
        let loadedURL = mask.url.resolvingSymlinksInPath().standardizedFileURL
        if let preferredID,
           let desc = bundle.maskDescriptors.first(where: { $0.id == preferredID }),
           SpatialCompanionLoader.resolveRelative(desc.path, in: bundle.bundleURL)?.resolvingSymlinksInPath().standardizedFileURL == loadedURL {
            return preferredID
        }
        return bundle.maskDescriptors.first(where: {
            SpatialCompanionLoader.resolveRelative($0.path, in: bundle.bundleURL)?.resolvingSymlinksInPath().standardizedFileURL == loadedURL
        })?.id
    }

    private func loadSpatialMask(
        descriptor: SpatialMaskDescriptor,
        bundleURL: URL,
        fallbackW: Int,
        fallbackH: Int,
        isA: Bool,
        previousID: String?
    ) {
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
                    if self.autoSaveROIsAndMasks && self.hasPendingOrActiveAutoSaveWork {
                        self.flushPendingAutoSaveSidecarIfNeeded(synchronous: true)
                    }
                    self.spatialMaskA = mask
                    self.lastMaskStats = nil
                    self.lastMaskStatsFingerprint = nil
                    if let idx = self.maskLayers.firstIndex(where: { $0.name == "Spatial Mask A" && ($0.source == .spatial || $0.source == .dips) }) {
                        let oldLayer = self.maskLayers[idx]
                        let oldID = oldLayer.id
                        let wasActive = (self.activeMaskLayerID == oldID)
                        let wasBundleSource = (self.bundleMaskSourceLayerID == oldID)
                        let plane16 = mask.toUInt16TIFFPlane()
                        let curation = Self.loadMaskCurationSidecar(forMaskURL: mask.url)
                        let newLayer = SegmentationMaskLayer(
                            id: UUID(),
                            name: "Spatial Mask A",
                            source: .spatial,
                            url: mask.url,
                            plane: plane16,
                            objectCount: mask.uniqueCellCount,
                            isVisible: oldLayer.isVisible,
                            colorARGB: oldLayer.colorARGB,
                            roiScopeLabel: mask.maxLabelID > UInt32(UInt16.max) ? "32-bit Spatial" : "Full Image",
                            excludedCellIDs: curation.excluded,
                            flaggedCellIDs: curation.flagged,
                            cellClasses: curation.cellClasses,
                            predictedCellIDs: curation.predictedCellIDs,
                            predictedCellConfidences: curation.predictedCellConfidences,
                            hasUnverifiedLegacyCellClasses: curation.hasUnverifiedLegacyCellClasses
                        )
                        if self.dirtyMaskLayerIDs.contains(oldID) {
                            let existingNames = Set(self.maskLayers.map(\.name))
                            let base = "Spatial Mask A (Edited)"
                            var uniqueName = base
                            if existingNames.contains(uniqueName) {
                                var n = 2
                                while existingNames.contains("\(base) #\(n)") { n += 1 }
                                uniqueName = "\(base) #\(n)"
                            }
                            self.maskLayers[idx].name = uniqueName
                            self.maskLayers[idx].source = .imported
                            self.maskLayers[idx].isVisible = false
                            self.maskLayers.insert(newLayer, at: idx)
                        } else {
                            if let oldFGURL = oldLayer.url, Self.isFieldglassGeneratedMaskURL(oldFGURL) {
                                self.removedMaskLayerPaths.insert(oldFGURL.standardizedFileURL.path)
                            }
                            self.maskLayers[idx] = newLayer
                            self.maskPlanes32ByID.removeValue(forKey: oldID)
                            self.effectiveMask32Cache.removeValue(forKey: oldID)
                            if self.customColoredMaskLayerIDs.remove(oldID) != nil {
                                self.customColoredMaskLayerIDs.insert(newLayer.id)
                            }
                        }
                        self.maskPlanes32ByID[newLayer.id] = mask
                        self.effectiveMask32Cache.removeValue(forKey: newLayer.id)
                        if wasActive {
                            self.activeMaskLayerID = newLayer.id
                        }
                        if wasActive || wasBundleSource {
                            let eff32 = self.effectiveMask32Plane(for: newLayer)
                            let eff = eff32?.toUInt16TIFFPlane() ?? plane16
                            self.attachMaskPlane(
                                eff,
                                url: mask.url,
                                cellCount: newLayer.activeObjectCount,
                                sourceLayerID: newLayer.id,
                                forceShowMasks: self.showMasks,
                                mask32: eff32
                            )
                            self.rebindSpotCellIDsToActiveMask()
                            if self.showMaskManager { self.extractActiveMaskStats() }
                        }
                    } else {
                        self.effectiveMask32Cache.removeAll()
                    }
                    self.setSelectedCell(id32: nil)
                    self.refreshSpatialMaskHarmonization()
                } else {
                    self.spatialMaskB = mask
                    self.refreshSpatialMaskHarmonization()
                    if self.spatialMaskA != nil {
                        self.showDualMaskOverlay = true
                        self.showMasks = true
                    }
                }
                self.refreshSpatialMaskDiffStaleState()
                self.spatialMaskGeneration += 1
                self.bumpMaskLayerVersion()
                self.requestRedraw()
            case .failure(let error):
                if isA {
                    self.spatialMaskAId = self.loadedSpatialMaskID(for: self.spatialMaskA, preferredID: previousID, in: self.spatialBundle)
                } else {
                    self.spatialMaskBId = self.loadedSpatialMaskID(for: self.spatialMaskB, preferredID: previousID, in: self.spatialBundle)
                }
                self.refreshSpatialMaskDiffStaleState()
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
        if showDualMaskOverlay {
            showMasks = true
        }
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
        if let selROIID = selectedPriorityROIID,
           let roi = sb.priorityROIs.first(where: { $0.id == selROIID }) {
            let r = roi.rectPx
            let cx = Double(coord.x)
            let cy = Double(coord.y)
            if cx < r.x || cy < r.y || cx >= r.x + r.width || cy >= r.y + r.height {
                selectedPriorityROIID = nil
            }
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
        guard let b = bundle, let overlay = b.stitchOverlay else { return nil }
        if b.overviewDownsampleFactor > 1, b.width > 0, b.height > 0 {
            let sx = b.originalWidth.map { Double($0) / Double(b.width) } ?? Double(b.overviewDownsampleFactor)
            let sy = b.originalHeight.map { Double($0) / Double(b.height) } ?? Double(b.overviewDownsampleFactor)
            return overlay.reconstructPixelProvenance(x: Double(p.x) * sx, y: Double(p.y) * sy)
        }
        return overlay.reconstructPixelProvenance(x: Double(p.x), y: Double(p.y))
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
        guard let b = bundle, let em = activeErrorMap else { return nil }
        return em.errorUm(atImageX: Double(p.x), y: Double(p.y), imageWidth: b.width, imageHeight: b.height)
    }

    // MARK: - Live GPU Registration Nudge, Live Affine/TPS/bUnwarpJ Warp, Multi-Channel Partner & BigWarp Landmarks

    /// Computes the 3×3 inverse transform rows (`fixed_xy -> partner_src_xy`) for 60 fps Metal GPU compositing.
    /// Automatically serves `lastAffineFit.inverseMatrix3x3` when in `.landmarkAffine` (or `.landmarkTPS` fallback with 3 pts),
    /// and centers mismatched-dimension partners cleanly via independent `(fixedWidth, fixedHeight)` / `(partnerWidth, partnerHeight)`.
    func partnerNudgeMatrix3x3() -> (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>) {
        guard compareSource == .externalPartner, let b = bundle else {
            return (
                SIMD4<Float>(1, 0, 0, 0),
                SIMD4<Float>(0, 1, 0, 0),
                SIMD4<Float>(0, 0, 1, 0)
            )
        }
        if partnerLiveWarpMode == .landmarkAffine, let inv = lastAffineFit?.inverseMatrix3x3PixelCenter {
            return inv
        }
        if partnerLiveWarpMode == .landmarkTPS, activeWarpField == nil, let inv = lastAffineFit?.inverseMatrix3x3PixelCenter {
            return inv
        }
        let pW = Double(compareBundle?.width ?? b.width)
        let pH = Double(compareBundle?.height ?? b.height)
        return partnerNudge.inverseMatrixRows(
            fixedWidth: Double(b.width),
            fixedHeight: Double(b.height),
            partnerWidth: pW,
            partnerHeight: pH
        )
    }

    /// Maps a primary/canvas image coordinate `(fx, fy)` to the exact moving-partner pixel coordinate `(mx, my)`
    /// under the active live GPU warp mode (Manual Nudge, Live Affine, Live TPS, or bUnwarpJ field).
    func partnerCanvasToMovingPoint(_ ip: CGPoint) -> CGPoint {
        if isPartnerWarpFieldActive, let field = activeWarpField {
            let pt = field.sampleMovingCoord(fixedX: Double(ip.x) - 0.5, fixedY: Double(ip.y) - 0.5)
            if pt.x.isFinite && pt.y.isFinite {
                return CGPoint(x: pt.x + 0.5, y: pt.y + 0.5)
            }
        }
        let (r0, r1, r2) = partnerNudgeMatrix3x3()
        let x = Double(ip.x)
        let y = Double(ip.y)
        let mx = Double(r0.x) * x + Double(r0.y) * y + Double(r0.z)
        let my = Double(r1.x) * x + Double(r1.y) * y + Double(r1.z)
        let mw = Double(r2.x) * x + Double(r2.y) * y + Double(r2.z)
        guard mx.isFinite && my.isFinite else { return ip }
        if abs(mw) > 1e-6 && abs(mw - 1.0) > 1e-6 {
            return CGPoint(x: mx / mw, y: my / mw)
        }
        return CGPoint(x: mx, y: my)
    }

    /// Forward-maps a raw partner pixel coordinate `(movingX, movingY)` into canvas image space for landmark overlay display.
    func partnerMovingToCanvasPoint(movingX: Double, movingY: Double) -> CGPoint {
        if isPartnerWarpFieldActive, let field = activeWarpField,
           field.gridWidth >= 2, field.gridHeight >= 2,
           field.packedRG32.count >= field.gridWidth * field.gridHeight * 2 {
            // Two-stage exact inverse of `field.sampleMovingCoord(fixedX:fixedY:)`:
            // 1) Coarse grid nearest-node seed across the RG32 lattice, 2) Damped Newton-Raphson refinement.
            let gw = field.gridWidth
            let gh = field.gridHeight
            let maxFX = Double(max(1, field.fixedWidth - 1))
            let maxFY = Double(max(1, field.fixedHeight - 1))
            var bestGX = 0
            var bestGY = 0
            var bestDist2 = Double.infinity
            for gy in 0..<gh {
                let rowOff = gy * gw
                for gx in 0..<gw {
                    let i = (rowOff + gx) * 2
                    let mx = Double(field.packedRG32[i])
                    let my = Double(field.packedRG32[i + 1])
                    guard mx.isFinite, my.isFinite else { continue }
                    let dx = mx - movingX
                    let dy = my - movingY
                    let d2 = dx * dx + dy * dy
                    if d2 < bestDist2 {
                        bestDist2 = d2
                        bestGX = gx
                        bestGY = gy
                    }
                }
            }
            var fx = Double(bestGX) * maxFX / Double(gw - 1)
            var fy = Double(bestGY) * maxFY / Double(gh - 1)
            var cur = field.sampleMovingCoord(fixedX: fx, fixedY: fy)
            var rx = cur.x - movingX
            var ry = cur.y - movingY
            var err2 = rx * rx + ry * ry
            let h = 0.5
            for _ in 0..<12 {
                if err2 < 1e-8 { break }
                let xLo = max(0.0, fx - h)
                let xHi = min(maxFX, fx + h)
                let yLo = max(0.0, fy - h)
                let yHi = min(maxFY, fy + h)
                let dxSpan = max(1e-6, xHi - xLo)
                let dySpan = max(1e-6, yHi - yLo)
                let pxLo = field.sampleMovingCoord(fixedX: xLo, fixedY: fy)
                let pxHi = field.sampleMovingCoord(fixedX: xHi, fixedY: fy)
                let pyLo = field.sampleMovingCoord(fixedX: fx, fixedY: yLo)
                let pyHi = field.sampleMovingCoord(fixedX: fx, fixedY: yHi)
                let j00 = (pxHi.x - pxLo.x) / dxSpan
                let j10 = (pxHi.y - pxLo.y) / dxSpan
                let j01 = (pyHi.x - pyLo.x) / dySpan
                let j11 = (pyHi.y - pyLo.y) / dySpan
                let det = j00 * j11 - j01 * j10
                guard det.isFinite, abs(det) > 1e-10 else { break }
                let stepX = -(j11 * rx - j01 * ry) / det
                let stepY = -(-j10 * rx + j00 * ry) / det
                guard stepX.isFinite, stepY.isFinite else { break }
                var improved = false
                for alpha in [1.0, 0.5, 0.25, 0.1] {
                    let nx = min(max(0.0, fx + alpha * stepX), maxFX)
                    let ny = min(max(0.0, fy + alpha * stepY), maxFY)
                    let next = field.sampleMovingCoord(fixedX: nx, fixedY: ny)
                    let nrx = next.x - movingX
                    let nry = next.y - movingY
                    let nerr2 = nrx * nrx + nry * nry
                    if nerr2 < err2 {
                        fx = nx
                        fy = ny
                        cur = next
                        rx = nrx
                        ry = nry
                        err2 = nerr2
                        improved = true
                        break
                    }
                }
                if !improved { break }
            }
            if let b = bundle, field.fixedWidth > 1, field.fixedHeight > 1,
               (field.fixedWidth != b.width || field.fixedHeight != b.height) {
                let scaleX = Double(max(1, b.width - 1)) / maxFX
                let scaleY = Double(max(1, b.height - 1)) / maxFY
                return CGPoint(x: fx * scaleX + 0.5, y: fy * scaleY + 0.5)
            }
            return CGPoint(x: fx + 0.5, y: fy + 0.5)
        }
        if (partnerLiveWarpMode == .landmarkAffine || (partnerLiveWarpMode == .landmarkTPS && activeWarpField == nil)),
           let fit = lastAffineFit {
            let t = fit.transform(movingX: movingX, movingY: movingY)
            if t.x.isFinite && t.y.isFinite {
                return CGPoint(x: t.x, y: t.y)
            }
        }
        let (r0, r1, _) = partnerNudgeMatrix3x3()
        let a00 = Double(r0.x), a01 = Double(r0.y), a02 = Double(r0.z)
        let a10 = Double(r1.x), a11 = Double(r1.y), a12 = Double(r1.z)
        let det = a00 * a11 - a01 * a10
        guard det.isFinite && abs(det) > 1e-12 else {
            return CGPoint(x: movingX, y: movingY)
        }
        let dx = movingX - a02
        let dy = movingY - a12
        let fx = (a11 * dx - a01 * dy) / det
        let fy = (-a10 * dx + a00 * dy) / det
        guard fx.isFinite && fy.isFinite else { return CGPoint(x: movingX, y: movingY) }
        return CGPoint(x: fx, y: fy)
    }

    /// Switches live 60 fps Metal GPU warp mode (`Manual | Live Affine | Live TPS | bUnwarpJ`) and syncs `activeWarpField`.
    func setPartnerLiveWarpMode(_ mode: PartnerLiveWarpMode) {
        if mode == .externalField && loadedBUnwarpJWarpField == nil {
            presentImportBUnwarpJTransformPanel()
            return
        }
        let changed = (partnerLiveWarpMode != mode)
        partnerLiveWarpMode = mode
        refreshActiveWarpField()
        if compareSource == .externalPartner && compareMode == .off && !splitGrid && canCompare {
            compareMode = .anaglyph
            compareGeneration += 1
        }
        if changed {
            invalidateQuantitativeCachesForPartnerTransformChange()
        }
        requestRedraw()
    }

    /// Recomputes `activeWarpField` (TPS from active landmarks or cached bUnwarpJ field) and bumps `warpFieldGeneration`.
    func refreshActiveWarpField() {
        var warpFieldChanged = false
        switch partnerLiveWarpMode {
        case .manualNudge, .landmarkAffine:
            if activeWarpField != nil {
                activeWarpField = nil
                warpFieldGeneration += 1
                warpFieldChanged = true
            }
        case .landmarkTPS:
            if let b = bundle, let cb = compareBundle {
                let next = BigWarpCSV.fitTPSField(
                    landmarks: bigWarpLandmarks,
                    fixedWidth: b.width,
                    fixedHeight: b.height,
                    movingWidth: cb.width,
                    movingHeight: cb.height,
                    gridSize: 96,
                    regularization: 1.0
                )
                if next != activeWarpField {
                    activeWarpField = next
                    warpFieldGeneration += 1
                    warpFieldChanged = true
                }
            } else if activeWarpField != nil {
                activeWarpField = nil
                warpFieldGeneration += 1
                warpFieldChanged = true
            }
        case .externalField:
            if activeWarpField != loadedBUnwarpJWarpField {
                activeWarpField = loadedBUnwarpJWarpField
                warpFieldGeneration += 1
                warpFieldChanged = true
            }
        }
        if warpFieldChanged {
            invalidateQuantitativeCachesForPartnerTransformChange()
        }
    }

    /// Cleanly switches between Off / Wipe / Residual / Anaglyph / Overlay from the Registration Workbench,
    /// leaving Side-by-Side Split Grid automatically when needed.
    func selectRegistrationCompareMode(_ mode: StageCompareMode) {
        if splitGrid {
            setSplitGridActive(false, preserveLandmarkMode: isPlacingLandmark)
        }
        setCompare(mode)
    }

    /// Activates synchronized 2-up Side-by-Side view (Left = Primary Fixed, Right = Partner Moving),
    /// preserving active landmark placement so pairing nuclei is effortless even across mismatched dimensions.
    func activateSideBySideCompare() {
        guard hasExternalPartnerChannels else {
            flashStatus("Load a Partner image (⌃⌘D) first for Side-by-Side compare")
            return
        }
        if isSideBySideCompareActive {
            setSplitGridActive(false, scope: .both, preserveLandmarkMode: isPlacingLandmark)
        } else {
            setSplitGridActive(true, scope: .sideBySide, preserveLandmarkMode: isPlacingLandmark)
            flashStatus("Side-by-Side compare · Left: Fixed Primary · Right: Moving Partner")
        }
    }

    // MARK: - Synced 2-Up Folder Compare (Shared 60 fps B/W/γ Lock)

    /// Opens `partnerURL` in synchronized 2-Up Side-by-Side Compare beside the active Primary image
    /// without forcing `.advanced` workspace mode.
    func openFolderTwoUpCompare(partnerURL: URL, lockContrast: Bool = true) {
        guard bundle != nil else {
            open(urls: [partnerURL])
            return
        }
        syncPartnerContrastWithPrimary = lockContrast
        let stdPath = partnerURL.standardizedFileURL.resolvingSymlinksInPath().path
        let matchedIdx = folderTIFFs.firstIndex {
            $0.standardizedFileURL.resolvingSymlinksInPath().path == stdPath
        }
        setComparePartnerFolderIndex(matchedIdx)
        let contrastSuffix = lockContrast ? " (Shared B/W/γ)" : " (Independent B/W/γ)"
        loadExternalPartnerImage(
            url: partnerURL,
            label: partnerURL.lastPathComponent,
            defaultMode: .off,
            forceAdvancedMode: false,
            activateSideBySideOnLoad: true,
            customStatusMessage: "2-Up Compare: \(partnerURL.lastPathComponent)\(contrastSuffix)"
        )
    }

    /// Cycles the right-hand 2-Up Compare pane through `folderTIFFs` (skipping the pinned Primary index when `folderTIFFs.count > 1`).
    func stepComparePartnerInFolder(by delta: Int) {
        let count = folderTIFFs.count
        guard count > 1 else {
            flashStatus("No other images in folder for 2-Up Compare")
            return
        }
        let primaryIdx: Int? = {
            if let idx = folderIndex, folderTIFFs.indices.contains(idx) { return idx }
            guard let pURL = bundle?.sourceURLs.first ?? bundle?.channels.first?.plane.url else { return nil }
            let std = pURL.standardizedFileURL.resolvingSymlinksInPath().path
            return folderTIFFs.firstIndex { $0.standardizedFileURL.resolvingSymlinksInPath().path == std }
        }()
        let stepDir = delta >= 0 ? 1 : -1
        let base = comparePartnerFolderIndex ?? primaryIdx ?? (stepDir > 0 ? -1 : 0)
        var candidate = ((base + delta) % count + count) % count
        if let pIdx = primaryIdx, candidate == pIdx {
            candidate = ((candidate + stepDir) % count + count) % count
        }
        if let currentPartnerIdx = comparePartnerFolderIndex, candidate == currentPartnerIdx {
            flashStatus("Only 1 other FOV in folder")
            return
        }
        openFolderTwoUpCompare(partnerURL: folderTIFFs[candidate], lockContrast: syncPartnerContrastWithPrimary)
    }

    /// Cleanly swaps the Left (Primary) and Right (Partner) images while preserving 2-Up Compare and `syncPartnerContrastWithPrimary`.
    func swapTwoUpPrimaryAndPartner() {
        guard let primaryURL = bundle?.sourceURLs.first ?? bundle?.channels.first?.plane.url,
              let partnerURL = arbitraryPartnerURL ?? rawPartnerSourceURL else {
            flashStatus("Open a 2-Up Compare partner first to swap panes")
            return
        }
        let primaryStd = primaryURL.standardizedFileURL.resolvingSymlinksInPath().path
        let partnerStd = partnerURL.standardizedFileURL.resolvingSymlinksInPath().path
        guard primaryStd != partnerStd else { return }

        let lockContrast = syncPartnerContrastWithPrimary
        pendingTwoUpPartnerAfterLoad = (url: primaryURL, lockContrast: lockContrast)
        if let partnerFolderIdx = folderTIFFs.firstIndex(where: {
            $0.standardizedFileURL.resolvingSymlinksInPath().path == partnerStd
        }) {
            openFolderImage(at: partnerFolderIdx)
        } else {
            reload(urls: [partnerURL])
        }
    }

    /// Exits 2-Up Side-by-Side Compare cleanly and releases any external partner opened for 2-Up compare.
    func closeFolderTwoUpCompare() {
        setComparePartnerFolderIndex(nil)
        if splitGrid && splitGridScope == .sideBySide {
            setSplitGridActive(false, scope: .both)
        }
        if compareSource == .externalPartner && spatialBundle == nil {
            clearExternalPartnerCompare()
        }
        flashStatus("Closed 2-Up Compare")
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

    func setPartnerChannelWindow(_ index: Int, black: UInt16, white: UInt16, recordUndo: Bool = true) {
        guard partnerChannelStates.indices.contains(index) else { return }
        if recordUndo {
            recordCoalescedUndo("Adjust Partner Ch \(index + 1) Window")
        }
        let (lo, hi) = AppModel.safeWindow(min(black, white), max(black, white))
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
        let (lo, hi) = AppModel.safeWindow(s.p01, s.p999)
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
        let rawLo = UInt16(clamping: Int((Double(s.median) + span * 0.06).rounded()))
        let (lo, hi) = AppModel.safeWindow(rawLo, s.p999)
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
            if splitGrid && splitGridScope != .sideBySide {
                setSplitGridActive(false, preserveLandmarkMode: true)
            }
            if !splitGrid && compareMode == .wipe {
                setCompare(.anaglyph)
            }
            exitAllInteractiveModes(keeping: "landmark")
            isPlacingLandmark = true
            showBigWarpLandmarks = true
            pendingFixedPoint = nil
            if isSideBySideCompareActive {
                flashStatus("Landmark mode (Side-by-Side): click Fixed nucleus on Left (Primary), then Moving on Right (Partner)")
            } else {
                flashStatus("Landmark mode: click Fixed nucleus on Primary, then Moving nucleus on Partner")
            }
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
    /// Supports both single-canvas compare modes (Anaglyph/Overlay/Wipe) and Side-by-Side 2-Up mode,
    /// mapping moving coordinates through the active live GPU transform (Manual/Affine/TPS/bUnwarpJ)
    /// and clamping strictly against the partner's own `(partnerW, partnerH)` dimensions.
    func handleLandmarkClick(atDevice devicePoint: CGPoint) -> Bool {
        guard isPlacingLandmark, let b = bundle, let tileIdx = localize(devicePoint).tile else { return false }
        let tiles = renderTiles
        let clickedTile = tiles.indices.contains(tileIdx) ? tiles[tileIdx] : nil
        let ip = imagePoint(fromDevice: devicePoint)
        guard ip.x >= 0, ip.y >= 0, ip.x < Double(b.width), ip.y < Double(b.height) else { return false }

        if let fixed = pendingFixedPoint {
            // In Side-by-Side mode, clicking Primary again cleanly repositions the pending Fixed point.
            if isSideBySideCompareActive, clickedTile?.source == .primary {
                pendingFixedPoint = ip
                flashStatus(String(format: "Updated Fixed Pt-%d at (%.1f, %.1f) — click Moving nucleus on Partner (right) · Esc cancels", bigWarpLandmarks.count, ip.x, ip.y))
                requestRedraw()
                return true
            }
            let mapped = partnerCanvasToMovingPoint(ip)
            let pW = Double(compareBundle?.width ?? b.width)
            let pH = Double(compareBundle?.height ?? b.height)
            let movingPt = CGPoint(
                x: min(max(mapped.x, 0.0), max(0.0, pW - 1.0)),
                y: min(max(mapped.y, 0.0), max(0.0, pH - 1.0))
            )
            addLandmarkPair(fixedPx: fixed, movingPx: movingPt)
            pendingFixedPoint = nil
        } else {
            if isSideBySideCompareActive, clickedTile?.source == .partner {
                flashStatus("Click the Fixed nucleus on the Primary (left) pane first, then Moving on Partner (right)")
                return true
            }
            pendingFixedPoint = ip
            flashStatus(String(format: "Fixed Pt-%d set at (%.1f, %.1f) — click Moving nucleus%@ · Esc cancels",
                               bigWarpLandmarks.count, ip.x, ip.y,
                               isSideBySideCompareActive ? " on Partner (right)" : ""))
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
        refreshActiveWarpField()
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

    // MARK: - Fiji bUnwarpJ Transform Import (Live 60 fps GPU Elastic Warp Preview)

    func presentImportBUnwarpJTransformPanel() {
        guard bundle != nil else {
            flashStatus("Open a primary image (and partner image) before importing a bUnwarpJ transform")
            return
        }
        let panel = NSOpenPanel()
        panel.title = "Import Fiji bUnwarpJ Transform (.txt)"
        panel.message = "Choose a Fiji bUnwarpJ raw dense or cubic B-spline transform (*_direct_transf.txt / *_transf.txt) for live 60 fps GPU preview"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.plainText, .data]
        if let dir = loadedBUnwarpJURL?.deletingLastPathComponent()
            ?? spatialBundle?.bundleURL
            ?? arbitraryPartnerURL?.deletingLastPathComponent()
            ?? bundle?.sourceDirectory {
            panel.directoryURL = dir
        }
        if panel.runModal() == .OK, let url = panel.url {
            importBUnwarpJTransform(from: url)
        }
    }

    func importBUnwarpJTransform(from url: URL) {
        guard let b = bundle else {
            errorMessage = "Open a primary image before importing a bUnwarpJ transform."
            return
        }
        let movingW = compareBundle?.width ?? b.width
        let movingH = compareBundle?.height ?? b.height
        do {
            let field = try BUnwarpJCodec.loadWarpField(
                from: url,
                fixedWidth: b.width,
                fixedHeight: b.height,
                movingWidth: movingW,
                movingHeight: movingH,
                gridSize: 96
            )
            loadedBUnwarpJURL = url
            loadedBUnwarpJWarpField = field
            activeWarpField = field
            partnerLiveWarpMode = .externalField
            warpFieldGeneration += 1
            if compareSource == .externalPartner && compareMode == .off && !splitGrid && canCompare {
                compareMode = .anaglyph
                compareGeneration += 1
            }
            invalidateQuantitativeCachesForPartnerTransformChange()
            requestRedraw()
            flashStatus("Loaded bUnwarpJ transform (\(url.lastPathComponent)) — live 60 fps GPU warp active")
        } catch {
            errorMessage = "Could not load bUnwarpJ transform: \(error.localizedDescription)"
        }
    }

    // MARK: - 1-Click In-App dips-spatial Registration & .fgspatial Bundle Export

    private func setSpatialRefitStatus(_ message: String?) {
        spatialRefitStatus = message
        lastRefitStatus = message
    }

    /// Cancels an active `dips-spatial register` subprocess cleanly (full process-tree termination).
    func cancelSpatialRegistration() {
        SpatialRegRunSequenceStore.invalidate(for: self)
        activeSpatialRegProcess?.cancel()
        activeSpatialRegProcess = nil
        activeSpatialRegTask?.cancel()
        activeSpatialRegTask = nil
        isRefittingRegistration = false
        setSpatialRefitStatus("Registration cancelled")
        flashStatus("Cancelled dips-spatial registration")
    }

    /// Compatibility alias invoking `runAutoRegisterPartnerWithDIPSSpatial` with the active backend selection.
    func refitRegistrationViaDipsSpatial() {
        runAutoRegisterPartnerWithDIPSSpatial(backend: registrationBackend.rawValue, saveAsBundle: false)
    }

    func refitRegistrationWithDIPSSpatial() {
        runAutoRegisterPartnerWithDIPSSpatial(backend: registrationBackend.rawValue, saveAsBundle: false)
    }

    /// Runs `dips-spatial register` (or `dips spatial register`) on ANY loaded Primary + External Partner pair
    /// (works both inside an existing `.fgspatial` bundle AND on standalone 2-image pairs loaded via `⌃⌘D`!).
    ///
    /// - Passes each image's real calibrated pixel size (`--fixed-px-um` and `--moving-px-um`).
    /// - Passes `--backend <backend>` and `--bunwarpj-transform <url>` when supported by the installed CLI.
    /// - Passes `--bigwarp-landmarks` when landmarks exist, and `--landmarks-only` ONLY when explicitly toggled.
    /// - Streams live progress text into `spatialRefitStatus` with Cancel support.
    /// - Automatically reloads `moving_warped.tif` + `registration_error_um.f32bin` + `registration.json` back onto the canvas.
    func runAutoRegisterPartnerWithDIPSSpatial(backend: String, saveAsBundle: Bool = false) {
        recomputeLandmarkAffineFit()
        guard let primary = bundle else {
            setSpatialRefitStatus("Open a primary image before running dips-spatial registration")
            return
        }
        guard compareSource == .externalPartner, let livePartner = compareBundle else {
            setSpatialRefitStatus("Load a Partner image (⌃⌘D) or .fgspatial bundle first")
            return
        }
        guard let command = DIPSRunner.findDipsSpatialCommand() else {
            let msg = "dips-spatial CLI not found in PATH — live Swift affine/TPS preview remains active locally"
            setSpatialRefitStatus(msg)
            flashStatus(msg)
            return
        }

        // Cancel any previous in-flight run cleanly before launching a new one.
        activeSpatialRegProcess?.cancel()
        activeSpatialRegProcess = nil
        activeSpatialRegTask?.cancel()
        activeSpatialRegTask = nil

        let fm = FileManager.default
        let isBundleMode = (spatialBundle != nil)
        let bundleSnapshot = spatialBundle

        // Determine working output directory (in-place for `.fgspatial`, or per-pair cache dir for standalone 2-image pairs).
        let outDir: URL
        let imagesDir: URL
        let targetWarpedPartnerURL: URL
        let partnerRawURL: URL
        let landmarksURL: URL
        let regURL: URL
        let isNonTIFFBundlePartner: Bool

        if let sb = bundleSnapshot, let sbPartnerURL = sb.partnerImageURL {
            outDir = sb.bundleURL
            imagesDir = sbPartnerURL.deletingLastPathComponent()
            let ext = sbPartnerURL.pathExtension.lowercased()
            isNonTIFFBundlePartner = (ext != "tif" && ext != "tiff")
            targetWarpedPartnerURL = isNonTIFFBundlePartner
                ? imagesDir.appendingPathComponent("partner.tif")
                : sbPartnerURL
            partnerRawURL = imagesDir.appendingPathComponent("partner_raw.tif")
            landmarksURL = sb.bigWarpLandmarksURL
            regURL = sb.registrationURL
        } else {
            let cacheRoot = fm.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Caches/Fieldglass/SpatialRegister", isDirectory: true)
            let pKey = "\(primary.sourceURLs.first?.standardizedFileURL.path ?? primary.title)|\(rawPartnerSourceURL?.standardizedFileURL.path ?? arbitraryPartnerURL?.standardizedFileURL.path ?? livePartner.title)"
            var hash: UInt64 = 0xcbf29ce484222325
            for byte in pKey.utf8 {
                hash ^= UInt64(byte)
                hash &*= 0x100000001b3
            }
            let slug = (arbitraryPartnerLabel ?? livePartner.title)
                .replacingOccurrences(of: "[^A-Za-z0-9._-]+", with: "_", options: .regularExpression)
                .prefix(28)
            outDir = cacheRoot.appendingPathComponent("\(slug)_\(String(format: "%08llx", hash & 0xFFFF_FFFF))", isDirectory: true)
            imagesDir = outDir.appendingPathComponent("images", isDirectory: true)
            isNonTIFFBundlePartner = false
            targetWarpedPartnerURL = imagesDir.appendingPathComponent("partner.tif")
            partnerRawURL = imagesDir.appendingPathComponent("partner_raw.tif")
            landmarksURL = outDir.appendingPathComponent("bigwarp_landmarks.csv")
            regURL = outDir.appendingPathComponent("registration.json")
        }

        // Snapshot existing `z_alignment` JSON bytes before refit so 2D re-registration never drops 3D axial alignment.
        let preservedZAlignmentData: Data? = {
            guard fm.fileExists(atPath: regURL.path),
                  let data = try? Data(contentsOf: regURL),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let zObj = obj["z_alignment"], !(zObj is NSNull) else { return nil }
            return try? JSONSerialization.data(withJSONObject: zObj, options: [])
        }()

        // Resolve real calibrated physical pixel sizes independently for Fixed and Moving;
        // never silently invent a microscope-specific scale (e.g. Xenium 0.2125 µm/px) when uncalibrated.
        let resolvedFixedPxUm: Double? = {
            if let px = primary.physicalSizeXUm, px.isFinite, px > 0 { return px }
            if let px = bundleSnapshot?.manifest.pixelSizeUm, px.isFinite, px > 0 { return px }
            return nil
        }()
        let resolvedMovingPxUm: Double? = {
            if let rawUm = rawPartnerPhysicalSizeUm, rawUm.isFinite, rawUm > 0 { return rawUm }
            if let px = livePartner.physicalSizeXUm, px.isFinite, px > 0 { return px }
            return resolvedFixedPxUm
        }()
        let fixedPxUm: Double = resolvedFixedPxUm ?? 1.0
        let movingPxUm: Double = resolvedMovingPxUm ?? 1.0
        let uncalibratedFallbackNote = resolvedFixedPxUm == nil ? " (uncalibrated — 1.0 px scale)" : ""

        let fixedDapiChannel: Int = primary.channels.firstIndex(where: {
            $0.label.lowercased().contains("dapi") || $0.wavelengthNm == 405
        }) ?? 0
        let movingDapiChannel: Int = bundleSnapshot?.manifest.partnerDapiChannel
            ?? livePartner.channels.firstIndex(where: {
                $0.label.lowercased().contains("dapi") || $0.wavelengthNm == 405
            })
            ?? 0

        let landmarksSnapshot = bigWarpLandmarks
        let activeLandmarksCount = landmarksSnapshot.filter(\.active).count
        let explicitLandmarksOnly = registrationLandmarksOnly && activeLandmarksCount >= 3
        let bunwarpjURLSnapshot = loadedBUnwarpJURL
        let liveWarpModeSnapshot = partnerLiveWarpMode
        let effectiveBackend: String = {
            if partnerLiveWarpMode == .externalField,
               let buURL = bunwarpjURLSnapshot,
               fm.fileExists(atPath: buURL.path) {
                return "bunwarpj"
            }
            return backend
        }()
        let nudgeSnapshot = partnerNudge
        let rawPartnerSnapshot = rawPartnerSourceURL ?? arbitraryPartnerURL
        let primarySourceURLs = primary.sourceURLs
        let bundlePrimaryURL = bundleSnapshot?.primaryImageURL
        let bundlePartnerURL = bundleSnapshot?.partnerImageURL
        let bundleManifest = bundleSnapshot?.manifest
        let executable = command.executable
        let prefixArgs = command.prefixArguments

        let startLoadToken = loadToken
        let startSpatialToken = spatialLoadToken
        let regSeq = SpatialRegRunSequenceStore.next(for: self)

        isRefittingRegistration = true
        let backendDisplay = effectiveBackend == "bunwarpj"
            ? "bUnwarpJ"
            : (RegistrationBackendOption(rawValue: effectiveBackend)?.displayName ?? effectiveBackend)
        setSpatialRefitStatus("Preparing inputs for dips-spatial (\(backendDisplay))\(uncalibratedFallbackNote)…")

        struct AutoRegOutcome: Sendable {
            let exitCode: Int32
            let cancelled: Bool
            let output: String
            let reloadedPartner: ChannelBundle?
            let updatedManifest: SpatialManifest?
            let updatedRegistration: SpatialRegistrationReport?
            let reloadedErrorMap: SpatialErrorMap?
            let replaceError: String?
            let warpedPartnerURL: URL
        }

        final class ProcessCancelBox: @unchecked Sendable {
            private let lock = NSLock()
            private var process: DIPSRunningProcess?
            private var cancelledFlag = false

            var isCancelled: Bool {
                lock.withLock { cancelledFlag }
            }

            func attach(_ proc: DIPSRunningProcess) -> Bool {
                let shouldKill: Bool = lock.withLock {
                    if cancelledFlag { return true }
                    process = proc
                    return false
                }
                if shouldKill {
                    proc.cancel()
                    return false
                }
                return true
            }

            func detach(_ proc: DIPSRunningProcess) {
                lock.withLock {
                    if process === proc { process = nil }
                }
            }

            func cancel() {
                let proc: DIPSRunningProcess? = lock.withLock {
                    cancelledFlag = true
                    let p = process
                    process = nil
                    return p
                }
                proc?.cancel()
            }
        }
        let cancelBox = ProcessCancelBox()

        let reportProgress: @MainActor @Sendable (String) -> Void = { [weak self] line in
            guard let self,
                  self.isRefittingRegistration,
                  self.loadToken == startLoadToken,
                  self.spatialLoadToken == startSpatialToken,
                  SpatialRegRunSequenceStore.isLatest(regSeq, for: self) else { return }
            self.setSpatialRefitStatus(line)
        }
        let registerProcess: @MainActor @Sendable (DIPSRunningProcess, String) -> Void = { [weak self] proc, status in
            guard let self,
                  self.loadToken == startLoadToken,
                  self.spatialLoadToken == startSpatialToken,
                  SpatialRegRunSequenceStore.isLatest(regSeq, for: self),
                  !cancelBox.isCancelled else {
                proc.cancel()
                return
            }
            self.activeSpatialRegProcess = proc
            self.setSpatialRefitStatus(status)
        }
        let clearProcess: @MainActor @Sendable (DIPSRunningProcess) -> Void = { [weak self] proc in
            if self?.activeSpatialRegProcess === proc {
                self?.activeSpatialRegProcess = nil
            }
        }

        let workTask = Task { [weak self] in
            let detachedWorker = Task.detached(priority: .userInitiated) { () -> AutoRegOutcome in
                func cancelledOutcome(_ output: String = "") -> AutoRegOutcome {
                    AutoRegOutcome(
                        exitCode: -1, cancelled: true, output: output,
                        reloadedPartner: nil, updatedManifest: nil, updatedRegistration: nil,
                        reloadedErrorMap: nil, replaceError: nil, warpedPartnerURL: targetWarpedPartnerURL
                    )
                }
                if Task.isCancelled || cancelBox.isCancelled {
                    return cancelledOutcome()
                }
                let fm = FileManager.default
                do {
                    try fm.createDirectory(at: imagesDir, withIntermediateDirectories: true)
                } catch {
                    return AutoRegOutcome(
                        exitCode: -1, cancelled: false,
                        output: "Could not create registration working folder: \(error.localizedDescription)",
                        reloadedPartner: nil, updatedManifest: nil, updatedRegistration: nil,
                        reloadedErrorMap: nil, replaceError: nil, warpedPartnerURL: targetWarpedPartnerURL
                    )
                }

                // 1. Resolve/stage Fixed TIFF input (non-TIFFs & multi-file folders staged losslessly as 16-bit TIFF).
                let resolvedFixedURL: URL
                let distinctPrimaryURLs = Set(primarySourceURLs.map(\.standardizedFileURL))
                if let bp = bundlePrimaryURL, fm.fileExists(atPath: bp.path),
                   ["tif", "tiff"].contains(bp.pathExtension.lowercased()) {
                    resolvedFixedURL = bp
                } else if distinctPrimaryURLs.count == 1,
                          let single = distinctPrimaryURLs.first,
                          fm.fileExists(atPath: single.path),
                          ["tif", "tiff"].contains(single.pathExtension.lowercased()) {
                    resolvedFixedURL = single
                } else {
                    let stagedFixed = imagesDir.appendingPathComponent("primary_fixed.tif")
                    do {
                        try HeadlessExporter.writeRaw16BitTIFF(
                            bundle: primary,
                            to: stagedFixed,
                            showRaw: false,
                            preserveAllChannels: true
                        )
                        resolvedFixedURL = stagedFixed
                    } catch {
                        return AutoRegOutcome(
                            exitCode: -1, cancelled: false,
                            output: "Failed staging fixed image as 16-bit TIFF: \(error.localizedDescription)",
                            reloadedPartner: nil, updatedManifest: nil, updatedRegistration: nil,
                            reloadedErrorMap: nil, replaceError: nil, warpedPartnerURL: targetWarpedPartnerURL
                        )
                    }
                }

                if Task.isCancelled || cancelBox.isCancelled {
                    return cancelledOutcome()
                }

                // 2. Preserve un-warped Partner as a real 16-bit TIFF `partner_raw.tif` so repeated runs NEVER double-warp.
                if !fm.fileExists(atPath: partnerRawURL.path) {
                    let tmpBackup = imagesDir.appendingPathComponent(".partner_raw_\(UUID().uuidString.prefix(8)).tmp.tif")
                    let srcPartnerFile = bundlePartnerURL ?? rawPartnerSnapshot
                    let srcIsTIFF = srcPartnerFile.map {
                        ["tif", "tiff"].contains($0.pathExtension.lowercased()) && fm.fileExists(atPath: $0.path)
                    } ?? false
                    do {
                        if srcIsTIFF, let src = srcPartnerFile {
                            try fm.copyItem(at: src, to: tmpBackup)
                        } else {
                            try HeadlessExporter.writeRaw16BitTIFF(
                                bundle: livePartner,
                                to: tmpBackup,
                                showRaw: false,
                                preserveAllChannels: true
                            )
                        }
                        try fm.moveItem(at: tmpBackup, to: partnerRawURL)
                    } catch {
                        return AutoRegOutcome(
                            exitCode: -1, cancelled: false,
                            output: "Failed preparing partner_raw.tif backup: \(error.localizedDescription)",
                            reloadedPartner: nil, updatedManifest: nil, updatedRegistration: nil,
                            reloadedErrorMap: nil, replaceError: nil, warpedPartnerURL: targetWarpedPartnerURL
                        )
                    }
                }

                if Task.isCancelled || cancelBox.isCancelled {
                    return cancelledOutcome()
                }

                // 3. Persist current BigWarp landmarks (if any) & manual nudge snapshot.
                if !landmarksSnapshot.isEmpty {
                    do {
                        try SpatialCompanionLoader.saveBigWarpLandmarks(landmarksSnapshot, to: landmarksURL)
                    } catch {
                        return AutoRegOutcome(
                            exitCode: -1, cancelled: false,
                            output: "Failed writing BigWarp landmarks CSV: \(error.localizedDescription)",
                            reloadedPartner: nil, updatedManifest: nil, updatedRegistration: nil,
                            reloadedErrorMap: nil, replaceError: nil, warpedPartnerURL: targetWarpedPartnerURL
                        )
                    }
                }
                if isBundleMode {
                    try? SpatialCompanionLoader.saveManualNudge(nudgeSnapshot, toRegistrationURL: regURL)
                }

                if Task.isCancelled || cancelBox.isCancelled {
                    return cancelledOutcome()
                }

                // 4. Probe `register --help` once to check `--backend` and `--bunwarpj-transform` CLI flag support cleanly.
                let helpText = Self.probeRegisterHelp(executable: executable, prefixArguments: prefixArgs)
                let supportsBackendFlag = helpText.contains("--backend")
                let supportsBUnwarpJFlag = helpText.contains("--bunwarpj-transform")

                var args: [String] = prefixArgs + [
                    "register",
                    resolvedFixedURL.path,
                    partnerRawURL.path,
                    "--out-dir", outDir.path,
                    "--fixed-px-um", String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), fixedPxUm),
                    "--moving-px-um", String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), movingPxUm),
                    "--fixed-channel", "\(fixedDapiChannel)",
                    "--moving-channel", "\(movingDapiChannel)",
                ]

                if supportsBackendFlag {
                    let resolvedBackend = Self.resolveBackendCLIValue(effectiveBackend, helpText: helpText)
                    args.append(contentsOf: ["--backend", resolvedBackend])
                }

                if (effectiveBackend.lowercased() == "bunwarpj" || liveWarpModeSnapshot == .externalField),
                   let buURL = bunwarpjURLSnapshot,
                   fm.fileExists(atPath: buURL.path),
                   supportsBUnwarpJFlag {
                    args.append(contentsOf: ["--bunwarpj-transform", buURL.path])
                }

                if !landmarksSnapshot.isEmpty && fm.fileExists(atPath: landmarksURL.path) {
                    args.append(contentsOf: ["--bigwarp-landmarks", landmarksURL.path])
                }

                let fallbackLandmarksOnly = (!supportsBackendFlag && (effectiveBackend == "bigwarp-tps" || effectiveBackend == "tps") && activeLandmarksCount >= 3)
                if explicitLandmarksOnly || fallbackLandmarksOnly {
                    args.append("--landmarks-only")
                }

                // 5. Launch streaming subprocess via DIPSRunner.start (with live progress updates & Cancel handle).
                final class OutputCollector: @unchecked Sendable {
                    private let lock = NSLock()
                    private var chunks: [String] = []
                    func append(_ text: String) {
                        lock.withLock { chunks.append(text) }
                    }
                    var combined: String {
                        lock.withLock { chunks.joined() }
                    }
                }
                let collector = OutputCollector()

                if Task.isCancelled || cancelBox.isCancelled {
                    return cancelledOutcome()
                }

                let running: DIPSRunningProcess
                do {
                    running = try DIPSRunner.start(
                        executable: executable,
                        arguments: args,
                        workingDirectory: outDir
                    ) { chunk in
                        collector.append(chunk)
                        let lines = chunk
                            .split(whereSeparator: \.isNewline)
                            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                            .filter { !$0.isEmpty && !$0.hasPrefix("{") && !$0.hasPrefix("}") && !$0.hasPrefix("\"") }
                        if let latest = lines.last {
                            let clipped = latest.count > 120 ? String(latest.prefix(117)) + "…" : latest
                            Task { await reportProgress(clipped) }
                        }
                    }
                } catch {
                    return AutoRegOutcome(
                        exitCode: -1, cancelled: false,
                        output: "Launch failed: \(error.localizedDescription)",
                        reloadedPartner: nil, updatedManifest: nil, updatedRegistration: nil,
                        reloadedErrorMap: nil, replaceError: nil, warpedPartnerURL: targetWarpedPartnerURL
                    )
                }

                guard cancelBox.attach(running) else {
                    _ = await running.waitForExit()
                    return cancelledOutcome(collector.combined)
                }

                await registerProcess(running, "Running dips-spatial register (\(backendDisplay))…")

                let exitCode = await running.waitForExit()
                cancelBox.detach(running)
                await clearProcess(running)

                if Task.isCancelled || cancelBox.isCancelled {
                    return AutoRegOutcome(
                        exitCode: exitCode, cancelled: true, output: collector.combined,
                        reloadedPartner: nil, updatedManifest: nil, updatedRegistration: nil,
                        reloadedErrorMap: nil, replaceError: nil, warpedPartnerURL: targetWarpedPartnerURL
                    )
                }

                guard exitCode == 0 else {
                    return AutoRegOutcome(
                        exitCode: exitCode, cancelled: false, output: collector.combined,
                        reloadedPartner: nil, updatedManifest: nil, updatedRegistration: nil,
                        reloadedErrorMap: nil, replaceError: nil, warpedPartnerURL: targetWarpedPartnerURL
                    )
                }

                // 6. Atomically install `moving_warped.tif` -> `images/partner.tif`.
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

                // Update bundle manifest if original partner was non-TIFF (e.g. `.ims`).
                var updatedManifest: SpatialManifest? = nil
                if isBundleMode && isNonTIFFBundlePartner && replaceErr == nil && fm.fileExists(atPath: targetWarpedPartnerURL.path) {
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

                if Task.isCancelled || cancelBox.isCancelled {
                    return cancelledOutcome(collector.combined)
                }

                ChannelLoader.invalidateCaches()
                let reloadedPartner = try? SpatialCompanionLoader.loadPartnerChannels(
                    at: targetWarpedPartnerURL,
                    manifest: updatedManifest ?? bundleManifest
                )

                // Persist identity manual_nudge AND preserve prior `z_alignment` in registration.json.
                if fm.fileExists(atPath: regURL.path) {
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

                return AutoRegOutcome(
                    exitCode: 0,
                    cancelled: false,
                    output: collector.combined,
                    reloadedPartner: reloadedPartner,
                    updatedManifest: updatedManifest,
                    updatedRegistration: updatedReg,
                    reloadedErrorMap: freshMap,
                    replaceError: replaceErr,
                    warpedPartnerURL: targetWarpedPartnerURL
                )
            }

            final class WeakSpatialModelRef: @unchecked Sendable {
                weak var value: AppModel?
                init(_ value: AppModel?) { self.value = value }
            }
            let weakModelRef = WeakSpatialModelRef(self)
            let outcome = await withTaskCancellationHandler {
                await detachedWorker.value
            } onCancel: {
                cancelBox.cancel()
                detachedWorker.cancel()
                Task { @MainActor in
                    guard let model = weakModelRef.value, SpatialRegRunSequenceStore.isLatest(regSeq, for: model) else { return }
                    model.activeSpatialRegProcess?.cancel()
                    model.activeSpatialRegProcess = nil
                }
            }

            guard let self else { return }
            let isLatestRun = SpatialRegRunSequenceStore.isLatest(regSeq, for: self)
            guard isLatestRun,
                  !Task.isCancelled, !outcome.cancelled,
                  self.loadToken == startLoadToken,
                  self.spatialLoadToken == startSpatialToken else {
                if isLatestRun {
                    self.isRefittingRegistration = false
                    self.activeSpatialRegTask = nil
                }
                return
            }
            self.isRefittingRegistration = false
            self.activeSpatialRegTask = nil

            if outcome.exitCode == 0 {
                if let replaceErr = outcome.replaceError {
                    let msg = "dips-spatial succeeded but replacing partner.tif failed: \(replaceErr)"
                    self.setSpatialRefitStatus(msg)
                    self.flashStatus(msg)
                    return
                }

                if let newPartner = outcome.reloadedPartner {
                    self.compareBundle = newPartner
                    self.compareSource = .externalPartner
                    self.arbitraryPartnerURL = outcome.warpedPartnerURL
                    if self.partnerChannelStates.count != newPartner.channels.count {
                        self.initPartnerChannelStates(from: newPartner, manifest: self.spatialBundle?.manifest)
                    }
                    if self.compareMode == .off && !self.splitGrid {
                        self.compareMode = .anaglyph
                    }
                    self.compareGeneration += 1
                }

                // Clear live GPU warp & nudge because `partner.tif` is now baked cleanly into primary pixel space!
                withImplicitUndoSuppressed {
                    self.partnerNudge = .identity
                }
                self.partnerLiveWarpMode = .manualNudge
                self.activeWarpField = nil
                self.warpFieldGeneration += 1
                self.clearUndoHistory()

                if let freshMap = outcome.reloadedErrorMap {
                    self.registrationErrorMaxUm = max(0.5, min(25.0, freshMap.p95ErrorUm > 0.05 ? freshMap.p95ErrorUm * 1.25 : 2.0))
                }

                if let currentSB = self.spatialBundle, currentSB.bundleURL == outDir {
                    let finalReg = outcome.updatedRegistration ?? currentSB.registration
                    let finalErrorMap: SpatialErrorMap? = {
                        if let m = outcome.reloadedErrorMap { return m }
                        if let existing = currentSB.errorMap,
                           FileManager.default.fileExists(atPath: existing.url.path) {
                            return try? SpatialCompanionLoader.loadErrorMap(at: existing.url, width: existing.width, height: existing.height)
                        }
                        return currentSB.errorMap
                    }()
                    self.spatialBundle = SpatialBundle(
                        bundleURL: currentSB.bundleURL,
                        manifest: outcome.updatedManifest ?? currentSB.manifest,
                        primaryImageURL: currentSB.primaryImageURL,
                        partnerImageURL: outcome.warpedPartnerURL,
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
                } else {
                    self.standaloneRegistrationReport = outcome.updatedRegistration
                    self.standaloneErrorMap = outcome.reloadedErrorMap
                }

                self.spatialGeneration += 1
                self.invalidateQuantitativeCachesForPartnerTransformChange()
                if let updated = outcome.updatedRegistration {
                    let med = updated.medianErrorUm.map { String(format: "%.3f µm", $0) } ?? "—"
                    let p95 = updated.p95ErrorUm.map { String(format: "%.3f µm", $0) } ?? "—"
                    self.setSpatialRefitStatus("Registration succeeded · Median \(med) · P95 \(p95)")
                } else {
                    self.setSpatialRefitStatus("dips-spatial registration completed")
                }
                self.flashStatus(self.spatialRefitStatus ?? "Registration complete")
                self.requestRedraw()
                if saveAsBundle {
                    self.presentExportSpatialBundlePanel()
                }
            } else {
                let tail = outcome.output.split(whereSeparator: \.isNewline).last.map(String.init) ?? "exit \(outcome.exitCode)"
                self.setSpatialRefitStatus("dips-spatial exited \(outcome.exitCode): \(tail)")
            }
        }
        activeSpatialRegTask = workTask
    }

    /// Exports the currently loaded Primary + Registered Partner + Landmarks + Error Map + Registration Report
    /// as a portable `fieldglass-spatial/v1` `.fgspatial` companion bundle folder.
    func presentExportSpatialBundlePanel() {
        guard bundle != nil else {
            flashStatus("Open a primary image first to export a .fgspatial bundle")
            return
        }
        let panel = NSSavePanel()
        panel.title = "Export .fgspatial Companion Bundle"
        panel.message = "Save Primary, Partner, BigWarp landmarks, and registration diagnostics as a self-contained .fgspatial bundle"
        let baseName = spatialBundle?.manifest.studyName ?? bundle?.title ?? "SpatialStudy"
        let cleanStem = baseName.hasSuffix(".fgspatial") ? baseName : "\(baseName).fgspatial"
        panel.nameFieldStringValue = cleanStem
        if let dir = spatialBundle?.bundleURL.deletingLastPathComponent() ?? bundle?.sourceDirectory {
            panel.directoryURL = dir
        }
        guard panel.runModal() == .OK, var destURL = panel.url else { return }
        if destURL.pathExtension.lowercased() != "fgspatial" {
            destURL = destURL.appendingPathExtension("fgspatial")
        }
        exportSpatialBundle(to: destURL)
    }

    func exportSpatialBundle(to destURL: URL) {
        guard let primary = bundle else { return }
        let partner = compareBundle
        let studyName = destURL.deletingPathExtension().lastPathComponent
        let existingSB = spatialBundle
        let landmarks = bigWarpLandmarks
        let nudge = partnerNudge
        let regReport = activeRegistrationReport
        let errMap = activeErrorMap
        let buURL = loadedBUnwarpJURL
        let rawPartner = rawPartnerSourceURL
        let partnerLabel = arbitraryPartnerLabel ?? existingSB?.manifest.partnerLabel ?? partner?.title
        let primaryLabel = existingSB?.manifest.primaryLabel ?? primary.title
        let partnerStatesSnapshot = partnerChannelStates
        let resolvedPxUm: Double? = {
            if let px = primary.physicalSizeXUm, px.isFinite, px > 0 { return px }
            if let px = existingSB?.manifest.pixelSizeUm, px.isFinite, px > 0 { return px }
            return nil
        }()
        let isUncalibratedExport = (resolvedPxUm == nil)
        let pxUm = resolvedPxUm ?? 1.0

        flashStatus("Exporting \(destURL.lastPathComponent)…")
        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) { () -> Result<URL, any Error> in
                Result {
                    let fm = FileManager.default
                    let imagesDir = destURL.appendingPathComponent("images", isDirectory: true)
                    try fm.createDirectory(at: imagesDir, withIntermediateDirectories: true)

                    // 1. Write primary.tif
                    let primaryOut = imagesDir.appendingPathComponent("primary.tif")
                    try HeadlessExporter.writeRaw16BitTIFF(
                        bundle: primary,
                        to: primaryOut,
                        showRaw: false,
                        preserveAllChannels: true
                    )

                    // 2. Write partner.tif (+ optional partner_raw.tif)
                    var partnerRelPath: String? = nil
                    if let partner {
                        let partnerOut = imagesDir.appendingPathComponent("partner.tif")
                        try HeadlessExporter.writeRaw16BitTIFF(
                            bundle: partner,
                            to: partnerOut,
                            showRaw: false,
                            preserveAllChannels: true
                        )
                        partnerRelPath = "images/partner.tif"
                        if let rawPartner, fm.fileExists(atPath: rawPartner.path),
                           ["tif", "tiff"].contains(rawPartner.pathExtension.lowercased()) {
                            let rawOut = imagesDir.appendingPathComponent("partner_raw.tif")
                            if rawOut.resolvingSymlinksInPath().standardizedFileURL != rawPartner.resolvingSymlinksInPath().standardizedFileURL {
                                if fm.fileExists(atPath: rawOut.path) { try? fm.removeItem(at: rawOut) }
                                try? fm.copyItem(at: rawPartner, to: rawOut)
                            }
                        }
                    }

                    // 3. Save BigWarp landmarks CSV
                    var bwRelPath: String? = nil
                    if !landmarks.isEmpty {
                        let bwOut = destURL.appendingPathComponent("bigwarp_landmarks.csv")
                        try SpatialCompanionLoader.saveBigWarpLandmarks(landmarks, to: bwOut)
                        bwRelPath = "bigwarp_landmarks.csv"
                    }

                    // 4. Copy bUnwarpJ transform if loaded
                    if let buURL, fm.fileExists(atPath: buURL.path) {
                        let buOut = destURL.appendingPathComponent("bunwarpj_transform.txt")
                        if buOut.resolvingSymlinksInPath().standardizedFileURL != buURL.resolvingSymlinksInPath().standardizedFileURL {
                            if fm.fileExists(atPath: buOut.path) { try? fm.removeItem(at: buOut) }
                            try? fm.copyItem(at: buURL, to: buOut)
                        }
                    }

                    // 5. Copy error map if present
                    var errMapRelPath: String? = nil
                    if let errMap, fm.fileExists(atPath: errMap.url.path) {
                        let errOut = destURL.appendingPathComponent("registration_error_um.f32bin")
                        if errOut.resolvingSymlinksInPath().standardizedFileURL != errMap.url.resolvingSymlinksInPath().standardizedFileURL {
                            if fm.fileExists(atPath: errOut.path) { try? fm.removeItem(at: errOut) }
                            try fm.copyItem(at: errMap.url, to: errOut)
                        }
                        errMapRelPath = "registration_error_um.f32bin"
                    }

                    // 5b. Copy deformation_field.npz if referenced by registration.json or present as a sibling
                    var deformRelPath: String? = nil
                    let sourceRegDict: [String: Any]? = {
                        let regCandidates: [URL] = [
                            existingSB?.registrationURL,
                            errMap?.url.deletingLastPathComponent().appendingPathComponent("registration.json")
                        ].compactMap { $0 }
                        for regCand in regCandidates {
                            if let data = try? Data(contentsOf: regCand),
                               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                                return obj
                            }
                        }
                        return nil
                    }()
                    let deformCandidates: [URL] = {
                        var list: [URL] = []
                        if let rawDeform = sourceRegDict?["deformation_field_path"] as? String {
                            if let regDir = existingSB?.registrationURL.deletingLastPathComponent(),
                               let u = SpatialCompanionLoader.resolveRelative(rawDeform, in: regDir) {
                                list.append(u)
                            }
                            if let sbURL = existingSB?.bundleURL,
                               let u = SpatialCompanionLoader.resolveRelative(rawDeform, in: sbURL) {
                                list.append(u)
                            }
                            if let errDir = errMap?.url.deletingLastPathComponent(),
                               let u = SpatialCompanionLoader.resolveRelative(rawDeform, in: errDir) {
                                list.append(u)
                            }
                        }
                        if let regDir = existingSB?.registrationURL.deletingLastPathComponent() {
                            list.append(regDir.appendingPathComponent("deformation_field.npz"))
                        }
                        if let sbURL = existingSB?.bundleURL {
                            list.append(sbURL.appendingPathComponent("deformation_field.npz"))
                        }
                        if let errDir = errMap?.url.deletingLastPathComponent() {
                            list.append(errDir.appendingPathComponent("deformation_field.npz"))
                        }
                        return list
                    }()
                    if let deformSrc = deformCandidates.first(where: { fm.fileExists(atPath: $0.path) }) {
                        let deformName = deformSrc.lastPathComponent.isEmpty ? "deformation_field.npz" : deformSrc.lastPathComponent
                        let deformOut = destURL.appendingPathComponent(deformName)
                        if deformOut.resolvingSymlinksInPath().standardizedFileURL != deformSrc.resolvingSymlinksInPath().standardizedFileURL {
                            if fm.fileExists(atPath: deformOut.path) { try? fm.removeItem(at: deformOut) }
                            try fm.copyItem(at: deformSrc, to: deformOut)
                        }
                        deformRelPath = deformName
                    }

                    // 6. Write registration.json
                    let regOut = destURL.appendingPathComponent("registration.json")
                    if let existingRegURL = existingSB?.registrationURL,
                       fm.fileExists(atPath: existingRegURL.path) {
                        if existingRegURL.resolvingSymlinksInPath().standardizedFileURL
                            != regOut.resolvingSymlinksInPath().standardizedFileURL {
                            if fm.fileExists(atPath: regOut.path) { try? fm.removeItem(at: regOut) }
                            try? fm.copyItem(at: existingRegURL, to: regOut)
                        }
                        if (errMapRelPath != nil || bwRelPath != nil || deformRelPath != nil),
                           let regData = try? Data(contentsOf: regOut),
                           var regDict = (try? JSONSerialization.jsonObject(with: regData)) as? [String: Any] {
                            if let rel = errMapRelPath, let em = errMap {
                                regDict["error_map_path"] = rel
                                regDict["error_map_width"] = em.width
                                regDict["error_map_height"] = em.height
                            }
                            if let bwRelPath {
                                regDict["bigwarp_landmarks_path"] = bwRelPath
                            }
                            if let deformRelPath {
                                regDict["deformation_field_path"] = deformRelPath
                            }
                            if let encoded = try? JSONSerialization.data(withJSONObject: regDict, options: [.prettyPrinted, .sortedKeys]) {
                                try? encoded.write(to: regOut, options: .atomic)
                            }
                        }
                    } else if let report = regReport {
                        var dict: [String: Any] = [:]
                        if let m = report.effectiveMethod { dict["registration_method"] = m }
                        if let v = report.medianErrorUm { dict["median_error_um"] = v }
                        if let v = report.p95ErrorUm { dict["p95_error_um"] = v }
                        if let v = report.maxErrorUm { dict["max_error_um"] = v }
                        if let v = report.matchedNuclei { dict["matched_nuclei"] = v }
                        if let v = report.unmatchedNuclei { dict["unmatched_nuclei"] = v }
                        if let v = report.ambiguousNuclei { dict["ambiguous_nuclei"] = v }
                        if let v = report.unresolvedFraction { dict["unresolved_fraction"] = v }
                        if let v = report.detectedRotationDeg { dict["detected_rotation_deg"] = v }
                        if let v = report.detectedFlipX { dict["detected_flip_x"] = v }
                        if let v = report.detectedFlipY { dict["detected_flip_y"] = v }
                        if let v = report.detectedScaleRatio { dict["detected_scale_ratio"] = v }
                        if let rel = errMapRelPath, let em = errMap {
                            dict["error_map_path"] = rel
                            dict["error_map_width"] = em.width
                            dict["error_map_height"] = em.height
                        }
                        if let bwRelPath { dict["bigwarp_landmarks_path"] = bwRelPath }
                        if let deformRelPath { dict["deformation_field_path"] = deformRelPath }
                        let encoded = try JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted, .sortedKeys])
                        try encoded.write(to: regOut, options: .atomic)
                    }
                    try SpatialCompanionLoader.saveManualNudge(nudge, toRegistrationURL: regOut)

                    // Read existing manifest.json before step 8 so in-place saves and copies both carry forward every existing key.
                    let existingManifestObj: [String: Any]? = {
                        guard let existingSB,
                              let existingData = try? Data(contentsOf: existingSB.bundleURL.appendingPathComponent("manifest.json")),
                              let existingObj = try? JSONSerialization.jsonObject(with: existingData) as? [String: Any] else {
                            return nil
                        }
                        return existingObj
                    }()

                    // 7. Preserve existing masks/transcripts/priority ROIs/adjudications/stitching metadata and any custom-path manifest assets
                    //    when exporting a copy of an open .fgspatial bundle to a different destination.
                    var relocatedManifestPaths: [String: String] = [:]
                    var relocatedMaskPathsByID: [String: String] = [:]
                    if let existingSB,
                       existingSB.bundleURL.resolvingSymlinksInPath().standardizedFileURL
                        != destURL.resolvingSymlinksInPath().standardizedFileURL {
                        let existingRoot = existingSB.bundleURL.resolvingSymlinksInPath().standardizedFileURL
                        let existingRootPath = existingRoot.path
                        let existingRootPrefix = existingRootPath.hasSuffix("/") ? existingRootPath : (existingRootPath + "/")
                        let bulkCopiedList = ["masks", "transcripts", "priority_rois.json", "adjudications.jsonl"]
                        let bulkCopiedTopLevel = Set(bulkCopiedList)
                        var claimedDestBySource: [String: String] = [:]

                        for subName in bulkCopiedList {
                            let srcItem = existingSB.bundleURL.appendingPathComponent(subName)
                            let dstItem = destURL.appendingPathComponent(subName)
                            if fm.fileExists(atPath: srcItem.path) {
                                if fm.fileExists(atPath: dstItem.path) { try? fm.removeItem(at: dstItem) }
                                try? fm.copyItem(at: srcItem, to: dstItem)
                            }
                        }

                        func copyManifestAsset(from srcURL: URL, fallbackRelPath: String, disambiguator: String? = nil) -> String? {
                            guard fm.fileExists(atPath: srcURL.path) else { return nil }
                            let stdSrc = srcURL.resolvingSymlinksInPath().standardizedFileURL
                            let insideExisting = stdSrc.path.hasPrefix(existingRootPrefix)
                            var relPath = insideExisting
                                ? String(stdSrc.path.dropFirst(existingRootPrefix.count))
                                : fallbackRelPath
                            var dstURL = destURL.appendingPathComponent(relPath)
                            var stdDst = dstURL.resolvingSymlinksInPath().standardizedFileURL
                            if stdDst == stdSrc {
                                claimedDestBySource[stdDst.path] = stdSrc.path
                                return relPath
                            }

                            let topComponent = relPath.split(separator: "/", maxSplits: 1).first.map(String.init) ?? ""
                            if insideExisting && bulkCopiedTopLevel.contains(topComponent) && fm.fileExists(atPath: dstURL.path) {
                                claimedDestBySource[stdDst.path] = stdSrc.path
                                return relPath
                            }

                            let collidesWithClaimed = claimedDestBySource[stdDst.path].map { $0 != stdSrc.path } ?? false
                            let collidesWithBundleFile = !insideExisting
                                && bulkCopiedTopLevel.contains(topComponent)
                                && fm.fileExists(atPath: existingSB.bundleURL.appendingPathComponent(relPath).path)
                            if collidesWithClaimed || collidesWithBundleFile {
                                let ext = dstURL.pathExtension
                                let stem = dstURL.deletingPathExtension().lastPathComponent
                                let dir = (relPath as NSString).deletingLastPathComponent
                                let rawTag = disambiguator.flatMap { $0.isEmpty ? nil : $0 } ?? String(UUID().uuidString.prefix(6))
                                let cleanedTag = rawTag.replacingOccurrences(of: "[^A-Za-z0-9._-]", with: "_", options: .regularExpression)
                                let tag = cleanedTag.isEmpty ? String(UUID().uuidString.prefix(6)) : cleanedTag
                                let uniqueName = ext.isEmpty ? "\(stem)_\(tag)" : "\(stem)_\(tag).\(ext)"
                                relPath = (dir.isEmpty || dir == ".") ? uniqueName : "\(dir)/\(uniqueName)"
                                dstURL = destURL.appendingPathComponent(relPath)
                                stdDst = dstURL.resolvingSymlinksInPath().standardizedFileURL
                            }

                            if claimedDestBySource[stdDst.path] != stdSrc.path {
                                do {
                                    try fm.createDirectory(at: dstURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                                    if fm.fileExists(atPath: dstURL.path) {
                                        try fm.removeItem(at: dstURL)
                                    }
                                    try fm.copyItem(at: stdSrc, to: dstURL)
                                    claimedDestBySource[stdDst.path] = stdSrc.path
                                } catch {
                                    return nil
                                }
                            }
                            return fm.fileExists(atPath: dstURL.path) ? relPath : nil
                        }

                        if let stitchURL = existingSB.stitchingMetadataURL,
                           let copiedRel = copyManifestAsset(from: stitchURL, fallbackRelPath: stitchURL.lastPathComponent) {
                            relocatedManifestPaths["stitching_metadata_path"] = copiedRel
                        }

                        let customPathKeys: [(key: String, fallbackDir: String)] = [
                            ("stitching_metadata_path", ""),
                            ("mask_diff_path", "masks"),
                            ("genes_path", "transcripts"),
                            ("points_path", "transcripts"),
                            ("priority_rois_path", ""),
                            ("adjudications_path", ""),
                        ]
                        if let existingObj = existingManifestObj {
                            for (key, fallbackDir) in customPathKeys {
                                guard relocatedManifestPaths[key] == nil,
                                      let rawPath = existingObj[key] as? String,
                                      let resolvedSrc = SpatialCompanionLoader.resolveRelative(rawPath, in: existingSB.bundleURL) else {
                                    continue
                                }
                                let fallback = fallbackDir.isEmpty
                                    ? resolvedSrc.lastPathComponent
                                    : "\(fallbackDir)/\(resolvedSrc.lastPathComponent)"
                                if let copiedRel = copyManifestAsset(from: resolvedSrc, fallbackRelPath: fallback) {
                                    relocatedManifestPaths[key] = copiedRel
                                } else if key == "adjudications_path",
                                          !resolvedSrc.resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix(existingRootPrefix) {
                                    relocatedManifestPaths[key] = "adjudications.jsonl"
                                }
                            }
                        }

                        for desc in existingSB.maskDescriptors {
                            if let resolvedMask = SpatialCompanionLoader.resolveRelative(desc.path, in: existingSB.bundleURL),
                               let copiedRel = copyManifestAsset(
                                   from: resolvedMask,
                                   fallbackRelPath: "masks/\(resolvedMask.lastPathComponent)",
                                   disambiguator: desc.id
                               ) {
                                relocatedMaskPathsByID[desc.id] = copiedRel
                            }
                        }
                    }

                    // 8. Write fieldglass-spatial/v1 manifest.json
                    var manifestObj: [String: Any] = [
                        "schema": SpatialManifest.expectedSchema,
                        "study_name": studyName,
                        "width_px": primary.width,
                        "height_px": primary.height,
                        "pixel_size_um": pxUm,
                        "primary_image": "images/primary.tif",
                        "primary_label": primaryLabel,
                        "primary_channels": primary.channels.map(\.label),
                        "registration_path": "registration.json",
                        "masks": [],
                        "adjudications_path": "adjudications.jsonl",
                    ]
                    if isUncalibratedExport {
                        manifestObj["pixel_size_uncalibrated"] = true
                    }
                    if existingSB != nil, let existingObj = existingManifestObj {
                        for carryKey in ["masks", "default_mask_a", "default_mask_b", "mask_diff_path",
                                         "genes_path", "points_path", "point_count", "priority_rois_path",
                                         "adjudications_path", "z_step_um", "partner_dapi_channel",
                                         "stitching_metadata_path", "spatialdata_zarr"] {
                            if let v = existingObj[carryKey] {
                                manifestObj[carryKey] = v
                            }
                        }
                    }
                    for (k, relPath) in relocatedManifestPaths {
                        manifestObj[k] = relPath
                    }
                    if !relocatedMaskPathsByID.isEmpty,
                       var maskEntries = manifestObj["masks"] as? [[String: Any]] {
                        for i in maskEntries.indices {
                            if let maskID = maskEntries[i]["id"] as? String,
                               let relocatedPath = relocatedMaskPathsByID[maskID] {
                                maskEntries[i]["path"] = relocatedPath
                            }
                        }
                        manifestObj["masks"] = maskEntries
                    }
                    let pWavelengths = primary.channels.compactMap(\.wavelengthNm)
                    if pWavelengths.count == primary.channels.count && !pWavelengths.isEmpty {
                        manifestObj["primary_wavelengths_nm"] = pWavelengths
                    }
                    if let partnerRelPath, let partner {
                        manifestObj["partner_image"] = partnerRelPath
                        if let partnerLabel { manifestObj["partner_label"] = partnerLabel }
                        let qNames = partnerStatesSnapshot.isEmpty ? partner.channels.map(\.label) : partnerStatesSnapshot.map(\.label)
                        manifestObj["partner_channels"] = qNames
                        let qNms = partnerStatesSnapshot.isEmpty
                            ? partner.channels.compactMap(\.wavelengthNm)
                            : partnerStatesSnapshot.compactMap(\.wavelengthNm)
                        if qNms.count == qNames.count && !qNms.isEmpty {
                            manifestObj["partner_wavelengths_nm"] = qNms
                        }
                    }
                    if let bwRelPath {
                        manifestObj["bigwarp_landmarks_path"] = bwRelPath
                    }
                    let manifestData = try JSONSerialization.data(withJSONObject: manifestObj, options: [.prettyPrinted, .sortedKeys])
                    try manifestData.write(to: destURL.appendingPathComponent("manifest.json"), options: .atomic)
                    return destURL
                }
            }.value

            guard let self else { return }
            switch result {
            case .success(let savedURL):
                let calSuffix = isUncalibratedExport ? " (uncalibrated — 1.0 px scale)" : ""
                self.flashStatus("Exported .fgspatial bundle to \(savedURL.lastPathComponent)\(calSuffix)")
                self.setSpatialRefitStatus("Saved \(savedURL.lastPathComponent)\(calSuffix)")
            case .failure(let error):
                self.errorMessage = "Could not export .fgspatial bundle: \(error.localizedDescription)"
            }
        }
    }

    private nonisolated static func probeRegisterHelp(executable: URL, prefixArguments: [String]) -> String {
        let proc = Process()
        proc.executableURL = executable
        proc.arguments = prefixArguments + ["register", "--help"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        proc.standardInput = FileHandle.nullDevice
        do {
            try proc.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            return String(data: data, encoding: .utf8) ?? ""
        } catch {
            return ""
        }
    }

    /// Maps our canonical backend token (`auto`, `bspline`, `optical-flow`, `bigwarp-tps`, `bunwarpj`) to the exact
    /// `--backend` choice advertised in `dips-spatial register --help`.
    private nonisolated static func resolveBackendCLIValue(_ backend: String, helpText: String) -> String {
        let lower = helpText.lowercased()
        switch backend {
        case "bspline":
            if lower.contains("bspline") { return "bspline" }
            if lower.contains("elastic") { return "elastic" }
            return "bspline"
        case "optical-flow", "optical_flow":
            if lower.contains("optical-flow") { return "optical-flow" }
            if lower.contains("optical_flow") { return "optical_flow" }
            if lower.contains("farneback") { return "farneback" }
            return "optical-flow"
        case "bigwarp-tps", "tps":
            if lower.contains("bigwarp-tps") { return "bigwarp-tps" }
            if lower.contains("bigwarp_tps") { return "bigwarp_tps" }
            if lower.contains("tps") { return "tps" }
            return "bigwarp-tps"
        case "bunwarpj":
            return lower.contains("bunwarpj") ? "bunwarpj" : "auto"
        default:
            return backend
        }
    }

    private nonisolated static func findDipsSpatialExecutable() -> URL? {
        DIPSRunner.findDipsSpatialExecutable()
    }
}
