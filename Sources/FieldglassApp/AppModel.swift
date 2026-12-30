import AppKit
import Foundation
import ImageIO
import Observation
import SwiftUI
import UniformTypeIdentifiers
import FieldglassCore

extension Notification.Name {
    static let fieldglassPreferencesDidChange = Notification.Name("FieldglassPreferencesDidChange")
    static let fieldglassHotKeyDidChange = Notification.Name("FieldglassHotKeyDidChange")
}

struct PixelCoord: Equatable, Sendable {
    var x: Int
    var y: Int
}

/// One channel's value under the cursor, taken from the plane currently displayed.
struct ChannelSample: Identifiable {
    let id: UUID
    let label: String
    let tint: ChannelTint
    let value: UInt16
    let isRaw: Bool
    let isVisible: Bool
}

/// Per-channel display settings saved before entering Depth-Color MIP mode so toggling off restores them losslessly.
struct DepthColorSavedChannelDisplay: Equatable, Sendable {
    let black: UInt16
    let white: UInt16
    let gamma: Float
    let lut: ChannelLUT
    let customName: String?
    let customPath: String?
}

/// Full view state carried from the QuickView HUD into the main window (no disk re-read, no texture doubling).
struct ViewStateSnapshot {
    let bundle: ChannelBundle
    let urls: [URL]
    let showClipOverlay: Bool
    let showMasks: Bool
    let showRaw: Bool
    let showScaleBar: Bool
    let splitGrid: Bool
    let scale: Double
    let center: CGPoint
    let isFitMode: Bool
    var zProjectionMode: ZProjectionKind = .max
    var preDepthColorDisplay: [DepthColorSavedChannelDisplay]? = nil
    var ruler: RulerLine? = nil
    var rulerLineWidthPx: Int = 1
    var rulerProfileMode: LineProfileViewMode = .both
    var compareMode: StageCompareMode = .off
    var wipePosition: Double = 0.5
    var maskRenderStyle: Int = 0
}

/// Distance ruler endpoints in continuous image-pixel coordinates (snapped to pixel centres).
struct RulerLine: Equatable, Sendable {
    var start: CGPoint
    var end: CGPoint
}

enum CellCounterTarget: String, CaseIterable, Identifiable, Sendable {
    case masks = "Cell Masks"
    case points = "Points"
    var id: String { rawValue }
}

/// Split-channel grid geometry: `count` tiles (N channels + 1 composite) laid out `cols × rows`.
struct GridLayout: Equatable {
    let cols: Int
    let rows: Int
    let count: Int
}

/// Source modality rendered inside a Split-Grid tile.
enum RenderTileSource: Int, Equatable {
    case primary = 0
    case partner = 1
    case mergedComposite = 2
}

/// Which modality channels appear in Split-Grid mode when a registered multi-channel partner is loaded.
enum SplitGridScope: String, CaseIterable, Equatable {
    case both = "All"
    case sideBySide = "Side-by-Side"
    case primaryOnly = "Primary"
    case partnerOnly = "Confocal"
}

/// One render tile in drawable pixels; `channelIndex == -1` renders the composite for `source`.
struct RenderTile: Equatable {
    let rect: CGRect
    let channelIndex: Int
    let source: RenderTileSource

    init(rect: CGRect, channelIndex: Int, source: RenderTileSource = .primary) {
        self.rect = rect
        self.channelIndex = channelIndex
        self.source = source
    }
}

/// Display mode for the live ruler profile panel.
enum LineProfileViewMode: String, CaseIterable {
    case curve1D = "1D"
    case strip2D = "2D"
    case both = "1D+2D"
}

/// Raw uint16 samples along the ruler (uniform Euclidean 1-px samples + perpendicular width band), one series per loaded channel.
struct LineProfile: Equatable {
    let points: [PixelCoord]
    let widthPx: Int
    /// Exact Euclidean length of the ruler in image pixels.
    let lengthPx: Double
    /// Calibrated physical Euclidean length in µm (`nil` when uncalibrated).
    let lengthUm: Double?
    /// Width-averaged raw uint16 values: `values[c][i]` = channel `c` at `points[i]`.
    let values: [[UInt16]]
    /// Straightened 2D strip: `stripValues[c][row * points.count + col]` (`row` in `0..<widthPx`, `col` in `0..<points.count`).
    let stripValues: [[UInt16]]

    func distancePx(at index: Int) -> Double {
        guard points.count > 1 else { return 0 }
        let clamped = min(max(index, 0), points.count - 1)
        return lengthPx * Double(clamped) / Double(points.count - 1)
    }

    func distanceUm(at index: Int) -> Double? {
        guard let lengthUm else { return nil }
        guard points.count > 1 else { return 0 }
        let clamped = min(max(index, 0), points.count - 1)
        return lengthUm * Double(clamped) / Double(points.count - 1)
    }
}

/// Unified single active sheet for `ContentView` so cross-sheet handoffs never collide or drop.
enum ActiveWorkbenchSheet: Identifiable, Equatable {
    case runner
    case stitchInspector
    case imsTileGrid
    case processInspector
    case zOrtho(ZOrthoRequest)
    case exportStudio(ExportCropScope)
    case spatialCompanion(SpatialWorkbenchTab)
    case roiManager
    case maskManager
    case spotManager
    case analysisStudio
    case shortcuts
    case preferences

    var id: String {
        switch self {
        case .runner: return "runner"
        case .stitchInspector: return "stitchInspector"
        case .imsTileGrid: return "imsTileGrid"
        case .processInspector: return "processInspector"
        case .zOrtho(let req): return "zOrtho-\(req.id)"
        case .exportStudio(let sc): return "exportStudio-\(sc.rawValue)"
        case .spatialCompanion(let tab): return "spatialCompanion-\(tab.rawValue)"
        case .roiManager: return "roiManager"
        case .maskManager: return "maskManager"
        case .spotManager: return "spotManager"
        case .analysisStudio: return "analysisStudio"
        case .shortcuts: return "shortcuts"
        case .preferences: return "preferences"
        }
    }
}

enum SpotsWorkspaceTab: String, CaseIterable, Identifiable {
    case layers = "Layers & Table"
    case inspector = "PSF & Overlap"
    var id: String { rawValue }
}

/// Spot layer metadata preserved across cropped workspace windows (`⇧⌘N`).
struct CroppedSpotRunMetadata: Sendable, Equatable {
    let runID: String
    let displayName: String
    let isVisible: Bool
    let colorARGB: UInt32
}

/// Parent display & overlay state carried cleanly into a cropped workspace window (`⇧⌘N`).
struct CroppedWorkspaceDisplayState: Sendable {
    var workspaceMode: WorkspaceComplexityMode = .advanced
    var activeInspectorTab: SidebarInspectorTab = .channels
    var showMasks: Bool = true
    var showManagedROIs: Bool = true
    var maskOpacity: Float = 0.85
    var maskRenderStyle: Int = 0
    var activeMaskLayerIndex: Int = 0
    var customColoredMaskIndices: Set<Int> = []
    var showSpotiflowOverlay: Bool = true
    var spotProbThreshold: Double = 0.5
    var spotMarkerStyle: Int = 0
    var spotColorMode: SpotColorMode = .channel
    var showScaleBar: Bool = true
    var showClipOverlay: Bool = false
    var showPixelGrid: Bool = false
    var spotRunMetadata: [CroppedSpotRunMetadata] = []
    var activeSpotRunID: String? = nil
    var spotChannelThresholds: [String: Double] = [:]
    var spotSyncWithImageChannels: Bool = true
    var hiddenSpotChannels: Set<String> = []
    var maskPlanes32ByID: [UUID: MaskPlane] = [:]
    var showRaw: Bool = false
    var hasManualCalibrationOverride: Bool = false
    var manualCalibrationZUm: Double? = nil
}

enum WorkspaceComplexityMode: String, CaseIterable, Identifiable, Sendable {
    case simple = "Simple"
    case advanced = "Advanced"
    var id: String { rawValue }
}

enum WorkspaceModePreference: String, CaseIterable, Identifiable, Sendable {
    case auto = "Auto (Smart)"
    case simple = "Always Simple"
    case advanced = "Always Advanced"
    var id: String { rawValue }
}

enum SidebarInspectorTab: String, CaseIterable, Identifiable, Sendable {
    case channels = "Channels"
    case layers = "Layers"
    case tools = "Tools"
    var id: String { rawValue }
}

typealias DetectCompanionQC = SpotiflowReader.DetectCompanionQC

struct PendingProjectRestore {
    let session: FieldglassProjectSession
    let projectURL: URL
    let restoredMasks: [SegmentationMaskLayer]
    let restoredSpots: [(run: SpotiflowRun, record: SavedSpotLayerRecord, csvURL: URL)]
    let restoredMaskPlanes32ByID: [UUID: MaskPlane]
    let precomputedActiveMaskEffectivePlane: (layerID: UUID, plane: TIFFPlane)?
    let prebuiltSpotSpatialIndices: [String: SpotiflowSpatialIndex]
    let warnings: [String]

    init(
        session: FieldglassProjectSession,
        projectURL: URL,
        restoredMasks: [SegmentationMaskLayer],
        restoredSpots: [(run: SpotiflowRun, record: SavedSpotLayerRecord, csvURL: URL)],
        restoredMaskPlanes32ByID: [UUID: MaskPlane] = [:],
        precomputedActiveMaskEffectivePlane: (layerID: UUID, plane: TIFFPlane)? = nil,
        prebuiltSpotSpatialIndices: [String: SpotiflowSpatialIndex] = [:],
        warnings: [String] = []
    ) {
        self.session = session
        self.projectURL = projectURL
        self.restoredMasks = restoredMasks
        self.restoredSpots = restoredSpots
        self.restoredMaskPlanes32ByID = restoredMaskPlanes32ByID
        self.precomputedActiveMaskEffectivePlane = precomputedActiveMaskEffectivePlane
        self.prebuiltSpotSpatialIndices = prebuiltSpotSpatialIndices
        self.warnings = warnings
    }
}

enum CineAxis: String, CaseIterable, Identifiable, Sendable {
    case time = "T"
    case z = "Z"
    var id: String { rawValue }
}

@MainActor
@Observable
final class AppModel {
    static let maxChannels = 12
    nonisolated static let maxTextureDimension = 16384
    static let minROISizePx: Double = 8.0
    static let zoomLadder: [Double] = [0.0625, 0.125, 0.25, 0.5, 1.0, 2.0, 4.0, 8.0, 16.0, 32.0]
    static let supportedCineFPS: [Int] = [1, 2, 4, 8, 15, 24, 30]

    private enum Keys {
        static let scaleBar = "FGShowScaleBar"
        static let pixelGrid = "FGShowPixelGrid"
        static let peakMip = "FGPeakPreservingMip"
        static let cineFPS = "FGCineFPS"
        static let cineBounce = "FGCineBounce"
        static let workspaceModePreference = "FGWorkspaceModePreference"
    }

    @ObservationIgnored private nonisolated(unsafe) var preferencesObserver: (any NSObjectProtocol)?

    private struct StartupEnvironmentProbe: Sendable {
        let fijiLUTs: [FijiLUT]
        let fijiAutoRunInstalled: Bool
        let dipsStudioInstalled: Bool
    }

    /// Shared one-time off-main probe so cold launch & secondary windows perform ZERO synchronous disk crawls in `init()`.
    private static var sharedStartupProbeTask: Task<StartupEnvironmentProbe, Never>?

    private static func startupProbeTask() -> Task<StartupEnvironmentProbe, Never> {
        if let existing = sharedStartupProbeTask { return existing }
        let task = Task.detached(priority: .utility) {
            StartupEnvironmentProbe(
                fijiLUTs: FijiLUTLibrary.installedLUTs(),
                fijiAutoRunInstalled: FijiAutoRunInstaller.isInstalledOffMain(),
                dipsStudioInstalled: DIPSRunner.findDIPSStudioApp() != nil
            )
        }
        sharedStartupProbeTask = task
        return task
    }

    init() {
        preferencesObserver = NotificationCenter.default.addObserver(
            forName: .fieldglassPreferencesDidChange,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let senderID = (note.object as AnyObject?).map(ObjectIdentifier.init)
            MainActor.assumeIsolated {
                guard let self else { return }
                if senderID == ObjectIdentifier(self) { return }
                self.reloadPreferencesFromDefaults(ignoringRunner: senderID == ObjectIdentifier(self.runner))
            }
        }
        let probe = Self.startupProbeTask()
        Task { [weak self] in
            let env = await probe.value
            guard let self else { return }
            if self.installedFijiLUTs.isEmpty {
                self.installedFijiLUTs = env.fijiLUTs
            }
            if !self.fijiAutoRunInstalled {
                self.fijiAutoRunInstalled = env.fijiAutoRunInstalled
            }
            self.isDIPSStudioInstalledCached = env.dipsStudioInstalled
        }
    }

    deinit {
        if let obs = preferencesObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    /// Synchronizes all UserDefaults-backed preferences when changed in Preferences or another window/QuickView.
    func reloadPreferencesFromDefaults(ignoringRunner: Bool = false) {
        let ud = UserDefaults.standard
        let nextPref: WorkspaceModePreference = ud.string(forKey: Keys.workspaceModePreference)
            .flatMap(WorkspaceModePreference.init(rawValue:)) ?? .auto
        if workspaceModePreference != nextPref {
            workspaceModePreference = nextPref
            userPinnedWorkspaceMode = false
            if bundle != nil {
                resolveWorkspaceModeIfAuto(allowDowngrade: true)
            } else {
                switch nextPref {
                case .simple: workspaceMode = .simple
                case .advanced, .auto: workspaceMode = .advanced
                }
            }
        }

        let nextCompact = ud.object(forKey: "FGCompactChannelCards") as? Bool
        if compactChannelCardsOverride != nextCompact {
            compactChannelCardsOverride = nextCompact
        }

        let savedWidth = ud.double(forKey: "FGSidebarWidth")
        let nextWidth: CGFloat = (savedWidth >= 270 && savedWidth <= 440) ? CGFloat(savedWidth) : 316
        if abs(sidebarWidth - nextWidth) > 0.5 {
            sidebarWidth = nextWidth
        }

        let nextCollapsed = Set(ud.stringArray(forKey: "FGCollapsedSidebarModules") ?? ["pipeline", "spotiflow"])
        if collapsedSidebarModules != nextCollapsed {
            collapsedSidebarModules = nextCollapsed
        }

        let savedFPS = ud.integer(forKey: Keys.cineFPS)
        let nextFPS = (1...30).contains(savedFPS) ? savedFPS : 8
        if cineFPS != nextFPS {
            cineFPS = nextFPS
        }
        let nextBounce = ud.bool(forKey: Keys.cineBounce)
        if cineBounce != nextBounce {
            cineBounce = nextBounce
        }

        var needsRedraw = false
        let nextScaleBar = (ud.object(forKey: Keys.scaleBar) as? Bool) ?? true
        if showScaleBar != nextScaleBar {
            showScaleBar = nextScaleBar
            needsRedraw = true
        }
        let nextPixelGrid = (ud.object(forKey: Keys.pixelGrid) as? Bool) ?? true
        if showPixelGrid != nextPixelGrid {
            showPixelGrid = nextPixelGrid
            needsRedraw = true
        }
        let nextPeakMip = ud.bool(forKey: Keys.peakMip)
        if peakPreservingMip != nextPeakMip {
            peakPreservingMip = nextPeakMip
            needsRedraw = true
        }

        let nextAutoSave = ud.bool(forKey: "FGAutoSaveROIsAndMasks")
        if autoSaveROIsAndMasks != nextAutoSave {
            autoSaveROIsAndMasks = nextAutoSave
        }

        if let savedFloating = ud.stringArray(forKey: "FGFloatingSubwindows") {
            let nextFloating = Set(savedFloating.compactMap(WorkbenchWindowKind.init(rawValue:)))
            if floatingSubwindows != nextFloating {
                floatingSubwindows = nextFloating
                for kind in openWorkbenchWindows {
                    windowManager?.setFloating(kind, floating: nextFloating.contains(kind))
                }
            }
        }

        let nextFijiAutoRun = FijiAutoRunInstaller.isInstalled()
        if fijiAutoRunInstalled != nextFijiAutoRun {
            fijiAutoRunInstalled = nextFijiAutoRun
        }
        let nextFijiLUTs = FijiLUTLibrary.installedLUTs()
        if installedFijiLUTs.map(\.id) != nextFijiLUTs.map(\.id) {
            installedFijiLUTs = nextFijiLUTs
            needsRedraw = true
        }

        if !ignoringRunner {
            runner.reloadOverridesFromDefaults()
        }
        if needsRedraw {
            bumpDisplayRevision()
            requestRedraw()
        }
    }

    // MARK: Workspace Complexity Mode (Simple | Advanced)

    var workspaceModePreference: WorkspaceModePreference = {
        if let raw = UserDefaults.standard.string(forKey: "FGWorkspaceModePreference"),
           let pref = WorkspaceModePreference(rawValue: raw) {
            return pref
        }
        return .auto
    }()

    private(set) var workspaceMode: WorkspaceComplexityMode = .advanced
    @ObservationIgnored private var userPinnedWorkspaceMode = false

    var isSimpleMode: Bool { workspaceMode == .simple }

    var hasAdvancedContext: Bool {
        bundle?.dipsOverview != nil
            || bundle?.hasMaskOverlay == true
            || !maskLayers.isEmpty
            || effectiveSpotiflow != nil
            || hasSpatialCompanionContext
            || !managedROIs.isEmpty
            || bundle?.stackDimensions?.hasT == true
            || timeSeriesProfile != nil
    }

    func setWorkspaceModePreference(_ pref: WorkspaceModePreference) {
        workspaceModePreference = pref
        UserDefaults.standard.set(pref.rawValue, forKey: Keys.workspaceModePreference)
        userPinnedWorkspaceMode = false
        if bundle != nil {
            resolveWorkspaceModeIfAuto(allowDowngrade: true)
        } else {
            switch pref {
            case .simple: workspaceMode = .simple
            case .advanced, .auto: workspaceMode = .advanced
            }
        }
        NotificationCenter.default.post(name: .fieldglassPreferencesDidChange, object: self)
    }

    func setWorkspaceMode(_ mode: WorkspaceComplexityMode, userInitiated: Bool = true) {
        if userInitiated { userPinnedWorkspaceMode = true }
        guard workspaceMode != mode else { return }
        workspaceMode = mode
        if userInitiated {
            flashStatus(mode == .simple ? "Simple Mode (⌥⌘E)" : "Advanced Mode (⌥⌘E)")
        }
        requestRedraw()
    }

    func toggleWorkspaceMode() {
        setWorkspaceMode(isSimpleMode ? .advanced : .simple, userInitiated: true)
    }

    func resolveWorkspaceModeIfAuto(allowDowngrade: Bool = false) {
        switch workspaceModePreference {
        case .simple:
            if !userPinnedWorkspaceMode { workspaceMode = .simple }
        case .advanced:
            if !userPinnedWorkspaceMode { workspaceMode = .advanced }
        case .auto:
            guard !userPinnedWorkspaceMode else { return }
            if hasAdvancedContext {
                workspaceMode = .advanced
            } else if allowDowngrade {
                workspaceMode = .simple
            }
        }
    }

    // MARK: Shared Workbench & Lifecycle Tokens

    var activePreferencesTab: PreferencesTab = .general
    let pythonSuite = ManagedSuiteController()
    private(set) var displayRevision: Int = 0
    private(set) var exportRequestToken: Int = 0
    var pendingExportInitialScope: ExportCropScope? = nil
    var pendingExportInitialMode: ExportStudioMode? = nil
    var pendingExportInitialPreviewKind: DataStatsDatasetKind? = nil
    var lastAppliedExportPreviewKind: DataStatsDatasetKind? = nil
    var exportPreviewRequestRevision: Int = 0
    private(set) var zOrthoRequestToken: Int = 0
    var pendingZOrthoRequest: ZOrthoRequest? = nil
    var isQuickView: Bool = false
    @ObservationIgnored var onPromoteFromQuickView: (() -> Void)? = nil
    var isSpacePanning: Bool = false
    var remoteSyncedCursor: PixelCoord? = nil

    // MARK: Cross-Window Keyboard Signals, Cropout Pinning & Window Layout Reset

    /// Paths of disk-discovered masks explicitly removed by the user in this session (never resurrected by Wave-2 enrichment).
    var removedMaskLayerPaths: Set<String> = []
    /// Cross-window `⌘F` Find / Filter focus signal (nil target = active Darkroom sidebar).
    var focusSearchSignal: Int = 0
    var focusSearchTargetKind: WorkbenchWindowKind? = nil
    /// Cross-window keyboard signals consumed by ROI / Mask / Spot / Z-Ortho views.
    var roiSelectAllSignal: Int = 0
    var roiStepRowSignal: Int = 0
    var roiStepRowDelta: Int = 0
    var maskStepRowSignal: Int = 0
    var maskStepRowDelta: Int = 0
    var maskDeleteKeySignal: Int = 0
    var maskLayerDeleteKeySignal: Int = 0
    var spotStepRowSignal: Int = 0
    var spotStepRowDelta: Int = 0
    var spotDeleteKeySignal: Int = 0
    var zOrthoStepCellSignal: Int = 0
    var zOrthoStepCellDelta: Int = 0
    /// Pin-above-canvas state for cropout darkroom windows (`⇧⌘N`).
    var isCropoutWindowPinned: Bool = false
    @ObservationIgnored var onToggleCropoutPinned: ((Bool) -> Void)? = nil
    @ObservationIgnored var onResetAllWindowPositions: (() -> Void)? = nil

    func triggerFocusSearch(for kind: WorkbenchWindowKind?) {
        if kind == nil && cleanView {
            setCleanView(false)
        }
        focusSearchTargetKind = kind
        focusSearchSignal &+= 1
    }

    func toggleCropoutWindowPinned() {
        isCropoutWindowPinned.toggle()
        onToggleCropoutPinned?(isCropoutWindowPinned)
        flashStatus(isCropoutWindowPinned ? "Pinned cropout above canvas" : "Unpinned cropout window")
    }

    func resetAllWindowPositions() {
        if let hook = onResetAllWindowPositions {
            hook()
        } else {
            let ud = UserDefaults.standard
            for key in ud.dictionaryRepresentation().keys where key.hasPrefix("NSWindow Frame Fieldglass") {
                ud.removeObject(forKey: key)
            }
            windowManager?.repositionOpenWindows()
        }
        flashStatus("Reset saved window positions & sizes")
    }

    func setMaskRenderStyle(_ style: Int) {
        let clamped = min(max(style, 0), 2)
        guard clamped != maskRenderStyle else { return }
        recordUndo("Change Mask Style")
        maskRenderStyle = clamped
        UserDefaults.standard.set(clamped, forKey: "FGExportMaskStyle")
        bumpMaskLayerVersion()
        requestRedraw()
    }

    func setMaskOpacity(_ value: Float) {
        let clamped = min(max(value, 0.0), 1.0)
        guard abs(clamped - maskOpacity) > 0.0005 else { return }
        recordCoalescedUndo("Adjust Mask Opacity", window: 0.5)
        maskOpacity = clamped
        bumpDisplayRevision()
        requestRedraw()
    }

    var hasActiveDrawTool: Bool {
        rulerMode || spotROIMode || roiDrawTool != .none || isPlacingLandmark || isCellCounterMode
    }

    func bumpDisplayRevision() {
        displayRevision &+= 1
    }

    func bumpZOrthoRequestToken() {
        zOrthoRequestToken &+= 1
    }

    // MARK: Data & view state

    private(set) var bundle: ChannelBundle? {
        didSet { syncSpotOverlayChannelMeta() }
    }
    var spotOverlayChannelMeta: [SpotOverlayChannelInfo] = []
    var spotOverlayImageSize: CGSize = .zero
    var syncedBundleSpotiflowRuns: [SpotiflowRun] = []
    var syncedBundleIsLabelMask: Bool = false
    private(set) var recentFiles: [RecentOpenItem] = RecentItemsStore.loadFiles()
    private(set) var recentFolders: [RecentFolderItem] = RecentItemsStore.loadFolders()
    var recentProjects: [RecentOpenItem] = RecentItemsStore.loadProjects()
    var timeSeriesProfile: TimeSeriesProfile?
    var isComputingTimeSeries = false
    private(set) var isLoading = false
    /// True during a lightweight folder/queue step while the previous frame stays mounted on GPU.
    private(set) var isFolderStepLoading = false
    /// When set by `--seams` or `fieldglass://open?...&seams=1`, enables stitch seams once overlay loads.
    var pendingOpenWithSeams = false
    /// Pending `fieldglass://open?...` actions applied immediately after primary image installation.
    var pendingSchemeDiffURL: URL? = nil
    var pendingSchemeRecipeURL: URL? = nil
    var pendingSchemePanel: String? = nil
    /// Routes app-wide singleton windows (Settings & Shortcuts) to the primary window manager.
    @ObservationIgnored var onOpenGlobalSingletonWindow: ((ActiveWorkbenchSheet, PreferencesTab?) -> Void)? = nil
    /// Live load progress & bottleneck diagnosis shown in `LoadingOverlay` while opening files or computing MIPs.
    struct LoadingState: Equatable {
        var title: String
        var stage: String
        var detail: String?
        var fraction: Double
        var fileBytes: Int64
        var isRemoteVolume: Bool
        var volumeName: String?
        var startedAt: Date

        var formattedSize: String? {
            guard fileBytes > 0 else { return nil }
            let mb = Double(fileBytes) / (1024 * 1024)
            if mb >= 1024 { return String(format: "%.2f GB", mb / 1024) }
            if mb >= 1 { return String(format: "%.1f MB", mb) }
            return "\(max(1, fileBytes / 1024)) KB"
        }

        func bottleneckHint(elapsed: TimeInterval) -> String? {
            guard elapsed >= 0.45 else { return nil }
            if isRemoteVolume {
                let vol = volumeName ?? "Network Share"
                if stage.localizedCaseInsensitiveContains("DIPS") || stage.localizedCaseInsensitiveContains("Scanning") {
                    return "Slow network directory scan on “\(vol)” (SMB/NFS latency)"
                }
                return "Limited by mounted network drive “\(vol)” transfer speed"
            }
            if stage.localizedCaseInsensitiveContains("Projection") || stage.localizedCaseInsensitiveContains("MIP") {
                return "Reading & projecting full Z-stack across all planes"
            }
            if fileBytes >= 150_000_000 {
                return "Large compressed/multi-plane volume (\(formattedSize ?? "")) — decoding on CPU"
            }
            if stage.localizedCaseInsensitiveContains("DIPS") {
                return "Discovering DIPS siblings, masks & Spotiflow outputs"
            }
            return nil
        }
    }
    private(set) var loadingState: LoadingState?
    private(set) var lastLoadTiming: LoadTimingReport?
    /// Phase-2 non-blocking background enrichment (DIPS stepper, masks, seams, cell CSV, Spotiflow)
    /// runs AFTER the fluorescence image is already live on GPU so slow SMB shares never block viewing.
    private(set) var isEnrichingDIPS = false
    private(set) var dipsEnrichmentStage: String?
    /// Cached asynchronously during load / Wave 1 — NEVER computed via `FileManager` in SwiftUI `body` or `validateMenuItem`!
    private(set) var hasZOrthoSource: Bool = false
    /// Cached asynchronously once at startup — NEVER calls `FileManager` in `validateMenuItem` or `View.body`!
    private(set) var isDIPSStudioInstalledCached: Bool = false
    @ObservationIgnored var zOrthoProbeTask: Task<Void, Never>?
    @ObservationIgnored var roiMeasureToken: Int = 0
    @ObservationIgnored var roiMeasureTask: Task<Void, Never>?
    @ObservationIgnored var spotProjectRebindTask: Task<Void, Never>?
    @ObservationIgnored var spotProjectRebindToken: Int = 0
    /// Cached asynchronously during Phase-2 enrichment — NEVER computed synchronously in SwiftUI body!
    var cachedProcessContext: ProcessExperimentContext?
    var discoveredStitchableIMSTiles: [URL] = []
    private(set) var isMaskLoading = false
    @ObservationIgnored private var enrichToken = 0
    @ObservationIgnored private var enrichmentTask: Task<Void, Never>?
    @ObservationIgnored private var neighboursTask: Task<Void, Never>?
    @ObservationIgnored var loadTask: Task<Void, Never>?
    struct FileStamp: Equatable, Sendable {
        let path: String
        let mtimeSeconds: TimeInterval?
        let fileSize: Int64?

        nonisolated static func capture(for url: URL) -> FileStamp {
            let std = url.standardizedFileURL
            let path = std.path
            var st = stat()
            if stat(path, &st) == 0 {
                let sec = TimeInterval(st.st_mtimespec.tv_sec) + TimeInterval(st.st_mtimespec.tv_nsec) * 1e-9
                return FileStamp(path: path, mtimeSeconds: sec, fileSize: Int64(st.st_size))
            }
            return FileStamp(path: path, mtimeSeconds: nil, fileSize: nil)
        }

        nonisolated static func captureAll(for urls: [URL]) -> [FileStamp] {
            var seen = Set<String>()
            var out: [FileStamp] = []
            for url in urls {
                let p = url.standardizedFileURL.path
                if seen.insert(p).inserted {
                    out.append(capture(for: url))
                }
            }
            return out.sorted { $0.path < $1.path }
        }
    }

    private struct PrefetchedFolderEntry: Sendable {
        let path: String
        let bundle: ChannelBundle
        let recipe: DisplayRecipe?
        let imageStamps: [FileStamp]
        let sidecarURL: URL?
        let sidecarStamp: FileStamp?
    }
    @ObservationIgnored private var prefetchedFolderEntry: PrefetchedFolderEntry?
    @ObservationIgnored private var prefetchTask: Task<Void, Never>?
    var errorMessage: String? {
        willSet {
            errorActionTitle = nil
            errorAction = nil
        }
    }
    var errorActionTitle: String? = nil
    var errorAction: (() -> Void)? = nil
    private(set) var statusMessage: String?

    private(set) var showRaw = false {
        didSet {
            guard showRaw != oldValue else { return }
            if enhanceConfig.isActive {
                if showRaw {
                    enhanceTask?.cancel()
                    enhanceTask = nil
                    enhanceRequestToken &+= 1
                    isComputingEnhancePreview = false
                } else {
                    scheduleEnhancePreviewRecompute()
                }
            }
        }
    }
    private(set) var showClipOverlay = false {
        didSet { if showClipOverlay != oldValue { bumpDisplayRevision() } }
    }
    private(set) var cleanView = false
    private(set) var cursor: PixelCoord?
    /// True while hovering a partner pane/tile (Split Grid partner tile, 2-Up Compare right pane,
    /// Wipe left partner half, or full-frame Partner Blink).
    var hoveredCursorIsPartner: Bool = false
    /// Mapped partner image coordinate when `hoveredCursorIsPartner == true`.
    var hoveredPartnerImagePoint: CGPoint? = nil

    /// Same-shape wavelength siblings next to the first loaded channel (Load Siblings / Stack all N ch).
    private(set) var siblingChannelURLs: [URL] = []
    /// All browsable images in the active folder or custom dropped multi-file queue, for ◀ ▶ scrubbing.
    private(set) var folderTIFFs: [URL] = []
    private(set) var folderIndex: Int?
    /// Non-nil when the user dropped multiple non-sibling images so the scrubber steps through that exact queue.
    @ObservationIgnored private(set) var customBrowseURLs: [URL]? = nil
    /// Standardized parent directory of the cached `folderTIFFs` list so stepping inside one folder never rescans or flashes.
    @ObservationIgnored private var cachedFolderDirectoryPath: String? = nil
    var isCustomBrowseQueue: Bool { customBrowseURLs != nil }
    /// One-line hint (QuickView: Finder selection empty / Automation not granted, …).
    var hint: String?
    /// Channels whose histogram uses the fixed 0–65535 axis instead of the data-adaptive one.
    /// Keyed by a stable channel key (index + wavelength) so the choice survives stage switches and Z/T scrubbing.
    private(set) var fullAxisChannels: Set<String> = []
    /// Channels currently using Smart Brightness (truthful set — cleared on any manual edit/preset and toggled off on re-click).
    private(set) var smartAutoChannels: Set<Int> = []
    /// Saved `(B, W, γ)` before Smart Brightness was enabled per channel so clicking Smart again toggles it cleanly off.
    @ObservationIgnored private var preSmartDisplay: [Int: (black: UInt16, white: UInt16, gamma: Float)] = [:]
    /// Saved `(B, W, γ)` before Full Range was enabled per channel so clicking Full again toggles it cleanly off.
    @ObservationIgnored private var preFullDisplay: [Int: (black: UInt16, white: UInt16, gamma: Float)] = [:]
    /// Saved visibility mask before entering Channel Solo (`S` / `⌥1–6`) so un-soloing restores prior visibility.
    @ObservationIgnored private var preSoloVisibility: [Bool]?
    /// Controls the DIPS provenance & physical calibration `(i)` popover (also toggled via `i` key).
    var showProvenancePopover = false {
        didSet {
            if !showProvenancePopover {
                if showCalibrationPopover {
                    showCalibrationPopover = false
                }
                if pendingOpenInfoQCTab {
                    pendingOpenInfoQCTab = false
                }
            }
        }
    }
    /// When true, highlights/focuses the Physical Calibration section inside `DIPSInfoPopoverView`.
    var showCalibrationPopover = false
    /// When true, `DIPSInfoPopoverView` opens directly on its `QC` tab (e.g. from `ScientificQualityPill`).
    var pendingOpenInfoQCTab = false
    /// Original file-metadata physical calibration captured when the primary bundle opened.
    private(set) var originalPhysicalSizeXUm: Double? = nil
    private(set) var originalPhysicalSizeYUm: Double? = nil
    private(set) var originalPhysicalSizeZUm: Double? = nil
    /// Optional manually overridden Z spacing (also stored for 2D bundles where `stackDimensions == nil`).
    private(set) var manualCalibrationZUm: Double? = nil
    /// True when the user has explicitly applied a manual physical calibration override on the active image.
    private(set) var hasManualCalibrationOverride: Bool = false

    // MARK: Microscopy overlays

    /// Calibrated scale bar (B). Defaults ON when unset; hidden automatically on uncalibrated images.
    private(set) var showScaleBar = (UserDefaults.standard.object(forKey: Keys.scaleBar) as? Bool) ?? true
    /// 1-device-px pixel grid at ≥ 800 % (never in PNG export).
    private(set) var showPixelGrid = (UserDefaults.standard.object(forKey: Keys.pixelGrid) as? Bool) ?? true
    /// Max-mip (peak preserving) instead of mean-mip downsampling when zoomed out.
    private(set) var peakPreservingMip = UserDefaults.standard.bool(forKey: Keys.peakMip)
    /// 2×2 split-channel grid (G): every channel + composite, synchronized pan/zoom.
    private(set) var splitGrid = false
    /// When true, Split Grid renders only currently visible channels (+ Composite) for clean 8–12 ch multiplex viewing.
    var splitGridVisibleOnly: Bool = false
    /// Index of the grid tile currently under the pointer (`nil` outside grid or in single-canvas view).
    private(set) var hoveredGridTileIndex: Int? = nil
    /// Ruler mode (R): supports BOTH click-drag AND click-two-points!
    var rulerMode = false
    private(set) var ruler: RulerLine?
    /// True after click 1 when user clicked (not dragged) in ruler mode — moving mouse previews point 2!
    var rulerAwaitingSecondClick = false
    /// Perpendicular averaging width in pixels (`1 · 3 · 5 · 11 · 21`, clamped `1...51`).
    var rulerLineWidthPx: Int = 1 {
        didSet {
            let clamped = min(max(rulerLineWidthPx, 1), 51)
            if rulerLineWidthPx != clamped { rulerLineWidthPx = clamped }
            profileCache = nil
        }
    }
    var rulerProfileMode: LineProfileViewMode = .both
    @ObservationIgnored private var rulerDownDevice: CGPoint?
    @ObservationIgnored private var rulerDidDrag = false
    @ObservationIgnored private var rulerPreGestureLine: RulerLine? = nil
    @ObservationIgnored private var rulerGestureUndoRecorded = false
    /// Hovered sample index on the line profile panel (dot on the canvas line).
    var profileHoverIndex: Int?
    @ObservationIgnored private var profileCache: (ruler: RulerLine, generation: Int, raw: Bool, widthPx: Int, profile: LineProfile)?

    // MARK: Cine playback & Substack Z-Projection Range

    private(set) var isPlaying = false
    private(set) var cineFPS: Int = {
        let v = UserDefaults.standard.integer(forKey: Keys.cineFPS)
        return (1...30).contains(v) ? v : 8
    }()
    private(set) var cineAxis: CineAxis = .time
    private(set) var cineBounce: Bool = UserDefaults.standard.bool(forKey: Keys.cineBounce)
    @ObservationIgnored private var cineDirection: Int = 1
    @ObservationIgnored private var cineToken = 0
    /// Optional 0-based inclusive substack Z-slice range for Z-projection (`nil` = full stack `0...(sizeZ - 1)`).
    private(set) var zProjectionRange: ClosedRange<Int>? = nil

    // MARK: DIPS: masks, hyperstack slices, pipeline stages

    /// Cellpose mask overlay visibility (only meaningful when `bundle.hasMaskOverlay`).
    var showMasks = true {
        didSet { if showMasks != oldValue { bumpDisplayRevision() } }
    }
    var maskOpacity: Float = 0.85 {
        didSet { if maskOpacity != oldValue { bumpDisplayRevision() } }
    }
    /// Mask overlay rendering style: `0 = Outline+Fill`, `1 = Outlines`, `2 = Solid`.
    var maskRenderStyle: Int = {
        guard UserDefaults.standard.object(forKey: "FGExportMaskStyle") != nil else { return 0 }
        return min(max(UserDefaults.standard.integer(forKey: "FGExportMaskStyle"), 0), 2)
    }() {
        didSet { if maskRenderStyle != oldValue { bumpDisplayRevision() } }
    }

    // MARK: DIPS workbench state (stage compare, cell inspector, seams, runner)

    /// W / D stage comparison (Wipe or signed residual).
    var compareMode: StageCompareMode = .off
    /// Normalized canvas X of the wipe curtain, clamped to [0.05, 0.95].
    var wipePosition: Double = 0.5
    /// Residual amplification for difference mode (1×–10×).
    var diffGain: Float = 3.0
    /// Partner stage decoded for comparison (never shown as the main display).
    var compareBundle: ChannelBundle? {
        didSet {
            if pinnedPixelMatrixIsPartner {
                let partnerChanged = compareBundle == nil
                    || oldValue == nil
                    || compareBundle?.title != oldValue?.title
                    || compareBundle?.width != oldValue?.width
                    || compareBundle?.height != oldValue?.height
                    || compareBundle?.sourceURLs != oldValue?.sourceURLs
                if partnerChanged {
                    pinnedPixelMatrixCoord = nil
                    pinnedPixelMatrixIsPartner = false
                    pinnedPixelMatrixIsRawWipe = false
                }
            }
        }
    }
    /// Where the partner planes come from.
    var compareSource: CompareSource?
    var isCompareLoading = false
    /// Locked display recipe applied automatically across newly opened FOVs (⌘K).
    var lockedRecipe: DisplayRecipe?
    /// Bumped whenever the partner planes change so the renderer re-uploads them exactly once.
    var compareGeneration = 0
    @ObservationIgnored var compareToken = 0
    @ObservationIgnored var compareTask: Task<Void, Never>? = nil
    /// Clicked Cellpose label (nil = none).
    var selectedCellID: UInt16?
    /// Clicked 32-bit spatial cell label (>65,535 cells supported cleanly).
    var selectedCellID32: UInt32?
    /// Per-cell forensic gene & stability breakdown computed on canvas click in `.fgspatial` bundles.
    var selectedSpatialCellForensics: SpatialCellForensics?

    // MARK: Spatial Imaging state (hidden in single-image darkroom until a partner image or .fgspatial bundle is loaded)

    var spatialBundle: SpatialBundle?
    var spatialGeneration = 0
    var showSpatialPoints = true
    var spatialPointColorMode: SpatialPointColorMode = .gene
    var spatialPointRadiusPx: Float = 3.2
    var spatialPointOpacity: Float = 0.88
    var spatialMinQV: Double = 0.0
    var spatialMinStability: Double = 0.0
    var spatialMaxStability: Double = 1.0
    var spatialOnlyReassigned = false
    var spatialOnlyZConflict = false
    var spatialHiddenGeneIDs: Set<UInt16> = []
    var spatialGeneFilterGeneration = 0
    var showDualMaskOverlay = false
    var spatialMaskA: MaskPlane?
    var spatialMaskB: MaskPlane?
    var harmonizedSpatialMaskB: MaskPlane? = nil
    var spatialMaskHarmonization: MaskIdentityHarmonizationResult? = nil
    var spatialMaskAId: String?
    var spatialMaskBId: String?
    var isSpatialMaskDiffStaleForActiveSelection: Bool = false
    @ObservationIgnored var spatialBundleDefaultMaskAId: String? = nil
    @ObservationIgnored var spatialBundleDefaultMaskBId: String? = nil
    @ObservationIgnored var spatialBundleDefaultMaskAURL: URL? = nil
    @ObservationIgnored var spatialBundleDefaultMaskBURL: URL? = nil
    var spatialMaskGeneration = 0
    @ObservationIgnored var spatialMaskHarmonizeToken = 0
    @ObservationIgnored var harmonizedMaskPairKey: String? = nil
    var showRegistrationErrorHeatmap = false
    var registrationErrorOpacity: Float = 0.48
    var registrationErrorMaxUm: Float = 2.0
    var arbitraryPartnerURL: URL?
    var arbitraryPartnerLabel: String?
    var selectedPriorityROIID: String?
    var activeSpatialTab: SpatialWorkbenchTab = .registration
    var partnerNudge: SpatialManualNudge = .identity {
        willSet {
            guard !isApplyingUndoRedo, !isSuppressingImplicitUndo, bundle != nil, newValue != partnerNudge else { return }
            recordCoalescedUndo("Adjust Partner Alignment", window: 0.6)
        }
        didSet {
            guard !isApplyingUndoRedo, bundle != nil, oldValue != partnerNudge else { return }
            invalidateQuantitativeCachesForPartnerTransformChange()
        }
    }
    var bigWarpLandmarks: [BigWarpLandmark] = []
    var isPlacingLandmark = false
    /// BigWarp landmark overlay on the main canvas — OFF by default for an unobstructed darkroom view.
    var showBigWarpLandmarks = false
    var pendingFixedPoint: CGPoint?
    var partnerChannelStates: [PartnerChannelState] = []
    var partnerOverlayOpacity: Float = 0.85
    var lastAffineFit: Affine2DFitResult?
    var isRefittingRegistration = false
    var lastRefitStatus: String?
    /// Live streaming registration progress & completion status (mirrored with `lastRefitStatus`).
    var spatialRefitStatus: String?
    var partnerLiveWarpMode: PartnerLiveWarpMode = .manualNudge
    var activeWarpField: WarpDisplacementField? = nil
    var loadedBUnwarpJURL: URL? = nil
    var loadedBUnwarpJWarpField: WarpDisplacementField? = nil
    var warpFieldGeneration: Int = 0
    var registrationBackend: RegistrationBackendOption = .auto
    var registrationLandmarksOnly: Bool = false
    /// Registration report & dense error map populated when running 1-click Auto-Register on standalone 2-image pairs.
    var standaloneRegistrationReport: SpatialRegistrationReport? = nil
    var standaloneErrorMap: SpatialErrorMap? = nil
    /// Un-warped original partner URL & calibrated pixel size preserved across repeated Auto-Register / Refit runs.
    var rawPartnerSourceURL: URL? = nil
    var rawPartnerPhysicalSizeUm: Double? = nil
    @ObservationIgnored var activeSpatialRegProcess: DIPSRunningProcess? = nil
    @ObservationIgnored var activeSpatialRegTask: Task<Void, Never>? = nil
    var showPartnerBlink = false
    /// Saved partner visibility before single-channel partner Solo (`S`) so second click restores cleanly.
    var preSoloPartnerVisibility: [Bool]?
    /// Scope selector for Cross-Modality Split Grid (`G`): All channels (Primary + Partner + Merged), Primary only, or Partner only.
    var splitGridScope: SplitGridScope = .both
    /// When true in 2-Up Side-by-Side Compare, right-pane partner channels mirror matched primary B/W/γ, tint, LUT & visibility at 60 fps.
    var syncPartnerContrastWithPrimary: Bool = true {
        didSet {
            if syncPartnerContrastWithPrimary != oldValue {
                bumpDisplayRevision()
                requestRedraw()
            }
        }
    }

    func setSyncPartnerContrastWithPrimary(_ locked: Bool) {
        guard syncPartnerContrastWithPrimary != locked else { return }
        syncPartnerContrastWithPrimary = locked
        flashStatus(locked ? "2-Up Contrast Locked to Primary" : "2-Up Contrast Independent")
    }
    /// Folder index of the right-pane partner when opened via 2-Up Folder Compare.
    private(set) var comparePartnerFolderIndex: Int? = nil
    @ObservationIgnored var pendingTwoUpPartnerAfterLoad: (url: URL, lockContrast: Bool)? = nil

    func setComparePartnerFolderIndex(_ index: Int?) {
        comparePartnerFolderIndex = index
    }
    @ObservationIgnored var spatialLoadToken = 0
    @ObservationIgnored var spatialMaskAToken = 0
    @ObservationIgnored var spatialMaskBToken = 0
    /// Signal-profile filter from the population strip (e.g. "405+ 488+").
    var activeSignalProfileFilter: String?

    // MARK: Wave 3 — Live 2D Cell Scatter & Quadrant Gating, vImage Enhance Display Preview & Figure Composer

    /// Visual emphasis for GPU-highlighted cell subsets (Gate-selected or Flagged cells).
    enum CellHighlightEmphasis: Int, CaseIterable, Identifiable, Sendable {
        case subtle = 0
        case vivid = 1
        case spotlight = 2

        var id: Int { rawValue }

        var title: String {
            switch self {
            case .subtle: return "Subtle"
            case .vivid: return "Vivid"
            case .spotlight: return "Spotlight"
            }
        }
    }

    enum CellHighlightSource: Equatable, Sendable {
        case gate(String)
        case flagged
        case profile(String)
        case compare(String)

        var accentKind: UInt32 {
            switch self {
            case .flagged, .compare: return 1
            case .gate, .profile: return 0
            }
        }

        func badgeTitle(count: Int) -> String {
            let noun = count == 1 ? "cell" : "cells"
            switch self {
            case .flagged:
                return "Flagged · \(Fmt.grouped(count)) \(noun)"
            case .gate(let name):
                return "\(name) · \(Fmt.grouped(count)) \(noun)"
            case .profile(let name):
                return "\(name) · \(Fmt.grouped(count)) \(noun)"
            case .compare(let name):
                return name.hasPrefix("Compare")
                    ? "\(name) · \(Fmt.grouped(count)) \(noun)"
                    : "Compare · \(name) · \(Fmt.grouped(count)) \(noun)"
            }
        }
    }

    /// Most recently selected inspectable measurement target for universal provenance prioritization.
    enum InspectableSelectionKind: Equatable, Sendable {
        case cell
        case roi
        case spot
    }

    var lastInspectableSelectionKind: InspectableSelectionKind? = nil

    /// Live 2D Cell Scatter & Quadrant Gating or Flagged-Cell spotlight (linked directly to GPU `filterBuffer`).
    var gatedCellHighlightIDs: Set<UInt32>? = nil
    var cellHighlightSource: CellHighlightSource? = nil
    var cellHighlightEmphasis: CellHighlightEmphasis = .vivid
    private(set) var gatedCellFilterToken: Int = 0
    var pendingOpenMaskScatterTab: Bool = false
    var pendingOpenMaskCompareTab: Bool = false

    var isHighlightingFlaggedCells: Bool {
        cellHighlightSource == .flagged && gatedCellHighlightIDs != nil
    }

    /// Non-destructive vImage Enhance Display Preview (populated in `AppModel+Workbench.swift`).
    var enhanceConfig: ImageEnhanceConfig = ImageEnhanceConfig() {
        didSet {
            if !enhanceConfig.applyToAllChannels
                && (oldValue.applyToAllChannels || (!oldValue.isActive && enhanceConfig.isActive)) {
                pinEnhanceTargetChannelIfNeeded()
            }
        }
    }
    /// Channel explicitly targeted by single-channel Display Enhance (decoupled from automatic hide-fallback focus shifts).
    var enhanceTargetChannelID: UUID? = nil
    @ObservationIgnored private var isAutoShiftingSelectedChannelOnHide: Bool = false
    var enhancedPlanesByChannel: [Int: TIFFPlane] = [:]
    var isComputingEnhancePreview: Bool = false
    var enhanceBeforeAfterHold: Bool = false
    var enhanceTextureGeneration: Int = 0
    @ObservationIgnored var enhanceTask: Task<Void, Never>?
    @ObservationIgnored var enhanceRequestToken: Int = 0

    func resolvedEnhanceTargetChannelIndex(in bundle: ChannelBundle) -> Int {
        if let targetID = enhanceTargetChannelID,
           let idx = bundle.channels.firstIndex(where: { $0.id == targetID }) {
            return idx
        }
        if let selID = selectedChannelID,
           let idx = bundle.channels.firstIndex(where: { $0.id == selID }) {
            return idx
        }
        return 0
    }

    private func pinEnhanceTargetChannelIfNeeded() {
        guard let b = bundle else { return }
        if let existing = enhanceTargetChannelID,
           b.channels.contains(where: { $0.id == existing }) {
            return
        }
        enhanceTargetChannelID = selectedChannelID ?? b.channels.first?.id
    }

    /// Multi-FOV Publication Figure Composer state.
    var showFigureComposer: Bool = false
    var figureComposerSeedURLs: [URL] = []

    func setGatedCellHighlightIDs(_ ids: Set<UInt32>?, source: CellHighlightSource? = nil) {
        gatedCellHighlightIDs = ids
        if ids == nil {
            cellHighlightSource = nil
        } else if let source {
            cellHighlightSource = source
        } else if cellHighlightSource == nil {
            cellHighlightSource = .gate("Gated")
        }
        gatedCellFilterToken &+= 1
        bumpDisplayRevision()
        requestRedraw()
    }

    func setCellHighlightEmphasis(_ emphasis: CellHighlightEmphasis) {
        guard cellHighlightEmphasis != emphasis else { return }
        cellHighlightEmphasis = emphasis
        bumpDisplayRevision()
        requestRedraw()
    }

    func clearCellHighlight() {
        guard gatedCellHighlightIDs != nil || cellHighlightSource != nil else { return }
        gatedCellHighlightIDs = nil
        cellHighlightSource = nil
        gatedCellFilterToken &+= 1
        bumpDisplayRevision()
        requestRedraw()
    }

    func setFlaggedCellHighlight(_ enabled: Bool) {
        if !enabled {
            if cellHighlightSource == .flagged {
                clearCellHighlight()
            }
            return
        }
        syncMaskLayersFromBundle()
        let flagged = activeMaskLayer.map { $0.flaggedCellIDs.subtracting($0.excludedCellIDs) } ?? []
        guard !flagged.isEmpty else {
            if cellHighlightSource == .flagged { clearCellHighlight() }
            flashStatus("No flagged cells on the active mask layer")
            return
        }
        setGatedCellHighlightIDs(flagged, source: .flagged)
        flashStatus("Highlighting \(Fmt.grouped(flagged.count)) flagged cell\(flagged.count == 1 ? "" : "s") on canvas (\(cellHighlightEmphasis.title))")
    }

    func toggleFlaggedCellHighlight() {
        setFlaggedCellHighlight(!isHighlightingFlaggedCells)
    }

    func syncFlaggedCellHighlightIfActive() {
        guard cellHighlightSource == .flagged else { return }
        let flagged = activeMaskLayer.map { $0.flaggedCellIDs.subtracting($0.excludedCellIDs) } ?? []
        if flagged.isEmpty {
            clearCellHighlight()
        } else if gatedCellHighlightIDs != flagged {
            setGatedCellHighlightIDs(flagged, source: .flagged)
        }
    }

    func openFigureComposer(seedURLs: [URL] = []) {
        figureComposerSeedURLs = seedURLs
        if openWorkbenchWindows.contains(.exportStudio) {
            windowManager?.bringToFront(.exportStudio)
        } else if openWorkbenchWindows.contains(.folderLightbox) {
            windowManager?.bringToFront(.folderLightbox)
        }
        showFigureComposer = true
    }

    func openMaskScatterGate() {
        pendingOpenMaskScatterTab = true
        openMaskManager()
    }

    func openMaskCompare() {
        pendingOpenMaskCompareTab = true
        openMaskManager()
    }

    func clearAllPhenotypeState() {
        cellPredictionsByLayer.removeAll()
        lastPhenotypeResultByLayer.removeAll()
        phenotypeCursorByLayer.removeAll()
        isRunningPhenotypePrediction = false
        phenotypeRequestToken &+= 1
    }

    func resetWave3TransientState() {
        clearAllPhenotypeState()
        if gatedCellHighlightIDs != nil || cellHighlightSource != nil {
            gatedCellHighlightIDs = nil
            cellHighlightSource = nil
            gatedCellFilterToken &+= 1
        }
        pinnedPixelMatrixCoord = nil
        pinnedPixelMatrixIsPartner = false
        pinnedPixelMatrixIsRawWipe = false
        pendingOpenMaskScatterTab = false
        pendingOpenMaskCompareTab = false
        pendingOpenInfoQCTab = false
        lastInspectableSelectionKind = nil
        maskStatsFingerprintCache = nil
        channelSaturationPercentCache = nil
        lastBatchQCUnassignedFOVCount = 0
        lastBatchQCWellOnlyWarning = false
        enhanceTask?.cancel()
        enhanceTask = nil
        enhanceRequestToken &+= 1
        let hadEnhance = enhanceConfig.isActive || !enhancedPlanesByChannel.isEmpty || enhanceBeforeAfterHold
        enhanceConfig = .off
        enhanceTargetChannelID = nil
        enhancedPlanesByChannel = [:]
        isComputingEnhancePreview = false
        enhanceBeforeAfterHold = false
        if hadEnhance {
            enhanceTextureGeneration &+= 1
        }
    }

    /// Flags a batch of cell IDs on the active mask layer in a single undoable step.
    func flagMaskCells(_ cellIDs: Set<UInt32>, label: String = "Gated") {
        syncMaskLayersFromBundle()
        guard !cellIDs.isEmpty,
              let activeID = activeMaskLayer?.id,
              let idx = maskLayers.firstIndex(where: { $0.id == activeID }) else { return }
        let newlyFlagged = cellIDs
            .subtracting(maskLayers[idx].excludedCellIDs)
            .subtracting(maskLayers[idx].flaggedCellIDs)
        guard !newlyFlagged.isEmpty else {
            flashStatus("All \(Fmt.grouped(cellIDs.count)) \(label.lowercased()) cells are already flagged")
            return
        }
        recordUndo("Flag \(newlyFlagged.count) \(label) Cell\(newlyFlagged.count == 1 ? "" : "s")")
        maskLayers[idx].flaggedCellIDs.formUnion(newlyFlagged)
        let allFlagged = maskLayers[idx].flaggedCellIDs
        if let stats = lastMaskStats {
            let predictedSet = maskLayers[idx].predictedCellIDs
            let predConfs = maskLayers[idx].predictedCellConfidences
            let predsByID = cellPredictionsByLayer[activeID] ?? [:]
            let activeClasses = maskLayers[idx].cellClasses
            let updated = stats.objects.map { obj -> MaskObjectStat in
                let isFlag = allFlagged.contains(obj.id)
                let resolvedClass = activeClasses[obj.id].map { counterClassName(for: $0) }
                let isPred = (resolvedClass != nil) && predictedSet.contains(obj.id)
                let conf: Double? = isPred ? (predsByID[obj.id]?.confidence ?? predConfs[obj.id]) : nil
                guard isFlag != obj.isFlagged
                    || resolvedClass != obj.cellClass
                    || isPred != obj.isPredictedClass
                    || conf != obj.cellClassConfidence else { return obj }
                return MaskObjectStat(
                    id: obj.id, layerName: obj.layerName, roiName: obj.roiName,
                    areaPx: obj.areaPx, areaUm2: obj.areaUm2,
                    centroidX: obj.centroidX, centroidY: obj.centroidY,
                    bbox: obj.bbox, perimeterPx: obj.perimeterPx,
                    circularity: obj.circularity, spotCount: obj.spotCount,
                    channels: obj.channels, isFlagged: isFlag,
                    perimeterUm: obj.perimeterUm,
                    cellClass: resolvedClass,
                    touchesBorder: obj.touchesBorder,
                    isPredictedClass: isPred,
                    cellClassConfidence: conf
                )
            }
            lastMaskStats = MaskStatsSummary(
                layerName: stats.layerName, scopeLabel: stats.scopeLabel,
                objectCount: stats.objectCount, totalAreaPx: stats.totalAreaPx,
                totalAreaUm2: stats.totalAreaUm2, objects: updated,
                channelLabels: stats.channelLabels, elapsedMs: stats.elapsedMs
            )
            if let b = bundle {
                lastMaskStatsFingerprint = currentMaskStatsFingerprint(for: maskLayers[idx], bundle: b)
            }
        }
        commitMaskLayerMutation(layerID: activeID, invalidateEffectiveCache: false, clearStats: false, scheduleAutoSave: true)
        syncFlaggedCellHighlightIfActive()
        flashStatus("Flagged \(Fmt.grouped(newlyFlagged.count)) \(label.lowercased()) cell\(newlyFlagged.count == 1 ? "" : "s") (⌘Z to undo)")
    }

    /// Non-destructively hides/excludes a batch of cell IDs on the active mask layer in a single undoable step.
    func excludeMaskCells(_ cellIDs: Set<UInt32>, label: String = "Ungated") {
        syncMaskLayersFromBundle()
        guard !cellIDs.isEmpty,
              let activeID = activeMaskLayer?.id,
              let idx = maskLayers.firstIndex(where: { $0.id == activeID }) else { return }
        if maskPlanes32ByID[activeID] == nil,
           let raw32 = rawMask32Plane(for: maskLayers[idx]),
           raw32.maxLabelID > UInt32(UInt16.max) {
            maskPlanes32ByID[activeID] = raw32
        }
        let toHide = cellIDs.subtracting(maskLayers[idx].excludedCellIDs)
        guard !toHide.isEmpty else {
            flashStatus("No visible \(label.lowercased()) cells to hide")
            return
        }
        recordUndo("Hide \(toHide.count) \(label) Cell\(toHide.count == 1 ? "" : "s")")
        maskLayers[idx].excludedCellIDs.formUnion(toHide)
        if let sel32 = selectedCellID32 ?? selectedCellID.map(UInt32.init), toHide.contains(sel32) {
            setSelectedCell(id32: nil)
        }
        commitMaskLayerMutation(
            layerID: activeID,
            markDirty: true,
            reattachActiveOverlay: true,
            rebindSpots: true,
            scheduleAutoSave: true,
            forceShowMasks: showMasks,
            refreshStats: lastMaskStats != nil || showMaskManager
        )
        flashStatus("Hidden \(Fmt.grouped(toHide.count)) \(label.lowercased()) cell\(toHide.count == 1 ? "" : "s") (⌘Z to undo)")
    }
    /// Controls the Population Stats popover (also triggered by clicking a green Stats dot).
    var showPopulationPopover = false
    var showStitchSeams = false
    /// Currently open native resizable workbench subwindows (multiple tools can be open side-by-side!).
    var openWorkbenchWindows: Set<WorkbenchWindowKind> = []
    @ObservationIgnored weak var windowManager: WorkbenchWindowManager?
    @ObservationIgnored private var subwindowEscapeHandlers: [WorkbenchWindowKind: () -> Bool] = [:]
    var hasActiveSheet: Bool { !openWorkbenchWindows.isEmpty }

    func registerSubwindowEscapeHandler(for kind: WorkbenchWindowKind, handler: @escaping () -> Bool) {
        subwindowEscapeHandlers[kind] = handler
    }

    func unregisterSubwindowEscapeHandler(for kind: WorkbenchWindowKind) {
        subwindowEscapeHandlers.removeValue(forKey: kind)
    }

    func consumeSubwindowEscape(for kind: WorkbenchWindowKind) -> Bool {
        subwindowEscapeHandlers[kind]?() ?? false
    }

    func presentSheet(_ sheet: ActiveWorkbenchSheet) {
        let kind = sheet.windowKind
        if (kind == .preferences || kind == .shortcuts), let openGlobal = onOpenGlobalSingletonWindow {
            openGlobal(sheet, kind == .preferences ? activePreferencesTab : nil)
            return
        }
        openWorkbenchWindows.insert(kind)
        windowManager?.open(sheet, model: self)
    }

    func closeSubwindow(_ kind: WorkbenchWindowKind) {
        openWorkbenchWindows.remove(kind)
        windowManager?.close(kind)
    }

    func closeDataBoundSubwindows(keepRunningRunner: Bool = true, preserveReactiveManagers: Bool = false) {
        if let wm = windowManager {
            wm.closeDataBoundWindows(
                keepRunningRunner: keepRunningRunner,
                preserveReactiveManagers: preserveReactiveManagers
            )
        } else {
            openWorkbenchWindows = openWorkbenchWindows.filter { kind in
                if preserveReactiveManagers && kind.survivesFolderStep { return true }
                if kind.isDataBound { return false }
                if kind == .runner { return keepRunningRunner && runner.isRunning }
                return true
            }
        }
    }

    func dismissActiveSheet() {
        if let wm = windowManager, wm.closeKeyWorkbenchWindow() {
            return
        }
        closeDataBoundSubwindows(keepRunningRunner: false)
    }

    func bringMainWindowToFront() {
        guard let win = window else { return }
        if win.isMiniaturized { win.deminiaturize(nil) }
        NSApp.activate()
        win.makeKeyAndOrderFront(nil)
        if let canvas {
            win.makeFirstResponder(canvas)
        }
    }

    /// Compatibility accessors backed by `openWorkbenchWindows` so call sites and GUI self-tests stay concise.
    var showStitchInspector: Bool {
        get { openWorkbenchWindows.contains(.stitchInspector) }
        set { if newValue { presentSheet(.stitchInspector) } else { closeSubwindow(.stitchInspector) } }
    }
    var inspectedSeamID: Int?
    var showProcessInspector: Bool {
        get { openWorkbenchWindows.contains(.processInspector) }
        set { if newValue { presentSheet(.processInspector) } else { closeSubwindow(.processInspector) } }
    }
    /// Persistent per-session tile cache for Process QC (`Analyze All N Tiles` survives closing/reopening the window).
    @ObservationIgnored var processTileCache: [Int: ProcessTileAnalysis] = [:]
    var showIMSTileGrid: Bool {
        get { openWorkbenchWindows.contains(.imsTileGrid) }
        set { if newValue { presentSheet(.imsTileGrid) } else { closeSubwindow(.imsTileGrid) } }
    }
    var imsTileGridURLs: [URL] = []
    /// Spot overlay & unified Spots workspace (Layers & Table + PSF & Overlap).
    var showSpotiflowOverlay = false
    var activeSpotsTab: SpotsWorkspaceTab = .layers
    /// Channel indices selected for native DoG + Radial Symmetry & Fiji RS-FISH spot detection.
    var spotDetectionChannelIndices: Set<Int> = []
    var spotDetectionChannelsInitialized: Bool = false
    var showSpotiflowInvestigator: Bool {
        get { openWorkbenchWindows.contains(.spotManager) && activeSpotsTab == .inspector }
        set {
            if newValue {
                activeSpotsTab = .inspector
                presentSheet(.spotManager)
            } else if activeSpotsTab == .inspector {
                closeSubwindow(.spotManager)
            }
        }
    }
    var customSpotiflowRuns: [SpotiflowRun] = [] {
        willSet {
            guard !isApplyingUndoRedo, !isSuppressingImplicitUndo, bundle != nil, newValue != customSpotiflowRuns else { return }
            let name = newValue.count < customSpotiflowRuns.count ? "Remove Spot Layer" : "Add Spot Layer"
            recordImplicitSpotLayerUndo(name)
        }
    }
    var activeSpotiflowRunID: String?
    var compareSpotiflowRunID: String?
    var spotLayerColors: [String: UInt32] = [:] {
        willSet {
            guard !isApplyingUndoRedo, !isSuppressingImplicitUndo, bundle != nil, newValue != spotLayerColors else { return }
            recordImplicitSpotLayerUndo("Change Spot Layer Color")
        }
    }
    var spotLayerCustomNames: [String: String] = [:] {
        willSet {
            guard !isApplyingUndoRedo, !isSuppressingImplicitUndo, bundle != nil, newValue != spotLayerCustomNames else { return }
            recordImplicitSpotLayerUndo("Rename Spot Layer")
        }
    }
    var hiddenSpotLayerIDs: Set<String> = [] {
        willSet {
            guard !isApplyingUndoRedo, !isSuppressingImplicitUndo, bundle != nil, newValue != hiddenSpotLayerIDs else { return }
            let name = newValue.count > hiddenSpotLayerIDs.count ? "Hide Spot Layer" : "Show Spot Layer"
            recordImplicitSpotLayerUndo(name)
        }
    }
    var removedSpotLayerIDs: Set<String> = [] {
        willSet {
            guard !isApplyingUndoRedo, !isSuppressingImplicitUndo, bundle != nil, newValue != removedSpotLayerIDs else { return }
            let name = newValue.count < removedSpotLayerIDs.count ? "Restore Spot Layers" : "Remove Spot Layer"
            recordImplicitSpotLayerUndo(name)
        }
    }
    /// Spot marker glyph style on the main canvas: `0 = Rings`, `1 = Dots`, `2 = Crosshairs`.
    var spotMarkerStyle: Int = 0
    var isRunningInstantSpots: Bool = false
    /// Non-destructive per-run rejected (excluded) spot IDs (undoable & persisted in `.fgproject`).
    var excludedSpotIDsByRunID: [String: Set<Int>] = [:]
    /// Non-destructive per-run manually added subpixel-snapped spots (undoable & persisted in `.fgproject`).
    var manualAddedSpotsByRunID: [String: [SpotiflowSpot]] = [:]
    /// When true, the Spot Manager table displays rejected spots for review & 1-click restoration.
    var showExcludedSpotsInTable: Bool = false
    /// Monotonic revision bumped whenever spot exclusions or manual spot additions change.
    var spotCurationVersion: Int = 0
    @ObservationIgnored var curatedSpotRunsCache: (key: String, runs: [SpotiflowRun])? = nil
    /// Live status string while a multi-channel sequential Fiji RS-FISH queue is running (`nil` when idle).
    var fijiRSFISHQueueProgress: String? = nil
    var isFijiRSFISHBatchRunning: Bool { fijiRSFISHQueueProgress != nil }
    @ObservationIgnored var fijiRSFISHBatchTask: Task<Void, Never>?
    @ObservationIgnored var fijiRSFISHBatchToken: Int = 0
    @ObservationIgnored var fijiRSFishWatchTask: Task<Void, Never>?
    @ObservationIgnored var fijiRSFishWatchCleanup: (() -> Void)?
    @ObservationIgnored var fijiRSFishWatchToken: Int = 0
    var spotCompareFilter: SpotCompareFilter = .all
    var spotMatchRadiusPx: Double = 2.0
    var spotOverlapRadiusPx: Double = 2.5
    var sharedSummaryConfig: SummaryConfig = .publication
    var compartmentConfig: CompartmentSelectionConfig = CompartmentSelectionConfig()
    var cachedCompartmentAnalysis: CompartmentAnalysisResult? = nil
    var isComputingCompartmentAnalysis: Bool = false
    var activeCompartmentFilter: CompartmentRule? = nil
    var cachedInlineSpotPSFResults: [SpotPSFResult] = []
    var detectCompanionQC: DetectCompanionQC? = nil
    var spotOverlapClusterStepSignal: Int = 0
    var spotOverlapClusterStepDelta: Int = 0
    var activeSpotInvestigatorListTabIsOverlap: Bool = false
    var zOrthoStepSignal: Int = 0
    var zOrthoStepDelta: Int = 0
    @ObservationIgnored var compartmentAnalysisToken: Int = 0
    @ObservationIgnored var compartmentAnalysisTask: Task<Void, Never>?
    @ObservationIgnored var spotReactiveSyncTask: Task<Void, Never>?
    struct CachedMask16Key: Equatable {
        let layerID: UUID
        let editGeneration: Int
        let excluded: Set<UInt32>
        let width: Int
        let height: Int
        let maxLabelID: UInt32
        let uniqueCellCount: Int
        let is32BitSource: Bool
    }

    var maskPlanes32ByID: [UUID: MaskPlane] = [:]
    @ObservationIgnored var effectiveMask32Cache: [UUID: (excluded: Set<UInt32>, rawCount: Int, rawMax: UInt32, plane: MaskPlane)] = [:]
    @ObservationIgnored var effectiveMask16Cache: [UUID: (key: CachedMask16Key, plane: TIFFPlane)] = [:]
    var stagedCropCacheDirectory: URL? = nil
    var spotProbThreshold: Double = 0.5
    /// Tracks whether the user explicitly adjusted the spot threshold on the active dataset so async enrichment never clobbers it.
    var userModifiedSpotThreshold: Bool = false
    /// Optional per-channel probability threshold overrides keyed by Spotiflow channel label (e.g. "488 nm": 0.65).
    /// Channels not present here inherit `spotProbThreshold`.
    var spotChannelThresholds: [String: Double] = [:]
    var spotCellFilter: SpotCellFilter = .all {
        didSet {
            guard oldValue != spotCellFilter, !isApplyingUndoRedo, bundle != nil else { return }
            invalidateSpotCaches(clearSpatialIndices: false)
            scheduleReactiveSpotStatsSync()
        }
    }
    var spotColorMode: SpotColorMode = .channel
    var hiddenSpotChannels: Set<String> = []
    /// When true, Spotiflow spot channel visibility automatically mirrors the image's visible/soloed channels.
    var spotSyncWithImageChannels = true
    /// Interactive drag-to-draw Canvas Crop / ROI box mode (`X` key — works for 3D Z-View, Export, and Spot Inspector).
    var spotROIMode = false
    var spotROIOpensInvestigatorOnRelease = false

    // MARK: Fiji Companion, Multi-ROI Manager, GPU Threshold, Colocalization & Window Sync state

    var installedFijiLUTs: [FijiLUT] = []
    var fijiRoundTripNotice: FijiRoundTripNotice?
    var fijiAutoRunInstalled: Bool = false
    @ObservationIgnored var fijiWatcher: FijiRoundTripWatcher?

    /// Managed ImageJ-compatible ROIs (`RoiSet.zip` lossless round-trip + multi-channel `Measure`).
    var managedROIs: [ImageJROI] = []
    var selectedROIID: UUID? {
        didSet {
            if selectedROIID != nil {
                lastInspectableSelectionKind = .roi
            } else if lastInspectableSelectionKind == .roi {
                lastInspectableSelectionKind = nil
            }
        }
    }
    /// Multi-selection set in ROI Manager for batch delete, recolor, hide/show, and Multi-ROI CellposeSAM/Spotiflow!
    var selectedROIIDs: Set<UUID> = []
    var hoveredROIID: UUID?
    /// When true, clicking an ROI in ROI Manager automatically pans/centers the canvas to it.
    var roiFollowSelection = false
    var showManagedROIs = true
    var roiDrawTool: ROIDrawTool = .none
    /// When false (default), drawing one ROI switches cleanly back to Select/Move mode so you are never trapped drawing accidental boxes.
    var roiKeepDrawingAfterCreate = false
    var activePolygonPoints: [CGPoint] = []
    var activeMultiPoints: [CGPoint] = []

    // MARK: Background ROI & Multi-Class Cell Counter

    @ObservationIgnored private var backgroundMeanCache: (
        bgROIs: [ImageJROI],
        pixelGen: Int,
        showRaw: Bool,
        loadToken: Int,
        means: [Int: Double]
    )? = nil

    var hasBackgroundROI: Bool {
        managedROIs.contains(where: { $0.isVisible && $0.isBackground })
    }

    var backgroundMeanByChannel: [Int: Double] {
        guard let b = bundle else { return [:] }
        let bgROIs = managedROIs.filter { $0.isVisible && $0.isBackground }
        guard !bgROIs.isEmpty else { return [:] }
        if let cached = backgroundMeanCache,
           cached.pixelGen == imagePixelGeneration,
           cached.showRaw == showRaw,
           cached.loadToken == loadToken,
           cached.bgROIs == bgROIs {
            return cached.means
        }
        let means = ROIMeasurementEngine.computeBackgroundMeans(rois: managedROIs, bundle: b, useRaw: showRaw)
        backgroundMeanCache = (bgROIs, imagePixelGeneration, showRaw, loadToken, means)
        return means
    }

    /// Activates Multi-Class Cell Counter on top of the `.multiPoint` ROI tool.
    var isCellCounterMode: Bool = false
    /// Whether Multi-Class Cell Counter classifies segmented Cell Masks or places Points.
    var cellCounterTarget: CellCounterTarget = .masks
    /// Active 1-based cell counter class (`1...8`).
    var activeCounterClass: Int = 1
    /// Default labels for Multi-Class Cell Counter classes (`1...4`; classes `5...8` default to `"Class N"`).
    static let defaultCounterClassNames: [Int: String] = [1: "Positive", 2: "Negative", 3: "Mitotic", 4: "Other"]
    /// Editable labels for Multi-Class Cell Counter classes (`1...8`).
    var counterClassNames: [Int: String] = AppModel.defaultCounterClassNames
    /// Ordered history entry for Cell Counter mask clicks (`⌫` / HUD Undo), preserving prediction provenance.
    struct CellCounterMaskHistoryEntry {
        let layerID: UUID
        let cellID: UInt32
        let previousClass: Int?
        let previousWasPredicted: Bool
        let previousConfidence: Double?
        let previousPrediction: CellPhenotypePrediction?
    }

    /// Ordered history of cell-mask classification clicks for `⌫` / HUD Undo.
    @ObservationIgnored var cellCounterMaskHistory: [CellCounterMaskHistoryEntry] = []
    /// Observed revision bumped whenever `cellCounterMaskHistory` changes so HUD/toolbar Undo buttons stay live.
    var cellCounterMaskHistoryVersion: Int = 0

    func bumpCellCounterMaskHistoryVersion() {
        cellCounterMaskHistoryVersion &+= 1
    }

    func clearCellCounterMaskHistory() {
        guard !cellCounterMaskHistory.isEmpty else { return }
        cellCounterMaskHistory.removeAll()
        cellCounterMaskHistoryVersion &+= 1
    }

    func pruneCellCounterMaskHistory(where shouldRemove: (CellCounterMaskHistoryEntry) -> Bool) {
        let before = cellCounterMaskHistory.count
        cellCounterMaskHistory.removeAll(where: shouldRemove)
        if cellCounterMaskHistory.count != before {
            cellCounterMaskHistoryVersion &+= 1
        }
    }

    /// True when the Cell Counter Undo action (`⌫` / HUD Undo) can revert a mask classification on the active mask layer.
    var canUndoCellCounterMaskAction: Bool {
        _ = cellCounterMaskHistoryVersion
        guard let activeLayer = activeMaskLayer else { return false }
        return cellCounterMaskHistory.contains(where: { $0.layerID == activeLayer.id })
    }

    private struct MaskStatsFingerprintCacheKey: Equatable {
        let layerID: UUID
        let layerName: String
        let layerObjectCount: Int
        let layerExcludedCount: Int
        let layerFlaggedCount: Int
        let layerClassCount: Int
        let layerPredictedCount: Int
        let maskLayerVersionToken: Int
        let imagePixelGeneration: Int
        let loadToken: Int
        let spotCurationVersion: Int
        let spotRevisionToken: Int
        let activeSpotiflowRunID: String?
        let spotProbThreshold: Double
        let spotChannelThresholds: [String: Double]
        let hiddenSpotChannels: Set<String>
        let spotCellFilter: SpotCellFilter
        let spotColocOnlyOverlay: Bool
        let spotColocHighlightCount: Int
        let roiGeometryRevision: Int
        let managedROICount: Int
        let showRaw: Bool
        let calX: Double?
        let calY: Double?
        let stackZ: Int
        let stackT: Int
        let stackMIP: Bool
        let channelLabels: [String]
    }

    @ObservationIgnored private var maskStatsFingerprintCache: (key: MaskStatsFingerprintCacheKey, fingerprint: String)? = nil

    @ObservationIgnored var channelSaturationPercentCache: (
        loadToken: Int,
        pixelGen: Int,
        showRaw: Bool,
        perChannelPct: [UUID: Double]
    )? = nil

    /// Canonical full mask-stats freshness fingerprint matching `DataStatsExporter` across every scientific axis
    /// (layer identity/exclusions/flags/classes/predictions, `showRaw`, Z/T/MIP pixel generation, calibration,
    /// active spot list/curation/channel thresholds, and background ROIs).
    func currentMaskStatsFingerprint(
        for layer: SegmentationMaskLayer,
        bundle b: ChannelBundle,
        spots: [SpotiflowSpot]? = nil
    ) -> String {
        let calX = b.hasValidCalibration ? b.physicalSizeXUm : nil
        let calY = b.hasValidCalibration ? b.effectivePhysicalSizeYUm : nil
        if spots == nil {
            let key = MaskStatsFingerprintCacheKey(
                layerID: layer.id,
                layerName: layer.name,
                layerObjectCount: layer.objectCount,
                layerExcludedCount: layer.excludedCellIDs.count,
                layerFlaggedCount: layer.flaggedCellIDs.count,
                layerClassCount: layer.cellClasses.count,
                layerPredictedCount: layer.predictedCellIDs.count,
                maskLayerVersionToken: maskLayerVersionToken,
                imagePixelGeneration: imagePixelGeneration,
                loadToken: loadToken,
                spotCurationVersion: spotCurationVersion,
                spotRevisionToken: spotRevisionToken,
                activeSpotiflowRunID: activeSpotiflowRunID,
                spotProbThreshold: spotProbThreshold,
                spotChannelThresholds: spotChannelThresholds,
                hiddenSpotChannels: hiddenSpotChannels,
                spotCellFilter: spotCellFilter,
                spotColocOnlyOverlay: spotColocOnlyOverlay,
                spotColocHighlightCount: spotColocHighlightIDs.count,
                roiGeometryRevision: roiGeometryRevision,
                managedROICount: managedROIs.count,
                showRaw: showRaw,
                calX: calX,
                calY: calY,
                stackZ: b.stackDimensions?.currentZ ?? 0,
                stackT: b.stackDimensions?.currentT ?? 0,
                stackMIP: b.stackDimensions?.isMIP ?? false,
                channelLabels: b.channels.map(\.label)
            )
            if let cached = maskStatsFingerprintCache, cached.key == key {
                return cached.fingerprint
            }
            let resolvedSpots = effectiveSpotiflow != nil ? filteredSpotiflowSpots(ignoringImageSync: true) : []
            let fp = DataStatsExporter.maskStatsFingerprint(
                for: layer,
                bundle: b,
                showRaw: showRaw,
                spots: resolvedSpots,
                imagePixelGeneration: imagePixelGeneration,
                physicalSizeXUm: calX,
                physicalSizeYUm: calY,
                spotCurationVersion: spotCurationVersion,
                spotChannelThresholds: spotChannelThresholds,
                partnerTransformSummary: nil,
                managedROIs: managedROIs
            )
            maskStatsFingerprintCache = (key, fp)
            return fp
        }
        let resolvedSpots = spots ?? []
        return DataStatsExporter.maskStatsFingerprint(
            for: layer,
            bundle: b,
            showRaw: showRaw,
            spots: resolvedSpots,
            imagePixelGeneration: imagePixelGeneration,
            physicalSizeXUm: calX,
            physicalSizeYUm: calY,
            spotCurationVersion: spotCurationVersion,
            spotChannelThresholds: spotChannelThresholds,
            partnerTransformSummary: nil,
            managedROIs: managedROIs
        )
    }

    /// Cached mask-stats fingerprint lookup avoiding repeated O(N log N) cell-ID sorting during SwiftUI render ticks.
    func cachedCurrentMaskStatsFingerprint(
        for layer: SegmentationMaskLayer,
        bundle b: ChannelBundle
    ) -> String {
        currentMaskStatsFingerprint(for: layer, bundle: b, spots: nil)
    }

    /// Returns cached Full-Image `lastMaskStats` ONLY when its full scientific fingerprint strictly matches
    /// the current image, layer, calibration, spot curation, and background ROI state.
    func freshFullImageMaskStats(
        for layer: SegmentationMaskLayer,
        bundle b: ChannelBundle,
        spots: [SpotiflowSpot]? = nil
    ) -> MaskStatsSummary? {
        guard let stats = lastMaskStats,
              stats.layerName == layer.name,
              stats.scopeLabel == "Full Image",
              stats.objectCount == layer.activeObjectCount,
              stats.objects.count == layer.activeObjectCount,
              !stats.objects.isEmpty,
              stats.channelLabels == b.channels.map(\.label),
              let cachedFP = lastMaskStatsFingerprint,
              cachedFP == currentMaskStatsFingerprint(for: layer, bundle: b, spots: spots) else {
            return nil
        }
        return stats
    }
    /// Interactive Cell Phenotyping (Random Forest active learning) session caches keyed by mask layer ID.
    /// Authoritative predicted cell IDs and confidences live directly on `SegmentationMaskLayer`.
    var cellPredictionsByLayer: [UUID: [UInt32: CellPhenotypePrediction]] = [:]
    var lastPhenotypeResultByLayer: [UUID: CellPhenotypeClassificationResult] = [:]
    /// Most recently trained or loaded portable classifier (persists across FOV switches in the same session).
    var lastTrainedPhenotypeModel: TrainedCellPhenotypeModel? = nil
    var isRunningPhenotypePrediction: Bool = false
    @ObservationIgnored var phenotypeCursorByLayer: [UUID: Int] = [:]
    @ObservationIgnored var phenotypeRequestToken: Int = 0

    var canClassifyMaskCells: Bool {
        !maskLayers.isEmpty || (bundle?.hasMaskOverlay == true)
    }

    var cellCounterSummaries: [CellCounterClassSummary] {
        let activeLayer = activeMaskLayer
        return ImageJROI.summarizeCellCounter(
            rois: managedROIs,
            maskCellClasses: activeLayer?.cellClasses ?? [:],
            excludedCellIDs: activeLayer?.excludedCellIDs ?? [],
            customClassNames: counterClassNames
        )
    }

    var activeCellCounterSummaries: [CellCounterClassSummary] {
        switch cellCounterTarget {
        case .masks:
            let activeLayer = activeMaskLayer
            return ImageJROI.summarizeCellCounter(
                rois: [],
                maskCellClasses: activeLayer?.cellClasses ?? [:],
                excludedCellIDs: activeLayer?.excludedCellIDs ?? [],
                customClassNames: counterClassNames
            )
        case .points:
            return ImageJROI.summarizeCellCounter(
                rois: managedROIs,
                maskCellClasses: [:],
                excludedCellIDs: [],
                customClassNames: counterClassNames
            )
        }
    }

    // MARK: First-Look Workbench Hooks (Command Palette, Lightbox, Kymograph, Focus Curve & Folder Triage)

    var showCommandPalette: Bool = false
    var showFolderLightbox: Bool = false
    var showKymographSheet: Bool = false
    var kymographRequestToken: Int = 0
    var pendingOpenBatchQC: Bool = false
    /// Live Batch QC replicate quality signals synced from Batch & Conditions into `ScientificQualityPill`.
    var lastBatchQCUnassignedFOVCount: Int = 0
    var lastBatchQCWellOnlyWarning: Bool = false
    @ObservationIgnored var onOpenFolderLightbox: (() -> Void)? = nil
    @ObservationIgnored var onOpenKymograph: (() -> Void)? = nil
    var cachedFocusCurve: FocusCurveResult? = nil
    var isComputingFocusCurve: Bool = false
    @ObservationIgnored var focusCurveTask: Task<Void, Never>? = nil
    @ObservationIgnored var focusCurveToken: Int = 0
    var folderTriageManifest: FolderTriageManifest = FolderTriageManifest()
    @ObservationIgnored private var triageLoadedFolderPath: String? = nil
    @ObservationIgnored private var triageLoadTask: Task<Void, Never>? = nil
    @ObservationIgnored private var triageSaveTask: Task<Void, Never>? = nil

    var activeFolderURL: URL? {
        if let first = bundle?.channels.first?.plane.url {
            return first.deletingLastPathComponent()
        }
        if let dir = bundle?.sourceDirectory {
            return dir
        }
        return folderTIFFs.first?.deletingLastPathComponent()
    }

    func reloadFolderTriage(force: Bool = false) {
        guard let folder = activeFolderURL else {
            triageLoadTask?.cancel()
            triageLoadTask = nil
            triageLoadedFolderPath = nil
            folderTriageManifest = FolderTriageManifest()
            lastBatchQCUnassignedFOVCount = 0
            lastBatchQCWellOnlyWarning = false
            return
        }
        let stdPath = folder.standardizedFileURL.resolvingSymlinksInPath().path
        if !force && triageLoadedFolderPath == stdPath { return }
        if triageLoadedFolderPath != stdPath {
            lastBatchQCUnassignedFOVCount = 0
            lastBatchQCWellOnlyWarning = false
        }
        triageLoadedFolderPath = stdPath
        triageLoadTask?.cancel()
        triageLoadTask = Task { [weak self] in
            let loaded = await Task.detached(priority: .utility) {
                FolderTriageStore.load(forFolder: folder)
            }.value
            guard !Task.isCancelled, let self, self.triageLoadedFolderPath == stdPath else { return }
            self.folderTriageManifest = loaded
            self.triageLoadTask = nil
        }
    }

    func updateTriageEntry(for url: URL, _ mutate: (inout FOVTriageEntry) -> Void) {
        let targetFolder = url.deletingLastPathComponent()
        let key = url.lastPathComponent
        var entry = folderTriageManifest.entry(forFilename: key)
        mutate(&entry)
        let entryIsEmpty = entry.isEmpty
        if entryIsEmpty {
            folderTriageManifest.entries.removeValue(forKey: key)
        } else {
            folderTriageManifest.entries[key] = entry
        }
        let isMultiFolderQueue = (customBrowseURLs?.isEmpty == false)
        let snapshot: FolderTriageManifest
        if isMultiFolderQueue, let queue = customBrowseURLs {
            let targetFolderStdPath = targetFolder.standardizedFileURL.resolvingSymlinksInPath().path
            let allowedFilenames = Set(
                queue
                    .filter { $0.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath().path == targetFolderStdPath }
                    .map(\.lastPathComponent)
            )
            var scoped = FolderTriageManifest(
                version: folderTriageManifest.version,
                entries: folderTriageManifest.entries.filter { allowedFilenames.contains($0.key) }
            )
            if !entryIsEmpty {
                scoped.entries[key] = entry
            }
            snapshot = scoped.pruningEmptyEntries()
        } else {
            snapshot = folderTriageManifest.pruningEmptyEntries()
        }
        let prevSave = triageSaveTask
        triageSaveTask = Task(priority: .utility) { [weak self] in
            let errorMsg: String? = await Task.detached(priority: .utility) {
                _ = await prevSave?.value
                do {
                    if isMultiFolderQueue {
                        var disk = FolderTriageStore.load(forFolder: targetFolder)
                        for (k, v) in snapshot.entries {
                            disk.entries[k] = v
                        }
                        if entryIsEmpty {
                            disk.entries.removeValue(forKey: key)
                        }
                        try FolderTriageStore.save(disk.pruningEmptyEntries(), forFolder: targetFolder)
                    } else {
                        try FolderTriageStore.save(snapshot, forFolder: targetFolder)
                    }
                    return nil
                } catch {
                    return error.localizedDescription
                }
            }.value
            if let errorMsg {
                self?.flashStatus("Could not save triage metadata: \(errorMsg)")
            }
        }
    }

    func openFolderLightbox() {
        guard bundle != nil || !folderTIFFs.isEmpty else {
            presentOpenPanel()
            return
        }
        reloadFolderTriage()
        if let hook = onOpenFolderLightbox {
            hook()
        } else {
            showFolderLightbox = true
        }
    }

    func toggleFolderLightbox() {
        if showFolderLightbox || openWorkbenchWindows.contains(.folderLightbox) {
            closeSubwindow(.folderLightbox)
        } else {
            openFolderLightbox()
        }
    }

    func openKymographForRuler() {
        guard ruler != nil else {
            flashStatus("Draw a Ruler line (R) first to generate a Kymograph")
            return
        }
        guard bundle?.stackDimensions?.hasT == true else {
            flashStatus("Kymograph requires a Time-Series (T > 1) stack")
            return
        }
        kymographRequestToken &+= 1
        if let hook = onOpenKymograph {
            hook()
        } else {
            showKymographSheet = true
        }
    }

    func openBatchQCInAnalysisStudio() {
        pendingOpenBatchQC = true
        openAnalysisStudio()
    }

    /// Multi-Layer Segmentation Mask Stack & Direct Object Quantification (NO ROI conversion needed!).
    var maskLayers: [SegmentationMaskLayer] = []
    var activeMaskLayerID: UUID?
    /// Tracks which `SegmentationMaskLayer.id` currently backs `bundle.maskPlane` so `syncMaskLayersFromBundle()`
    /// never overwrites raw pixels with a curated `effectivePlane()` or inserts phantom duplicates.
    var bundleMaskSourceLayerID: UUID? = nil
    /// Layers modified in memory (erase, merge, replace, curation) that still need persistence on Auto-Save.
    var dirtyMaskLayerIDs: Set<UUID> = [] {
        didSet {
            for id in dirtyMaskLayerIDs where !oldValue.contains(id) {
                maskLayerEditGenerations[id, default: 0] &+= 1
            }
        }
    }
    /// Monotonically increasing per-layer edit revision counter so async auto-save only clears
    /// `dirtyMaskLayerIDs` when no newer edit occurred while the write was in flight.
    @ObservationIgnored var maskLayerEditGenerations: [UUID: Int] = [:]
    /// Layers whose tint color was explicitly customized in Masks Manager (triggers tinted live compositing).
    var customColoredMaskLayerIDs: Set<UUID> = []
    var lastMaskStats: MaskStatsSummary? {
        didSet {
            if lastMaskStats == nil {
                lastMaskStatsFingerprint = nil
            }
        }
    }
    var lastMaskStatsFingerprint: String? = nil
    var isExtractingMaskStats = false
    var maskStatsScope: ROIRunScope = .fullImage
    var maskStatsRequestToken: Int = 0
    var colocRequestToken: Int = 0
    var particleRequestToken: Int = 0
    private(set) var maskLayerVersionToken: Int = 0
    private(set) var roiGeometryRevision: Int = 0
    private(set) var imagePixelGeneration: Int = 0
    var spotRevisionToken: Int = 0

    /// Compact revision key capturing all quantitative analysis invalidation dimensions.
    var currentAnalysisRevisionKey: AnalysisRevisionKey {
        var hash: UInt64 = 14695981039346656037
        func mix(_ value: UInt64) {
            hash ^= value
            hash &*= 1099511628211
        }
        func mixString(_ text: String) {
            for b in text.utf8 {
                hash ^= UInt64(b)
                hash &*= 1099511628211
            }
            mix(0xFF)
        }
        mix(UInt64(bitPattern: Int64(spotRevisionToken)))
        mixString(activeSpotiflowRunID ?? "")
        mix(UInt64(bitPattern: Int64(allSpotiflowRuns.count)))
        mix(UInt64(bitPattern: Int64((spotProbThreshold * 10_000).rounded())))
        for key in spotChannelThresholds.keys.sorted() {
            mixString(key)
            let v = spotChannelThresholds[key] ?? spotProbThreshold
            mix(UInt64(bitPattern: Int64((v * 10_000).rounded())))
        }
        for hidden in hiddenSpotChannels.sorted() {
            mixString(hidden)
        }
        mixString(spotCellFilter.rawValue)
        mix(UInt64(bitPattern: Int64((spotOverlapRadiusPx * 100).rounded())))
        return AnalysisRevisionKey(
            imagePixelGeneration: imagePixelGeneration,
            maskLayerVersion: maskLayerVersionToken,
            roiGeometryRevision: roiGeometryRevision,
            spotRevision: Int(truncatingIfNeeded: hash),
            showRaw: showRaw
        )
    }
    var isUnsavedCropWorkspace: Bool = false
    @ObservationIgnored var compartmentRefreshDebounceTask: Task<Void, Never>?
    @ObservationIgnored var recentOpenToken: Int = 0
    @ObservationIgnored var previousFolderIndexBeforeStep: Int? = nil
    @ObservationIgnored private var failedFolderStepIndex: Int? = nil
    @ObservationIgnored private var failedFolderStepDirection: Int? = nil
    @ObservationIgnored private var pendingFolderStepDirection: Int? = nil
    @ObservationIgnored private var cancelledEnrichmentForOldBundleDuringStep: Bool = false
    @ObservationIgnored private var pendingPostWave1Recipe: DisplayRecipe? = nil
    @ObservationIgnored private var didRestoreProjectRecipeForCurrentLoad: Bool = false
    @ObservationIgnored var didRestoreMasksFromProject: Bool = false
    @ObservationIgnored var didRestoreSpotsFromProject: Bool = false
    @ObservationIgnored var restoredProjectShowSpotOverlay: Bool? = nil
    @ObservationIgnored var restoredProjectMaskExternalPaths: Set<String> = []
    @ObservationIgnored var restoredProjectSpotExclusionIDScheme: String? = nil
    @ObservationIgnored var pendingLegacyExcludedSpotIDsByRunID: [String: Set<Int>] = [:]

    func bumpMaskLayerVersion() {
        if isApplyingUndoRedo {
            for layer in maskLayers {
                maskLayerEditGenerations[layer.id, default: 0] &+= 1
            }
        }
        maskLayerVersionToken &+= 1
        if cachedCompartmentAnalysis != nil
            || compartmentRefreshDebounceTask != nil
            || compartmentAnalysisTask != nil
            || openWorkbenchWindows.contains(.exportStudio) {
            invalidateOrRefreshCompartmentAnalysis(debounced: true)
        }
    }

    func bumpROIGeometryRevision(liveDragOnly: Bool = false) {
        roiGeometryRevision &+= 1
        guard !liveDragOnly else { return }
        bumpDisplayRevision()
        invalidateOrRefreshCompartmentAnalysis(debounced: true)
    }

    func invalidateOrRefreshCompartmentAnalysis(debounced: Bool = true) {
        let shouldRefresh = (cachedCompartmentAnalysis != nil
            || compartmentRefreshDebounceTask != nil
            || compartmentAnalysisTask != nil
            || openWorkbenchWindows.contains(.exportStudio))
        compartmentAnalysisTask?.cancel()
        compartmentAnalysisTask = nil
        isComputingCompartmentAnalysis = false
        cachedCompartmentAnalysis = nil
        compartmentRefreshDebounceTask?.cancel()
        compartmentRefreshDebounceTask = nil
        guard shouldRefresh, bundle != nil, !isDepthColorProjectionActive else { return }
        if !debounced {
            refreshCompartmentAnalysis()
            return
        }
        let token = loadToken
        compartmentRefreshDebounceTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(160))
            guard !Task.isCancelled, let self, self.loadToken == token else { return }
            self.compartmentRefreshDebounceTask = nil
            self.refreshCompartmentAnalysis()
        }
    }

    /// Optional Auto-Save ROIs & Mask Layers as clean ImageJ sidecars (`<stem>.fieldglass_rois.zip` + `*_mask.tif`) beside the image.
    var autoSaveROIsAndMasks: Bool = UserDefaults.standard.bool(forKey: "FGAutoSaveROIsAndMasks")
    @ObservationIgnored var autoSaveTask: Task<Void, Never>?
    @ObservationIgnored var activeAutoSaveWriteTask: Task<Void, Never>? = nil
    @ObservationIgnored var activeAutoSaveInFlight: SidecarInFlightWrite? = nil
    @ObservationIgnored var pendingAutoSaveAfterCurrentWrite: Bool = false
    @ObservationIgnored var queuedDetachedAutoSaveSnapshots: [(snapToken: Int, saveGeneration: UInt64, snapshot: SidecarSaveSnapshot)] = []
    @ObservationIgnored let autoSaveGenerationGate = AutoSaveGenerationGate()
    @ObservationIgnored var lastAutoSaveFailed: Bool = false
    @ObservationIgnored var lastAutoSaveFailedLoadToken: Int? = nil
    @ObservationIgnored var lastAutoSaveErrorMessage: String? = nil
    @ObservationIgnored var failedAutoSaveSnapshots: [PendingSidecarWriteSnapshot] = []
    @ObservationIgnored var isPresentingFailedAutoSaveAlert: Bool = false
    @ObservationIgnored var roiSidecarLoadFailed: Bool = false
    @ObservationIgnored var isRestoringSavedROIs: Bool = false
    @ObservationIgnored var loadedOrWrittenFGMaskPaths: Set<String> = []

    /// Native Undo / Redo snapshot stack (`⌘Z` / `⇧⌘Z`).
    var undoStack: [FieldglassUndoSnapshot] = []
    var redoStack: [FieldglassUndoSnapshot] = []
    @ObservationIgnored var isApplyingUndoRedo = false
    @ObservationIgnored var isSuppressingImplicitUndo = false
    @ObservationIgnored private var lastImplicitSpotUndoAt: CFAbsoluteTime = 0

    @discardableResult
    func withImplicitUndoSuppressed<T>(_ body: () -> T) -> T {
        let prev = isSuppressingImplicitUndo
        isSuppressingImplicitUndo = true
        defer { isSuppressingImplicitUndo = prev }
        return body()
    }

    private func recordImplicitSpotLayerUndo(_ actionName: String) {
        let now = CFAbsoluteTimeGetCurrent()
        // Coalesce multi-property mutations belonging to one synchronous spot-layer edit
        // (e.g. removeSpotLayer clearing customSpotiflowRuns + hiddenSpotLayerIDs + colors/names).
        guard now - lastImplicitSpotUndoAt >= 0.02 else { return }
        lastImplicitSpotUndoAt = now
        recordUndo(actionName)
    }

    /// Modular Sidebar, Inspector Tab & Channel Density Preferences (persisted in UserDefaults).
    var activeInspectorTab: SidebarInspectorTab = .channels
    var selectedChannelID: UUID? = nil {
        didSet {
            guard selectedChannelID != oldValue else { return }
            guard !isAutoShiftingSelectedChannelOnHide else { return }
            let previousEnhanceTarget = enhanceTargetChannelID
            if let nextID = selectedChannelID {
                enhanceTargetChannelID = nextID
            }
            if enhanceConfig.isActive && !enhanceConfig.applyToAllChannels && !showRaw
                && enhanceTargetChannelID != previousEnhanceTarget {
                scheduleEnhancePreviewRecompute()
            }
        }
    }
    var compactChannelCardsOverride: Bool? = UserDefaults.standard.object(forKey: "FGCompactChannelCards") as? Bool
    var expandedChannelIDs: Set<UUID> = []
    var sidebarWidth: CGFloat = {
        let saved = UserDefaults.standard.double(forKey: "FGSidebarWidth")
        return saved >= 270 && saved <= 440 ? CGFloat(saved) : 316
    }()
    var collapsedSidebarModules: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "FGCollapsedSidebarModules") ?? ["pipeline", "spotiflow"])

    /// True when any overlay/companion layer (masks, spots, ROIs, or partner image) is present on the dataset.
    var hasOverlayLayers: Bool {
        bundle?.hasMaskOverlay == true
            || bundle?.maskURL != nil
            || !maskLayers.isEmpty
            || effectiveSpotiflow != nil
            || !allSpotiflowRuns.isEmpty
            || !managedROIs.isEmpty
            || hasSpatialCompanionContext
    }

    var effectiveCompactChannelCards: Bool {
        if let override = compactChannelCardsOverride { return override }
        return (bundle?.channels.count ?? 0) >= 5
    }

    func setCompactChannelCards(_ compact: Bool?) {
        compactChannelCardsOverride = compact
        if let compact {
            UserDefaults.standard.set(compact, forKey: "FGCompactChannelCards")
        } else {
            UserDefaults.standard.removeObject(forKey: "FGCompactChannelCards")
        }
        NotificationCenter.default.post(name: .fieldglassPreferencesDidChange, object: self)
    }

    func toggleCompactChannelCards() {
        switch compactChannelCardsOverride {
        case nil:
            setCompactChannelCards(true)
            flashStatus("Channel cards: Compact")
        case true?:
            setCompactChannelCards(false)
            flashStatus("Channel cards: Detailed")
        case false?:
            setCompactChannelCards(nil)
            flashStatus("Channel cards: Auto Focus")
        }
    }

    func setSidebarWidth(_ width: CGFloat, persist: Bool = true) {
        let clamped = min(max(width, 280), 420)
        sidebarWidth = clamped
        if persist {
            UserDefaults.standard.set(Double(clamped), forKey: "FGSidebarWidth")
            NotificationCenter.default.post(name: .fieldglassPreferencesDidChange, object: self)
        }
    }

    func isSidebarModuleCollapsed(_ id: String) -> Bool {
        collapsedSidebarModules.contains(id)
    }

    func toggleSidebarModule(_ id: String) {
        if collapsedSidebarModules.contains(id) {
            collapsedSidebarModules.remove(id)
        } else {
            collapsedSidebarModules.insert(id)
        }
        UserDefaults.standard.set(Array(collapsedSidebarModules), forKey: "FGCollapsedSidebarModules")
        NotificationCenter.default.post(name: .fieldglassPreferencesDidChange, object: self)
    }

    var showROIManager: Bool {
        get { openWorkbenchWindows.contains(.roiManager) }
        set { if newValue { presentSheet(.roiManager) } else { closeSubwindow(.roiManager) } }
    }

    var showAnalysisStudio: Bool {
        get { openWorkbenchWindows.contains(.analysisStudio) }
        set { if newValue { presentSheet(.analysisStudio) } else { closeSubwindow(.analysisStudio) } }
    }

    var showShortcuts: Bool {
        get { openWorkbenchWindows.contains(.shortcuts) }
        set { if newValue { presentSheet(.shortcuts) } else { closeSubwindow(.shortcuts) } }
    }

    var showPreferences: Bool {
        get { openWorkbenchWindows.contains(.preferences) }
        set { if newValue { presentSheet(.preferences) } else { closeSubwindow(.preferences) } }
    }

    func openShortcuts() {
        if let openGlobal = onOpenGlobalSingletonWindow {
            openGlobal(.shortcuts, nil)
            return
        }
        presentSheet(.shortcuts)
    }

    func openPreferences(tab: PreferencesTab? = nil) {
        if let tab { activePreferencesTab = tab }
        if let openGlobal = onOpenGlobalSingletonWindow {
            openGlobal(.preferences, tab)
            return
        }
        presentSheet(.preferences)
    }

    /// Resolves lossless 32-bit `MaskPlane` objects keyed by `SegmentationMaskLayer.id` (including active Spatial Masks A/B).
    /// Resolves effective (curated, `excludedCellIDs` applied) 32-bit `MaskPlane`s for all mask layers.
    func resolvedMaskPlanes32ByID() -> [UUID: MaskPlane] {
        var result: [UUID: MaskPlane] = [:]
        for layer in maskLayers {
            if let eff = effectiveMask32Plane(for: layer) {
                result[layer.id] = eff
            }
        }
        return result
    }

    /// Resolves raw (pre-exclusion) 32-bit `MaskPlane`s for lossless `.fgproject` packaging where `excludedCellIDs` are stored separately.
    func resolvedRawMaskPlanes32ByID() -> [UUID: MaskPlane] {
        var result: [UUID: MaskPlane] = [:]
        for layer in maskLayers {
            if let raw = rawMask32Plane(for: layer) {
                result[layer.id] = raw
            }
        }
        return result
    }

    static func maskRenderStyleRawString(_ style: Int) -> String {
        switch style {
        case 1: return "outlines"
        case 2: return "solid"
        default: return "outlineFill"
        }
    }

    static func parseMaskRenderStyle(_ raw: String) -> Int? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "0", "outlinefill", "outline+fill", "outline_fill", "both":
            return 0
        case "1", "outlines", "outline", "contours", "contour":
            return 1
        case "2", "solid", "fill":
            return 2
        default:
            return nil
        }
    }

    /// Asynchronously computes spatial compartment & multi-layer spot/mask combination analysis off `@MainActor`.
    func refreshCompartmentAnalysis(config overrideConfig: CompartmentSelectionConfig? = nil) {
        guard let b = bundle else {
            compartmentAnalysisTask?.cancel()
            compartmentAnalysisTask = nil
            isComputingCompartmentAnalysis = false
            cachedCompartmentAnalysis = nil
            return
        }
        if isDepthColorProjectionActive {
            compartmentAnalysisTask?.cancel()
            compartmentAnalysisTask = nil
            isComputingCompartmentAnalysis = false
            cachedCompartmentAnalysis = nil
            return
        }
        syncMaskLayersFromBundle()
        let layers = maskLayers
        var effectiveCfg = overrideConfig ?? compartmentConfig
        let wasUninitialized = (effectiveCfg.primaryMaskLayerID == nil && effectiveCfg.secondaryMaskLayerID == nil)
        if let overrideConfig {
            compartmentConfig = overrideConfig
        }
        if effectiveCfg.primaryMaskLayerID == nil
            || !layers.contains(where: { $0.id == effectiveCfg.primaryMaskLayerID }) {
            effectiveCfg.primaryMaskLayerID = activeMaskLayer?.id ?? layers.first?.id
        }
        if let secID = effectiveCfg.secondaryMaskLayerID {
            if secID == effectiveCfg.primaryMaskLayerID || !layers.contains(where: { $0.id == secID }) {
                effectiveCfg.secondaryMaskLayerID = nil
            }
        }
        if wasUninitialized, effectiveCfg.secondaryMaskLayerID == nil, layers.count >= 2 {
            effectiveCfg.secondaryMaskLayerID = layers.first(where: { $0.id != effectiveCfg.primaryMaskLayerID })?.id
        }
        if wasUninitialized && overrideConfig == nil {
            compartmentConfig.primaryMaskLayerID = effectiveCfg.primaryMaskLayerID
            compartmentConfig.secondaryMaskLayerID = effectiveCfg.secondaryMaskLayerID
        }

        let frozenConfig = effectiveCfg
        let spotSources: [LabeledSpotSource] = allSpotiflowRuns.map { run in
            LabeledSpotSource(
                id: run.id,
                name: spotLayerDisplayName(run),
                spots: filteredSpots(in: run.dataset, ignoringImageSync: false, applyColocFilter: false)
            )
        }
        let rois = effectiveExportROIs().filter(\.isVisible)
        let planes32 = resolvedMaskPlanes32ByID()
        let token = loadToken
        let pxGen = imagePixelGeneration
        compartmentAnalysisToken += 1
        let reqToken = compartmentAnalysisToken
        compartmentAnalysisTask?.cancel()
        isComputingCompartmentAnalysis = true

        compartmentAnalysisTask = Task { [weak self] in
            let workTask = Task.detached(priority: .userInitiated) {
                CompartmentAnalysisEngine.analyze(
                    bundle: b,
                    spotSources: spotSources,
                    maskLayers: layers,
                    rois: rois,
                    config: frozenConfig,
                    maskPlanes32ByID: planes32
                )
            }
            let result = await withTaskCancellationHandler {
                await workTask.value
            } onCancel: {
                workTask.cancel()
            }
            await MainActor.run {
                guard let self, !Task.isCancelled,
                      self.loadToken == token,
                      self.imagePixelGeneration == pxGen,
                      self.compartmentAnalysisToken == reqToken else { return }
                self.cachedCompartmentAnalysis = result
                self.isComputingCompartmentAnalysis = false
                self.compartmentAnalysisTask = nil
            }
        }
    }

    /// Opens Export Studio directly to `.dataStats` (`Measurements`) and triggers spatial compartment analysis.
    func openSpatialCompartments() {
        guard bundle != nil else { return }
        pendingExportInitialPreviewKind = .compartmentAnalysis
        exportPreviewRequestRevision &+= 1
        presentExportPanel(mode: .dataStats)
        refreshCompartmentAnalysis()
    }

    /// Removes any temporary staged cropout directory under `~/Library/Caches/Fieldglass/CroppedWorkspaces/`.
    func cleanupStagedCropCacheDirectory() {
        guard let dir = stagedCropCacheDirectory else { return }
        stagedCropCacheDirectory = nil
        let stdPath = dir.standardizedFileURL.path
        guard stdPath.contains("/Library/Caches/Fieldglass/CroppedWorkspaces/") else { return }
        try? FileManager.default.removeItem(at: dir)
    }

    /// Applies any pending `fieldglass://open?...` actions (`recipe`, `diff`, `panel`) once primary data is ready.
    func applyPendingSchemeActions() {
        if let recipeURL = pendingSchemeRecipeURL {
            pendingSchemeRecipeURL = nil
            if FileManager.default.fileExists(atPath: recipeURL.path),
               let recipe = try? DisplayRecipe.load(from: recipeURL) {
                applyDisplayRecipe(recipe)
            }
        }
        if let diffURL = pendingSchemeDiffURL {
            pendingSchemeDiffURL = nil
            if bundle?.isLabelMask != true, FileManager.default.fileExists(atPath: diffURL.path) {
                loadExternalPartnerImage(url: diffURL, defaultMode: .difference)
            }
        }
        if let panel = pendingSchemePanel {
            pendingSchemePanel = nil
            openNamedWorkbenchPanel(panel)
        }
    }

    func openNamedWorkbenchPanel(_ rawPanel: String) {
        switch rawPanel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "compartments", "compartment":
            openSpatialCompartments()
        case "spots", "spot", "spotiflow":
            openSpotManager()
        case "masks", "mask":
            openMaskManager()
        case "spatial":
            openSpatialWorkbench()
        default:
            break
        }
    }

    func openThresholdForActiveRegion() {
        if let ctx = activeRegionContext {
            setAnalysisScope(ctx.roiID.map { .roi($0) } ?? .quickCrop)
        }
        analysisStudioTab = .threshold
        if isDepthColorProjectionActive {
            warnDepthColorQuantificationBlocked()
        } else if !thresholdEnabled {
            toggleThresholdOverlay()
        }
        openAnalysisStudio()
    }

    func openColocalizationForActiveRegion() {
        if let ctx = activeRegionContext {
            setAnalysisScope(ctx.roiID.map { .roi($0) } ?? .quickCrop)
        }
        analysisStudioTab = .colocalization
        openAnalysisStudio()
    }

    func openSpotsForActiveRegion() {
        guard let ctx = activeRegionContext else {
            openSpotiflowInvestigator()
            return
        }
        let r = ctx.rect
        openSpotiflowInvestigator(scope: .region(minX: Double(r.minX), minY: Double(r.minY), maxX: Double(r.maxX), maxY: Double(r.maxY)))
    }

    /// Live GPU Interactive Thresholding (`buffer(5)` on Metal, 60 fps zero-copy).
    var thresholdEnabled = false {
        didSet { if thresholdEnabled != oldValue { bumpDisplayRevision() } }
    }
    var thresholdChannelIndex = 0
    /// 0 = Red fill, 1 = Over/Under (Blue < lo, Red > hi), 2 = Cyan outline.
    var thresholdOverlayMode = 0
    var thresholdLower: UInt16 = 500
    var thresholdUpper: UInt16 = 65535
    var thresholdOpacity: Float = 0.55
    /// Highlighted auto-threshold method (`nil` when adjusted manually).
    var activeAutoThresholdMethod: AutoThresholdMethod? = nil
    /// Unified analysis scope shared across GPU Threshold clip, Particle Counter, and 2D Colocalization.
    var analysisScope: AnalysisScope = .fullImage
    /// Active tab in Analysis Studio (`Threshold` vs `Colocalization`).
    var analysisStudioTab: AnalysisStudioTab = .threshold
    /// Subwindows pinned to float cleanly above the darkroom canvas so interacting with the canvas never buries them.
    var floatingSubwindows: Set<WorkbenchWindowKind> = {
        if let saved = UserDefaults.standard.stringArray(forKey: "FGFloatingSubwindows") {
            return Set(saved.compactMap(WorkbenchWindowKind.init(rawValue:)))
        }
        return [.roiManager, .maskManager, .spotManager, .analysisStudio]
    }()
    /// One-shot crop rect passed to Export Studio without mutating the live canvas `spotROIRect`.
    var pendingExportCropRect: CGRect? = nil

    /// Live 9×9 raw uint16 Pixel Matrix Inspector floating pill.
    var showPixelMatrix = false
    /// Optional frozen pixel coordinate in the 9×9 matrix so you can move the cursor to Copy TSV without numbers shifting.
    var pinnedPixelMatrixCoord: PixelCoord? = nil {
        didSet {
            if pinnedPixelMatrixCoord == nil {
                if pinnedPixelMatrixIsPartner { pinnedPixelMatrixIsPartner = false }
                if pinnedPixelMatrixIsRawWipe { pinnedPixelMatrixIsRawWipe = false }
            }
        }
    }
    /// Whether the pinned 9×9 matrix targets the Partner compare tile/bundle instead of the Primary image.
    var pinnedPixelMatrixIsPartner: Bool = false
    /// Whether the pinned 9×9 matrix targets the Raw side of a Raw Sibling wipe/compare instead of Processed pixels.
    var pinnedPixelMatrixIsRawWipe: Bool = false
    /// Synchronize pan/zoom/Z/cursor across multiple Fieldglass windows.
    var syncWindowsEnabled = false
    /// Active Z-projection mode when projection is enabled (`max`, `mean`, `sum`, `stdDev`, `depthColor`).
    var zProjectionMode: ZProjectionKind = .max
    /// Live drag preview for ROI drawing tools (`Rect`, `Oval`, `Line`).
    var activeROIDragStart: CGPoint?
    var activeROIDragCurrent: CGPoint?
    /// Last computed multi-ROI measurement table & analysis results.
    var roiMeasurements: [ROIMeasurementResult] = [] {
        didSet {
            if roiMeasurements.isEmpty {
                lastROIMeasurementsFingerprint = nil
            }
        }
    }
    private(set) var lastROIMeasurementsFingerprint: String? = nil

    func setROIMeasurements(_ measurements: [ROIMeasurementResult], fingerprint: String?) {
        roiMeasurements = measurements
        lastROIMeasurementsFingerprint = measurements.isEmpty ? nil : fingerprint
    }
    var lastParticleSummary: ParticleAnalysisSummary?
    /// Exact population mean intensity across ALL detected particles before the 2,000-row table truncation cap.
    var lastParticlePopulationMeanIntensity: Double? = nil
    var lastColocalization: ColocalizationResult?
    @ObservationIgnored var thresholdPrefixCache: (key: String, total: Int, prefix: [Int])?
    @ObservationIgnored var draggingROIID: UUID?
    @ObservationIgnored var draggingROILastImagePt: CGPoint?
    @ObservationIgnored var draggingROIStartImagePt: CGPoint?
    @ObservationIgnored var draggingROIStartDevicePt: CGPoint?
    @ObservationIgnored var draggingROIInitialBounds: CGRect?
    @ObservationIgnored var draggingROIInitialPoints: [CGPoint]?
    @ObservationIgnored var draggingROIInitialLineStart: CGPoint?
    @ObservationIgnored var draggingROIInitialLineEnd: CGPoint?
    @ObservationIgnored var draggingROIDidMutate = false
    @ObservationIgnored var resizingROICorner: ROICornerHandle?
    @ObservationIgnored var resizingROIAnchorBounds: CGRect?
    @ObservationIgnored var draggingRulerEndpoint: Int? = nil
    @ObservationIgnored var draggingRulerDidMutate = false
    @ObservationIgnored private var draggingRulerInitialLine: RulerLine? = nil
    @ObservationIgnored var lastCoalescedUndo: (actionName: String, timestamp: Date)?
    @ObservationIgnored var roiMeasureDebounceTask: Task<Void, Never>?
    @ObservationIgnored var onOpenBundleInNewWindow: ((ChannelBundle, [SegmentationMaskLayer], [ImageJROI], [SpotiflowRun], String, CroppedWorkspaceDisplayState) -> Void)?
    @ObservationIgnored var pendingRestoredROIs: [ImageJROI]?
    @ObservationIgnored var pendingRestoredMaskLayers: [SegmentationMaskLayer]?
    @ObservationIgnored var pendingDroppedLUTs: [URL] = []
    @ObservationIgnored var pendingProjectRestore: PendingProjectRestore?
    @ObservationIgnored private(set) var preDepthColorDisplay: [DepthColorSavedChannelDisplay]?
    var spotROIRect: CGRect?
    @ObservationIgnored var spotROIDragStart: CGPoint?
    var spotInvestigationScope: SpotInvestigationScope = .fullImage
    var selectedSpotID: Int? {
        didSet {
            if selectedSpotID != nil {
                lastInspectableSelectionKind = .spot
            } else if lastInspectableSelectionKind == .spot {
                lastInspectableSelectionKind = nil
            }
        }
    }
    var selectedSpotRunID: String? = nil
    var hoveredSpotID: Int? {
        didSet {
            if hoveredSpotID == nil { hoveredSpotCache = nil }
        }
    }
    @ObservationIgnored var hoveredSpotCache: SpotiflowSpot?
    /// Highlight only cross-channel colocalized spots on the live canvas when toggled from Investigator.
    var spotColocOnlyOverlay = false
    var spotColocHighlightIDs: Set<Int> = []
    var spotCompartmentHighlightIDs: Set<Int> = [] {
        didSet { compartmentHighlightSpotsCache = nil }
    }
    var spotCompartmentHighlightRunID: String? = nil {
        didSet { compartmentHighlightSpotsCache = nil }
    }
    var spotColocPairLabels: (String, String)? = nil
    @ObservationIgnored var spotFilterCache: (key: String, spots: [SpotiflowSpot])?
    @ObservationIgnored var spotGridFilterCache: (key: String, spots: [SpotiflowSpot])?
    @ObservationIgnored var spotCompareCache: (key: String, comparison: SpotiflowComparison)?
    @ObservationIgnored var spotSpatialIndexCache: (key: String, index: SpotiflowSpatialIndex)?
    @ObservationIgnored var perLayerSpotSpatialIndices: [String: (key: String, index: SpotiflowSpatialIndex)] = [:]
    @ObservationIgnored var perLayerSpotFilterCache: [String: (key: String, spots: [SpotiflowSpot])] = [:]
    @ObservationIgnored var compartmentHighlightSpotsCache: (key: String, spots: [SpotiflowSpot])?
    @ObservationIgnored var spotMaskRebindTask: Task<Void, Never>?
    @ObservationIgnored var spotMaskRebindToken: Int = 0
    @ObservationIgnored var spotCellCountsCache: (key: String, counts: [UInt32: [Int: Int]], totals: [UInt32: Int])?
    /// Pipeline runner window presentation + pre-selected step.
    var showRunnerSheet: Bool {
        get { openWorkbenchWindows.contains(.runner) }
        set { if newValue { presentSheet(.runner) } else { closeSubwindow(.runner) } }
    }
    var runnerKind: DIPSCommandKind = .process
    /// Z/T requested by the scrubber but not yet installed (keeps the slider responsive while loading).
    private(set) var pendingZ: Int?
    private(set) var pendingT: Int?
    private(set) var isSliceLoading = false
    private(set) var isMIPComputing = false
    private(set) var isStageLoading = false
    /// Top-centre HUD pill after a stage blink ("DENOISED" / "CORRECTED").
    private(set) var stageHUD: String?
    @ObservationIgnored private var sliceToken = 0
    @ObservationIgnored private var stageToken = 0
    @ObservationIgnored private var sliceTask: Task<Void, Never>?
    @ObservationIgnored private var stageTask: Task<Void, Never>?
    @ObservationIgnored private var stageHUDToken = 0

    /// Identity of a decoded stage bundle: the stage files plus the exact Z/T/MIP/projection it was decoded at.
    struct StageCacheKey: Equatable {
        let stageURLs: [String]
        let z: Int
        let t: Int
        let isMIP: Bool
        let projectionKind: ZProjectionKind
        let zRange: ClosedRange<Int>?
    }

    /// One-stage blink cache: the previously shown DIPS stage, fully decoded (zero disk I/O on Space).
    @ObservationIgnored var stageCache: (key: StageCacheKey, bundle: ChannelBundle)?

    func stageKey(for b: ChannelBundle) -> StageCacheKey {
        let urls = b.dipsStages.first(where: \.isCurrent)?.urls ?? b.sourceURLs
        let d = b.stackDimensions
        let mip = d?.isMIP ?? false
        return StageCacheKey(
            stageURLs: urls.map(\.standardizedFileURL.path).sorted(),
            z: d?.currentZ ?? 0,
            t: d?.currentT ?? 0,
            isMIP: mip,
            projectionKind: mip ? zProjectionMode : .max,
            zRange: mip ? zProjectionRange : nil
        )
    }

    /// Shared stage decode helper respecting the active Z-projection mode & Z-range,
    /// reused by both `switchStage(to:)` and Stage Compare (`loadPartnerStage(for:)`).
    nonisolated static func loadStageBundle(
        urls: [URL],
        zIndex: Int?,
        tIndex: Int,
        mip: Bool,
        projectionKind: ZProjectionKind,
        zRange: ClosedRange<Int>?
    ) throws -> (bundle: ChannelBundle, appliedDepthColor: Bool) {
        if Task.isCancelled { throw CancellationError() }
        let needsCustomProjection = mip && (projectionKind != .max || zRange != nil)
        if needsCustomProjection {
            let base = try ChannelLoader.load(urls: urls, zIndex: zIndex ?? 0, tIndex: tIndex, mip: false)
            if Task.isCancelled { throw CancellationError() }
            if let dims = base.stackDimensions, dims.sizeZ > 1 {
                let projected = try ChannelLoader.loadSlice(
                    of: base,
                    zIndex: zIndex ?? 0,
                    tIndex: tIndex,
                    mip: true,
                    projectionKind: projectionKind,
                    zRange: zRange
                )
                if Task.isCancelled { throw CancellationError() }
                return (projected, projectionKind == .depthColor)
            }
            return (base, false)
        }
        let loaded = try ChannelLoader.load(urls: urls, zIndex: zIndex, tIndex: tIndex, mip: mip)
        if Task.isCancelled { throw CancellationError() }
        return (loaded, false)
    }

    fileprivate func nextSliceToken() -> Int {
        sliceToken += 1
        return sliceToken
    }

    fileprivate func isCurrentSlice(_ token: Int) -> Bool { token == sliceToken }

    /// Cancels any in-flight Z/T slice load and resets its spinners.
    func cancelSliceLoad() {
        sliceToken += 1
        sliceTask?.cancel()
        sliceTask = nil
        isSliceLoading = false
        isMIPComputing = false
        pendingZ = nil
        pendingT = nil
    }

    /// Cancels any in-flight DIPS stage switch and resets its spinner.
    func cancelStageLoad() {
        stageToken += 1
        stageTask?.cancel()
        stageTask = nil
        isStageLoading = false
    }

    /// Carries every per-channel display setting from `old` onto `loaded` (matched by wavelength, else index).
    private static func preservingDisplay(_ loaded: ChannelBundle, from old: ChannelBundle) -> ChannelBundle {
        var out = loaded
        for i in out.channels.indices {
            let nm = out.channels[i].wavelengthNm
            let match = old.channels.first { nm != nil && $0.wavelengthNm == nm }
                ?? (old.channels.indices.contains(i) ? old.channels[i] : nil)
            if let match { out.channels[i].display = match.display }
        }
        return out
    }

    /// Installs a same-FOV bundle (slice / stage) without touching contrast or viewport.
    func installPreservingView(_ loaded: ChannelBundle, isSliceInstall: Bool = false) {
        let old = bundle
        let previousSelectedIndex = old?.channels.firstIndex(where: { $0.id == selectedChannelID })
        let previousEnhanceTargetIndex = old.flatMap { oldBundle in
            enhanceTargetChannelID.flatMap { tid in oldBundle.channels.firstIndex(where: { $0.id == tid }) }
        }
        var next = loaded
        if let old { next = Self.preservingDisplay(loaded, from: old) }
        if next.channels.count > Self.maxChannels { next.channels = Array(next.channels.prefix(Self.maxChannels)) }
        let sameShape = old.map { $0.width == next.width && $0.height == next.height } ?? false
        let samePrimarySource: Bool = {
            guard let old else { return false }
            if isSliceInstall { return true }
            let oldPaths = old.sourceURLs.map { $0.standardizedFileURL.path }.sorted()
            let nextPaths = next.sourceURLs.map { $0.standardizedFileURL.path }.sorted()
            return !oldPaths.isEmpty && oldPaths == nextPaths
        }()
        // Preserve enrichment fields that completed asynchronously while a Z/T slice decode was in flight.
        if samePrimarySource, let old {
            var mergedChannels = next.channels
            for i in mergedChannels.indices where old.channels.indices.contains(i) {
                let curCh = mergedChannels[i]
                let oldCh = old.channels[i]
                let resolvedNm = curCh.wavelengthNm ?? oldCh.wavelengthNm
                let resolvedLabel: String = {
                    if curCh.label.isEmpty && !oldCh.label.isEmpty { return oldCh.label }
                    if let nm = resolvedNm, curCh.label == "\(nm) nm", oldCh.label.contains("·") {
                        return oldCh.label
                    }
                    return curCh.label
                }()
                if resolvedLabel != curCh.label || resolvedNm != curCh.wavelengthNm {
                    mergedChannels[i] = LoadedChannel(
                        id: curCh.id, index: curCh.index, label: resolvedLabel, wavelengthNm: resolvedNm,
                        plane: curCh.plane, stats: curCh.stats,
                        rawSiblingURL: curCh.rawSiblingURL, rawPlane: curCh.rawPlane, display: curCh.display
                    )
                }
            }
            let mergedMaskURL = next.maskURL ?? (sameShape ? old.maskURL : nil)
            let mergedMaskPlane = next.maskPlane ?? (sameShape ? old.maskPlane : nil)
            let mergedMaskPlane32 = next.maskPlane32 ?? (sameShape ? old.maskPlane32 : nil)
            let mergedMaskCellCount = (next.maskPlane != nil || next.maskPlane32 != nil)
                ? next.maskCellCount
                : ((sameShape && (old.maskPlane != nil || old.maskPlane32 != nil)) ? old.maskCellCount : next.maskCellCount)
            let mergedSpotiflowRuns = next.spotiflowRuns.isEmpty ? old.spotiflowRuns : next.spotiflowRuns
            let mergedSpotiflow = next.spotiflow ?? mergedSpotiflowRuns.first?.dataset ?? old.spotiflow
            next = ChannelBundle(
                title: next.title, sourceDirectory: next.sourceDirectory,
                width: next.width, height: next.height, channels: mergedChannels,
                isStandardRGB: next.isStandardRGB,
                physicalSizeXUm: next.physicalSizeXUm ?? old.physicalSizeXUm,
                physicalSizeYUm: next.physicalSizeYUm ?? old.physicalSizeYUm,
                fileFormat: next.fileFormat, isLabelMask: next.isLabelMask,
                maskURL: mergedMaskURL,
                maskPlane: mergedMaskPlane,
                maskPlane32: mergedMaskPlane32,
                maskCellCount: mergedMaskCellCount,
                stackDimensions: next.stackDimensions, sourceURLs: next.sourceURLs,
                dipsStages: next.dipsStages.isEmpty ? old.dipsStages : next.dipsStages,
                dipsInfo: next.dipsInfo ?? old.dipsInfo,
                dipsOverview: next.dipsOverview ?? old.dipsOverview,
                stitchOverlay: next.stitchOverlay ?? old.stitchOverlay,
                cellTable: next.cellTable ?? old.cellTable,
                spotiflow: mergedSpotiflow,
                spotiflowRuns: mergedSpotiflowRuns,
                overviewDownsampleFactor: next.overviewDownsampleFactor,
                originalWidth: next.originalWidth, originalHeight: next.originalHeight
            )
        }
        if sameShape, !next.isLabelMask,
           let active = activeMaskLayer,
           active.plane.width == next.width,
           active.plane.height == next.height {
            let effPlane = cachedEffectiveMask16Plane(for: active)
            let effPlane32 = effectiveMask32Plane(for: active)
            next = ChannelBundle(
                title: next.title, sourceDirectory: next.sourceDirectory,
                width: next.width, height: next.height, channels: next.channels,
                isStandardRGB: next.isStandardRGB,
                physicalSizeXUm: next.physicalSizeXUm, physicalSizeYUm: next.physicalSizeYUm,
                fileFormat: next.fileFormat, isLabelMask: next.isLabelMask,
                maskURL: active.url ?? next.maskURL,
                maskPlane: effPlane,
                maskPlane32: effPlane32 ?? next.maskPlane32,
                maskCellCount: active.activeObjectCount,
                stackDimensions: next.stackDimensions, sourceURLs: next.sourceURLs,
                dipsStages: next.dipsStages, dipsInfo: next.dipsInfo,
                dipsOverview: next.dipsOverview, stitchOverlay: next.stitchOverlay,
                cellTable: next.cellTable, spotiflow: next.spotiflow, spotiflowRuns: next.spotiflowRuns,
                overviewDownsampleFactor: next.overviewDownsampleFactor,
                originalWidth: next.originalWidth, originalHeight: next.originalHeight
            )
            bundleMaskSourceLayerID = active.id
        }
        if hasManualCalibrationOverride, let old {
            next = next.withPhysicalCalibration(
                xUm: old.physicalSizeXUm,
                yUm: old.physicalSizeYUm,
                zSpacingUm: manualCalibrationZUm ?? old.stackDimensions?.spacingZUm
            )
        }
        bundle = next
        if let idx = previousSelectedIndex, next.channels.indices.contains(idx) {
            isAutoShiftingSelectedChannelOnHide = true
            selectedChannelID = next.channels[idx].id
            isAutoShiftingSelectedChannelOnHide = false
        } else if !next.channels.contains(where: { $0.id == selectedChannelID }) {
            isAutoShiftingSelectedChannelOnHide = true
            selectedChannelID = next.channels.first?.id
            isAutoShiftingSelectedChannelOnHide = false
        }
        if let eIdx = previousEnhanceTargetIndex, next.channels.indices.contains(eIdx) {
            enhanceTargetChannelID = next.channels[eIdx].id
        } else if let tid = enhanceTargetChannelID, !next.channels.contains(where: { $0.id == tid }) {
            enhanceTargetChannelID = nil
        }
        lastMaskStats = nil
        lastMaskStatsFingerprint = nil
        lastParticleSummary = nil
        lastParticlePopulationMeanIntensity = nil
        lastColocalization = nil
        let zChanged = old?.stackDimensions?.currentZ != next.stackDimensions?.currentZ
        let mipChanged = old?.stackDimensions?.isMIP != next.stackDimensions?.isMIP
        let stageChanged = old?.dipsStages.first(where: \.isCurrent)?.token != next.dipsStages.first(where: \.isCurrent)?.token
        if zChanged || mipChanged || stageChanged || !sameShape {
            timeSeriesProfile = nil
        }
        if stageChanged || !sameShape {
            focusCurveTask?.cancel()
            focusCurveTask = nil
            focusCurveToken &+= 1
            cachedFocusCurve = nil
            isComputingFocusCurve = false
        }
        if zChanged || mipChanged || stageChanged {
            clearSpotCompartmentHighlight()
        }
        if !next.hasAnyRawSibling && showRaw {
            showRaw = false
        }
        if !next.channels.indices.contains(thresholdChannelIndex) {
            thresholdChannelIndex = 0
        }
        compartmentAnalysisTask?.cancel()
        compartmentAnalysisTask = nil
        isComputingCompartmentAnalysis = false
        cachedCompartmentAnalysis = nil
        cachedInlineSpotPSFResults = []
        smartAutoChannels.removeAll()
        preSmartDisplay.removeAll()
        textureGeneration += 1
        imagePixelGeneration += 1
        bumpDisplayRevision()
        if enhanceConfig.isActive {
            enhanceTask?.cancel()
            enhanceTask = nil
            enhanceRequestToken &+= 1
            isComputingEnhancePreview = false
            enhancedPlanesByChannel = [:]
            enhanceTextureGeneration &+= 1
            if !showRaw {
                scheduleEnhancePreviewRecompute()
            }
        }
        if !sameShape {
            ruler = nil
            rulerMode = false
            rulerAwaitingSecondClick = false
            clearSpotROI()
            clearAllManagedROIs()
            thresholdEnabled = false
            thresholdPrefixCache = nil
            setSelectedCell(id32: nil)
            if gatedCellHighlightIDs != nil {
                setGatedCellHighlightIDs(nil)
            }
            activeSignalProfileFilter = nil
            isCellCounterMode = false
            clearCellCounterMaskHistory()
            pinnedPixelMatrixCoord = nil
            clearAllPhenotypeState()
            selectedSpotID = nil
            selectedSpotRunID = nil
            fit()
        } else {
            clampCenter()
            thresholdPrefixCache = nil
            if !managedROIs.isEmpty || spotROIRect != nil { measureManagedROIs() }
        }
        if !canSplitGrid { splitGrid = false }
        refreshHasZOrthoSourceAsync(for: next, loadToken: loadToken)
        window?.title = "Fieldglass — \(next.title)"
        windowManager?.refreshDataBoundTitles(model: self)
        refreshCompareAfterInstall()
        requestRedraw()
    }

    /// Prepares the darkroom canvas for loading a `.fgspatial` companion bundle cleanly.
    func beginSpatialBundleLoading(title: String, preserveFolderStep: Bool = false) {
        flushPendingAutoSaveSidecarIfNeeded()
        stopCine()
        bundle = nil
        isCellCounterMode = false
        clearCellCounterMaskHistory()
        activeInspectorTab = .channels
        selectedChannelID = nil
        enhanceTargetChannelID = nil
        stageCache = nil
        ruler = nil
        rulerMode = false
        rulerAwaitingSecondClick = false
        cursor = nil
        hoveredCursorIsPartner = false
        hoveredPartnerImagePoint = nil
        hoveredGridTileIndex = nil
        showRaw = false
        cancelSliceLoad()
        cancelStageLoad()
        stageHUDToken += 1
        stageHUD = nil
        profileCache = nil
        profileHoverIndex = nil
        fullAxisChannels.removeAll()
        preSoloVisibility = nil
        zProjectionMode = .max
        zProjectionRange = nil
        cineDirection = 1
        originalPhysicalSizeXUm = nil
        originalPhysicalSizeYUm = nil
        originalPhysicalSizeZUm = nil
        manualCalibrationZUm = nil
        hasManualCalibrationOverride = false
        preFullDisplay.removeAll()
        focusCurveTask?.cancel()
        focusCurveTask = nil
        focusCurveToken &+= 1
        cachedFocusCurve = nil
        isComputingFocusCurve = false
        isCellCounterMode = false
        clearCellCounterMaskHistory()
        closeSubwindow(.kymograph)
        backgroundMeanCache = nil
        comparePartnerFolderIndex = nil
        compartmentConfig = CompartmentSelectionConfig()
        sharedSummaryConfig.selectedChannelLabels = nil
        spotCompartmentHighlightIDs = []
        spotCompartmentHighlightRunID = nil
        pendingPostWave1Recipe = nil
        didRestoreProjectRecipeForCurrentLoad = false
        didRestoreMasksFromProject = false
        didRestoreSpotsFromProject = false
        restoredProjectShowSpotOverlay = nil
        restoredProjectMaskExternalPaths = []
        restoredProjectSpotExclusionIDScheme = nil
        pendingLegacyExcludedSpotIDsByRunID = [:]
        isRestoringSavedROIs = false
        cancelledEnrichmentForOldBundleDuringStep = false
        if !preserveFolderStep {
            previousFolderIndexBeforeStep = nil
        }
        WindowSyncManager.shared.broadcastCursor(from: self, imageCoord: nil)
        removedMaskLayerPaths = []
        loadedOrWrittenFGMaskPaths = []
        isUnsavedCropWorkspace = false
        cleanupStagedCropCacheDirectory()
        resetROIInteractionState()
        resetWave3TransientState()
        resetWorkbenchState(preserveReactiveManagers: preserveFolderStep)
        canvas?.purgeGPUBuffers()
        if !preserveFolderStep {
            canvasSessionID &+= 1
        }
        textureGeneration += 1
        imagePixelGeneration += 1
        smartAutoChannels.removeAll()
        preSmartDisplay.removeAll()
        enrichToken += 1
        enrichmentTask?.cancel()
        enrichmentTask = nil
        neighboursTask?.cancel()
        neighboursTask = nil
        isEnrichingDIPS = false
        dipsEnrichmentStage = nil
        isMaskLoading = false
        cleanView = false
        activeInspectorTab = .channels
        selectedChannelID = nil
        loadTask?.cancel()
        loadTask = nil
        isLoading = true
        dismissError()
        loadToken += 1
        loadingState = LoadingState(
            title: title,
            stage: "Loading spatial bundle…",
            detail: nil,
            fraction: 0.25,
            fileBytes: 0,
            isRemoteVolume: false,
            volumeName: nil,
            startedAt: Date()
        )
    }

    /// Installs the primary image bundle decoded as part of a `.fgspatial` companion bundle.
    func installSpatialPrimaryBundle(_ loaded: ChannelBundle, windowTitle: String) {
        isLoading = false
        loadingState = nil
        preDepthColorDisplay = nil
        pendingExportCropRect = nil
        var next = loaded
        if next.channels.count > Self.maxChannels {
            next.channels = Array(next.channels.prefix(Self.maxChannels))
        }
        bundle = next
        captureOriginalCalibration(from: next)
        resetHyperstackPlaybackDefaults(for: next)
        activeInspectorTab = .channels
        selectedChannelID = next.channels.first?.id
        enhanceTargetChannelID = nil
        showRaw = false
        if !canSplitGrid { splitGrid = false }
        refreshHasZOrthoSourceAsync(for: next, loadToken: loadToken)
        textureGeneration += 1
        imagePixelGeneration += 1
        bumpDisplayRevision()
        fit()
        window?.title = "Fieldglass — \(windowTitle)"
        windowManager?.refreshDataBoundTitles(model: self)
        if let pr = pendingProjectRestore {
            pendingProjectRestore = nil
            applyProjectRestore(pr, isSpatialBundle: true)
        } else {
            requestRedraw()
        }
        reloadFolderTriage()
        if let pendingTwoUp = pendingTwoUpPartnerAfterLoad {
            pendingTwoUpPartnerAfterLoad = nil
            openFolderTwoUpCompare(partnerURL: pendingTwoUp.url, lockContrast: pendingTwoUp.lockContrast)
        }
    }

    /// Prepares the darkroom canvas loading overlay for an asynchronous `.fgproject` read without exposing `private(set)` setters.
    func beginProjectSessionLoading(title: String, detail: String?, isRemoteVolume: Bool) -> Int {
        cleanView = false
        loadTask?.cancel()
        loadTask = nil
        loadToken += 1
        isLoading = true
        dismissError()
        loadingState = LoadingState(
            title: title,
            stage: "Reading .fgproject workspace…",
            detail: detail,
            fraction: 0.12,
            fileBytes: 0,
            isRemoteVolume: isRemoteVolume,
            volumeName: nil,
            startedAt: Date()
        )
        return loadToken
    }

    func endProjectSessionLoading() {
        isLoading = false
        loadingState = nil
    }

    /// Cancels spatial loading overlay and displays an error message if loading failed.
    func failSpatialBundleLoading(_ message: String) {
        isLoading = false
        isFolderStepLoading = false
        loadingState = nil
        pendingOpenWithSeams = false
        pendingProjectRestore = nil
        restoreStateAfterAbortedLoad()
        errorMessage = message
        requestRedraw()
    }

    fileprivate func finishSlice(_ result: Result<ChannelBundle, any Error>, isDepthColor: Bool = false) {
        isSliceLoading = false
        isMIPComputing = false
        pendingZ = nil
        pendingT = nil
        switch result {
        case .success(let loaded):
            // Z, T or MIP changed: the cached partner stage is now at the wrong position.
            stageCache = nil
            installPreservingView(loaded, isSliceInstall: true)
            if isDepthColor && loaded.stackDimensions?.isMIP == true {
                if preDepthColorDisplay == nil, let b = bundle {
                    preDepthColorDisplay = b.channels.map { ch in
                        let d = ch.display
                        return DepthColorSavedChannelDisplay(
                            black: d.blackPoint,
                            white: d.whitePoint,
                            gamma: d.gamma,
                            lut: d.lut,
                            customName: d.customLUTName,
                            customPath: d.customLUTPath
                        )
                    }
                }
                if var b = bundle {
                    for i in b.channels.indices {
                        b.channels[i].display.blackPoint = 0
                        b.channels[i].display.whitePoint = 65535
                        b.channels[i].display.gamma = 1.0
                        b.channels[i].display.lut = .viridis
                        b.channels[i].display.customLUTName = nil
                        b.channels[i].display.customLUTPath = nil
                    }
                    bundle = b
                    requestRedraw()
                }
            } else if let saved = preDepthColorDisplay {
                preDepthColorDisplay = nil
                if var b = bundle {
                    for i in b.channels.indices where i < saved.count {
                        let s = saved[i]
                        b.channels[i].display.blackPoint = s.black
                        b.channels[i].display.whitePoint = max(s.white, min(65534, s.black) + 1)
                        b.channels[i].display.gamma = s.gamma
                        b.channels[i].display.lut = s.lut
                        b.channels[i].display.customLUTName = s.customName
                        b.channels[i].display.customLUTPath = s.customPath
                    }
                    bundle = b
                    requestRedraw()
                }
            }
        case .failure(let error):
            if error is CancellationError { return }
            stopCine()
            errorMessage = error.localizedDescription
        }
    }

    fileprivate func finishStage(
        _ result: Result<ChannelBundle, any Error>,
        displayName: String,
        appliedDepthColor: Bool = false
    ) {
        isStageLoading = false
        switch result {
        case .success(let loaded):
            if let current = bundle { stageCache = (stageKey(for: current), current) }
            installPreservingView(loaded, isSliceInstall: false)
            if appliedDepthColor && loaded.stackDimensions?.isMIP == true {
                if preDepthColorDisplay == nil, let b = bundle {
                    preDepthColorDisplay = b.channels.map { ch in
                        let d = ch.display
                        return DepthColorSavedChannelDisplay(
                            black: d.blackPoint,
                            white: d.whitePoint,
                            gamma: d.gamma,
                            lut: d.lut,
                            customName: d.customLUTName,
                            customPath: d.customLUTPath
                        )
                    }
                }
                if var b = bundle {
                    for i in b.channels.indices {
                        b.channels[i].display.blackPoint = 0
                        b.channels[i].display.whitePoint = 65535
                        b.channels[i].display.gamma = 1.0
                        b.channels[i].display.lut = .viridis
                        b.channels[i].display.customLUTName = nil
                        b.channels[i].display.customLUTPath = nil
                    }
                    bundle = b
                    requestRedraw()
                }
            } else {
                if zProjectionMode == .depthColor || loaded.stackDimensions?.hasZ != true {
                    if zProjectionMode == .depthColor {
                        zProjectionMode = .max
                    }
                    if loaded.stackDimensions?.hasZ != true {
                        zProjectionRange = nil
                    }
                }
                if let saved = preDepthColorDisplay {
                    preDepthColorDisplay = nil
                    if var b = bundle {
                        for i in b.channels.indices where i < saved.count {
                            let s = saved[i]
                            b.channels[i].display.blackPoint = s.black
                            b.channels[i].display.whitePoint = max(s.white, min(65534, s.black) + 1)
                            b.channels[i].display.gamma = s.gamma
                            b.channels[i].display.lut = s.lut
                            b.channels[i].display.customLUTName = s.customName
                            b.channels[i].display.customLUTPath = s.customPath
                        }
                        bundle = b
                        requestRedraw()
                    }
                }
            }
            flashStageHUD(displayName.uppercased())
        case .failure(let error):
            if error is CancellationError { return }
            errorMessage = error.localizedDescription
        }
    }

    fileprivate func swapWithStageCache() {
        guard let cached = stageCache, let current = bundle else { return }
        stopCine()
        // An in-flight slice or stage load must never overwrite the blink.
        cancelSliceLoad()
        cancelStageLoad()
        stageCache = (stageKey(for: current), current)
        installPreservingView(cached.bundle, isSliceInstall: false)
        if let b = bundle { flashStageHUD(Self.stageLabel(b)) }
    }

    func flashStageHUD(_ text: String) {
        stageHUDToken += 1
        let token = stageHUDToken
        stageHUD = text
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.1))
            guard let self, self.stageHUDToken == token else { return }
            self.stageHUD = nil
        }
    }

    static func axisKey(_ ch: LoadedChannel) -> String { "\(ch.index)-\(ch.wavelengthNm ?? -1)" }

    func usesFullAxis(_ ch: LoadedChannel) -> Bool { fullAxisChannels.contains(Self.axisKey(ch)) }

    func toggleFullAxis(_ ch: LoadedChannel) {
        let key = Self.axisKey(ch)
        if fullAxisChannels.contains(key) { fullAxisChannels.remove(key) } else { fullAxisChannels.insert(key) }
    }

    // MARK: Viewport (device pixels per image pixel; center in image pixel coordinates)

    private(set) var scale: Double = 1
    private(set) var center = CGPoint.zero
    private(set) var isFitMode = true

    /// Bumped whenever a new bundle arrives so the renderer re-uploads textures exactly once.
    /// Observed on purpose: MetalCompositorView.updateNSView re-reports its viewport when it changes.
    private(set) var textureGeneration = 0
    /// Bumped when closing a window or switching to an unrelated dataset so SwiftUI mounts a virgin
    /// `CompositorMTKView` / `CAMetalLayer` swapchain (making stale IOSurface drawables from a closed image impossible).
    private(set) var canvasSessionID = 0
    /// Exact drawable size of the canvas in device pixels (reported by CompositorMTKView).
    private(set) var viewportPixelSize: CGSize = .zero
    /// Device pixels per point of the canvas' window.
    private(set) var backingScale: Double = 2
    /// Live `dips` runner session (console, options, process) behind the ⇧⌘D sheet.
    @ObservationIgnored let runner = DIPSRunnerSession()
    @ObservationIgnored weak var canvas: CompositorMTKView?
    @ObservationIgnored weak var window: NSWindow?
    @ObservationIgnored private var lastRequestedPaths: [String] = []
    @ObservationIgnored private var lastRequestedFileStamps: [FileStamp] = []
    @ObservationIgnored private var lastRequestedAt: CFAbsoluteTime = 0
    var loadToken = 0
    @ObservationIgnored private var statusToken = 0

    private func clearLastRequestedTracking() {
        lastRequestedPaths = []
        lastRequestedFileStamps = []
        lastRequestedAt = 0
    }

    // MARK: Clearing

    /// Drops every trace of the current image: in-flight loads, decoded bundles, caches and GPU textures.
    /// Called when the window / QuickView closes so nothing stale can ever reappear.
    func clear(purgeCaches: Bool = false) {
        flushPendingAutoSaveSidecarIfNeeded()
        stopCine()
        loadToken += 1
        spatialLoadToken += 1
        loadTask?.cancel()
        loadTask = nil
        cancelPrefetch()
        cancelSliceLoad()
        cancelStageLoad()
        statusToken += 1
        stageHUDToken += 1
        bundle = nil
        isCellCounterMode = false
        clearCellCounterMaskHistory()
        activeInspectorTab = .channels
        selectedChannelID = nil
        enhanceTargetChannelID = nil
        stageCache = nil
        clearLastRequestedTracking()
        isLoading = false
        isFolderStepLoading = false
        pendingOpenWithSeams = false
        pendingSchemeDiffURL = nil
        pendingSchemeRecipeURL = nil
        pendingSchemePanel = nil
        loadingState = nil
        lastLoadTiming = nil
        isEnrichingDIPS = false
        dipsEnrichmentStage = nil
        enrichToken += 1
        enrichmentTask?.cancel()
        enrichmentTask = nil
        neighboursTask?.cancel()
        neighboursTask = nil
        roiMeasureDebounceTask?.cancel()
        roiMeasureDebounceTask = nil
        roiMeasureTask?.cancel()
        roiMeasureTask = nil
        roiMeasureToken &+= 1
        spotProjectRebindTask?.cancel()
        spotProjectRebindTask = nil
        spotProjectRebindToken &+= 1
        zOrthoProbeTask?.cancel()
        zOrthoProbeTask = nil
        hasZOrthoSource = false
        hoveredGridTileIndex = nil
        isMaskLoading = false
        isSpacePanning = false
        remoteSyncedCursor = nil
        userPinnedWorkspaceMode = false
        smartAutoChannels.removeAll()
        preSmartDisplay.removeAll()
        preFullDisplay.removeAll()
        preSoloVisibility = nil
        zProjectionMode = .max
        preDepthColorDisplay = nil
        compartmentConfig = CompartmentSelectionConfig()
        sharedSummaryConfig.selectedChannelLabels = nil
        spotCompartmentHighlightIDs = []
        spotCompartmentHighlightRunID = nil
        spotColocHighlightIDs = []
        pendingPostWave1Recipe = nil
        didRestoreProjectRecipeForCurrentLoad = false
        didRestoreMasksFromProject = false
        didRestoreSpotsFromProject = false
        restoredProjectShowSpotOverlay = nil
        restoredProjectMaskExternalPaths = []
        restoredProjectSpotExclusionIDScheme = nil
        pendingLegacyExcludedSpotIDsByRunID = [:]
        previousFolderIndexBeforeStep = nil
        failedFolderStepIndex = nil
        failedFolderStepDirection = nil
        pendingFolderStepDirection = nil
        cancelledEnrichmentForOldBundleDuringStep = false
        isRestoringSavedROIs = false
        compartmentRefreshDebounceTask?.cancel()
        compartmentRefreshDebounceTask = nil
        pendingExportCropRect = nil
        pendingExportInitialPreviewKind = nil
        pendingProjectRestore = nil
        pendingRestoredROIs = nil
        pendingRestoredMaskLayers = nil
        pendingDroppedLUTs = []
        pendingTwoUpPartnerAfterLoad = nil
        fullAxisChannels.removeAll()
        showClipOverlay = false
        showMasks = true
        cleanView = false
        showProvenancePopover = false
        isSliceLoading = false
        isStageLoading = false
        isMIPComputing = false
        pendingZ = nil
        pendingT = nil
        cursor = nil
        hoveredCursorIsPartner = false
        hoveredPartnerImagePoint = nil
        cursorDeviceAnchor = nil
        dismissError()
        statusMessage = nil
        hint = nil
        stageHUD = nil
        siblingChannelURLs = []
        folderTIFFs = []
        folderIndex = nil
        customBrowseURLs = nil
        cachedFolderDirectoryPath = nil
        customColoredMaskLayerIDs = []
        bundleMaskSourceLayerID = nil
        dirtyMaskLayerIDs = []
        maskLayerEditGenerations = [:]
        pendingAutoSaveAfterCurrentWrite = false
        roiSidecarLoadFailed = false
        removedMaskLayerPaths = []
        loadedOrWrittenFGMaskPaths = []
        maskPlanes32ByID = [:]
        effectiveMask32Cache = [:]
        effectiveMask16Cache = [:]
        compartmentAnalysisTask?.cancel()
        compartmentAnalysisTask = nil
        isComputingCompartmentAnalysis = false
        cachedCompartmentAnalysis = nil
        activeCompartmentFilter = nil
        cachedInlineSpotPSFResults = []
        detectCompanionQC = nil
        spotReactiveSyncTask?.cancel()
        spotReactiveSyncTask = nil
        isUnsavedCropWorkspace = false
        selectedSpotRunID = nil
        showRaw = false
        ruler = nil
        rulerMode = false
        rulerAwaitingSecondClick = false
        splitGrid = false
        profileCache = nil
        profileHoverIndex = nil
        lockedRecipe = nil
        resetROIInteractionState()
        resetWave3TransientState()
        resetWorkbenchState()
        WindowSyncManager.shared.broadcastCursor(from: self, imageCoord: nil)
        canvas?.resetAllDragStates()
        canvas?.purgeGPUBuffers()
        canvasSessionID &+= 1
        textureGeneration += 1
        imagePixelGeneration += 1
        window?.title = "Fieldglass"
        if purgeCaches { ChannelLoader.invalidateCaches() }
    }

    /// Recovers from an interrupted sidecar ROI restore when a subsequent load is cancelled
    /// or fails while the previous `bundle` remains mounted.
    private func resumeInterruptedROIRestoreIfNeeded() {
        guard isRestoringSavedROIs else { return }
        isRestoringSavedROIs = false
        guard bundle != nil else { return }
        if managedROIs.isEmpty {
            restoreSavedSidecarROIsIfPresent()
        } else {
            scheduleAutoSaveSidecarIfEnabled()
        }
    }

    /// Restores `folderIndex`, restarts any interrupted Phase-2 DIPS enrichment on a still-mounted bundle,
    /// and recovers any interrupted sidecar ROI restore when a folder step or open fails/cancels.
    private func restoreStateAfterAbortedLoad(isCancellation: Bool = false) {
        let stepDirection = pendingFolderStepDirection
        pendingFolderStepDirection = nil
        if let prevIdx = previousFolderIndexBeforeStep {
            if isCancellation {
                folderIndex = prevIdx
                failedFolderStepIndex = nil
                failedFolderStepDirection = nil
            } else {
                // Record the failed index so the next arrow press advances past a corrupt file
                // instead of restoring the previous index and looping onto the corrupt file forever.
                let failedIdx = folderIndex
                if bundle != nil {
                    folderIndex = prevIdx
                }
                failedFolderStepIndex = failedIdx
                failedFolderStepDirection = stepDirection
            }
            previousFolderIndexBeforeStep = nil
        }
        let shouldRestartEnrichment = cancelledEnrichmentForOldBundleDuringStep
        cancelledEnrichmentForOldBundleDuringStep = false
        if shouldRestartEnrichment, let active = bundle, !isEnrichingDIPS, enrichmentTask == nil,
           !active.isLabelMask && !active.isStandardRGB {
            startAsyncDIPSEnrichment(for: active, loadToken: loadToken)
        }
        resumeInterruptedROIRestoreIfNeeded()
    }

    /// Cancels an in-flight image, spatial bundle, or `.fgproject` load and returns cleanly to the welcome view.
    func cancelLoad() {
        loadToken += 1
        spatialLoadToken += 1
        recentOpenToken &+= 1
        loadTask?.cancel()
        loadTask = nil
        cancelPrefetch()
        pendingProjectRestore = nil
        pendingRestoredROIs = nil
        pendingRestoredMaskLayers = nil
        pendingDroppedLUTs = []
        pendingTwoUpPartnerAfterLoad = nil
        isLoading = false
        isFolderStepLoading = false
        pendingOpenWithSeams = false
        pendingSchemeDiffURL = nil
        pendingSchemeRecipeURL = nil
        pendingSchemePanel = nil
        loadingState = nil
        clearLastRequestedTracking()
        restoreStateAfterAbortedLoad(isCancellation: true)
        flashStatus("Load cancelled")
    }

    /// Shows the wait indicator on frame 0 (`< 16 ms`) BEFORE any async path probe or sibling directory scan.
    func beginImmediateLoadingFeedback(
        title: String,
        stage: String = "Opening…",
        detail: String? = nil,
        isRemoteVolume: Bool = false,
        keepMountedIfOpen: Bool = true
    ) {
        isFolderStepLoading = keepMountedIfOpen && (bundle != nil)
        isLoading = true
        dismissError()
        loadingState = LoadingState(
            title: title,
            stage: stage,
            detail: detail,
            fraction: 0.04,
            fileBytes: 0,
            isRemoteVolume: isRemoteVolume,
            volumeName: nil,
            startedAt: Date()
        )
    }

    /// Clears the immediate wait indicator when a pre-load probe fails or falls back to a panel.
    func clearImmediateLoadingFeedbackIfIdle() {
        isLoading = false
        isFolderStepLoading = false
        loadingState = nil
    }

    // MARK: Loading

    private static func canonicalFolderPath(for url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }

    private func cancelPrefetch() {
        prefetchTask?.cancel()
        prefetchTask = nil
        prefetchedFolderEntry = nil
    }

    nonisolated private static func isPrefetchedEntryValid(_ entry: PrefetchedFolderEntry) -> Bool {
        guard !entry.imageStamps.isEmpty else { return false }
        for recorded in entry.imageStamps {
            let url = URL(fileURLWithPath: recorded.path)
            // Never run synchronous main-thread `stat(2)` against remote SMB/NFS/WebDAV shares.
            guard !VolumeProbe.isRemoteVolume(url) else { return false }
            let current = FileStamp.capture(for: url)
            guard current.mtimeSeconds != nil, current == recorded else { return false }
        }
        if let sidecarURL = entry.sidecarURL, let recordedSidecar = entry.sidecarStamp {
            guard !VolumeProbe.isRemoteVolume(sidecarURL) else { return false }
            let currentSidecar = FileStamp.capture(for: sidecarURL)
            guard currentSidecar == recordedSidecar else { return false }
        }
        return true
    }

    private func scheduleNextFolderNeighborPrefetch(for loaded: ChannelBundle, loadToken token: Int) {
        guard folderTIFFs.count > 1,
              let curIdx = folderIndex,
              folderTIFFs.indices.contains(curIdx) else { return }
        let pixelCount = loaded.width * loaded.height
        guard pixelCount > 0, pixelCount <= 25_000_000 else { return }

        let nextIdx = (curIdx + 1) % folderTIFFs.count
        guard nextIdx != curIdx else { return }
        let nextURL = folderTIFFs[nextIdx].standardizedFileURL
        guard nextURL.pathExtension.lowercased() != "fgspatial" else { return }

        let nextCanonicalPath = Self.canonicalFolderPath(for: nextURL)
        if let existing = prefetchedFolderEntry,
           existing.path == nextCanonicalPath,
           Self.isPrefetchedEntryValid(existing) {
            return
        }

        let currentURL = loaded.channels.first?.plane.url ?? nextURL
        prefetchTask?.cancel()
        prefetchTask = Task { [weak self] in
            let workTask = Task.detached(priority: .utility) { () -> PrefetchedFolderEntry? in
                if Task.isCancelled { return nil }
                if SpatialCompanionLoader.isSpatialBundle(nextURL) { return nil }
                if VolumeProbe.isRemoteVolume(currentURL) || VolumeProbe.isRemoteVolume(nextURL) {
                    return nil
                }
                let initialStamp = FileStamp.capture(for: nextURL)
                guard initialStamp.mtimeSeconds != nil else { return nil }
                guard let prefetched = try? ChannelLoader.load(urls: [nextURL], includeDIPSContext: false) else {
                    return nil
                }
                if Task.isCancelled { return nil }
                guard prefetched.width * prefetched.height <= 25_000_000 else { return nil }
                let allImageURLs = [nextURL] + prefetched.sourceURLs
                if allImageURLs.contains(where: { VolumeProbe.isRemoteVolume($0) }) {
                    return nil
                }
                let imageStamps = FileStamp.captureAll(for: allImageURLs)
                if FileStamp.capture(for: nextURL) != initialStamp {
                    return nil
                }
                var sidecarURL: URL? = nil
                var sidecarStamp: FileStamp? = nil
                var sidecarRecipe: DisplayRecipe? = nil
                if !prefetched.isLabelMask && !prefetched.isStandardRGB,
                   let primaryFile = prefetched.sourceURLs.first ?? prefetched.channels.first?.plane.url {
                    let stem = DIPSInspector.tiffStem(of: primaryFile)
                    let candidateSidecar = prefetched.sourceDirectory.appendingPathComponent("\(stem).fieldglass.json")
                    if VolumeProbe.isRemoteVolume(candidateSidecar) {
                        return nil
                    }
                    sidecarURL = candidateSidecar
                    let stamp = FileStamp.capture(for: candidateSidecar)
                    sidecarStamp = stamp
                    if stamp.mtimeSeconds != nil {
                        sidecarRecipe = try? DisplayRecipe.load(from: candidateSidecar)
                    }
                }
                if Task.isCancelled { return nil }
                return PrefetchedFolderEntry(
                    path: nextCanonicalPath,
                    bundle: prefetched,
                    recipe: sidecarRecipe,
                    imageStamps: imageStamps,
                    sidecarURL: sidecarURL,
                    sidecarStamp: sidecarStamp
                )
            }
            let prefetched = await withTaskCancellationHandler {
                await workTask.value
            } onCancel: {
                workTask.cancel()
            }
            guard !Task.isCancelled, let self, self.loadToken == token else { return }
            self.prefetchTask = nil
            if let entry = prefetched {
                self.prefetchedFolderEntry = entry
            }
        }
    }

    enum RemainingUnsavedAfterSaveChoice {
        case saveAgain
        case discard
        case cancel
    }

    /// Presents a follow-up warning when saving left unsaved changes behind (for example, saving a TIFF
    /// with companion masks unchecked so edited mask layers were not written to disk).
    func promptRemainingUnsavedAfterPartialSave(
        documentTitle: String? = nil,
        actionDescription: String,
        discardButtonTitle: String
    ) -> RemainingUnsavedAfterSaveChoice {
        guard NSApp != nil else { return .cancel }
        let stillUnsavedCrop = isUnsavedCropWorkspace && bundle != nil
        let stillDirtyMaskCount = bundle != nil ? dirtyMaskLayerIDs.count : 0
        let titleSuffix = documentTitle.map { " in “\($0)”" } ?? ""
        let alert = NSAlert()
        alert.alertStyle = .warning
        if stillUnsavedCrop {
            alert.messageText = "Cropped workspace\(titleSuffix) is still unsaved"
            alert.informativeText = "The cropped workspace was not saved. Save it before \(actionDescription), or discard it."
        } else {
            alert.messageText = "\(stillDirtyMaskCount) edited mask layer\(stillDirtyMaskCount == 1 ? "" : "s")\(titleSuffix) \(stillDirtyMaskCount == 1 ? "was" : "were") not saved"
            alert.informativeText = "Saving without companion files left \(stillDirtyMaskCount) edited mask layer\(stillDirtyMaskCount == 1 ? "" : "s") unsaved. Save again with companion masks enabled (or as a .fgproject), or discard your remaining mask edits before \(actionDescription)."
        }
        alert.addButton(withTitle: "Save Again…")
        alert.addButton(withTitle: discardButtonTitle)
        alert.addButton(withTitle: "Cancel")
        NSApp.activate()
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            return .saveAgain
        case .alertSecondButtonReturn:
            return .discard
        default:
            return .cancel
        }
    }

    /// Flushes any pending auto-save sidecars and prompts before discarding an unsaved crop workspace
    /// or unsaved edited mask layers when replacing the currently open dataset.
    func confirmDiscardUnsavedWorkIfNeeded(
        isFolderStep: Bool = false,
        onProceed: @escaping @MainActor () -> Void
    ) {
        if CommandLine.arguments.contains("--gui-self-test")
            || CommandLine.arguments.contains("--capture-design-audit") {
            onProceed()
            return
        }
        let canAutoSaveCurrentBundle = autoSaveROIsAndMasks && bundle != nil && !isUnsavedCropWorkspace
        if canAutoSaveCurrentBundle, let currentBundle = bundle {
            if hasUnsavedAutoSaveEditsForCurrentBundle
                && (lastAutoSaveFailed || !isAutoSaveDirectoryWritable(for: currentBundle)) {
                // Target directory is not writable or a prior auto-save failed: flush synchronously
                // BEFORE clearing state, and abort the switch (offering Save As… / Retry / Discard) if it fails.
                let flushedCleanly = flushPendingAutoSaveSidecarIfNeeded(
                    synchronous: true,
                    forceWriteIfPreviouslyFailed: lastAutoSaveFailed
                )
                if !flushedCleanly || !dirtyMaskLayerIDs.isEmpty {
                    presentSyncAutoSaveFailureRecoveryIfInteractive(
                        for: currentBundle,
                        onProceed: onProceed
                    )
                    return
                }
                onProceed()
                return
            }
            // Snapshot sidecar ROIs & dirty masks synchronously on MainActor and write off-main so
            // folder steps and image transitions never stall on disk I/O.
            flushPendingAutoSaveSidecarIfNeeded(synchronous: false)
            onProceed()
            return
        }
        flushPendingAutoSaveSidecarIfNeeded(synchronous: !isFolderStep)
        let hasUnsavedCrop = isUnsavedCropWorkspace && bundle != nil
        let hasDirtyMasks = !dirtyMaskLayerIDs.isEmpty && bundle != nil
        guard hasUnsavedCrop || hasDirtyMasks else {
            onProceed()
            return
        }
        guard NSApp != nil else {
            onProceed()
            return
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Discard Unsaved Changes?"
        if hasUnsavedCrop {
            alert.informativeText = "This cropped workspace has not been saved yet. Save it before opening another image, or discard it."
        } else {
            let count = dirtyMaskLayerIDs.count
            alert.informativeText = "\(count) edited mask layer\(count == 1 ? "" : "s") have unsaved changes. Save them before opening another image, or discard your mask edits."
        }
        alert.addButton(withTitle: "Save…")
        alert.addButton(withTitle: "Discard")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate()
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            presentSaveThenProceed(onProceed: onProceed)
        case .alertSecondButtonReturn:
            // Keep dirty state and staged crop files intact until `finishLoad` or
            // `beginSpatialBundleLoading` actually replaces the workspace.
            onProceed()
        default:
            pendingTwoUpPartnerAfterLoad = nil
            return
        }
    }

    private func presentSaveThenProceed(onProceed: @escaping @MainActor () -> Void) {
        presentSaveDatasetPanel(onSaved: { [weak self] in
            guard let self else { return }
            let stillUnsavedCrop = self.isUnsavedCropWorkspace && self.bundle != nil
            let stillDirtyMasks = !self.dirtyMaskLayerIDs.isEmpty && self.bundle != nil
            guard stillUnsavedCrop || stillDirtyMasks else {
                onProceed()
                return
            }
            switch self.promptRemainingUnsavedAfterPartialSave(
                actionDescription: "opening another image",
                discardButtonTitle: "Discard Remaining"
            ) {
            case .saveAgain:
                self.presentSaveThenProceed(onProceed: onProceed)
            case .discard:
                onProceed()
            case .cancel:
                self.pendingTwoUpPartnerAfterLoad = nil
                return
            }
        }, onDismissWithoutSaving: { [weak self] in
            self?.pendingTwoUpPartnerAfterLoad = nil
        })
    }

    func openSampleDataset() {
        confirmDiscardUnsavedWorkIfNeeded { [weak self] in
            guard let self else { return }
            self.loadTask?.cancel()
            self.loadTask = nil
            self.cancelPrefetch()
            self.dismissError()
            self.bundle = nil
            self.canvas?.purgeGPUBuffers()
            self.canvasSessionID &+= 1
            self.textureGeneration += 1
            self.imagePixelGeneration += 1
            self.isFolderStepLoading = false
            self.isLoading = true
            self.loadToken += 1
            let token = self.loadToken
            self.loadingState = LoadingState(
                title: "Sample Dataset",
                stage: "Preparing sample dataset…",
                detail: "4-channel 16-bit fluorescence",
                fraction: 0.25,
                fileBytes: 0,
                isRemoteVolume: false,
                volumeName: nil,
                startedAt: Date()
            )
            self.loadTask = Task { [weak self] in
                let workTask = Task.detached(priority: .userInitiated) { () -> Result<SampleDatasetResult, any Error> in
                    if Task.isCancelled { return .failure(CancellationError()) }
                    return Result { try SampleDatasetGenerator.ensureSampleDataset() }
                }
                let result = await withTaskCancellationHandler {
                    await workTask.value
                } onCancel: {
                    workTask.cancel()
                }
                guard !Task.isCancelled, let self, self.loadToken == token else { return }
                switch result {
                case .success(let sample):
                    self.clearLastRequestedTracking()
                    self.open(urls: [sample.firstFieldURL])
                case .failure(let error):
                    self.isLoading = false
                    self.loadingState = nil
                    self.restoreStateAfterAbortedLoad()
                    if !(error is CancellationError) {
                        self.errorMessage = error.localizedDescription
                    }
                }
            }
        }
    }

    func open(urls rawURLs: [URL], isFolderStep: Bool = false) {
        let urls = rawURLs.map(\.standardizedFileURL)
        guard !urls.isEmpty else { return }
        // Only synchronize an in-flight auto-save write when the target file itself matches
        // a pending sidecar write (e.g. rapid step-back to the same image); otherwise snapshot
        // on MainActor and write asynchronously off-main so folder stepping never stalls!
        let targetMatchesPendingAutoSave = hasPendingAutoSaveTargeting(urls: urls)
        flushPendingAutoSaveSidecarIfNeeded(
            synchronous: targetMatchesPendingAutoSave
        )
        // Fast O(1) extension check before `isLoading = true` (zero `manifest.json` disk I/O on @MainActor;
        // any non-.fgspatial directory containing a spatial manifest is detected off-main inside Task.detached).
        if urls.count == 1, urls[0].pathExtension.lowercased() == "fgspatial" {
            if !isFolderStep {
                customBrowseURLs = nil
                cachedFolderDirectoryPath = nil
            }
            cancelPrefetch()
            openSpatialBundle(at: urls[0], autoOpenWorkbench: false, isFolderStep: isFolderStep)
            return
        }
        let key = urls.map(\.path).sorted()
        let now = CFAbsoluteTimeGetCurrent()
        let isSameRequestedPaths = (!isFolderStep && key == lastRequestedPaths)
        // AppKit may deliver the same CLI paths both via argv and application(_:open:) right after launch.
        // Only suppress an immediate duplicate (~0.5 s window) when the active bundle hasn't switched to a
        // different DIPS stage URL AND the on-disk `(mtime, fileSize)` stamps are unchanged.
        if isSameRequestedPaths, isLoading || bundle != nil {
            let withinLaunchDebounce = (now - lastRequestedAt) < 0.5
            if withinLaunchDebounce {
                let activeMatchesRequested: Bool = {
                    if isLoading { return true }
                    guard let b = bundle else { return false }
                    let currentURLs = b.dipsStages.first(where: \.isCurrent)?.urls ?? b.sourceURLs
                    let currentPaths = currentURLs.map { $0.standardizedFileURL.path }.sorted()
                    if currentPaths == key { return true }
                    if urls.count == 1, b.sourceDirectory.standardizedFileURL.path == key[0],
                       b.dipsStages.isEmpty || b.dipsStages.first(where: \.isCurrent)?.urls == b.sourceURLs {
                        return true
                    }
                    return false
                }()
                if activeMatchesRequested {
                    let currentStamps = FileStamp.captureAll(for: urls)
                    let stampsMatch = !lastRequestedFileStamps.isEmpty && currentStamps == lastRequestedFileStamps
                    if stampsMatch || (isLoading && lastRequestedFileStamps.isEmpty) {
                        return
                    }
                }
            }
        }
        lastRequestedPaths = key
        lastRequestedAt = now
        lastRequestedFileStamps = []

        let keepMountedForStep = isFolderStep && bundle != nil
        let previousSize: (Int, Int)? = keepMountedForStep ? bundle.map { ($0.width, $0.height) } : nil
        let previousViewport: (scale: Double, center: CGPoint, isFitMode: Bool)? = keepMountedForStep
            ? (scale: scale, center: center, isFitMode: isFitMode)
            : nil

        var invalidateLoaderCachesBeforeRead = isSameRequestedPaths
        let prefetchedHit: PrefetchedFolderEntry?
        if isFolderStep, urls.count == 1,
           let cached = prefetchedFolderEntry,
           cached.path == Self.canonicalFolderPath(for: urls[0]) {
            if Self.isPrefetchedEntryValid(cached) {
                prefetchedHit = cached
            } else {
                prefetchedHit = nil
                invalidateLoaderCachesBeforeRead = true
            }
        } else {
            prefetchedHit = nil
        }
        cancelPrefetch()

        stopCine()
        cancelSliceLoad()
        cancelStageLoad()
        let wasEnrichingOldBundle = keepMountedForStep && (enrichmentTask != nil || isEnrichingDIPS)
        if keepMountedForStep {
            if wasEnrichingOldBundle {
                cancelledEnrichmentForOldBundleDuringStep = true
            }
        } else {
            cancelledEnrichmentForOldBundleDuringStep = false
            failedFolderStepIndex = nil
            failedFolderStepDirection = nil
            pendingFolderStepDirection = nil
        }
        enrichToken += 1
        enrichmentTask?.cancel()
        enrichmentTask = nil
        neighboursTask?.cancel()
        neighboursTask = nil
        isEnrichingDIPS = false
        dipsEnrichmentStage = nil
        isMaskLoading = false
        loadTask?.cancel()
        loadTask = nil

        if !isFolderStep {
            customBrowseURLs = nil
            cachedFolderDirectoryPath = nil
        }

        if let cached = prefetchedHit {
            lastRequestedFileStamps = cached.imageStamps
            dismissError()
            loadToken += 1
            let token = loadToken
            finishLoad(
                .success(cached.bundle),
                token: token,
                timing: nil,
                isFolderStep: true,
                previousSize: previousSize,
                previousViewport: previousViewport,
                preloadedSidecarRecipe: cached.recipe
            )
            return
        }

        if keepMountedForStep {
            // Keep the previous image mounted behind a lightweight HUD so MetalCompositorView and the sidebar
            // never unmount, flicker, or lose scroll position while stepping through a folder or drop queue.
            isFolderStepLoading = true
        } else {
            // A fresh image never shows (or flashes) the previous one: drop it before decoding starts.
            flushPendingAutoSaveSidecarIfNeeded(synchronous: targetMatchesPendingAutoSave)
            bundle = nil
            isCellCounterMode = false
            clearCellCounterMaskHistory()
            stageCache = nil
            ruler = nil
            rulerMode = false
            rulerAwaitingSecondClick = false
            cursor = nil
            hoveredCursorIsPartner = false
            hoveredPartnerImagePoint = nil
            hoveredGridTileIndex = nil
            showRaw = false
            stageHUDToken += 1
            stageHUD = nil
            profileCache = nil
            profileHoverIndex = nil
            // NOTE: Do NOT clear `lockedRecipe` here! Contrast Lock (⌘K) must persist across FOV opens!
            fullAxisChannels.removeAll()
            preSoloVisibility = nil
            zProjectionMode = .max
            preFullDisplay.removeAll()
            compartmentConfig = CompartmentSelectionConfig()
            sharedSummaryConfig.selectedChannelLabels = nil
            spotCompartmentHighlightIDs = []
            spotCompartmentHighlightRunID = nil
            pendingPostWave1Recipe = nil
            didRestoreProjectRecipeForCurrentLoad = false
            didRestoreMasksFromProject = false
            didRestoreSpotsFromProject = false
            restoredProjectShowSpotOverlay = nil
            restoredProjectMaskExternalPaths = []
            restoredProjectSpotExclusionIDScheme = nil
            pendingLegacyExcludedSpotIDsByRunID = [:]
            isRestoringSavedROIs = false
            enhanceTargetChannelID = nil
            WindowSyncManager.shared.broadcastCursor(from: self, imageCoord: nil)
            resetWave3TransientState()
            resetWorkbenchState()
            canvas?.purgeGPUBuffers()
            canvasSessionID &+= 1
            textureGeneration += 1
            imagePixelGeneration += 1
            smartAutoChannels.removeAll()
            preSmartDisplay.removeAll()
            cleanView = false
            isFolderStepLoading = false
        }

        isLoading = true
        dismissError()
        loadToken += 1
        let token = loadToken
        let firstURL = urls[0]
        // ZERO filesystem syscalls on @MainActor! Show the loading card on frame 0 and probe
        // volume locality / file size / sibling stacking inside the background worker.
        loadingState = LoadingState(
            title: urls.count == 1 ? firstURL.lastPathComponent : "\(urls.count) files · \(firstURL.deletingLastPathComponent().lastPathComponent)",
            stage: keepMountedForStep ? "Loading \(firstURL.lastPathComponent)…" : "Opening file…",
            detail: nil,
            fraction: 0.04,
            fileBytes: 0,
            isRemoteVolume: false,
            volumeName: nil,
            startedAt: Date()
        )
        let timingBox = TimingBox()
        let onProgress: LoadProgressHandler = { [weak self] update in
            Task { @MainActor in
                guard let self, self.loadToken == token else { return }
                self.loadingState?.stage = update.stage
                self.loadingState?.detail = update.detail
                self.loadingState?.fraction = update.fraction
            }
        }

        enum BackgroundLoadOutcome: Sendable {
            case spatialRedirect(URL)
            case loaded(ChannelBundle, sidecarRecipe: DisplayRecipe?, hasZOrtho: Bool, fileStamps: [FileStamp])
        }

        let isProjectRestore = (pendingProjectRestore != nil)
        let shouldInvalidateCaches = invalidateLoaderCachesBeforeRead
        loadTask = Task { [weak self] in
            let workTask = Task.detached(priority: .userInitiated) { () -> Result<BackgroundLoadOutcome, any Error> in
                if Task.isCancelled { return .failure(CancellationError()) }

                var loadTargets = urls
                if !isFolderStep && !isProjectRestore && urls.count > 1 {
                    let stackAsSiblings = ChannelLoader.shouldStackAsMultiChannelSiblings(urls)
                    if !stackAsSiblings {
                        let sorted = urls.sorted {
                            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
                        }
                        loadTargets = [sorted[0]]
                        await MainActor.run { [weak self] in
                            guard let self, self.loadToken == token else { return }
                            self.customBrowseURLs = sorted
                            self.cachedFolderDirectoryPath = nil
                            self.folderTIFFs = sorted
                            self.folderIndex = 0
                            self.lastRequestedPaths = [sorted[0].path]
                            self.lastRequestedFileStamps = []
                            self.loadingState?.title = sorted[0].lastPathComponent
                            self.loadingState?.detail = "Queue 1 / \(sorted.count) dropped files"
                        }
                    }
                }

                if Task.isCancelled { return .failure(CancellationError()) }
                if loadTargets.count == 1, SpatialCompanionLoader.isSpatialBundle(loadTargets[0]) {
                    return .success(.spatialRedirect(loadTargets[0]))
                }
                if shouldInvalidateCaches {
                    ChannelLoader.invalidateCaches()
                }
                let fileStamps = FileStamp.captureAll(for: loadTargets)
                let primaryURL = loadTargets[0]
                let isRemote = VolumeProbe.isRemoteVolume(primaryURL)
                let volName = VolumeProbe.volumeName(primaryURL)
                let bytes: Int64 = loadTargets.reduce(0) { $0 + (VolumeProbe.fileSize($1) ?? 0) }
                Task { @MainActor [weak self] in
                    guard let self, self.loadToken == token else { return }
                    self.loadingState?.isRemoteVolume = isRemote
                    self.loadingState?.volumeName = volName
                    self.loadingState?.fileBytes = bytes
                    if isRemote && self.loadingState?.detail == nil {
                        self.loadingState?.detail = "Mounted network share (\(volName ?? "SMB"))"
                    }
                }
                return Result {
                    let loaded = try ChannelLoader.load(
                        urls: loadTargets,
                        includeDIPSContext: false,
                        progress: onProgress,
                        onTiming: { report in
                            timingBox.set(report)
                        }
                    )
                    if Task.isCancelled { throw CancellationError() }
                    var sidecarRecipe: DisplayRecipe? = nil
                    if !loaded.isLabelMask && !loaded.isStandardRGB,
                       let primaryFile = loaded.sourceURLs.first ?? loaded.channels.first?.plane.url {
                        let stem = DIPSInspector.tiffStem(of: primaryFile)
                        let sidecarRecipeURL = loaded.sourceDirectory.appendingPathComponent("\(stem).fieldglass.json")
                        if FileManager.default.fileExists(atPath: sidecarRecipeURL.path) {
                            sidecarRecipe = try? DisplayRecipe.load(from: sidecarRecipeURL)
                        }
                    }
                    let hasZOrtho = (!loaded.isLabelMask && !loaded.isStandardRGB)
                        ? ZOrthoExtractor.likelyHasZSource(for: loaded)
                        : false
                    return .loaded(loaded, sidecarRecipe: sidecarRecipe, hasZOrtho: hasZOrtho, fileStamps: fileStamps)
                }
            }
            let outcome = await withTaskCancellationHandler {
                await workTask.value
            } onCancel: {
                workTask.cancel()
            }
            guard !Task.isCancelled, let self, self.loadToken == token else { return }
            switch outcome {
            case .success(.spatialRedirect(let spatialURL)):
                self.clearLastRequestedTracking()
                self.openSpatialBundle(at: spatialURL, autoOpenWorkbench: false, isFolderStep: isFolderStep)
            case .success(.loaded(let loaded, let sidecarRecipe, let hasZOrtho, let fileStamps)):
                self.lastRequestedFileStamps = fileStamps
                self.finishLoad(
                    .success(loaded),
                    token: token,
                    timing: timingBox.get(),
                    isFolderStep: isFolderStep,
                    previousSize: previousSize,
                    previousViewport: previousViewport,
                    preloadedSidecarRecipe: sidecarRecipe,
                    preloadedHasZOrtho: hasZOrtho
                )
            case .failure(let error):
                self.finishLoad(
                    .failure(error),
                    token: token,
                    timing: timingBox.get(),
                    isFolderStep: isFolderStep,
                    previousSize: previousSize,
                    previousViewport: previousViewport
                )
            }
        }
    }

    private final class TimingBox: @unchecked Sendable {
        private let lock = NSLock()
        private var report: LoadTimingReport?
        func set(_ r: LoadTimingReport) { lock.withLock { report = r } }
        func get() -> LoadTimingReport? { lock.withLock { report } }
    }

    func refreshHasZOrthoSourceAsync(for target: ChannelBundle, loadToken token: Int) {
        zOrthoProbeTask?.cancel()
        zOrthoProbeTask = nil
        guard !target.isLabelMask && !target.isStandardRGB else {
            hasZOrthoSource = false
            return
        }
        // Fast O(1) memory-only initial estimate (zero disk I/O); off-main task refines `_TIF_Stack` / OME-Zarr accurately.
        if let d = target.stackDimensions, d.sizeZ > 1, target.fileFormat != "OME-Zarr" {
            hasZOrthoSource = true
        }
        zOrthoProbeTask = Task { [weak self] in
            let available = await Task.detached(priority: .utility) {
                ZOrthoExtractor.likelyHasZSource(for: target)
            }.value
            guard !Task.isCancelled, let self, self.loadToken == token else { return }
            self.hasZOrthoSource = available
        }
    }

    private func finishLoad(
        _ result: Result<ChannelBundle, any Error>,
        token: Int,
        timing: LoadTimingReport? = nil,
        preserveExistingDisplay: Bool = false,
        isFolderStep: Bool = false,
        previousSize: (Int, Int)? = nil,
        previousViewport: (scale: Double, center: CGPoint, isFitMode: Bool)? = nil,
        recordInRecents: Bool = true,
        preloadedSidecarRecipe: DisplayRecipe? = nil,
        preloadedHasZOrtho: Bool? = nil
    ) {
        guard token == loadToken else { return }
        isLoading = false
        isFolderStepLoading = false
        loadingState = nil
        lastLoadTiming = timing
        isSliceLoading = false
        isStageLoading = false
        isMIPComputing = false
        pendingZ = nil
        pendingT = nil
        switch result {
        case .failure(let error):
            clearLastRequestedTracking()
            pendingProjectRestore = nil
            pendingDroppedLUTs = []
            pendingTwoUpPartnerAfterLoad = nil
            let wasCancelled = (error is CancellationError)
            restoreStateAfterAbortedLoad(isCancellation: wasCancelled)
            if wasCancelled {
                return
            }
            pendingOpenWithSeams = false
            pendingSchemeDiffURL = nil
            pendingSchemeRecipeURL = nil
            pendingSchemePanel = nil
            errorMessage = error.localizedDescription
        case .success(var loaded):
            guard loaded.width <= Self.maxTextureDimension, loaded.height <= Self.maxTextureDimension else {
                clearLastRequestedTracking()
                pendingProjectRestore = nil
                pendingDroppedLUTs = []
                pendingTwoUpPartnerAfterLoad = nil
                restoreStateAfterAbortedLoad(isCancellation: false)
                errorMessage = "Image is \(loaded.width) × \(loaded.height); the GPU compositor supports up to \(Self.maxTextureDimension) × \(Self.maxTextureDimension)."
                return
            }
            guard !loaded.channels.isEmpty else {
                clearLastRequestedTracking()
                pendingProjectRestore = nil
                pendingDroppedLUTs = []
                pendingTwoUpPartnerAfterLoad = nil
                restoreStateAfterAbortedLoad(isCancellation: false)
                errorMessage = FieldglassError.emptyInput.localizedDescription
                return
            }
            previousFolderIndexBeforeStep = nil
            failedFolderStepIndex = nil
            failedFolderStepDirection = nil
            pendingFolderStepDirection = nil
            cancelledEnrichmentForOldBundleDuringStep = false
            let projectRestore = pendingProjectRestore
            pendingProjectRestore = nil
            if loaded.overviewDownsampleFactor > 1, let ow = loaded.originalWidth, let oh = loaded.originalHeight {
                flashStatus("Opened \(loaded.overviewDownsampleFactor)× calibrated overview of \(Fmt.grouped(ow))×\(Fmt.grouped(oh)) stitch")
            }
            if loaded.channels.count > Self.maxChannels {
                let total = loaded.channels.count
                loaded.channels = Array(loaded.channels.prefix(Self.maxChannels))
                flashStatus("Showing first \(Self.maxChannels) of \(total) channels on Metal GPU")
            }
            var loadedSidecarRecipe: DisplayRecipe? = nil
            if !preserveExistingDisplay {
                if loaded.isStandardRGB {
                    // A photo is shown as-is: linear 0–65535, γ 1, never percentile-stretched on load.
                    for i in loaded.channels.indices {
                        loaded.channels[i].display.blackPoint = 0
                        loaded.channels[i].display.whitePoint = 65535
                        loaded.channels[i].display.gamma = 1
                    }
                } else if !loaded.isLabelMask, projectRestore?.session.primaryRecipe == nil, let locked = lockedRecipe {
                    loaded = locked.applied(to: loaded)
                } else if !loaded.isLabelMask, projectRestore?.session.primaryRecipe == nil,
                          let sidecarRecipe = preloadedSidecarRecipe {
                    loaded = sidecarRecipe.applied(to: loaded)
                    loadedSidecarRecipe = sidecarRecipe
                }
            }
            stageCache = nil
            zProjectionMode = .max
            preDepthColorDisplay = nil
            preFullDisplay.removeAll()
            focusCurveTask?.cancel()
            focusCurveTask = nil
            focusCurveToken &+= 1
            cachedFocusCurve = nil
            isComputingFocusCurve = false
            isCellCounterMode = false
            clearCellCounterMaskHistory()
            closeSubwindow(.kymograph)
            backgroundMeanCache = nil
            comparePartnerFolderIndex = nil
            compartmentConfig = CompartmentSelectionConfig()
            sharedSummaryConfig.selectedChannelLabels = nil
            spotCompartmentHighlightIDs = []
            spotCompartmentHighlightRunID = nil
            pendingPostWave1Recipe = loadedSidecarRecipe
            didRestoreProjectRecipeForCurrentLoad = (projectRestore?.session.primaryRecipe != nil)
            didRestoreMasksFromProject = false
            didRestoreSpotsFromProject = false
            restoredProjectShowSpotOverlay = nil
            restoredProjectMaskExternalPaths = []
            restoredProjectSpotExclusionIDScheme = nil
            pendingLegacyExcludedSpotIDsByRunID = [:]
            pendingExportCropRect = nil
            pendingExportInitialPreviewKind = nil
            // Snapshot & flush any pending sidecar auto-save for the outgoing image BEFORE clearing dirty flags & masks.
            flushPendingAutoSaveSidecarIfNeeded(synchronous: false)
            customColoredMaskLayerIDs = []
            bundleMaskSourceLayerID = nil
            dirtyMaskLayerIDs = []
            maskLayerEditGenerations = [:]
            pendingAutoSaveAfterCurrentWrite = false
            roiSidecarLoadFailed = false
            isRestoringSavedROIs = false
            removedMaskLayerPaths = []
            loadedOrWrittenFGMaskPaths = []
            maskPlanes32ByID = [:]
            effectiveMask32Cache.removeAll()
            effectiveMask16Cache = [:]
            compartmentAnalysisTask?.cancel()
            compartmentAnalysisTask = nil
            compartmentRefreshDebounceTask?.cancel()
            compartmentRefreshDebounceTask = nil
            isComputingCompartmentAnalysis = false
            cachedCompartmentAnalysis = nil
            activeCompartmentFilter = nil
            cachedInlineSpotPSFResults = []
            detectCompanionQC = nil
            isUnsavedCropWorkspace = false
            cleanupStagedCropCacheDirectory()
            resetROIInteractionState()
            resetWave3TransientState()
            resetWorkbenchState(preserveReactiveManagers: isFolderStep)
            if let restored = pendingRestoredROIs {
                pendingRestoredROIs = nil
                managedROIs = restored
                showManagedROIs = !restored.isEmpty
                selectedROIID = restored.first?.id
                selectedROIIDs = restored.first.map { [$0.id] } ?? []
            }
            let restoredMasks = pendingRestoredMaskLayers
            pendingRestoredMaskLayers = nil
            timeSeriesProfile = nil
            isComputingTimeSeries = false
            smartAutoChannels.removeAll()
            preSmartDisplay.removeAll()
            preSoloVisibility = nil
            if let sf = loaded.spotiflow {
                spotProbThreshold = sf.defaultThreshold
                if sf.totalCount <= 15_000 {
                    showSpotiflowOverlay = true
                }
            }
            let prevSelectedIndex: Int? = isFolderStep
                ? bundle?.channels.firstIndex(where: { $0.id == selectedChannelID })
                : nil
            stopCine()
            bundle = loaded
            captureOriginalCalibration(from: loaded)
            resetHyperstackPlaybackDefaults(for: loaded)
            if !isFolderStep && !preserveExistingDisplay {
                activeInspectorTab = .channels
            }
            if let idx = prevSelectedIndex, loaded.channels.indices.contains(idx) {
                selectedChannelID = loaded.channels[idx].id
            } else if !preserveExistingDisplay || selectedChannelID == nil || !loaded.channels.contains(where: { $0.id == selectedChannelID }) {
                selectedChannelID = loaded.channels.first?.id
            }
            enhanceTargetChannelID = nil
            showRaw = false
            cancelSliceLoad()
            cancelStageLoad()
            ruler = nil
            rulerMode = false
            rulerAwaitingSecondClick = false
            profileCache = nil
            profileHoverIndex = nil
            if !canSplitGrid { splitGrid = false }
            if !isFolderStep {
                cleanView = false // a freshly opened/promoted bundle always shows its controls
            }
            cursor = nil
            hoveredCursorIsPartner = false
            hoveredPartnerImagePoint = nil
            WindowSyncManager.shared.broadcastCursor(from: self, imageCoord: nil)
            textureGeneration += 1
            imagePixelGeneration += 1
            bumpDisplayRevision()

            if isFolderStep,
               let prev = previousSize, prev.0 == loaded.width, prev.1 == loaded.height,
               let vp = previousViewport, !vp.isFitMode, vp.scale.isFinite, vp.scale > 0 {
                // Keep exact zoom & pan across same-dimension images while scrubbing a folder!
                isFitMode = false
                scale = min(max(vp.scale, minScale), maxScale)
                center = vp.center
                clampCenter()
            } else {
                isFitMode = true
                fit()
            }

            window?.title = "Fieldglass — \(loaded.title)"
            windowManager?.refreshDataBoundTitles(model: self)
            hint = nil
            if !preserveExistingDisplay && !isFolderStep {
                userPinnedWorkspaceMode = false
            }
            if !pendingDroppedLUTs.isEmpty {
                let luts = pendingDroppedLUTs
                pendingDroppedLUTs = []
                for (offset, lutURL) in luts.enumerated() where offset < loaded.channels.count {
                    installAndApplyFijiLUT(from: lutURL, channelIndex: offset)
                }
            }
            if let timing, timing.totalMs >= 500 || timing.isRemoteVolume {
                flashStatus("Loaded · \(timing.compactSummary) · bottleneck: \(timing.dominantBottleneck)")
            }
            if recordInRecents {
                recordRecentOpen(urls: lastRequestedPaths.map { URL(fileURLWithPath: $0) }, bundle: loaded)
            }
            refreshNeighbours(isFolderStep: isFolderStep)
            if let restoredMasks, !restoredMasks.isEmpty {
                let matching = restoredMasks.filter { $0.plane.width == loaded.width && $0.plane.height == loaded.height }
                if !matching.isEmpty {
                    maskLayers = matching
                    let active = matching.first(where: \.isVisible) ?? matching[0]
                    activeMaskLayerID = active.id
                    attachMaskPlane(
                        active.effectivePlane(),
                        url: active.url ?? active.plane.url,
                        cellCount: active.activeObjectCount,
                        sourceLayerID: active.id
                    )
                    showMasks = true
                }
            }
            if let preloadedHasZOrtho {
                hasZOrthoSource = preloadedHasZOrtho
            } else {
                refreshHasZOrthoSourceAsync(for: loaded, loadToken: token)
            }
            if let pr = projectRestore {
                applyProjectRestore(pr, isSpatialBundle: false)
            }
            syncMaskLayersFromBundle()
            let willRunDIPSEnrichment = !loaded.isLabelMask && !loaded.isStandardRGB
                && loaded.dipsOverview == nil && loaded.dipsStages.isEmpty && loaded.stitchOverlay == nil
            // When DIPS enrichment will run Wave 2 (`loadDIPSStagesAndMasks`), defer additional mask discovery
            // until right after Wave 2 installs its primary `_masks/` TIFF so both tasks never double-decode the same file!
            if !didRestoreMasksFromProject && !willRunDIPSEnrichment {
                discoverAdditionalMaskLayers()
            }
            if projectRestore == nil {
                restoreSavedSidecarROIsIfPresent()
            }
            // Avoid duplicate `measureManagedROIs()`: `applyProjectRestore` already measures restored ROIs, and
            // async `restoreSavedSidecarROIsIfPresent()` triggers measurement when sidecar ROIs arrive.
            if projectRestore == nil && !managedROIs.isEmpty {
                measureManagedROIs()
            }
            if pendingOpenWithSeams && loaded.stitchOverlay != nil {
                showStitchSeams = true
                pendingOpenWithSeams = false
            }
            applyPendingSchemeActions()
            reloadFolderTriage()
            if let pendingTwoUp = pendingTwoUpPartnerAfterLoad {
                pendingTwoUpPartnerAfterLoad = nil
                openFolderTwoUpCompare(partnerURL: pendingTwoUp.url, lockContrast: pendingTwoUp.lockContrast)
            }
            resolveWorkspaceModeIfAuto(allowDowngrade: !isFolderStep && !preserveExistingDisplay)
            let loadedSnapshot = loaded
            let primaryDetectURL = loaded.sourceURLs.first ?? loaded.channels.first?.plane.url
            Task { [weak self] in
                let (sidecar, detectQC) = await Task.detached(priority: .utility) { () -> (TimeSeriesProfile?, DetectCompanionQC?) in
                    let ts = TimeSeriesAnalyzer.loadPhotobleachingSidecar(for: loadedSnapshot)
                    let qc = primaryDetectURL.flatMap { SpotiflowReader.discoverDetectQC(near: $0) }
                    return (ts, qc)
                }.value
                await MainActor.run {
                    guard let self, self.loadToken == token else { return }
                    if let sidecar, self.timeSeriesProfile == nil {
                        self.timeSeriesProfile = sidecar
                    }
                    self.detectCompanionQC = detectQC
                }
            }
            canvas?.requestMetalRedraw(immediate: true)
            scheduleNextFolderNeighborPrefetch(for: loaded, loadToken: token)
            // Phase 2: asynchronously populate DIPS stepper, masks, seams, cell CSV, stages & Spotiflow
            // WITHOUT blocking the live GPU image!
            if willRunDIPSEnrichment {
                startAsyncDIPSEnrichment(for: loaded, loadToken: token)
            } else {
                pendingOpenWithSeams = false
            }
        }
    }

    func skipDIPSEnrichment() {
        enrichToken += 1
        enrichmentTask?.cancel()
        enrichmentTask = nil
        isEnrichingDIPS = false
        dipsEnrichmentStage = nil
    }

    /// Progressive 3-wave non-blocking background enrichment:
    /// Wave 1 (stepper, seams JSON, calibration, .ims tiles) → Wave 2 (stages, masks, Process QC) →
    /// Wave 3 (cell stats CSV, Spotiflow runs, local raw siblings). Each wave publishes immediately
    /// to the live UI and checks cancellation so clicking Skip or switching files stops cleanly.
    private func startAsyncDIPSEnrichment(for loaded: ChannelBundle, loadToken token: Int) {
        enrichToken += 1
        enrichmentTask?.cancel()
        let eToken = enrichToken
        isEnrichingDIPS = true
        dipsEnrichmentStage = "Scanning DIPS stepper…"

        enrichmentTask = Task { [weak self] in
            // Wave 1: fast metadata, stepper overview, stitch overlay JSON, .ims grid list + cached Z-Ortho check
            let (fast, wave1HasZOrtho) = await Task.detached(priority: .utility) { () -> (DIPSFastContext, Bool) in
                let f = ChannelLoader.loadDIPSFastContext(for: loaded)
                var hasZ = ZOrthoExtractor.likelyHasZSource(for: loaded)
                if !hasZ, let ov = f.dipsOverview {
                    if ov.steps.contains(where: { $0.step == .rawIMS && $0.isPresent }) {
                        hasZ = true
                    } else if FileManager.default.fileExists(atPath: ov.experimentRoot.appendingPathComponent("_TIF_Stack", isDirectory: true).path) {
                        hasZ = true
                    }
                }
                return (f, hasZ)
            }.value
            guard !Task.isCancelled else { return }
            let afterFast: (bundle: ChannelBundle, shouldLoadDismissed: Bool)? = await MainActor.run {
                guard let self, self.loadToken == token, self.enrichToken == eToken else { return nil }
                self.hasZOrthoSource = wave1HasZOrtho
                self.applyFastContext(fast)
                self.dipsEnrichmentStage = "Scanning stages & masks…"
                guard let current = self.bundle else { return nil }
                return (current, !self.isUnsavedCropWorkspace && !current.isLabelMask)
            }
            guard !Task.isCancelled, let fastState = afterFast else { return }
            let snapshot1 = fastState.bundle
            let shouldLoadDismissed = fastState.shouldLoadDismissed

            // Wave 2: sibling stages, masks (lazy-deferred if > 32 MB on remote SMB), Process QC context,
            // and dismissed-masks JSON sidecar read off `@MainActor`.
            let (heavy, preloadedDismissedPaths) = await Task.detached(priority: .utility) { () -> (DIPSStagesAndMasks, Set<String>) in
                let h = ChannelLoader.loadDIPSStagesAndMasks(for: snapshot1, isRemoteVolume: fast.isRemoteVolume)
                let dismissed: Set<String> = shouldLoadDismissed
                    ? AppModel.loadDismissedMaskPaths(from: AppModel.dismissedMasksSidecarURL(for: snapshot1))
                    : []
                return (h, dismissed)
            }.value
            guard !Task.isCancelled else { return }
            let afterHeavy: ChannelBundle? = await MainActor.run {
                guard let self, self.loadToken == token, self.enrichToken == eToken else { return nil }
                self.applyStagesAndMasks(heavy, preloadedDismissedPaths: preloadedDismissedPaths)
                self.dipsEnrichmentStage = "Checking stats & spots…"
                return self.bundle
            }
            guard !Task.isCancelled, let snapshot2 = afterHeavy else { return }

            // Wave 3: cell stats CSV, Spotiflow runs, local raw siblings + off-main SpotiflowSpatialIndex pre-build
            let (extra, prebuiltSpatialIndices) = await Task.detached(priority: .utility) { () -> (DIPSStatsAndSpots, [String: (count: Int, index: SpotiflowSpatialIndex)]) in
                let ex = ChannelLoader.loadDIPSStatsAndSpots(for: snapshot2, isRemoteVolume: fast.isRemoteVolume)
                var indices: [String: (count: Int, index: SpotiflowSpatialIndex)] = [:]
                indices.reserveCapacity(ex.spotiflowRuns.count)
                for run in ex.spotiflowRuns where !run.dataset.spots.isEmpty {
                    if Task.isCancelled { break }
                    indices[run.id] = (run.dataset.totalCount, SpotiflowSpatialIndex(spots: run.dataset.spots, cellSize: 32.0))
                }
                return (ex, indices)
            }.value
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, self.loadToken == token, self.enrichToken == eToken else { return }
                self.applyStatsAndSpots(extra, prebuiltSpatialIndices: prebuiltSpatialIndices)
                self.isEnrichingDIPS = false
                self.dipsEnrichmentStage = nil
                self.enrichmentTask = nil
                self.pendingOpenWithSeams = false
            }
        }
    }

    private func applyFastContext(_ fast: DIPSFastContext) {
        guard let cur = bundle else { return }
        discoveredStitchableIMSTiles = fast.stitchableIMSTiles
        var updatedChannels = cur.channels
        var wavelengthsResolved = false
        for i in updatedChannels.indices {
            let newLabel = fast.channelLabelsByIndex[i] ?? updatedChannels[i].label
            let newNm = fast.channelWavelengthsByIndex[i] ?? updatedChannels[i].wavelengthNm
            if newNm != updatedChannels[i].wavelengthNm && newNm != nil {
                wavelengthsResolved = true
            }
            if newLabel != updatedChannels[i].label || newNm != updatedChannels[i].wavelengthNm {
                let old = updatedChannels[i]
                // Migrate any active 16-bit axis key when wavelength is resolved asynchronously.
                let oldKey = Self.axisKey(old)
                let newKey = "\(old.index)-\(newNm ?? -1)"
                if oldKey != newKey && fullAxisChannels.remove(oldKey) != nil {
                    fullAxisChannels.insert(newKey)
                }
                updatedChannels[i] = LoadedChannel(
                    id: old.id, index: old.index, label: newLabel, wavelengthNm: newNm,
                    plane: old.plane, stats: old.stats,
                    rawSiblingURL: old.rawSiblingURL, rawPlane: old.rawPlane, display: old.display
                )
            }
        }
        var updatedBundle = ChannelBundle(
            title: cur.title, sourceDirectory: cur.sourceDirectory,
            width: cur.width, height: cur.height, channels: updatedChannels,
            isStandardRGB: cur.isStandardRGB,
            physicalSizeXUm: hasManualCalibrationOverride ? cur.physicalSizeXUm : (fast.physicalSizeXUm ?? cur.physicalSizeXUm),
            physicalSizeYUm: hasManualCalibrationOverride ? cur.physicalSizeYUm : (fast.physicalSizeYUm ?? cur.physicalSizeYUm),
            fileFormat: cur.fileFormat, isLabelMask: cur.isLabelMask,
            maskURL: cur.maskURL, maskPlane: cur.maskPlane, maskPlane32: cur.maskPlane32, maskCellCount: cur.maskCellCount,
            stackDimensions: cur.stackDimensions, sourceURLs: cur.sourceURLs,
            dipsStages: cur.dipsStages,
            dipsInfo: fast.dipsInfo ?? cur.dipsInfo,
            dipsOverview: fast.dipsOverview ?? cur.dipsOverview,
            stitchOverlay: fast.stitchOverlay ?? cur.stitchOverlay,
            cellTable: cur.cellTable, spotiflow: cur.spotiflow, spotiflowRuns: cur.spotiflowRuns,
            overviewDownsampleFactor: cur.overviewDownsampleFactor,
            originalWidth: cur.originalWidth,
            originalHeight: cur.originalHeight
        )
        if !hasManualCalibrationOverride {
            if originalPhysicalSizeXUm == nil { originalPhysicalSizeXUm = updatedBundle.physicalSizeXUm }
            if originalPhysicalSizeYUm == nil { originalPhysicalSizeYUm = updatedBundle.physicalSizeYUm }
            if originalPhysicalSizeZUm == nil {
                originalPhysicalSizeZUm = updatedBundle.stackDimensions?.spacingZUm ?? updatedBundle.dipsInfo?.resolutionZUm
            }
        }
        if wavelengthsResolved, !updatedBundle.isLabelMask, !updatedBundle.isStandardRGB, !didRestoreProjectRecipeForCurrentLoad {
            if let locked = lockedRecipe {
                updatedBundle = locked.applied(to: updatedBundle)
            } else if let sidecar = pendingPostWave1Recipe {
                updatedBundle = sidecar.applied(to: updatedBundle)
            }
            pendingPostWave1Recipe = nil
        }
        bundle = updatedBundle
        if pendingOpenWithSeams && (fast.stitchOverlay != nil || cur.stitchOverlay != nil) {
            showStitchSeams = true
            pendingOpenWithSeams = false
        }
        resolveWorkspaceModeIfAuto(allowDowngrade: false)
        requestRedraw()
    }

    private func applyStagesAndMasks(_ heavy: DIPSStagesAndMasks, preloadedDismissedPaths: Set<String>) {
        guard let cur = bundle else { return }
        cachedProcessContext = heavy.processContext
        if !isUnsavedCropWorkspace && !cur.isLabelMask && !preloadedDismissedPaths.isEmpty {
            removedMaskLayerPaths.formUnion(preloadedDismissedPaths)
        }
        let heavyMaskRemoved: Bool = {
            guard let maskURL = heavy.maskURL else { return false }
            let stdPath = maskURL.standardizedFileURL.path
            let resolvedPath = maskURL.standardizedFileURL.resolvingSymlinksInPath().path
            return removedMaskLayerPaths.contains(stdPath) || removedMaskLayerPaths.contains(resolvedPath)
        }()
        let allowDiskMask = !didRestoreMasksFromProject && !heavyMaskRemoved
        let maskChanged = allowDiskMask && ((heavy.maskPlane != nil || heavy.maskPlane32 != nil) && cur.maskPlane == nil && cur.maskPlane32 == nil)
        bundle = ChannelBundle(
            title: cur.title, sourceDirectory: cur.sourceDirectory,
            width: cur.width, height: cur.height, channels: cur.channels,
            isStandardRGB: cur.isStandardRGB,
            physicalSizeXUm: cur.physicalSizeXUm, physicalSizeYUm: cur.physicalSizeYUm,
            fileFormat: cur.fileFormat, isLabelMask: cur.isLabelMask,
            maskURL: allowDiskMask ? (heavy.maskURL ?? cur.maskURL) : cur.maskURL,
            maskPlane: allowDiskMask ? (heavy.maskPlane ?? cur.maskPlane) : cur.maskPlane,
            maskPlane32: allowDiskMask ? (heavy.maskPlane32 ?? cur.maskPlane32) : cur.maskPlane32,
            maskCellCount: (allowDiskMask && (heavy.maskPlane != nil || heavy.maskPlane32 != nil)) ? heavy.maskCellCount : cur.maskCellCount,
            stackDimensions: cur.stackDimensions, sourceURLs: cur.sourceURLs,
            dipsStages: heavy.dipsStages.isEmpty ? cur.dipsStages : heavy.dipsStages,
            dipsInfo: cur.dipsInfo, dipsOverview: cur.dipsOverview,
            stitchOverlay: cur.stitchOverlay, cellTable: cur.cellTable,
            spotiflow: cur.spotiflow, spotiflowRuns: cur.spotiflowRuns,
            overviewDownsampleFactor: cur.overviewDownsampleFactor,
            originalWidth: cur.originalWidth,
            originalHeight: cur.originalHeight
        )
        if maskChanged {
            // Bump mask version ONLY (NEVER `textureGeneration += 1`, which redundantly re-uploaded all channel textures + mips!).
            bumpMaskLayerVersion()
            syncMaskLayersFromBundle()
            rebindSpotCellIDsToActiveMask()
        }
        // Coordinate additional mask layer discovery cleanly AFTER Wave 2 installs its primary `_masks/` TIFF
        // so both scanners never race & double-decode the same mask file.
        if !didRestoreMasksFromProject {
            discoverAdditionalMaskLayers()
        }
        resolveWorkspaceModeIfAuto(allowDowngrade: false)
        requestRedraw()
    }

    private func applyStatsAndSpots(
        _ extra: DIPSStatsAndSpots,
        prebuiltSpatialIndices: [String: (count: Int, index: SpotiflowSpatialIndex)] = [:]
    ) {
        guard let cur = bundle else { return }
        var updatedChannels = cur.channels
        for i in updatedChannels.indices {
            if let rawPair = extra.rawSiblingsByIndex[i] {
                let old = updatedChannels[i]
                updatedChannels[i] = LoadedChannel(
                    id: old.id, index: old.index, label: old.label, wavelengthNm: old.wavelengthNm,
                    plane: old.plane, stats: old.stats,
                    rawSiblingURL: rawPair.url, rawPlane: rawPair.plane, display: old.display
                )
            }
        }

        // Deduplicate newly discovered spot runs against already-restored / custom spot layers by ID,
        // normalized file/directory path, and restored layer display name so linked `.fgproject` v4 restores
        // NEVER produce duplicate spot layers.
        let existingCustomIDs = Set(customSpotiflowRuns.map(\.id))
        let existingCustomDirPaths = Set(customSpotiflowRuns.map { $0.directory.standardizedFileURL.path })
        let existingCustomCSVPaths = Set(
            customSpotiflowRuns.flatMap { $0.dataset.channels.map { $0.csvURL.standardizedFileURL.path } }
        )
        let existingRestoredNames: Set<String> = didRestoreSpotsFromProject
            ? Set(customSpotiflowRuns.flatMap { [
                $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                spotLayerDisplayName($0).trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            ] })
            : []

        var seenDiscoveredIDs = Set<String>()
        let dedupedExtraRuns = extra.spotiflowRuns.filter { run in
            guard seenDiscoveredIDs.insert(run.id).inserted else { return false }
            if existingCustomIDs.contains(run.id) || removedSpotLayerIDs.contains(run.id) { return false }
            if existingCustomDirPaths.contains(run.directory.standardizedFileURL.path) { return false }
            let runCSVs = run.dataset.channels.map { $0.csvURL.standardizedFileURL.path }
            if !runCSVs.isEmpty && runCSVs.allSatisfy({ existingCustomCSVPaths.contains($0) }) { return false }
            if didRestoreSpotsFromProject {
                let normName = run.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if existingRestoredNames.contains(normName) { return false }
            }
            return true
        }

        let mergedBundleRuns = dedupedExtraRuns.isEmpty ? cur.spotiflowRuns : dedupedExtraRuns
        let enriched = ChannelBundle(
            title: cur.title, sourceDirectory: cur.sourceDirectory,
            width: cur.width, height: cur.height, channels: updatedChannels,
            isStandardRGB: cur.isStandardRGB,
            physicalSizeXUm: cur.physicalSizeXUm, physicalSizeYUm: cur.physicalSizeYUm,
            fileFormat: cur.fileFormat, isLabelMask: cur.isLabelMask,
            maskURL: cur.maskURL, maskPlane: cur.maskPlane, maskPlane32: cur.maskPlane32, maskCellCount: cur.maskCellCount,
            stackDimensions: cur.stackDimensions, sourceURLs: cur.sourceURLs,
            dipsStages: cur.dipsStages, dipsInfo: cur.dipsInfo,
            dipsOverview: cur.dipsOverview, stitchOverlay: cur.stitchOverlay,
            cellTable: extra.cellTable ?? cur.cellTable,
            spotiflow: mergedBundleRuns.first?.dataset ?? cur.spotiflow,
            spotiflowRuns: mergedBundleRuns,
            overviewDownsampleFactor: cur.overviewDownsampleFactor,
            originalWidth: cur.originalWidth,
            originalHeight: cur.originalHeight
        )
        bundle = enriched
        if restoredProjectSpotExclusionIDScheme == nil && !pendingLegacyExcludedSpotIDsByRunID.isEmpty {
            var resolvedAny = false
            for run in dedupedExtraRuns {
                if let savedIDs = pendingLegacyExcludedSpotIDsByRunID.removeValue(forKey: run.id) {
                    let mapped = run.dataset.resolveLegacyExcludedSpotIDs(savedIDs).union(savedIDs.filter { $0 < 0 })
                    if mapped.isEmpty {
                        excludedSpotIDsByRunID.removeValue(forKey: run.id)
                    } else {
                        excludedSpotIDsByRunID[run.id] = mapped
                    }
                    resolvedAny = true
                }
            }
            if resolvedAny {
                curatedSpotRunsCache = nil
                spotCurationVersion &+= 1
            }
        }
        for run in dedupedExtraRuns {
            if let prebuilt = prebuiltSpatialIndices[run.id] {
                let key = "\(textureGeneration)|\(run.id)|\(prebuilt.count)"
                perLayerSpotSpatialIndices[run.id] = (key, prebuilt.index)
            }
        }
        if !dedupedExtraRuns.isEmpty && activeMaskLayer != nil {
            rebindSpotCellIDsToActiveMask()
        }
        if let explicitShow = restoredProjectShowSpotOverlay {
            showSpotiflowOverlay = explicitShow
        } else if !didRestoreSpotsFromProject, let sf = enriched.spotiflow, !showSpotiflowOverlay {
            if !userModifiedSpotThreshold {
                spotProbThreshold = sf.defaultThreshold
            }
            // Auto-enable spot overlay for clean FOV spot sets; keep huge (>15k) stitched spot clouds
            // one click away on `Spots (N)` (O) so stitched cells stay unobstructed on initial open.
            if sf.totalCount <= 15_000 {
                showSpotiflowOverlay = true
            }
        }
        resolveWorkspaceModeIfAuto(allowDowngrade: false)
        requestRedraw()
    }

    /// Takes over an already-decoded bundle and its full view state (QuickView → full window) without re-reading disk.
    func adopt(_ state: ViewStateSnapshot) {
        let loaded = state.bundle
        skipDIPSEnrichment()
        loadTask?.cancel()
        loadTask = nil
        cancelPrefetch()
        cancelSliceLoad()
        cancelStageLoad()
        neighboursTask?.cancel()
        neighboursTask = nil
        loadToken += 1
        stageHUDToken += 1
        stageHUD = nil
        isLoading = false
        errorMessage = nil
        // Deduplicate paths (multi-channel .ims / OME-TIFF shares one URL across channels!)
        var seenPaths = Set<String>()
        let uniqueURLs = (state.urls.isEmpty ? loaded.channels.map(\.plane.url) : state.urls)
            .map(\.standardizedFileURL)
            .filter { seenPaths.insert($0.path).inserted }
        lastRequestedPaths = uniqueURLs.map(\.path).sorted()
        lastRequestedAt = CFAbsoluteTimeGetCurrent()
        lastRequestedFileStamps = []
        showClipOverlay = state.showClipOverlay
        showMasks = state.showMasks
        if state.showScaleBar != showScaleBar { toggleScaleBarPreference() }
        cleanView = false
        canvas?.purgeGPUBuffers()
        canvasSessionID &+= 1
        finishLoad(.success(loaded), token: loadToken, preserveExistingDisplay: true)
        guard bundle != nil else { return }
        showRaw = state.showRaw && loaded.hasAnyRawSibling
        splitGrid = state.splitGrid && canSplitGrid
        maskRenderStyle = min(max(state.maskRenderStyle, 0), 2)
        wipePosition = min(max(state.wipePosition, 0.05), 0.95)
        if !splitGrid && state.compareMode != .off && canCompare {
            setCompare(state.compareMode)
        }
        zProjectionMode = state.zProjectionMode
        preDepthColorDisplay = state.preDepthColorDisplay
        rulerLineWidthPx = state.rulerLineWidthPx
        rulerProfileMode = state.rulerProfileMode
        if let restoredRuler = state.ruler {
            ruler = restoredRuler
            rulerAwaitingSecondClick = false
            profileHoverIndex = nil
            profileCache = nil
        }
        // If QuickView was promoted mid-enrichment (Wave 1 done, Waves 2/3 incomplete), finish enrichment cleanly!
        if !loaded.isLabelMask && !loaded.isStandardRGB && !isEnrichingDIPS
            && (loaded.dipsStages.isEmpty && loaded.maskPlane == nil && loaded.cellTable == nil && loaded.spotiflowRuns.isEmpty) {
            startAsyncDIPSEnrichment(for: loaded, loadToken: loadToken)
        }
        let restore = !state.isFitMode
        let restoredScale = state.scale
        let restoredCenter = state.center
        // The main window's CompositorMTKView may only now get real bounds: fit / restore on the next tick.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.bundle != nil else { return }
            self.canvas?.reportViewportNow()
            if restore, restoredScale.isFinite, restoredScale > 0 {
                self.scale = min(max(restoredScale, self.minScale), self.maxScale)
                self.center = restoredCenter
                self.isFitMode = false
                self.clampCenter()
            } else {
                self.fit()
            }
            self.canvas?.requestMetalRedraw(immediate: true)
        }
    }

    /// Installs an already-cropped lossless 16-bit workspace (channels, cropped masks, translated ROIs, translated spots)
    /// directly into this darkroom window without polluting Recent Files or hijacking canvas interactions.
    func installCroppedWorkspace(
        bundle cropped: ChannelBundle,
        maskLayers croppedMasks: [SegmentationMaskLayer],
        rois translatedROIs: [ImageJROI],
        spotRuns translatedSpots: [SpotiflowRun],
        title windowTitle: String,
        displayState: CroppedWorkspaceDisplayState = CroppedWorkspaceDisplayState()
    ) {
        skipDIPSEnrichment()
        loadTask?.cancel()
        loadTask = nil
        cancelPrefetch()
        cancelSliceLoad()
        cancelStageLoad()
        loadToken += 1
        stageHUDToken += 1
        stageHUD = nil
        isLoading = false
        errorMessage = nil
        clearLastRequestedTracking()
        cleanView = false
        finishLoad(.success(cropped), token: loadToken, preserveExistingDisplay: true, recordInRecents: false)
        isUnsavedCropWorkspace = true
        if cropped.sourceDirectory.standardizedFileURL.path.contains("/Library/Caches/Fieldglass/CroppedWorkspaces/") {
            stagedCropCacheDirectory = cropped.sourceDirectory.standardizedFileURL
        }
        workspaceMode = displayState.workspaceMode
        userPinnedWorkspaceMode = true
        activeInspectorTab = displayState.activeInspectorTab
        maskOpacity = displayState.maskOpacity
        maskRenderStyle = displayState.maskRenderStyle
        showScaleBar = displayState.showScaleBar
        showClipOverlay = displayState.showClipOverlay
        showPixelGrid = displayState.showPixelGrid
        spotProbThreshold = displayState.spotProbThreshold
        spotChannelThresholds = displayState.spotChannelThresholds
        spotSyncWithImageChannels = displayState.spotSyncWithImageChannels
        hiddenSpotChannels = displayState.hiddenSpotChannels
        spotMarkerStyle = displayState.spotMarkerStyle
        spotColorMode = displayState.spotColorMode
        if displayState.hasManualCalibrationOverride {
            hasManualCalibrationOverride = true
            manualCalibrationZUm = displayState.manualCalibrationZUm
            if let cur = bundle {
                bundle = cur.withPhysicalCalibration(
                    xUm: cur.physicalSizeXUm,
                    yUm: cur.physicalSizeYUm,
                    zSpacingUm: displayState.manualCalibrationZUm ?? cur.stackDimensions?.spacingZUm
                )
            }
        }
        if displayState.showRaw && cropped.hasAnyRawSibling {
            showRaw = true
        }
        window?.title = windowTitle

        // Install spots BEFORE measuring ROIs so translated ROI measurements immediately include spot counts.
        withImplicitUndoSuppressed {
            if !translatedSpots.isEmpty {
                customSpotiflowRuns = translatedSpots
                for meta in displayState.spotRunMetadata {
                    spotLayerCustomNames[meta.runID] = meta.displayName
                    spotLayerColors[meta.runID] = meta.colorARGB
                    if !meta.isVisible {
                        hiddenSpotLayerIDs.insert(meta.runID)
                    }
                }
                if let activeID = displayState.activeSpotRunID,
                   translatedSpots.contains(where: { $0.id == activeID }) {
                    activeSpotiflowRunID = activeID
                } else {
                    activeSpotiflowRunID = translatedSpots.first?.id
                }
                showSpotiflowOverlay = displayState.showSpotiflowOverlay
                invalidateSpotCaches()
            }
            if !croppedMasks.isEmpty {
                maskLayers = croppedMasks
                maskPlanes32ByID = displayState.maskPlanes32ByID
                effectiveMask32Cache.removeAll()
                effectiveMask16Cache.removeAll()
                let activeIdx = croppedMasks.indices.contains(displayState.activeMaskLayerIndex)
                    ? displayState.activeMaskLayerIndex : 0
                let active = croppedMasks[activeIdx]
                activeMaskLayerID = active.id
                customColoredMaskLayerIDs = Set(displayState.customColoredMaskIndices.compactMap {
                    croppedMasks.indices.contains($0) ? croppedMasks[$0].id : nil
                })
                let eff = cachedEffectiveMask16Plane(for: active)
                let wantsMasks = displayState.showMasks && croppedMasks.contains(where: \.isVisible)
                attachMaskPlane(eff, url: active.url, cellCount: active.activeObjectCount, sourceLayerID: active.id, forceShowMasks: wantsMasks)
                showMasks = wantsMasks
            }
            if !translatedROIs.isEmpty {
                managedROIs = translatedROIs
                showManagedROIs = displayState.showManagedROIs
                // Never auto-select translated ROIs on cropout open so pan/zoom/cell inspection work immediately.
                selectedROIID = nil
                selectedROIIDs = []
                measureManagedROIs()
            }
        }
        clearUndoHistory()
        DispatchQueue.main.async { [weak self] in
            guard let self, self.bundle != nil else { return }
            self.canvas?.reportViewportNow()
            self.fit()
            self.bumpDisplayRevision()
            self.requestRedraw()
        }
        flashStatus("Opened \(cropped.width)×\(cropped.height) crop workspace (\(cropped.channels.count) ch) — press ⌘S to save")
    }

    /// Re-binds an unsaved cropout (or active) workspace to a newly saved lossless TIFF on disk so Cellpose,
    /// Spotiflow, Fiji, Auto-Save, and Recents treat it as a first-class saved dataset.
    func rebindSavedWorkspace(primaryURL: URL, displayTitle: String, recordInRecents: Bool = true) {
        guard let cur = bundle else { return }
        guard cur.stackDimensions?.isMultiPlane != true || isUnsavedCropWorkspace else { return }
        let savedDir = primaryURL.deletingLastPathComponent()
        let updatedChannels = cur.channels.map { ch -> LoadedChannel in
            let reboundPlane = TIFFPlane(url: primaryURL, metadata: ch.plane.metadata, pixels: ch.plane.pixels)
            return LoadedChannel(
                id: ch.id, index: ch.index, label: ch.label, wavelengthNm: ch.wavelengthNm,
                plane: reboundPlane, stats: ch.stats,
                rawSiblingURL: nil, rawPlane: nil, display: ch.display
            )
        }
        bundle = ChannelBundle(
            title: displayTitle,
            sourceDirectory: savedDir,
            width: cur.width, height: cur.height,
            channels: updatedChannels,
            isStandardRGB: cur.isStandardRGB,
            physicalSizeXUm: cur.physicalSizeXUm,
            physicalSizeYUm: cur.physicalSizeYUm,
            fileFormat: "TIFF",
            isLabelMask: cur.isLabelMask,
            maskURL: cur.maskURL,
            maskPlane: cur.maskPlane,
            maskPlane32: cur.maskPlane32,
            maskCellCount: cur.maskCellCount,
            stackDimensions: cur.stackDimensions,
            sourceURLs: [primaryURL],
            dipsStages: cur.dipsStages,
            dipsInfo: cur.dipsInfo,
            dipsOverview: cur.dipsOverview,
            stitchOverlay: cur.stitchOverlay,
            cellTable: cur.cellTable,
            spotiflow: cur.spotiflow,
            spotiflowRuns: cur.spotiflowRuns,
            overviewDownsampleFactor: cur.overviewDownsampleFactor,
            originalWidth: cur.originalWidth,
            originalHeight: cur.originalHeight
        )
        isUnsavedCropWorkspace = false
        cleanupStagedCropCacheDirectory()
        lastRequestedPaths = [primaryURL.standardizedFileURL.path]
        lastRequestedAt = CFAbsoluteTimeGetCurrent()
        lastRequestedFileStamps = []
        window?.title = "Fieldglass — \(displayTitle)"
        windowManager?.refreshDataBoundTitles(model: self)
        if recordInRecents, let updated = bundle {
            recordRecentOpen(urls: [primaryURL], bundle: updated)
        }
        refreshNeighbours(isFolderStep: false)
        bumpDisplayRevision()
    }

    /// Re-binds an unsaved cropout workspace after saving as a split per-channel TIFF folder so file URLs
    /// point to the saved folder and temporary `CroppedWorkspaces` caches are cleaned up immediately.
    func rebindSavedSplitFolderWorkspace(folderURL: URL, channelURLs: [URL], displayTitle: String) {
        guard let cur = bundle else { return }
        guard cur.stackDimensions?.isMultiPlane != true || isUnsavedCropWorkspace else { return }
        let updatedChannels = cur.channels.enumerated().map { idx, ch -> LoadedChannel in
            let chURL = channelURLs.indices.contains(idx) ? channelURLs[idx] : (channelURLs.first ?? folderURL)
            let reboundPlane = TIFFPlane(url: chURL, metadata: ch.plane.metadata, pixels: ch.plane.pixels)
            return LoadedChannel(
                id: ch.id, index: ch.index, label: ch.label, wavelengthNm: ch.wavelengthNm,
                plane: reboundPlane, stats: ch.stats,
                rawSiblingURL: nil, rawPlane: nil, display: ch.display
            )
        }
        let validURLs = channelURLs.isEmpty ? [folderURL] : channelURLs
        bundle = ChannelBundle(
            title: displayTitle,
            sourceDirectory: folderURL,
            width: cur.width, height: cur.height,
            channels: updatedChannels,
            isStandardRGB: cur.isStandardRGB,
            physicalSizeXUm: cur.physicalSizeXUm,
            physicalSizeYUm: cur.physicalSizeYUm,
            fileFormat: "TIFF",
            isLabelMask: cur.isLabelMask,
            maskURL: cur.maskURL,
            maskPlane: cur.maskPlane,
            maskPlane32: cur.maskPlane32,
            maskCellCount: cur.maskCellCount,
            stackDimensions: cur.stackDimensions,
            sourceURLs: validURLs,
            dipsStages: cur.dipsStages,
            dipsInfo: cur.dipsInfo,
            dipsOverview: cur.dipsOverview,
            stitchOverlay: cur.stitchOverlay,
            cellTable: cur.cellTable,
            spotiflow: cur.spotiflow,
            spotiflowRuns: cur.spotiflowRuns,
            overviewDownsampleFactor: cur.overviewDownsampleFactor,
            originalWidth: cur.originalWidth,
            originalHeight: cur.originalHeight
        )
        isUnsavedCropWorkspace = false
        cleanupStagedCropCacheDirectory()
        lastRequestedPaths = validURLs.map { $0.standardizedFileURL.path }.sorted()
        lastRequestedAt = CFAbsoluteTimeGetCurrent()
        lastRequestedFileStamps = []
        window?.title = "Fieldglass — \(displayTitle)"
        windowManager?.refreshDataBoundTitles(model: self)
        if let updated = bundle {
            recordRecentOpen(urls: validURLs, bundle: updated)
        }
        refreshNeighbours(isFolderStep: false)
        if let updated = bundle {
            refreshHasZOrthoSourceAsync(for: updated, loadToken: loadToken)
        }
        bumpDisplayRevision()
    }

    /// Forces a reload even if the same paths were opened before.
    func reload(urls: [URL]) {
        let canonical = urls.map(\.standardizedFileURL)
        clearLastRequestedTracking()
        if canonical.count == 1, canonical[0].pathExtension.lowercased() == "fgspatial" {
            openSpatialBundle(at: canonical[0], autoOpenWorkbench: false)
            return
        }
        open(urls: canonical)
    }

    private func refreshNeighbours(isFolderStep: Bool = false) {
        neighboursTask?.cancel()
        neighboursTask = nil
        guard let first = bundle?.channels.first?.plane.url else {
            if !isFolderStep && customBrowseURLs == nil {
                siblingChannelURLs = []
                folderTIFFs = []
                folderIndex = nil
                cachedFolderDirectoryPath = nil
                lastBatchQCUnassignedFOVCount = 0
                lastBatchQCWellOnlyWarning = false
            }
            return
        }
        let token = loadToken
        let firstResolvedPath = first.standardizedFileURL.resolvingSymlinksInPath().path

        // Preserve active multi-file dropped queue without wiping folderTIFFs or rescanning the directory.
        if let queue = customBrowseURLs, !queue.isEmpty {
            folderTIFFs = queue
            if let match = queue.firstIndex(where: { $0.standardizedFileURL.resolvingSymlinksInPath().path == firstResolvedPath }) {
                folderIndex = match
            }
            siblingChannelURLs = []
            neighboursTask = Task { [weak self] in
                let sibs = await Task.detached(priority: .utility) {
                    ChannelLoader.findSiblingChannelURLs(for: first)
                }.value
                guard !Task.isCancelled, let self, token == self.loadToken else { return }
                self.siblingChannelURLs = sibs
            }
            return
        }

        let dirPath = first.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath().path
        if cachedFolderDirectoryPath == dirPath && !folderTIFFs.isEmpty {
            // Same directory: keep cached folderTIFFs intact so the scrubber strip never flashes or jumps!
            if let match = folderTIFFs.firstIndex(where: { $0.standardizedFileURL.resolvingSymlinksInPath().path == firstResolvedPath }) {
                folderIndex = match
            }
            let cachedCount = folderTIFFs.count
            neighboursTask = Task { [weak self] in
                let sibs = await Task.detached(priority: .utility) {
                    let isRemote = VolumeProbe.isRemoteVolume(first)
                    return (isRemote && cachedCount > 24) ? [first] : ChannelLoader.findSiblingChannelURLs(for: first)
                }.value
                guard !Task.isCancelled, let self, token == self.loadToken else { return }
                self.siblingChannelURLs = sibs
            }
            return
        }

        siblingChannelURLs = []
        if !isFolderStep {
            folderTIFFs = []
            folderIndex = nil
        }
        // Keep ALL filesystem probes (including VolumeProbe) off @MainActor so slow SMB mounts never stall UI.
        neighboursTask = Task { [weak self] in
            let (siblings, list) = await Task.detached(priority: .utility) {
                let isRemote = VolumeProbe.isRemoteVolume(first)
                let dirList = ChannelLoader.listTIFFsInDirectory(of: first)
                let sibs = (isRemote && dirList.count > 24) ? [first] : ChannelLoader.findSiblingChannelURLs(for: first)
                return (sibs, dirList)
            }.value
            guard !Task.isCancelled, let self, token == self.loadToken else { return }
            if self.cachedFolderDirectoryPath != dirPath {
                self.lastBatchQCUnassignedFOVCount = 0
                self.lastBatchQCWellOnlyWarning = false
            }
            self.cachedFolderDirectoryPath = dirPath
            self.siblingChannelURLs = siblings
            self.folderTIFFs = list
            self.folderIndex = list.firstIndex { $0.standardizedFileURL.resolvingSymlinksInPath().path == firstResolvedPath }
            self.reloadFolderTriage()
            if let cur = self.bundle {
                self.scheduleNextFolderNeighborPrefetch(for: cur, loadToken: token)
            }
        }
    }

    func presentOpenPanel(startingIn directoryURL: URL? = nil) {
        let panel = NSOpenPanel()
        panel.title = "Open Microscopy / Multimodal Files"
        panel.message = "TIFF · OME-TIFF · BigTIFF · Imaris .ims · OME-Zarr · PNG/JPG/WebP/HEIC · .npy · .nrrd · .czi/.nd2/.lif · .fgspatial · .fgproject"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        if let dir = directoryURL { panel.directoryURL = dir }
        let extraExts = ["ims", "btf", "tf8", "qptiff", "svs", "npy", "nrrd", "zarr", "czi", "nd2", "lif", "lsm", "oib", "oif", "vsi", "bmp", "jp2", "heif", "fgspatial", "fgproject", "roi", "lut"]
        let extraTypes = extraExts.compactMap { UTType(filenameExtension: $0) }
        panel.allowedContentTypes = [UTType.tiff, UTType.png, UTType.jpeg, UTType.webP, UTType.heic, UTType.bmp, UTType.folder] + extraTypes
        if let win = self.window, win.isVisible, win.attachedSheet == nil {
            panel.beginSheetModal(for: win) { [weak self] response in
                MainActor.assumeIsolated {
                    guard response == .OK, let self else { return }
                    let chosen = panel.urls
                    panel.orderOut(nil)
                    guard !chosen.isEmpty else { return }
                    self.handleDroppedURLs(chosen)
                }
            }
        } else {
            panel.begin { [weak self] response in
                MainActor.assumeIsolated {
                    guard response == .OK, let self else { return }
                    let chosen = panel.urls
                    panel.orderOut(nil)
                    guard !chosen.isEmpty else { return }
                    self.handleDroppedURLs(chosen)
                }
            }
        }
    }

    // MARK: Recent Files & Folders

    nonisolated static func probePathAvailability(_ path: String) -> (exists: Bool, unmountedVolume: String?) {
        if FileManager.default.fileExists(atPath: path) {
            return (true, nil)
        }
        if path.hasPrefix("/Volumes/") {
            let rest = path.dropFirst("/Volumes/".count)
            if let vol = rest.split(separator: "/").first.map(String.init), !vol.isEmpty {
                let volPath = "/Volumes/\(vol)"
                if !FileManager.default.fileExists(atPath: volPath) {
                    return (false, vol)
                }
            }
        }
        return (false, nil)
    }

    func recordRecentOpen(urls: [URL], bundle: ChannelBundle) {
        let valid = urls.isEmpty ? bundle.sourceURLs : urls
        RecentItemsStore.recordOpen(requestedURLs: valid, bundle: bundle, files: &recentFiles, folders: &recentFolders)
    }

    func openRecent(_ item: RecentOpenItem) {
        let paths = item.paths
        guard !paths.isEmpty else { return }
        confirmDiscardUnsavedWorkIfNeeded { [weak self] in
            guard let self else { return }
            self.recentOpenToken &+= 1
            let rToken = self.recentOpenToken
            let startLoadToken = self.loadToken
            self.beginImmediateLoadingFeedback(
                title: item.title,
                stage: "Opening…",
                detail: item.parentPath,
                isRemoteVolume: item.isRemoteVolume,
                keepMountedIfOpen: true
            )
            Task { [weak self] in
                let probe = await Task.detached(priority: .userInitiated) { () -> (missingPath: String?, unmountedVol: String?) in
                    for p in paths {
                        let res = AppModel.probePathAvailability(p)
                        if !res.exists { return (p, res.unmountedVolume) }
                    }
                    return (nil, nil)
                }.value
                await MainActor.run {
                    guard let self, self.recentOpenToken == rToken, self.loadToken == startLoadToken else { return }
                    if let missing = probe.missingPath {
                        self.clearImmediateLoadingFeedbackIfIdle()
                        let msg: String
                        if let vol = probe.unmountedVol {
                            msg = "“\(item.title)” is on volume “\(vol)”, which is currently unmounted or disconnected."
                        } else {
                            msg = "“\(item.title)” could not be found at \(RecentItemsStore.shortenHome(missing)) (moved or deleted)."
                        }
                        self.setError(msg, actionTitle: "Remove from Recents") { [weak self] in
                            self?.removeRecentFile(item)
                            self?.dismissError()
                        }
                        return
                    }
                    self.clearLastRequestedTracking()
                    self.reload(urls: item.urls)
                }
            }
        }
    }

    func openRecentFolder(_ folder: RecentFolderItem, browseInPanel: Bool = false) {
        let targetURL = folder.url
        let targetPath = targetURL.path
        recentOpenToken &+= 1
        let rToken = recentOpenToken
        let startLoadToken = loadToken
        beginImmediateLoadingFeedback(
            title: folder.name,
            stage: browseInPanel ? "Checking folder…" : "Opening…",
            detail: folder.parentPath,
            isRemoteVolume: folder.isRemoteVolume,
            keepMountedIfOpen: true
        )
        Task { [weak self] in
            // Probe existence & contents off the main thread so slow/unmounted SMB folders never block UI!
            let plan = await Task.detached(priority: .userInitiated) { () -> (exists: Bool, unmountedVol: String?, imsTiles: [URL], images: [URL]) in
                let avail = AppModel.probePathAvailability(targetPath)
                guard avail.exists else {
                    return (false, avail.unmountedVolume, [], [])
                }
                let entries = (try? FileManager.default.contentsOfDirectory(
                    at: targetURL, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
                )) ?? []
                let ims = IMSTileGridLoader.discoverStitchableTiles(from: entries)
                let images = entries.filter {
                    !$0.lastPathComponent.hasPrefix("._")
                        && ChannelLoader.browsableImageExtensions.contains($0.pathExtension.lowercased())
                        && !DIPSInspector.isLabelMaskFilename($0.path)
                }.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
                return (true, nil, ims, images)
            }.value
            await MainActor.run {
                guard let self, self.recentOpenToken == rToken, self.loadToken == startLoadToken else { return }
                if !plan.exists {
                    self.clearImmediateLoadingFeedbackIfIdle()
                    let msg: String
                    if let vol = plan.unmountedVol {
                        msg = "Folder “\(folder.name)” on volume “\(vol)” is unavailable (drive disconnected or unmounted)."
                    } else {
                        msg = "Folder “\(folder.name)” could not be found at \(RecentItemsStore.shortenHome(targetPath)) (moved or deleted)."
                    }
                    self.setError(msg, actionTitle: "Remove from Recents") { [weak self] in
                        self?.removeRecentFolder(folder)
                        self?.dismissError()
                    }
                    return
                }
                if browseInPanel {
                    self.clearImmediateLoadingFeedbackIfIdle()
                    self.presentOpenPanel(startingIn: targetURL)
                    return
                }
                if !plan.images.isEmpty {
                    let hasTiff = plan.images.contains {
                        let ext = $0.pathExtension.lowercased()
                        return ext == "tif" || ext == "tiff" || ext == "btf" || ext == "tf8"
                    }
                    self.clearImmediateLoadingFeedbackIfIdle()
                    let targetURLs = hasTiff ? [targetURL] : [plan.images[0]]
                    self.confirmDiscardUnsavedWorkIfNeeded { [weak self] in
                        guard let self else { return }
                        self.clearLastRequestedTracking()
                        self.reload(urls: targetURLs)
                    }
                } else if !plan.imsTiles.isEmpty {
                    self.clearImmediateLoadingFeedbackIfIdle()
                    let firstTile = plan.imsTiles[0]
                    self.confirmDiscardUnsavedWorkIfNeeded { [weak self] in
                        guard let self else { return }
                        self.clearLastRequestedTracking()
                        self.reload(urls: [firstTile])
                    }
                } else {
                    self.clearImmediateLoadingFeedbackIfIdle()
                    self.presentOpenPanel(startingIn: targetURL)
                }
            }
        }
    }

    func recordRecentProject(url: URL, detail: String) {
        RecentItemsStore.recordProject(url: url, detail: detail, projects: &recentProjects)
    }

    func openRecentProject(_ item: RecentOpenItem) {
        guard let path = item.paths.first else { return }
        recentOpenToken &+= 1
        let rToken = recentOpenToken
        let startLoadToken = loadToken
        beginImmediateLoadingFeedback(
            title: item.title,
            stage: "Opening…",
            detail: item.parentPath,
            isRemoteVolume: item.isRemoteVolume,
            keepMountedIfOpen: true
        )
        Task { [weak self] in
            let avail = await Task.detached(priority: .userInitiated) {
                AppModel.probePathAvailability(path)
            }.value
            await MainActor.run {
                guard let self, self.recentOpenToken == rToken, self.loadToken == startLoadToken else { return }
                if !avail.exists {
                    self.clearImmediateLoadingFeedbackIfIdle()
                    let msg: String
                    if let vol = avail.unmountedVolume {
                        msg = "Project “\(item.title)” is on volume “\(vol)”, which is currently unmounted or disconnected."
                    } else {
                        msg = "Project “\(item.title)” could not be found at \(RecentItemsStore.shortenHome(path)) (moved or deleted)."
                    }
                    self.setError(msg, actionTitle: "Remove from Recents") { [weak self] in
                        self?.removeRecentProject(item)
                        self?.dismissError()
                    }
                    return
                }
                self.clearImmediateLoadingFeedbackIfIdle()
                self.confirmDiscardUnsavedWorkIfNeeded { [weak self] in
                    self?.openProjectSession(from: URL(fileURLWithPath: path))
                }
            }
        }
    }

    func removeRecentProject(_ item: RecentOpenItem) {
        recentProjects.removeAll { $0.id == item.id }
        RecentItemsStore.saveProjects(recentProjects)
    }

    func removeRecentFile(_ item: RecentOpenItem) {
        recentFiles.removeAll { $0.id == item.id }
        RecentItemsStore.saveFiles(recentFiles)
    }

    func removeRecentFolder(_ folder: RecentFolderItem) {
        recentFolders.removeAll { $0.id == folder.id }
        RecentItemsStore.saveFolders(recentFolders)
    }

    func reloadRecentItemsFromStore() {
        recentFiles = RecentItemsStore.loadFiles()
        recentFolders = RecentItemsStore.loadFolders()
        recentProjects = RecentItemsStore.loadProjects()
    }

    /// Canonical cell selection setter keeping 16-bit (`selectedCellID`), 32-bit (`selectedCellID32`),
    /// and spatial cell forensics atomically synchronized across canvas clicks, inspectors, and mask ops.
    func setSelectedCell(id32: UInt32?) {
        let id16: UInt16? = id32.flatMap { $0 <= UInt32(UInt16.max) ? UInt16($0) : nil }
        let changed = (selectedCellID32 != id32) || (selectedCellID != id16)
        selectedCellID32 = id32
        selectedCellID = id16
        if id32 != nil {
            lastInspectableSelectionKind = .cell
        } else if lastInspectableSelectionKind == .cell {
            lastInspectableSelectionKind = nil
        }
        if id32 == nil || changed {
            selectedSpatialCellForensics = nil
        }
        if changed {
            requestRedraw()
        }
    }

    /// Updates `bundle.spotiflowRuns` / `bundle.spotiflow` in-place while preserving every other bundle field.
    func replaceBundleSpotiflowRuns(_ runs: [SpotiflowRun]) {
        guard let cur = bundle else { return }
        bundle = ChannelBundle(
            title: cur.title, sourceDirectory: cur.sourceDirectory,
            width: cur.width, height: cur.height, channels: cur.channels,
            isStandardRGB: cur.isStandardRGB,
            physicalSizeXUm: cur.physicalSizeXUm, physicalSizeYUm: cur.physicalSizeYUm,
            fileFormat: cur.fileFormat, isLabelMask: cur.isLabelMask,
            maskURL: cur.maskURL, maskPlane: cur.maskPlane, maskPlane32: cur.maskPlane32, maskCellCount: cur.maskCellCount,
            stackDimensions: cur.stackDimensions, sourceURLs: cur.sourceURLs,
            dipsStages: cur.dipsStages, dipsInfo: cur.dipsInfo,
            dipsOverview: cur.dipsOverview, stitchOverlay: cur.stitchOverlay,
            cellTable: cur.cellTable,
            spotiflow: runs.first?.dataset,
            spotiflowRuns: runs,
            overviewDownsampleFactor: cur.overviewDownsampleFactor,
            originalWidth: cur.originalWidth,
            originalHeight: cur.originalHeight
        )
    }

    /// Unhides image channels without recording individual undo steps (used when importing/detecting spots onto a hidden channel).
    func unhideChannelsSilently(_ indices: [Int]) {
        guard var b = bundle, !b.isLabelMask, !indices.isEmpty else { return }
        var changed = false
        for idx in indices where b.channels.indices.contains(idx) {
            if !b.channels[idx].display.isVisible {
                b.channels[idx].display.isVisible = true
                changed = true
            }
        }
        guard changed else { return }
        preSoloVisibility = nil
        bundle = b
        syncLockedRecipeIfNeeded()
        if spotSyncWithImageChannels && cachedCompartmentAnalysis != nil {
            invalidateOrRefreshCompartmentAnalysis(debounced: true)
        }
        bumpDisplayRevision()
        requestRedraw()
    }

    func clearRecentFiles() {
        recentFiles = []
        RecentItemsStore.clearFiles()
        WindowSyncManager.shared.broadcastRecentItemsReload(from: self)
        flashStatus("Cleared recent files")
    }

    func clearRecentFolders() {
        recentFolders = []
        RecentItemsStore.clearFolders()
        WindowSyncManager.shared.broadcastRecentItemsReload(from: self)
        flashStatus("Cleared recent folders")
    }

    func clearRecentProjects() {
        recentProjects = []
        RecentItemsStore.clearProjects()
        WindowSyncManager.shared.broadcastRecentItemsReload(from: self)
        flashStatus("Cleared recent projects")
    }

    func clearRecentItems() {
        recentFiles = []
        recentFolders = []
        recentProjects = []
        RecentItemsStore.clearAll()
        WindowSyncManager.shared.broadcastRecentItemsReload(from: self)
        flashStatus("Cleared recent files, folders, and projects")
    }

    func revealPathInFinder(_ path: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    // MARK: Status

    func dismissError() {
        errorMessage = nil
        errorActionTitle = nil
        errorAction = nil
    }

    func setError(_ message: String, actionTitle: String? = nil, action: (() -> Void)? = nil) {
        errorMessage = message
        errorActionTitle = actionTitle
        errorAction = action
    }

    func flashStatus(_ text: String) {
        statusToken += 1
        let token = statusToken
        statusMessage = text
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.4))
            guard let self, self.statusToken == token else { return }
            self.statusMessage = nil
        }
    }

    // MARK: Rendering hooks

    func requestRedraw() {
        canvas?.requestMetalRedraw(immediate: false)
    }

    // MARK: Viewport

    /// `pixelSize` is the canvas' exact drawable size, so cursor math and the shader agree to the pixel.
    func viewportDidChange(pixelSize: CGSize, backingScale newBacking: Double? = nil, force: Bool = false) {
        if let newBacking, newBacking > 0, newBacking != backingScale { backingScale = newBacking }
        guard force || pixelSize != viewportPixelSize else { return }
        viewportPixelSize = pixelSize
        if isFitMode { fit() } else { clampCenter() }
        requestRedraw()
    }

    // MARK: Split grid geometry

    var hasExternalPartnerChannels: Bool {
        compareSource == .externalPartner && compareBundle != nil && !partnerChannelStates.isEmpty
    }

    var canSplitGrid: Bool {
        guard spotOverlayImageSize.width > 0, !syncedBundleIsLabelMask else { return false }
        let total = spotOverlayChannelMeta.count + (hasExternalPartnerChannels ? partnerChannelStates.count : 0)
        return total >= 2
    }

    private var splitGridDescriptors: [(source: RenderTileSource, channelIndex: Int)] {
        guard spotOverlayImageSize.width > 0 else { return [] }
        let primaryCount = spotOverlayChannelMeta.count
        let primaryIndices: [Int] = {
            let all = Array(0..<primaryCount)
            guard splitGridVisibleOnly else { return all }
            let visible = all.filter { spotOverlayChannelMeta[$0].isVisible }
            return visible.isEmpty ? all : visible
        }()
        let partnerIndices: [Int] = {
            let all = Array(0..<partnerChannelStates.count)
            guard splitGridVisibleOnly else { return all }
            let visible = all.filter { partnerChannelStates[$0].isVisible }
            return visible.isEmpty ? all : visible
        }()
        let hasPartner = hasExternalPartnerChannels
        var list: [(RenderTileSource, Int)] = []
        if !hasPartner {
            for i in primaryIndices { list.append((.primary, i)) }
            list.append((.primary, -1))
            return list
        }
        switch splitGridScope {
        case .both:
            for i in primaryIndices { list.append((.primary, i)) }
            for j in partnerIndices { list.append((.partner, j)) }
            list.append((.mergedComposite, -1))
        case .sideBySide:
            list.append((.primary, -1))
            list.append((.partner, -1))
        case .primaryOnly:
            for i in primaryIndices { list.append((.primary, i)) }
            list.append((.primary, -1))
        case .partnerOnly:
            for j in partnerIndices { list.append((.partner, j)) }
            list.append((.partner, -1))
        }
        return list
    }

    var gridLayout: GridLayout? {
        guard splitGrid, canSplitGrid else { return nil }
        let n = splitGridDescriptors.count
        guard n >= 2 else { return nil }
        let vpW = viewportPixelSize.width > 0 ? Double(viewportPixelSize.width) : 1000.0
        let vpH = viewportPixelSize.height > 0 ? Double(viewportPixelSize.height) : 700.0
        let imgW = max(1.0, Double(spotOverlayImageSize.width))
        let imgH = max(1.0, Double(spotOverlayImageSize.height))

        var bestCols = 1
        var bestRows = n
        var bestScale = -1.0
        var bestEmpty = Int.max
        var bestBalance = Int.max
        for cols in 1...n {
            let rows = (n + cols - 1) / cols
            let tileScale = min((vpW / Double(cols)) / imgW, (vpH / Double(rows)) / imgH)
            let emptyCells = cols * rows - n
            let balance = abs(cols - rows)
            let better: Bool
            if tileScale > bestScale + 1e-9 {
                better = true
            } else if abs(tileScale - bestScale) <= 1e-9 {
                if emptyCells != bestEmpty {
                    better = emptyCells < bestEmpty
                } else {
                    better = balance < bestBalance
                }
            } else {
                better = false
            }
            if better {
                bestScale = tileScale
                bestCols = cols
                bestRows = rows
                bestEmpty = emptyCells
                bestBalance = balance
            }
        }
        return GridLayout(cols: bestCols, rows: bestRows, count: n)
    }

    private func gridColumnEdge(_ col: Int, cols: Int) -> CGFloat {
        guard cols > 0 else { return 0 }
        if col <= 0 { return 0 }
        if col >= cols { return viewportPixelSize.width.rounded() }
        return (viewportPixelSize.width * CGFloat(col) / CGFloat(cols)).rounded()
    }

    private func gridRowEdge(_ row: Int, rows: Int) -> CGFloat {
        guard rows > 0 else { return 0 }
        if row <= 0 { return 0 }
        if row >= rows { return viewportPixelSize.height.rounded() }
        return (viewportPixelSize.height * CGFloat(row) / CGFloat(rows)).rounded()
    }

    /// Size of one image viewport in device pixels (a tile in split grid, else the whole canvas).
    var contentPixelSize: CGSize {
        guard let g = gridLayout else { return viewportPixelSize }
        return CGSize(
            width: max(1, (viewportPixelSize.width / Double(g.cols)).rounded()),
            height: max(1, (viewportPixelSize.height / Double(g.rows)).rounded())
        )
    }

    func tileOrigin(_ index: Int) -> CGPoint {
        guard let g = gridLayout else { return .zero }
        let col = index % g.cols
        let row = index / g.cols
        return CGPoint(x: gridColumnEdge(col, cols: g.cols), y: gridRowEdge(row, rows: g.rows))
    }

    /// Tiles to render this frame (drawable pixels, top-left origin) using exact rounded edge boundaries (zero 1-px slivers).
    var renderTiles: [RenderTile] {
        guard let g = gridLayout else {
            return [RenderTile(rect: CGRect(origin: .zero, size: viewportPixelSize), channelIndex: -1, source: .primary)]
        }
        let descs = splitGridDescriptors
        return descs.enumerated().map { i, d in
            let col = i % g.cols
            let row = i / g.cols
            let x0 = gridColumnEdge(col, cols: g.cols)
            let x1 = gridColumnEdge(col + 1, cols: g.cols)
            let y0 = gridRowEdge(row, rows: g.rows)
            let y1 = gridRowEdge(row + 1, rows: g.rows)
            return RenderTile(
                rect: CGRect(x: x0, y: y0, width: max(1, x1 - x0), height: max(1, y1 - y0)),
                channelIndex: d.channelIndex,
                source: d.source
            )
        }
    }

    /// Splits a device point into (tile index, tile-local device point). Tile index is nil on an empty grid cell.
    func localize(_ p: CGPoint) -> (tile: Int?, local: CGPoint) {
        guard let g = gridLayout else { return (0, p) }
        guard viewportPixelSize.width > 0, viewportPixelSize.height > 0 else { return (nil, p) }
        var col = g.cols - 1
        for c in 0..<g.cols {
            if p.x < gridColumnEdge(c + 1, cols: g.cols) {
                col = c
                break
            }
        }
        col = min(max(col, 0), g.cols - 1)
        var row = g.rows - 1
        for r in 0..<g.rows {
            if p.y < gridRowEdge(r + 1, rows: g.rows) {
                row = r
                break
            }
        }
        row = min(max(row, 0), g.rows - 1)
        let index = row * g.cols + col
        let x0 = gridColumnEdge(col, cols: g.cols)
        let y0 = gridRowEdge(row, rows: g.rows)
        let local = CGPoint(x: p.x - x0, y: p.y - y0)
        return (index < g.count ? index : nil, local)
    }

    /// Top-left of the image in tile-local device pixels; snapped to whole device pixels at ≥ 100 %
    /// so every image pixel spans an identical number of device pixels (no uneven columns, no pan shimmer).
    var viewOrigin: CGPoint {
        let c = contentPixelSize
        var o = CGPoint(x: c.width / 2 - center.x * scale, y: c.height / 2 - center.y * scale)
        if scale >= 1 {
            o.x = o.x.rounded()
            o.y = o.y.rounded()
        }
        return o
    }

    private var fitScale: Double {
        let c = contentPixelSize
        guard let b = bundle, c.width > 0, c.height > 0 else { return 1 }
        return min(c.width / Double(b.width), c.height / Double(b.height)) * 0.97
    }

    private var minScale: Double { min(0.02, fitScale * 0.25) }
    private var maxScale: Double { max(32.0, fitScale * 8.0) }

    private var viewportCenter: CGPoint {
        let c = contentPixelSize
        return CGPoint(x: c.width / 2, y: c.height / 2)
    }

    var zoomBadge: String {
        if isFitMode { return "Fit" }
        let pct = scale * 100
        return pct >= 10 ? "\(Int(pct.rounded()))%" : String(format: "%.1f%%", pct)
    }

    func fit() {
        isFitMode = true
        guard let b = bundle else { return }
        scale = min(max(fitScale, minScale), maxScale)
        center = CGPoint(x: Double(b.width) / 2, y: Double(b.height) / 2)
        requestRedraw()
        WindowSyncManager.shared.broadcastViewport(from: self, center: center, scale: scale, isFitMode: true)
    }

    func actualSize() {
        setScale(1.0, anchor: cursorDeviceAnchor ?? viewportCenter)
    }

    /// Clean microscopy rungs (6.25 % … 3200 %): integer zoom factors keep pixels perfectly square.
    func zoomStep(in zoomIn: Bool) {
        let s = scale
        let next = zoomIn ? Self.zoomLadder.first { $0 > s * 1.001 } : Self.zoomLadder.last { $0 < s / 1.001 }
        guard let next else { return }
        setScale(next, anchor: viewportCenter)
    }

    /// Zoom anchored at a device-pixel position (top-left origin) inside the canvas.
    func zoom(by factor: Double, anchor: CGPoint) {
        guard factor.isFinite, factor > 0 else { return }
        setScale(scale * factor, anchor: anchor)
    }

    func pan(deviceDelta d: CGPoint) {
        guard bundle != nil, scale > 0 else { return }
        center.x -= d.x / scale
        center.y -= d.y / scale
        isFitMode = false
        clampCenter()
        requestRedraw()
        WindowSyncManager.shared.broadcastViewport(from: self, center: center, scale: scale, isFitMode: isFitMode)
    }

    private func setScale(_ newScale: Double, anchor: CGPoint) {
        guard bundle != nil, viewportPixelSize.width > 0 else { return }
        let s = min(max(newScale, minScale), maxScale)
        let loc = localize(anchor)
        let local = loc.tile != nil ? loc.local : viewportCenter
        let anchorImage = imagePoint(fromLocal: local)
        let c = contentPixelSize
        scale = s
        center = CGPoint(x: anchorImage.x - (local.x - c.width / 2) / s,
                         y: anchorImage.y - (local.y - c.height / 2) / s)
        isFitMode = false
        clampCenter()
        requestRedraw()
        WindowSyncManager.shared.broadcastViewport(from: self, center: center, scale: scale, isFitMode: isFitMode)
    }

    func applySyncedViewport(center newCenter: CGPoint, scale newScale: Double, isFitMode fitFlag: Bool) {
        guard bundle != nil else { return }
        if fitFlag {
            fit()
            return
        }
        scale = min(max(newScale, minScale), maxScale)
        center = newCenter
        isFitMode = false
        clampCenter()
        requestRedraw()
    }

    func clampCenter() {
        guard let b = bundle else { return }
        center.x = min(max(center.x, 0), Double(b.width))
        center.y = min(max(center.y, 0), Double(b.height))
    }

    /// Centers the canvas on an image point at `atScale` device px per image px (200 % = 2 × backing-independent).
    func focus(onImage p: CGPoint, atScale s: Double) {
        guard bundle != nil, viewportPixelSize.width > 0 else { return }
        scale = min(max(s, minScale), maxScale)
        center = p
        isFitMode = false
        clampCenter()
        requestRedraw()
        WindowSyncManager.shared.broadcastViewport(from: self, center: center, scale: scale, isFitMode: false)
    }

    private func imagePoint(fromLocal local: CGPoint) -> CGPoint {
        let o = viewOrigin
        return CGPoint(x: (local.x - o.x) / scale, y: (local.y - o.y) / scale)
    }

    /// Device pixel (top-left origin, whole canvas) → continuous image coordinates, mapped through the hovered tile.
    func imagePoint(fromDevice p: CGPoint) -> CGPoint {
        imagePoint(fromLocal: localize(p).local)
    }

    /// Image coordinates → canvas points (top-left origin) inside `tile`, for SwiftUI overlays.
    func viewPoint(fromImage ip: CGPoint, tile: Int = 0) -> CGPoint {
        let o = viewOrigin
        let t = tileOrigin(tile)
        let s = max(backingScale, 0.5)
        return CGPoint(x: (t.x + o.x + ip.x * scale) / s, y: (t.y + o.y + ip.y * scale) / s)
    }

    @ObservationIgnored private var cursorDeviceAnchor: CGPoint?

    func updateCursor(device p: CGPoint?, skipHitTest: Bool = false) {
        cursorDeviceAnchor = p
        let locTile: Int? = p.flatMap { localize($0).tile }
        let nextHoveredTile: Int? = (gridLayout != nil) ? locTile : nil
        if nextHoveredTile != hoveredGridTileIndex {
            hoveredGridTileIndex = nextHoveredTile
        }
        var next: PixelCoord?
        var nextIsPartner = false
        var nextPartnerPoint: CGPoint? = nil
        if let p, let b = bundle, let tileIdx = locTile {
            let ip = imagePoint(fromDevice: p)
            let x = Int(ip.x.rounded(.down))
            let y = Int(ip.y.rounded(.down))
            if x >= 0, y >= 0, x < b.width, y < b.height {
                next = PixelCoord(x: x, y: y)
                let tiles = renderTiles
                let tileSource: RenderTileSource = tiles.indices.contains(tileIdx) ? tiles[tileIdx].source : .primary
                let isPartnerTile = (gridLayout != nil && tileSource == .partner)
                let isPartnerBlink = (gpuCompareCode == 5)
                let isWipePartnerHalf: Bool = {
                    guard gpuCompareCode == 1, viewportPixelSize.width > 0 else { return false }
                    let wipeX = (wipePosition * Double(viewportPixelSize.width)).rounded(.down) + 0.5
                    return Double(p.x) < wipeX
                }()
                if isPartnerTile || isPartnerBlink || isWipePartnerHalf {
                    if compareBundle != nil {
                        nextIsPartner = true
                        nextPartnerPoint = (compareSource == .externalPartner)
                            ? partnerCanvasToMovingPoint(ip)
                            : ip
                    } else if compareSource == .rawSibling {
                        nextIsPartner = true
                        nextPartnerPoint = ip
                    }
                }
            }
        }
        if nextIsPartner != hoveredCursorIsPartner {
            hoveredCursorIsPartner = nextIsPartner
        }
        if nextPartnerPoint != hoveredPartnerImagePoint {
            hoveredPartnerImagePoint = nextPartnerPoint
        }
        if next != cursor {
            cursor = next
            WindowSyncManager.shared.broadcastCursor(from: self, imageCoord: next)
        }
        if skipHitTest {
            return
        }
        let hit = p.flatMap { hitTestSpotWithRun(atDevice: $0) }
        hoveredSpotCache = hit?.spot
        let nextHover = hit?.spot.id
        if nextHover != hoveredSpotID { hoveredSpotID = nextHover }
        let nextROIHover: UUID? = (showManagedROIs && !managedROIs.isEmpty) ? p.flatMap { hitTestManagedROI(atDevice: $0) } : nil
        if nextROIHover != hoveredROIID { hoveredROIID = nextROIHover }
    }

    // MARK: Cursor readout

    func partnerSamples(at pCoord: CGPoint) -> [ChannelSample] {
        if let pb = compareBundle {
            let px = Int(pCoord.x.rounded(.down))
            let py = Int(pCoord.y.rounded(.down))
            return pb.channels.enumerated().map { idx, ch in
                let label: String
                let tint: ChannelTint
                let isVisible: Bool
                if compareSource == .externalPartner, partnerChannelStates.indices.contains(idx) {
                    let st = partnerChannelStates[idx]
                    label = st.label
                    tint = st.tint
                    isVisible = st.isVisible
                } else if let b = bundle, b.channels.indices.contains(idx) {
                    label = ch.label
                    tint = b.channels[idx].display.tint
                    isVisible = b.channels[idx].display.isVisible
                } else {
                    label = ch.label
                    tint = ch.display.tint
                    isVisible = ch.display.isVisible
                }
                return ChannelSample(
                    id: ch.id,
                    label: label,
                    tint: tint,
                    value: ch.plane.sample(x: px, y: py) ?? 0,
                    isRaw: false,
                    isVisible: isVisible
                )
            }
        }
        if compareSource == .rawSibling, let b = bundle {
            let px = Int(pCoord.x.rounded(.down))
            let py = Int(pCoord.y.rounded(.down))
            return b.channels.map { ch in
                let hasRaw = ch.rawPlane != nil
                let plane = ch.rawPlane ?? ch.plane
                return ChannelSample(
                    id: ch.id,
                    label: ch.label,
                    tint: ch.display.tint,
                    value: plane.sample(x: px, y: py) ?? 0,
                    isRaw: hasRaw,
                    isVisible: ch.display.isVisible
                )
            }
        }
        return []
    }

    func liveCursorSamples() -> [ChannelSample] {
        if hoveredCursorIsPartner, let pCoord = hoveredPartnerImagePoint {
            let partner = partnerSamples(at: pCoord)
            if !partner.isEmpty { return partner }
        }
        guard let p = cursor else { return [] }
        return primarySamples(at: p)
    }

    private func primarySamples(at p: PixelCoord) -> [ChannelSample] {
        guard let b = bundle else { return [] }
        return b.channels.map { ch in
            let useRaw = showRaw && ch.rawPlane != nil
            let plane = useRaw ? ch.rawPlane! : ch.plane
            return ChannelSample(id: ch.id, label: ch.label, tint: ch.display.tint,
                                 value: plane.sample(x: p.x, y: p.y) ?? 0, isRaw: useRaw,
                                 isVisible: ch.display.isVisible)
        }
    }

    func samples(at p: PixelCoord) -> [ChannelSample] {
        if hoveredCursorIsPartner, p == cursor, let pCoord = hoveredPartnerImagePoint {
            let partner = partnerSamples(at: pCoord)
            if !partner.isEmpty { return partner }
        }
        return primarySamples(at: p)
    }

    /// Lossless 32-bit segmentation label under the cursor (standalone label mask, or overlay mask while visible).
    func labelID32(at p: PixelCoord) -> UInt32? {
        guard let b = bundle else { return nil }
        if b.isLabelMask {
            if let m32 = activeMask32Plane(for: b) ?? b.maskPlane32 {
                let raw = m32.maskLabel32(atX: p.x, y: p.y)
                return raw > 0 ? raw : nil
            }
            let raw = b.channels.first?.plane.maskLabel32(atX: p.x, y: p.y) ?? 0
            return raw > 0 ? raw : nil
        }
        if showMasks {
            if !maskLayers.isEmpty && !showDualMaskOverlay && activeMaskLayer?.isVisible != true {
                return nil
            }
            if let m32 = activeMask32Plane(for: b) {
                let raw = m32.maskLabel32(atX: p.x, y: p.y)
                return raw > 0 ? raw : nil
            }
            let raw = b.maskLabel32(atX: p.x, y: p.y)
            return raw > 0 ? raw : nil
        }
        return nil
    }

    /// Cellpose label under the cursor (standalone label mask, or overlay mask while visible).
    func labelID(at p: PixelCoord) -> UInt16? {
        guard let raw = labelID32(at: p), raw <= UInt32(UInt16.max) else { return nil }
        return UInt16(raw)
    }

    // MARK: Toggles

    func toggleClipOverlay() {
        guard let b = bundle, !b.isLabelMask else { return }
        recordUndo(showClipOverlay ? "Hide Clip Overlay" : "Show Clip Overlay")
        showClipOverlay.toggle()
        bumpDisplayRevision()
        requestRedraw()
    }

    func toggleRawBlink() {
        guard bundle?.hasAnyRawSibling == true else { return }
        recordUndo(showRaw ? "Show Corrected View" : "Show Raw View")
        showRaw.toggle()
        lastMaskStats = nil
        lastParticleSummary = nil
        lastParticlePopulationMeanIntensity = nil
        lastColocalization = nil
        timeSeriesProfile = nil
        compartmentAnalysisTask?.cancel()
        compartmentAnalysisTask = nil
        isComputingCompartmentAnalysis = false
        cachedCompartmentAnalysis = nil
        cachedInlineSpotPSFResults = []
        thresholdPrefixCache = nil
        smartAutoChannels.removeAll()
        preSmartDisplay.removeAll()
        if !managedROIs.isEmpty || spotROIRect != nil { measureManagedROIs() }
        bumpDisplayRevision()
        requestRedraw()
    }

    func toggleCleanView() {
        cleanView.toggle()
    }

    func setCleanView(_ on: Bool) {
        if cleanView != on { cleanView = on }
    }

    /// Space: Partner blink when an external/.fgspatial partner is loaded, else DIPS stage blink, else raw ↔ corrected blink.
    /// Clean View lives on Tab so controls never vanish on an accidental Space press.
    func spaceAction() {
        guard let b = bundle else { return }
        if compareSource == .externalPartner && compareBundle != nil {
            togglePartnerBlink()
        } else if b.dipsStages.count > 1 {
            stageBlink()
        } else if b.hasAnyRawSibling {
            toggleRawBlink()
        }
    }

    var canSpaceBlink: Bool {
        guard let b = bundle else { return false }
        return (compareSource == .externalPartner && compareBundle != nil)
            || b.dipsStages.count > 1 || b.hasAnyRawSibling
    }

    // MARK: Scale bar, pixel grid, mip mode, split grid

    var canShowScaleBar: Bool { bundle?.hasValidCalibration == true }

    private func toggleScaleBarPreference() {
        showScaleBar.toggle()
        UserDefaults.standard.set(showScaleBar, forKey: Keys.scaleBar)
        NotificationCenter.default.post(name: .fieldglassPreferencesDidChange, object: self)
    }

    func toggleScaleBar() {
        guard canShowScaleBar else {
            flashStatus("No physical pixel size in this file — use Analyze › Set Scale / Calibration…")
            return
        }
        toggleScaleBarPreference()
        flashStatus(showScaleBar ? "Scale bar on" : "Scale bar off")
    }

    // MARK: Manual Physical Calibration Override ("Set Scale…")

    /// Effective Z spacing in µm, respecting any manual calibration override first.
    var effectivePhysicalSizeZUm: Double? {
        if hasManualCalibrationOverride {
            return manualCalibrationZUm ?? bundle?.stackDimensions?.spacingZUm
        }
        return bundle?.stackDimensions?.spacingZUm ?? bundle?.dipsInfo?.resolutionZUm
    }

    private func captureOriginalCalibration(from loaded: ChannelBundle) {
        originalPhysicalSizeXUm = loaded.physicalSizeXUm
        originalPhysicalSizeYUm = loaded.physicalSizeYUm
        originalPhysicalSizeZUm = loaded.stackDimensions?.spacingZUm ?? loaded.dipsInfo?.resolutionZUm
        manualCalibrationZUm = nil
        hasManualCalibrationOverride = false
    }

    private func resetHyperstackPlaybackDefaults(for loaded: ChannelBundle) {
        zProjectionRange = nil
        cineDirection = 1
        if let d = loaded.stackDimensions {
            if d.hasT {
                cineAxis = .time
            } else if d.hasZ {
                cineAxis = .z
            } else {
                cineAxis = .time
            }
        } else {
            cineAxis = .time
        }
    }

    func openCalibrationPopover() {
        guard bundle != nil else { return }
        if cleanView { setCleanView(false) }
        showCalibrationPopover = true
        showProvenancePopover = true
    }

    /// Non-destructively overrides the active bundle's physical XY (µm/px) and optional Z-step (µm) calibration
    /// and immediately recalculates all calibrated overlays, ROIs, masks, ruler profiles, and spot metrics.
    func setPhysicalCalibration(xyUm: Double?, zSpacingUm: Double?, recordUndo shouldRecordUndo: Bool = true) {
        setPhysicalCalibration(xUm: xyUm, yUm: xyUm, zSpacingUm: zSpacingUm, recordUndo: shouldRecordUndo)
    }

    /// Non-destructively overrides the active bundle's physical X/Y (µm/px) and optional Z-step (µm) calibration
    /// while preserving full-precision anisotropic pixel sizes when `xUm` and `yUm` differ.
    func setPhysicalCalibration(xUm: Double?, yUm: Double?, zSpacingUm: Double?, recordUndo shouldRecordUndo: Bool = true) {
        guard let cur = bundle else { return }
        if let x = xUm, !(x.isFinite && x > 0) {
            flashStatus("XY pixel size must be a positive number (µm/px)")
            return
        }
        if let y = yUm, !(y.isFinite && y > 0) {
            flashStatus("XY pixel size must be a positive number (µm/px)")
            return
        }
        if let z = zSpacingUm, !(z.isFinite && z > 0) {
            flashStatus("Z-step spacing must be a positive number (µm)")
            return
        }
        if shouldRecordUndo {
            recordUndo("Set Physical Calibration")
        }
        bundle = cur.withPhysicalCalibration(xUm: xUm, yUm: yUm, zSpacingUm: zSpacingUm)
        manualCalibrationZUm = zSpacingUm
        hasManualCalibrationOverride = true
        refreshAfterCalibrationChange()

        let xyText: String? = {
            guard let x = xUm else { return nil }
            let y = yUm ?? x
            if abs(y - x) > x * 0.001 {
                return String(format: "%.4g × %.4g µm/px", x, y)
            }
            return String(format: "%.4g µm/px", x)
        }()
        if let xy = xyText, let z = zSpacingUm {
            flashStatus(String(format: "Calibration set: %@ · Z %.4g µm", xy, z))
        } else if let xy = xyText {
            flashStatus("Calibration set: \(xy)")
        } else if let z = zSpacingUm {
            flashStatus(String(format: "Z calibration set: %.4g µm", z))
        } else {
            flashStatus("Calibration cleared (pixel units)")
        }
    }

    /// Restores the original file-metadata physical calibration captured when the active image opened.
    func resetPhysicalCalibration(recordUndo shouldRecordUndo: Bool = true) {
        guard let cur = bundle else { return }
        if shouldRecordUndo {
            recordUndo("Reset Physical Calibration")
        }
        bundle = cur.withPhysicalCalibration(
            xUm: originalPhysicalSizeXUm,
            yUm: originalPhysicalSizeYUm,
            zSpacingUm: originalPhysicalSizeZUm
        )
        manualCalibrationZUm = nil
        hasManualCalibrationOverride = false
        refreshAfterCalibrationChange()
        flashStatus("Calibration reset to metadata")
    }

    /// Computes physical XY calibration (`knownLengthUm / rulerPixelLength`) from the active canvas ruler line.
    func calibrateFromRuler(knownLengthUm: Double) {
        guard let r = ruler else {
            flashStatus("Draw a ruler line (R) over a known reference first")
            return
        }
        guard knownLengthUm.isFinite, knownLengthUm > 0 else {
            flashStatus("Known ruler length must be positive (µm)")
            return
        }
        let pxLen = hypot(Double(r.end.x - r.start.x), Double(r.end.y - r.start.y))
        guard pxLen > 0.5 else {
            flashStatus("Ruler line is too short to calibrate")
            return
        }
        let xyUm = knownLengthUm / pxLen
        setPhysicalCalibration(xyUm: xyUm, zSpacingUm: effectivePhysicalSizeZUm)
    }

    func restoreCalibrationFromUndo(
        xUm: Double?,
        yUm: Double?,
        zSpacingUm: Double?,
        manualZUm: Double?,
        hasOverride: Bool
    ) {
        guard let cur = bundle else { return }
        bundle = cur.withPhysicalCalibration(xUm: xUm, yUm: yUm, zSpacingUm: zSpacingUm)
        manualCalibrationZUm = manualZUm
        hasManualCalibrationOverride = hasOverride
        refreshAfterCalibrationChange()
    }

    func refreshAfterCalibrationChange() {
        profileCache = nil
        lastMaskStats = nil
        lastMaskStatsFingerprint = nil
        lastParticleSummary = nil
        lastParticlePopulationMeanIntensity = nil
        cachedInlineSpotPSFResults = []
        if !managedROIs.isEmpty || spotROIRect != nil {
            measureManagedROIs()
        }
        if showMaskManager && activeMaskLayer != nil {
            extractActiveMaskStats()
        }
        invalidateSpotCaches(clearSpatialIndices: false)
        if cachedCompartmentAnalysis != nil || openWorkbenchWindows.contains(.exportStudio) {
            refreshCompartmentAnalysis()
        }
        bumpDisplayRevision()
        requestRedraw()
    }

    func setScaleBarDefault(_ enabled: Bool) {
        showScaleBar = enabled
        UserDefaults.standard.set(enabled, forKey: Keys.scaleBar)
        NotificationCenter.default.post(name: .fieldglassPreferencesDidChange, object: self)
        requestRedraw()
    }

    func applyRecipeOverlays(showScaleBar newScaleBar: Bool, showMasks newMasks: Bool, showClipOverlay newClip: Bool) {
        showScaleBar = newScaleBar
        showMasks = newMasks
        showClipOverlay = newClip
    }

    func togglePixelGrid() {
        showPixelGrid.toggle()
        UserDefaults.standard.set(showPixelGrid, forKey: Keys.pixelGrid)
        NotificationCenter.default.post(name: .fieldglassPreferencesDidChange, object: self)
        requestRedraw()
    }

    func togglePeakPreservingMip() {
        peakPreservingMip.toggle()
        UserDefaults.standard.set(peakPreservingMip, forKey: Keys.peakMip)
        NotificationCenter.default.post(name: .fieldglassPreferencesDidChange, object: self)
        flashStatus(peakPreservingMip ? "Zoomed-out view: peak-preserving max downsampling" : "Zoomed-out view: mean downsampling")
        requestRedraw()
    }

    func toggleSplitGrid() {
        guard canSplitGrid else { return }
        splitGrid.toggle()
        if splitGrid {
            // Cancel only in-progress drawing (rulerAwaitingSecondClick, spotROIDragStart, roiDrawTool)
            // while preserving placed `ruler`, `spotROIRect`, and selected cell so toggling Split Grid never loses context.
            exitAllInteractiveModes()
            setCompare(.off)
        }
        cursor = nil
        hoveredCursorIsPartner = false
        hoveredPartnerImagePoint = nil
        hoveredGridTileIndex = nil
        if isFitMode { fit() } else { clampCenter() }
        requestRedraw()
    }

    func setSplitGridVisibleOnly(_ visibleOnly: Bool) {
        guard splitGridVisibleOnly != visibleOnly else { return }
        splitGridVisibleOnly = visibleOnly
        if isFitMode { fit() } else { clampCenter() }
        requestRedraw()
    }

    func toggleSplitGridVisibleOnly() {
        setSplitGridVisibleOnly(!splitGridVisibleOnly)
    }

    /// Exits Split Grid cleanly into the clicked/expanded tile (individual channel soloed, or Composite/Merged).
    func exitSplitGridToTile(_ tile: RenderTile) {
        guard splitGrid else { return }
        splitGrid = false
        hoveredGridTileIndex = nil
        switch tile.source {
        case .primary:
            if tile.channelIndex >= 0, let b = bundle, b.channels.indices.contains(tile.channelIndex) {
                if !isSoloed(tile.channelIndex) {
                    solo(tile.channelIndex)
                }
                flashStatus("Expanded \(tileLabel(for: tile))")
            } else {
                flashStatus("Composite view")
            }
        case .partner:
            if tile.channelIndex >= 0, partnerChannelStates.indices.contains(tile.channelIndex) {
                if !isPartnerChannelSoloed(tile.channelIndex) {
                    soloPartnerChannel(tile.channelIndex)
                }
            }
            if hasExternalPartnerChannels && activeCompare == .off {
                setCompare(.partnerOverlay)
            }
            flashStatus("Expanded \(tileLabel(for: tile))")
        case .mergedComposite:
            if hasExternalPartnerChannels && activeCompare == .off {
                setCompare(.partnerOverlay)
            }
            flashStatus("Merged composite view")
        }
        if isFitMode { fit() } else { clampCenter() }
        requestRedraw()
    }

    /// Handles double-click inside Split Grid: expands the tile when clicking inside image bounds,
    /// or returns `false` (falling back to Fit) when clicking letterboxing / empty grid cells or in 2-Up Compare.
    func handleSplitGridDoubleClick(atDevice p: CGPoint) -> Bool {
        guard splitGrid, !isSideBySideCompareActive, let b = bundle else { return false }
        let loc = localize(p)
        guard let tileIdx = loc.tile else { return false }
        let tiles = renderTiles
        guard tiles.indices.contains(tileIdx) else { return false }
        let ip = imagePoint(fromDevice: p)
        guard ip.x >= 0, ip.y >= 0, ip.x <= Double(b.width), ip.y <= Double(b.height) else {
            return false
        }
        exitSplitGridToTile(tiles[tileIdx])
        return true
    }

    /// Full biological label for a split-grid tile (e.g., "405 nm · DAPI", channel label, or "Composite").
    func tileLabel(_ channelIndex: Int) -> String {
        guard let b = bundle, b.channels.indices.contains(channelIndex) else { return "Composite" }
        let ch = b.channels[channelIndex]
        if !ch.label.isEmpty { return ch.label }
        if let nm = ch.wavelengthNm { return "\(nm) nm" }
        return "Ch \(channelIndex + 1)"
    }

    /// Modality-aware full biological label for a cross-modality split-grid tile.
    func tileLabel(for tile: RenderTile) -> String {
        let prefixPrimary = spatialBundle != nil ? "PRIMARY" : nil
        let prefixPartner = spatialBundle != nil ? "CONFOCAL" : "PARTNER"
        switch tile.source {
        case .primary:
            guard let b = bundle, b.channels.indices.contains(tile.channelIndex) else {
                if splitGridScope == .sideBySide && hasExternalPartnerChannels {
                    return "FIXED · \(compareLabels.current)"
                }
                return hasExternalPartnerChannels ? "Primary Composite" : "Composite"
            }
            let ch = b.channels[tile.channelIndex]
            let base = !ch.label.isEmpty ? ch.label : (ch.wavelengthNm.map { "\($0) nm" } ?? "Ch \(tile.channelIndex + 1)")
            if hasExternalPartnerChannels, let p = prefixPrimary { return "\(p) · \(base)" }
            return base
        case .partner:
            guard partnerChannelStates.indices.contains(tile.channelIndex) else {
                if splitGridScope == .sideBySide && hasExternalPartnerChannels {
                    return "MOVING · \(compareLabels.partner)"
                }
                return "\(prefixPartner) Composite"
            }
            return "\(prefixPartner) · \(partnerChannelStates[tile.channelIndex].label)"
        case .mergedComposite:
            return "MERGED (ALL)"
        }
    }

    func tileTint(for tile: RenderTile) -> ChannelTint? {
        switch tile.source {
        case .primary:
            guard let b = bundle, b.channels.indices.contains(tile.channelIndex) else { return nil }
            return b.channels[tile.channelIndex].display.tint
        case .partner:
            guard partnerChannelStates.indices.contains(tile.channelIndex) else { return nil }
            return partnerChannelStates[tile.channelIndex].tint
        case .mergedComposite:
            return nil
        }
    }

    func setSplitGridScope(_ scope: SplitGridScope) {
        guard splitGridScope != scope else { return }
        splitGridScope = scope
        if isFitMode { fit() } else { clampCenter() }
        requestRedraw()
    }

    /// Programmatically enables/disables Split Grid with an optional scope while optionally keeping
    /// landmark placement active (used by Side-by-Side registration compare mode).
    func setSplitGridActive(_ active: Bool, scope: SplitGridScope? = nil, preserveLandmarkMode: Bool = false) {
        if active {
            guard canSplitGrid else { return }
            if let scope { splitGridScope = scope }
            splitGrid = true
            exitAllInteractiveModes(keeping: preserveLandmarkMode ? "landmark" : nil)
            setCompare(.off)
        } else {
            guard splitGrid else { return }
            splitGrid = false
            if let scope { splitGridScope = scope }
        }
        cursor = nil
        hoveredCursorIsPartner = false
        hoveredPartnerImagePoint = nil
        hoveredGridTileIndex = nil
        if isFitMode { fit() } else { clampCenter() }
        requestRedraw()
    }

    // MARK: Centralized Interactive Mode Transitions & Cancellation

    /// Clears all transient ROI, crop-box, and ruler drag/resize interaction snapshots so aborted gestures
    /// or dataset switches can never resurrect stale geometry.
    func resetROIInteractionState() {
        let state = roiInteraction
        state.draggingROISnapshots.removeAll()
        state.resizingROIInitialSnapshot = nil
        state.isDraggingSpotROI = false
        state.resizingSpotROICorner = nil
        state.draggingSpotROIStartDevicePt = nil
        state.draggingSpotROIStartImagePt = nil
        state.draggingSpotROIInitialRect = nil
        state.draggingSpotROIDidMutate = false
        state.activeUndoActionName = nil
        draggingROIID = nil
        draggingROILastImagePt = nil
        draggingROIStartImagePt = nil
        draggingROIStartDevicePt = nil
        draggingROIInitialBounds = nil
        draggingROIInitialPoints = nil
        draggingROIInitialLineStart = nil
        draggingROIInitialLineEnd = nil
        draggingROIDidMutate = false
        resizingROICorner = nil
        resizingROIAnchorBounds = nil
        draggingRulerEndpoint = nil
        draggingRulerDidMutate = false
        draggingRulerInitialLine = nil
        rulerDownDevice = nil
        rulerDidDrag = false
        rulerPreGestureLine = nil
        rulerGestureUndoRecorded = false
    }

    /// Cleanly concludes any in-flight canvas drag/resize/draw gesture when the window resigns key
    /// or the app resigns active (where AppKit never delivers a matching `mouseUp`).
    /// Preserves already-completed ROIs while clearing transient drag/resize state.
    func endActiveCanvasInteractionsOnFocusLoss() {
        var didChange = false
        if draggingRulerEndpoint != nil {
            endDraggingRulerEndpoint()
            didChange = true
        }
        if roiInteraction.resizingSpotROICorner != nil {
            endResizingSpotROI()
            didChange = true
        }
        if roiInteraction.isDraggingSpotROI {
            endDraggingSpotROI()
            didChange = true
        }
        if resizingROICorner != nil {
            endResizingManagedROI()
            didChange = true
        }
        if draggingROIID != nil {
            endDraggingManagedROI()
            didChange = true
        }
        if activeROIDragStart != nil || activeROIDragCurrent != nil {
            activeROIDragStart = nil
            activeROIDragCurrent = nil
            didChange = true
        }
        if spotROIDragStart != nil {
            spotROIDragStart = nil
            if let r = spotROIRect, (Double(r.width) < Self.minROISizePx || Double(r.height) < Self.minROISizePx) {
                spotROIRect = nil
            }
            didChange = true
        }
        if rulerDownDevice != nil {
            let hadDrag = rulerDidDrag
            rulerDownDevice = nil
            rulerDidDrag = false
            if hadDrag {
                rulerAwaitingSecondClick = false
                rulerPreGestureLine = nil
                rulerGestureUndoRecorded = false
            } else if let r = ruler, hypot(r.end.x - r.start.x, r.end.y - r.start.y) < 1.0 {
                rulerAwaitingSecondClick = false
                ruler = rulerPreGestureLine
                rulerPreGestureLine = nil
                rulerGestureUndoRecorded = false
                profileCache = nil
            }
            didChange = true
        }
        if didChange {
            requestRedraw()
        }
    }

    /// Centralized mode cleanup so draw, ruler, crop, landmark, and blink modes NEVER collide or leave ghost pins.
    func exitAllInteractiveModes(keeping: String? = nil) {
        if keeping != "roi" {
            isCellCounterMode = false
            roiDrawTool = .none
            cancelActiveROIDraw()
        }
        if keeping != "ruler" {
            rulerMode = false
            draggingRulerEndpoint = nil
            draggingRulerDidMutate = false
            draggingRulerInitialLine = nil
            if rulerAwaitingSecondClick {
                rulerAwaitingSecondClick = false
                if let prev = rulerPreGestureLine {
                    ruler = prev
                    profileCache = nil
                } else if let r = ruler, hypot(r.end.x - r.start.x, r.end.y - r.start.y) < 1.0 {
                    clearRuler()
                }
            }
            rulerPreGestureLine = nil
            rulerGestureUndoRecorded = false
        }
        if keeping != "crop" {
            spotROIMode = false
            spotROIOpensInvestigatorOnRelease = false
            spotROIDragStart = nil
        }
        if keeping != "landmark" {
            isPlacingLandmark = false
            pendingFixedPoint = nil
        }
        if keeping != "blink" {
            showPartnerBlink = false
        }
        resetROIInteractionState()
        canvas?.resetAllDragStates()
    }

    /// Cancels ONLY active draw/placement modes without wiping Threshold, Cell selection, ROI selection,
    /// Compare mode, or Pixel Matrix (used when pressing Esc inside floating utility windows).
    @discardableResult
    func cancelActiveDrawToolOnly() -> Bool {
        if isPlacingLandmark || pendingFixedPoint != nil {
            if pendingFixedPoint != nil {
                pendingFixedPoint = nil
            } else {
                isPlacingLandmark = false
            }
            requestRedraw()
            return true
        }
        if !activePolygonPoints.isEmpty || !activeMultiPoints.isEmpty {
            cancelActiveROIDraw()
            requestRedraw()
            return true
        }
        if isCellCounterMode {
            isCellCounterMode = false
            cancelActiveROIDraw()
            roiDrawTool = .none
            requestRedraw()
            return true
        }
        if roiDrawTool != .none {
            cancelActiveROIDraw()
            roiDrawTool = .none
            requestRedraw()
            return true
        }
        if rulerAwaitingSecondClick {
            rulerAwaitingSecondClick = false
            if let prev = rulerPreGestureLine {
                ruler = prev
                rulerPreGestureLine = nil
                rulerGestureUndoRecorded = false
                profileCache = nil
            } else if let r = ruler, hypot(r.end.x - r.start.x, r.end.y - r.start.y) < 1.0 {
                clearRuler()
            }
            requestRedraw()
            return true
        }
        if rulerMode {
            rulerMode = false
            requestRedraw()
            return true
        }
        if spotROIMode {
            spotROIMode = false
            spotROIOpensInvestigatorOnRelease = false
            if spotROIDragStart != nil {
                spotROIDragStart = nil
                spotROIRect = nil
                popLastUndoIfMatching("Draw Crop Box")
            }
            requestRedraw()
            return true
        }
        return false
    }

    // MARK: Ruler & line profile (supports click-drag, click-two-points, draggable endpoints, Shift 45° snap, line width & 2D strip)

    func toggleRulerMode() {
        guard bundle != nil else { return }
        if splitGrid {
            flashStatus("Ruler is unavailable in Split Grid — press G to leave the grid")
            return
        }
        if rulerMode || ruler != nil {
            rulerMode = false
            clearRuler(recordUndoHistory: ruler != nil)
            flashStatus("Ruler off")
            return
        }
        exitAllInteractiveModes(keeping: "ruler")
        rulerMode = true
        clearSpotROI(recordUndoHistory: true)
        if compareMode != .off { setCompare(.off) }
        flashStatus("Ruler: drag or click 2 points · Shift snaps 45° · ⌥/Space-drag pans · Esc clears")
    }

    func setRuler(_ newRuler: RulerLine?) {
        guard newRuler != ruler else { return }
        recordUndo(newRuler == nil ? "Clear Ruler" : "Set Ruler")
        ruler = newRuler
        rulerAwaitingSecondClick = false
        profileHoverIndex = nil
        profileCache = nil
        requestRedraw()
    }

    func clearRuler(recordUndoHistory: Bool = false) {
        if recordUndoHistory, ruler != nil {
            recordUndo("Clear Ruler")
        }
        ruler = nil
        rulerAwaitingSecondClick = false
        draggingRulerEndpoint = nil
        draggingRulerDidMutate = false
        draggingRulerInitialLine = nil
        rulerDownDevice = nil
        rulerDidDrag = false
        rulerPreGestureLine = nil
        rulerGestureUndoRecorded = false
        profileHoverIndex = nil
        profileCache = nil
    }

    /// Clamps to the image and snaps to the pixel centre.
    private func rulerPoint(_ device: CGPoint) -> CGPoint? {
        guard let b = bundle else { return nil }
        let ip = imagePoint(fromDevice: device)
        let x = min(max(ip.x.rounded(.down), 0), Double(b.width - 1)) + 0.5
        let y = min(max(ip.y.rounded(.down), 0), Double(b.height - 1)) + 0.5
        return CGPoint(x: x, y: y)
    }

    /// Snaps `pt` relative to `anchor` to the nearest 45° angle (0°/45°/90°/…) when Shift is held.
    private func snappedRulerPoint(_ pt: CGPoint, relativeTo anchor: CGPoint) -> CGPoint {
        guard let b = bundle else { return pt }
        let dx = Double(pt.x - anchor.x)
        let dy = Double(pt.y - anchor.y)
        let len = hypot(dx, dy)
        guard len >= 1.0 else { return pt }
        let step = Double.pi / 4.0
        let angle = (atan2(dy, dx) / step).rounded() * step
        let sx = min(max((Double(anchor.x) + cos(angle) * len).rounded(.down), 0), Double(b.width - 1)) + 0.5
        let sy = min(max((Double(anchor.y) + sin(angle) * len).rounded(.down), 0), Double(b.height - 1)) + 0.5
        return CGPoint(x: sx, y: sy)
    }

    /// Hit-tests the start (`0`) or end (`1`) endpoint of the active ruler within 10 pt.
    func hitTestRulerEndpoint(atDevice device: CGPoint) -> Int? {
        guard let r = ruler, !rulerAwaitingSecondClick, !splitGrid,
              hypot(r.end.x - r.start.x, r.end.y - r.start.y) >= 1.0 else { return nil }
        let s = max(backingScale, 0.5)
        let clickPt = CGPoint(x: device.x / s, y: device.y / s)
        let p0 = viewPoint(fromImage: r.start, tile: 0)
        let p1 = viewPoint(fromImage: r.end, tile: 0)
        let d0 = hypot(clickPt.x - p0.x, clickPt.y - p0.y)
        let d1 = hypot(clickPt.x - p1.x, clickPt.y - p1.y)
        if d0 <= 10.0 && d0 <= d1 { return 0 }
        if d1 <= 10.0 { return 1 }
        return nil
    }

    func beginDraggingRulerEndpoint(_ endpoint: Int) {
        draggingRulerEndpoint = endpoint
        draggingRulerDidMutate = false
        draggingRulerInitialLine = ruler
    }

    func dragRulerEndpoint(toDevice p: CGPoint, snapAngle: Bool = false) {
        guard let ep = draggingRulerEndpoint, var r = ruler, let rawPt = rulerPoint(p) else { return }
        if !draggingRulerDidMutate {
            recordUndo("Adjust Ruler")
            draggingRulerDidMutate = true
        }
        let anchor = (ep == 0) ? r.end : r.start
        let ip = snapAngle ? snappedRulerPoint(rawPt, relativeTo: anchor) : rawPt
        if ep == 0 {
            if r.start != ip { r.start = ip; ruler = r; profileCache = nil }
        } else {
            if r.end != ip { r.end = ip; ruler = r; profileCache = nil }
        }
        requestRedraw()
    }

    func endDraggingRulerEndpoint() {
        draggingRulerEndpoint = nil
        draggingRulerDidMutate = false
        draggingRulerInitialLine = nil
    }

    private func recordPendingRulerUndoIfNeeded() {
        guard !rulerGestureUndoRecorded else { return }
        let current = ruler
        ruler = rulerPreGestureLine
        recordUndo("Set Ruler")
        ruler = current
        rulerGestureUndoRecorded = true
    }

    /// Mouse down in ruler mode: either commits point 2 (click-two-points) or starts a new line.
    func rulerPressDown(device p: CGPoint, snapAngle: Bool = false) {
        guard rulerMode, let rawPt = rulerPoint(p) else { return }
        if rulerAwaitingSecondClick, let start = ruler?.start {
            rulerAwaitingSecondClick = false
            rulerDownDevice = nil
            rulerDidDrag = false
            let ip = snapAngle ? snappedRulerPoint(rawPt, relativeTo: start) : rawPt
            let dist = hypot(ip.x - start.x, ip.y - start.y)
            if dist < 1.0 {
                if rulerPreGestureLine != nil {
                    recordPendingRulerUndoIfNeeded()
                }
                clearRuler()
            } else {
                recordPendingRulerUndoIfNeeded()
                ruler = RulerLine(start: start, end: ip)
                rulerPreGestureLine = nil
                rulerGestureUndoRecorded = false
                profileHoverIndex = nil
            }
            return
        }
        rulerPreGestureLine = ruler
        rulerGestureUndoRecorded = false
        rulerDownDevice = p
        rulerDidDrag = false
        ruler = RulerLine(start: rawPt, end: rawPt)
        profileHoverIndex = nil
    }

    func rulerBegin(device p: CGPoint) {
        rulerPressDown(device: p)
    }

    func rulerDrag(device p: CGPoint, snapAngle: Bool = false) {
        guard rulerMode, let r = ruler, let rawPt = rulerPoint(p) else { return }
        let deadzone = CGFloat(4.0 * max(backingScale, 1.0))
        if let down = rulerDownDevice, hypot(p.x - down.x, p.y - down.y) >= deadzone {
            if !rulerDidDrag {
                recordPendingRulerUndoIfNeeded()
            }
            rulerDidDrag = true
        }
        guard rulerDidDrag else { return }
        let ip = snapAngle ? snappedRulerPoint(rawPt, relativeTo: r.start) : rawPt
        if ruler?.end != ip { ruler?.end = ip }
    }

    /// Mouse move while awaiting second click: live rubber-band preview of the ruler line.
    func rulerHoverMove(device p: CGPoint, snapAngle: Bool = false) {
        guard rulerMode, rulerAwaitingSecondClick, let r = ruler, let rawPt = rulerPoint(p) else { return }
        let ip = snapAngle ? snappedRulerPoint(rawPt, relativeTo: r.start) : rawPt
        if ruler?.end != ip { ruler?.end = ip }
    }

    /// Mouse up in ruler mode: if dragged → finish line; if clicked → wait for point 2 (never leaves a 0-px dot!).
    func rulerReleaseUp(device p: CGPoint, snapAngle: Bool = false) {
        guard rulerMode, let r = ruler else { return }
        defer { rulerDownDevice = nil }
        if rulerDidDrag {
            rulerDidDrag = false
            rulerAwaitingSecondClick = false
            if let rawPt = rulerPoint(p) {
                ruler?.end = snapAngle ? snappedRulerPoint(rawPt, relativeTo: r.start) : rawPt
            }
            if let final = ruler, hypot(final.end.x - final.start.x, final.end.y - final.start.y) < 1.0 {
                if undoStack.last?.ruler == nil {
                    popLastUndoIfMatching("Set Ruler")
                }
                clearRuler()
            } else {
                rulerPreGestureLine = nil
                rulerGestureUndoRecorded = false
            }
        } else if rulerDownDevice != nil {
            // Single click without drag → enter click-second-point placement!
            if hypot(r.end.x - r.start.x, r.end.y - r.start.y) < 1.0 {
                rulerAwaitingSecondClick = true
                flashStatus("Ruler: click second point (Esc cancels)")
            }
        }
    }

    /// Esc clears active tools/overlays cleanly in priority order. Returns true when it consumed the key.
    @discardableResult
    func escapeAction() -> Bool {
        if showCommandPalette {
            showCommandPalette = false
            return true
        }
        if draggingRulerEndpoint != nil {
            if let orig = draggingRulerInitialLine {
                ruler = orig
                profileCache = nil
            }
            if draggingRulerDidMutate {
                popLastUndoIfMatching("Adjust Ruler")
            }
            draggingRulerEndpoint = nil
            draggingRulerDidMutate = false
            draggingRulerInitialLine = nil
            canvas?.resetAllDragStates()
            requestRedraw()
            return true
        }
        if rulerDownDevice != nil {
            if rulerGestureUndoRecorded {
                popLastUndoIfMatching("Set Ruler")
            }
            ruler = rulerPreGestureLine
            rulerDownDevice = nil
            rulerDidDrag = false
            rulerAwaitingSecondClick = false
            rulerPreGestureLine = nil
            rulerGestureUndoRecorded = false
            profileCache = nil
            canvas?.resetAllDragStates()
            requestRedraw()
            return true
        }
        if cancelActiveROIMoveOrResize() {
            return true
        }
        if showProvenancePopover || showPopulationPopover {
            showProvenancePopover = false
            showPopulationPopover = false
            return true
        }
        if isPlacingLandmark || pendingFixedPoint != nil {
            cancelLandmarkPlacement()
            return true
        }
        if isCellCounterMode {
            isCellCounterMode = false
            cancelActiveROIDraw()
            roiDrawTool = .none
            flashStatus("Cell Counter exited")
            requestRedraw()
            return true
        }
        if !activePolygonPoints.isEmpty || !activeMultiPoints.isEmpty {
            cancelActiveROIDraw()
            requestRedraw()
            return true
        }
        if roiDrawTool != .none {
            cancelActiveROIDraw()
            roiDrawTool = .none
            requestRedraw()
            return true
        }
        if rulerAwaitingSecondClick {
            rulerAwaitingSecondClick = false
            if let prev = rulerPreGestureLine {
                ruler = prev
                rulerPreGestureLine = nil
                rulerGestureUndoRecorded = false
                profileCache = nil
                requestRedraw()
            } else {
                clearRuler()
            }
            return true
        }
        if ruler != nil {
            clearRuler(recordUndoHistory: true)
            return true
        }
        if rulerMode {
            rulerMode = false
            return true
        }
        if spotROIMode {
            spotROIMode = false
            spotROIOpensInvestigatorOnRelease = false
            if spotROIDragStart != nil {
                spotROIDragStart = nil
                spotROIRect = nil
                popLastUndoIfMatching("Draw Crop Box")
            }
            requestRedraw()
            return true
        }
        if spotROIRect != nil {
            clearSpotROI(recordUndoHistory: true)
            return true
        }
        if selectedROIID != nil || !selectedROIIDs.isEmpty {
            selectedROIID = nil
            selectedROIIDs.removeAll()
            requestRedraw()
            return true
        }
        if showPartnerBlink {
            showPartnerBlink = false
            requestRedraw()
            return true
        }
        if compareMode != .off {
            setCompare(.off)
            return true
        }
        if selectedSpotID != nil {
            selectedSpotID = nil
            selectedSpotRunID = nil
            return true
        }
        if selectedCellID != nil || selectedCellID32 != nil || selectedSpatialCellForensics != nil {
            clearSpatialCellSelection()
            return true
        }
        if activeSignalProfileFilter != nil {
            setSignalProfileFilter(nil)
            return true
        }
        if thresholdEnabled {
            thresholdEnabled = false
            bumpDisplayRevision()
            requestRedraw()
            return true
        }
        if showPixelMatrix {
            showPixelMatrix = false
            pinnedPixelMatrixCoord = nil
            return true
        }
        if cleanView {
            setCleanView(false)
            return true
        }
        return false
    }

    /// (pixel length, calibrated µm length, angle in degrees counter-clockwise from +x).
    var rulerMeasurement: (px: Double, um: Double?, angle: Double)? {
        guard let r = ruler, let b = bundle else { return nil }
        let dx = Double(r.end.x - r.start.x)
        let dy = Double(r.end.y - r.start.y)
        let px = (dx * dx + dy * dy).squareRoot()
        guard px >= 0.5 else { return nil }
        var um: Double?
        if b.hasValidCalibration, let sx = b.physicalSizeXUm, let sy = b.effectivePhysicalSizeYUm, sy.isFinite, sy > 0 {
            um = ((dx * sx) * (dx * sx) + (dy * sy) * (dy * sy)).squareRoot()
        }
        let angle = px > 0 ? atan2(-dy, dx) * 180 / .pi : 0
        return (px, um, angle)
    }

    /// Raw uint16 samples along the ruler at uniform Euclidean 1-px intervals (+ perpendicular width band for 1D averaging & 2D strip).
    var lineProfile: LineProfile? {
        guard let r = ruler, let b = bundle, !b.isLabelMask else { return nil }
        let dx = Double(r.end.x - r.start.x)
        let dy = Double(r.end.y - r.start.y)
        let len = hypot(dx, dy)
        guard len >= 1.0 else { return nil }
        let lw = max(1, min(51, rulerLineWidthPx))
        if let c = profileCache, c.ruler == r, c.generation == textureGeneration, c.raw == showRaw, c.widthPx == lw {
            return c.profile
        }
        let steps = max(2, Int(len.rounded()) + 1)
        let nx = -dy / len
        let ny = dx / len
        let halfW = Double(lw - 1) * 0.5

        var sampleCenters: [(x: Double, y: Double)] = []
        var points: [PixelCoord] = []
        sampleCenters.reserveCapacity(steps)
        points.reserveCapacity(steps)
        for i in 0..<steps {
            let t = Double(i) / Double(steps - 1)
            let cx = Double(r.start.x) + dx * t
            let cy = Double(r.start.y) + dy * t
            sampleCenters.append((cx, cy))
            points.append(PixelCoord(x: Int(cx.rounded(.down)), y: Int(cy.rounded(.down))))
        }

        var values: [[UInt16]] = []
        var strips: [[UInt16]] = []
        values.reserveCapacity(b.channels.count)
        strips.reserveCapacity(b.channels.count)

        for ch in b.channels {
            let plane = (showRaw ? ch.rawPlane : nil) ?? ch.plane
            if lw == 1 {
                let row = points.map { plane.sample(x: $0.x, y: $0.y) ?? 0 }
                values.append(row)
                strips.append(row)
            } else {
                var avg = [UInt16](repeating: 0, count: steps)
                var strip = [UInt16](repeating: 0, count: lw * steps)
                for i in 0..<steps {
                    let (cx, cy) = sampleCenters[i]
                    var sum = 0
                    var valid = 0
                    for row in 0..<lw {
                        let off = Double(row) - halfW
                        let sx = Int((cx + nx * off).rounded(.down))
                        let sy = Int((cy + ny * off).rounded(.down))
                        let v = plane.sample(x: sx, y: sy) ?? 0
                        strip[row * steps + i] = v
                        if sx >= 0 && sx < plane.width && sy >= 0 && sy < plane.height {
                            sum += Int(v)
                            valid += 1
                        }
                    }
                    avg[i] = UInt16(clamping: valid > 0 ? sum / valid : 0)
                }
                values.append(avg)
                strips.append(strip)
            }
        }
        var lengthUm: Double?
        if b.hasValidCalibration, let sx = b.physicalSizeXUm, let sy = b.effectivePhysicalSizeYUm, sy.isFinite, sy > 0 {
            lengthUm = hypot(dx * sx, dy * sy)
        }
        let profile = LineProfile(
            points: points,
            widthPx: lw,
            lengthPx: len,
            lengthUm: lengthUm,
            values: values,
            stripValues: strips
        )
        profileCache = (r, textureGeneration, showRaw, lw, profile)
        return profile
    }

    static func bresenham(from a: PixelCoord, to b: PixelCoord) -> [PixelCoord] {
        var x0 = a.x, y0 = a.y
        let dx = abs(b.x - a.x), dy = -abs(b.y - a.y)
        let sx = a.x < b.x ? 1 : -1, sy = a.y < b.y ? 1 : -1
        var err = dx + dy
        var out: [PixelCoord] = []
        out.reserveCapacity(max(dx, -dy) + 1)
        while true {
            out.append(PixelCoord(x: x0, y: y0))
            if x0 == b.x && y0 == b.y { break }
            let e2 = 2 * err
            if e2 >= dy { err += dy; x0 += sx }
            if e2 <= dx { err += dx; y0 += sy }
        }
        return out
    }

    func copyProfileCSV() {
        guard let p = lineProfile, let b = bundle else { return }
        let hasCal = p.lengthUm != nil
        let channelHeaders = b.channels.map { "\"\($0.label.replacingOccurrences(of: "\"", with: "\"\""))\"" }.joined(separator: ",")
        let baseHeader = hasCal ? "index,distance_px,distance_um,x,y" : "index,distance_px,x,y"
        var lines = [baseHeader + (channelHeaders.isEmpty ? "" : "," + channelHeaders)]
        lines.reserveCapacity(p.points.count + 1)
        for (i, pt) in p.points.enumerated() {
            let dPx = String(format: "%.3f", p.distancePx(at: i))
            let vals = p.values.map { String($0[i]) }.joined(separator: ",")
            if let dUmVal = p.distanceUm(at: i) {
                let dUm = String(format: "%.4f", dUmVal)
                lines.append("\(i),\(dPx),\(dUm),\(pt.x),\(pt.y)" + (vals.isEmpty ? "" : "," + vals))
            } else {
                lines.append("\(i),\(dPx),\(pt.x),\(pt.y)" + (vals.isEmpty ? "" : "," + vals))
            }
        }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(lines.joined(separator: "\n") + "\n", forType: .string)
        flashStatus("Copied \(p.points.count)-point line profile as CSV")
    }

    // MARK: Per-channel display edits

    func syncLockedRecipeIfNeeded() {
        guard let existing = lockedRecipe, let captured = currentDisplayRecipe() else { return }
        lockedRecipe = existing.merging(with: captured)
    }

    private func mutateChannel(_ i: Int, _ body: (inout ChannelDisplaySettings, LoadedChannel) -> Void) {
        guard var b = bundle, b.channels.indices.contains(i) else { return }
        pendingPostWave1Recipe = nil
        body(&b.channels[i].display, b.channels[i])
        bundle = b
        syncLockedRecipeIfNeeded()
        bumpDisplayRevision()
        requestRedraw()
    }

    /// Safely clamps a uint16 `(black, white)` contrast window so `black <= 65534` and `white > black` (never wraps `65535 &+ 1 -> 0`).
    nonisolated static func safeWindow(_ black: UInt16, _ white: UInt16) -> (black: UInt16, white: UInt16) {
        let lo = min(black, 65534)
        return (lo, max(white, lo + 1))
    }

    func setWindow(_ index: Int, black: UInt16, white: UInt16, recordUndo shouldRecordUndo: Bool = true) {
        guard let b = bundle, b.channels.indices.contains(index) else { return }
        let (lo, hi) = Self.safeWindow(black, white)
        let cur = b.channels[index].display
        if shouldRecordUndo, lo != cur.blackPoint || hi != cur.whitePoint {
            let recentExplicitSet = lastCoalescedUndo.map {
                $0.actionName == "Set Ch \(index + 1) Window" && Date().timeIntervalSince($0.timestamp) < 0.1
            } ?? false
            if !recentExplicitSet {
                recordCoalescedUndo("Adjust Ch \(index + 1) Window", window: 0.6)
            }
        }
        smartAutoChannels.remove(index)
        preSmartDisplay.removeValue(forKey: index)
        preFullDisplay.removeValue(forKey: index)
        mutateChannel(index) { d, _ in
            d.blackPoint = lo
            d.whitePoint = hi
        }
    }

    func setGamma(_ i: Int, _ gamma: Float) {
        guard let b = bundle, b.channels.indices.contains(i) else { return }
        let clamped = min(max(gamma, 0.25), 3.0)
        let cur = b.channels[i].display
        if abs(clamped - cur.gamma) > 0.0005 {
            let recentExplicitReset = lastCoalescedUndo.map {
                $0.actionName == "Reset Ch \(i + 1) Gamma" && Date().timeIntervalSince($0.timestamp) < 0.1
            } ?? false
            if !recentExplicitReset {
                recordCoalescedUndo("Adjust Ch \(i + 1) Gamma", window: 0.6)
            }
        }
        smartAutoChannels.remove(i)
        preSmartDisplay.removeValue(forKey: i)
        preFullDisplay.removeValue(forKey: i)
        mutateChannel(i) { d, _ in d.gamma = clamped }
    }

    func setTint(_ i: Int, _ tint: ChannelTint) {
        recordUndo("Change Ch \(i + 1) Tint")
        mutateChannel(i) { d, _ in
            d.tint = tint
            d.lut = .tint
            d.customLUTName = nil
            d.customLUTPath = nil
        }
    }

    /// Derived: 1 when every loaded channel is currently using Smart Brightness, else 0.
    var smartAutoLevelAll: Int {
        guard let b = bundle, !b.channels.isEmpty else { return 0 }
        return b.channels.indices.allSatisfy { smartAutoChannels.contains($0) } ? 1 : 0
    }

    func smartAutoLevel(channel index: Int) -> Int {
        smartAutoChannels.contains(index) ? 1 : 0
    }

    /// Truthful preset highlight check for a channel card (`1–99%`, `Log`, `Full`).
    func isPresetActive(_ preset: WindowPreset, channel i: Int) -> Bool {
        guard let b = bundle, b.channels.indices.contains(i), !smartAutoChannels.contains(i) else { return false }
        let d = b.channels[i].display
        switch preset {
        case .log:
            return abs(d.gamma - WindowPreset.logGamma) < 0.005
        case .p1to99:
            let w = Self.window(.p1to99, stats: b.channels[i].stats)
            return d.blackPoint == w.black && d.whitePoint == w.white && abs(d.gamma - 1.0) < 0.005
        case .p01to999:
            let w = Self.window(.p01to999, stats: b.channels[i].stats)
            return d.blackPoint == w.black && d.whitePoint == w.white && abs(d.gamma - 1.0) < 0.005
        case .full:
            let w = Self.window(.full, stats: b.channels[i].stats)
            return d.blackPoint == w.black && d.whitePoint == w.white && abs(d.gamma - 1.0) < 0.005
        }
    }

    /// Clean ON ↔ OFF toggle for per-channel Smart Brightness:
    /// - When OFF: saves current `(B, W, γ)`, applies background-suppressed foreground-preserving Smart window.
    /// - When ON: turns Smart OFF and restores the exact prior `(B, W, γ)` (or `1–99%` if none saved).
    func smartBrightness(channel i: Int) {
        guard var b = bundle, b.channels.indices.contains(i) else { return }
        let ch = b.channels[i]
        recordUndo("Smart Brightness Ch \(i + 1)")
        if smartAutoChannels.contains(i) {
            smartAutoChannels.remove(i)
            if let prev = preSmartDisplay.removeValue(forKey: i) {
                let sw = Self.safeWindow(prev.black, prev.white)
                b.channels[i].display.blackPoint = sw.black
                b.channels[i].display.whitePoint = sw.white
                b.channels[i].display.gamma = prev.gamma
            } else {
                let rawW = HistogramMath.defaultWindow(for: ch.stats)
                let sw = Self.safeWindow(rawW.black, rawW.white)
                b.channels[i].display.blackPoint = sw.black
                b.channels[i].display.whitePoint = sw.white
                b.channels[i].display.gamma = 1.0
            }
            bundle = b
            syncLockedRecipeIfNeeded()
            bumpDisplayRevision()
            requestRedraw()
            flashStatus("\(ch.label) · Smart off")
            return
        }
        preSmartDisplay[i] = (ch.display.blackPoint, ch.display.whitePoint, ch.display.gamma)
        let plane = (showRaw ? ch.rawPlane : nil) ?? ch.plane
        let stats = showRaw && ch.rawPlane != nil ? HistogramMath.computeStats(pixels: plane.pixels) : ch.stats
        let w = HistogramMath.smartFluorescenceWindow(pixels: plane.pixels, stats: stats)
        let sw = Self.safeWindow(w.black, w.white)
        b.channels[i].display.blackPoint = sw.black
        b.channels[i].display.whitePoint = sw.white
        b.channels[i].display.gamma = w.gamma
        smartAutoChannels.insert(i)
        bundle = b
        syncLockedRecipeIfNeeded()
        bumpDisplayRevision()
        requestRedraw()
        flashStatus("\(ch.label) · Smart (\(Fmt.grouped(sw.black))–\(Fmt.grouped(sw.white)) · γ \(String(format: "%.2f", w.gamma)))")
    }

    /// Clean ON ↔ OFF toggle for global Smart Brightness (`⇧A`):
    /// activates Smart across all channels, or turns Smart OFF across all channels when already active.
    func smartBrightnessAll() {
        guard var b = bundle, !b.isLabelMask else { return }
        if b.isStandardRGB {
            flashStatus("RGB photo kept linear — use a channel's Smart button to stretch it explicitly")
            return
        }
        recordUndo("Smart Brightness All")
        if smartAutoLevelAll > 0 {
            for i in b.channels.indices {
                smartAutoChannels.remove(i)
                if let prev = preSmartDisplay.removeValue(forKey: i) {
                    let sw = Self.safeWindow(prev.black, prev.white)
                    b.channels[i].display.blackPoint = sw.black
                    b.channels[i].display.whitePoint = sw.white
                    b.channels[i].display.gamma = prev.gamma
                } else {
                    let rawW = HistogramMath.defaultWindow(for: b.channels[i].stats)
                    let sw = Self.safeWindow(rawW.black, rawW.white)
                    b.channels[i].display.blackPoint = sw.black
                    b.channels[i].display.whitePoint = sw.white
                    b.channels[i].display.gamma = 1.0
                }
            }
            bundle = b
            syncLockedRecipeIfNeeded()
            bumpDisplayRevision()
            requestRedraw()
            flashStatus("Smart Brightness off")
            return
        }
        for i in b.channels.indices {
            let ch = b.channels[i]
            if !smartAutoChannels.contains(i) {
                preSmartDisplay[i] = (ch.display.blackPoint, ch.display.whitePoint, ch.display.gamma)
            }
            let plane = (showRaw ? ch.rawPlane : nil) ?? ch.plane
            let stats = showRaw && ch.rawPlane != nil ? HistogramMath.computeStats(pixels: plane.pixels) : ch.stats
            let w = HistogramMath.smartFluorescenceWindow(pixels: plane.pixels, stats: stats)
            let sw = Self.safeWindow(w.black, w.white)
            b.channels[i].display.blackPoint = sw.black
            b.channels[i].display.whitePoint = sw.white
            b.channels[i].display.gamma = w.gamma
            smartAutoChannels.insert(i)
        }
        bundle = b
        syncLockedRecipeIfNeeded()
        bumpDisplayRevision()
        requestRedraw()
        flashStatus("Smart Brightness on · background suppressed, foreground peaks preserved")
    }

    /// True when every loaded channel currently matches its 1–99% auto window (γ 1.0, not Smart).
    var isAutoWindowAll: Bool {
        guard let b = bundle, !b.channels.isEmpty, !b.isLabelMask, !b.isStandardRGB else { return false }
        return b.channels.indices.allSatisfy { isPresetActive(.p1to99, channel: $0) }
    }

    /// True when every loaded channel currently matches its Full data-range window (γ 1.0, not Smart).
    var isFullWindowAll: Bool {
        guard let b = bundle, !b.channels.isEmpty, !b.isLabelMask, !b.isStandardRGB else { return false }
        return b.channels.indices.allSatisfy { isPresetActive(.full, channel: $0) }
    }

    /// Clean ON ↔ OFF toggle for Full Range across all channels (`⇧F`).
    func toggleFullWindowAll() {
        guard var b = bundle, !b.isLabelMask else { return }
        if b.isStandardRGB {
            resetLinearAll()
            return
        }
        recordUndo("Full Range All")
        smartAutoChannels.removeAll()
        preSmartDisplay.removeAll()
        if isFullWindowAll {
            for i in b.channels.indices {
                if let prev = preFullDisplay.removeValue(forKey: i) {
                    let sw = Self.safeWindow(prev.black, prev.white)
                    b.channels[i].display.blackPoint = sw.black
                    b.channels[i].display.whitePoint = sw.white
                    b.channels[i].display.gamma = prev.gamma
                } else {
                    let rawW = HistogramMath.defaultWindow(for: b.channels[i].stats)
                    let sw = Self.safeWindow(rawW.black, rawW.white)
                    b.channels[i].display.blackPoint = sw.black
                    b.channels[i].display.whitePoint = sw.white
                    b.channels[i].display.gamma = 1.0
                }
            }
            bundle = b
            syncLockedRecipeIfNeeded()
            bumpDisplayRevision()
            requestRedraw()
            flashStatus("Full range off")
            return
        }
        for i in b.channels.indices {
            let d = b.channels[i].display
            preFullDisplay[i] = (d.blackPoint, d.whitePoint, d.gamma)
            let rawW = HistogramMath.fullRangeWindow(for: b.channels[i].stats)
            let sw = Self.safeWindow(rawW.black, rawW.white)
            b.channels[i].display.blackPoint = sw.black
            b.channels[i].display.whitePoint = sw.white
            b.channels[i].display.gamma = 1.0
        }
        bundle = b
        syncLockedRecipeIfNeeded()
        bumpDisplayRevision()
        requestRedraw()
        flashStatus("Full range applied to all channels")
    }

    /// Clean 1-click display reset: restores all channels visible, 1–99% (or linear RGB), γ 1.0, Tint LUT,
    /// Enhance preview off, and Clip off — while keeping `showRaw` (the underlying Raw vs. Processed data plane) unchanged.
    func resetDisplayAll() {
        guard var b = bundle, !b.isLabelMask else { return }
        recordUndo("Reset Display")
        smartAutoChannels.removeAll()
        preSmartDisplay.removeAll()
        preFullDisplay.removeAll()
        preSoloVisibility = nil
        showClipOverlay = false
        if enhanceConfig.isActive || !enhancedPlanesByChannel.isEmpty || enhanceBeforeAfterHold {
            enhanceTask?.cancel()
            enhanceTask = nil
            enhanceRequestToken &+= 1
            isComputingEnhancePreview = false
            enhanceConfig = .off
            enhanceBeforeAfterHold = false
            enhancedPlanesByChannel = [:]
            enhanceTextureGeneration &+= 1
        }
        for i in b.channels.indices {
            b.channels[i].display.isVisible = true
            b.channels[i].display.gamma = 1.0
            b.channels[i].display.lut = .tint
            b.channels[i].display.customLUTName = nil
            b.channels[i].display.customLUTPath = nil
            if b.isStandardRGB {
                b.channels[i].display.blackPoint = 0
                b.channels[i].display.whitePoint = 65535
            } else {
                let rawW = HistogramMath.defaultWindow(for: b.channels[i].stats)
                let sw = Self.safeWindow(rawW.black, rawW.white)
                b.channels[i].display.blackPoint = sw.black
                b.channels[i].display.whitePoint = sw.white
            }
        }
        bundle = b
        syncLockedRecipeIfNeeded()
        invalidateSpotCaches(clearSpatialIndices: false, invalidateCompartmentAnalysis: spotSyncWithImageChannels)
        bumpDisplayRevision()
        requestRedraw()
        flashStatus("Display reset to clean defaults")
    }

    func autoWindowAll() {
        guard var b = bundle, !b.isLabelMask else { return }
        if b.isStandardRGB {
            flashStatus("RGB photo kept linear — use a channel's 1–99% to stretch it explicitly")
            return
        }
        recordUndo("Auto 1–99% All")
        smartAutoChannels.removeAll()
        preSmartDisplay.removeAll()
        preFullDisplay.removeAll()
        for i in b.channels.indices {
            let rawW = HistogramMath.defaultWindow(for: b.channels[i].stats)
            let sw = Self.safeWindow(rawW.black, rawW.white)
            b.channels[i].display.blackPoint = sw.black
            b.channels[i].display.whitePoint = sw.white
            b.channels[i].display.gamma = 1.0
        }
        bundle = b
        syncLockedRecipeIfNeeded()
        bumpDisplayRevision()
        flashStatus("Auto 1–99% applied to all channels")
        requestRedraw()
    }

    func toggleVisibility(_ i: Int) {
        guard let b = bundle, !b.isLabelMask, b.channels.indices.contains(i) else { return }
        let targetID = b.channels[i].id
        let effectiveSelectedID = selectedChannelID ?? b.channels.first?.id
        let willBeVisible = !b.channels[i].display.isVisible
        recordUndo("Toggle Ch \(i + 1) Visibility")
        preSoloVisibility = nil
        mutateChannel(i) { d, _ in d.isVisible.toggle() }
        if willBeVisible {
            selectedChannelID = targetID
        } else if effectiveSelectedID == targetID, let updated = bundle {
            if let nextVis = updated.channels.first(where: { $0.id != targetID && $0.display.isVisible }) {
                isAutoShiftingSelectedChannelOnHide = true
                selectedChannelID = nextVis.id
                isAutoShiftingSelectedChannelOnHide = false
            }
        }
        invalidateSpotCaches(clearSpatialIndices: false, invalidateCompartmentAnalysis: spotSyncWithImageChannels)
    }

    func setChannelVisible(_ i: Int, _ visible: Bool) {
        guard let b = bundle, !b.isLabelMask, b.channels.indices.contains(i) else { return }
        let targetID = b.channels[i].id
        let effectiveSelectedID = selectedChannelID ?? b.channels.first?.id
        if visible != b.channels[i].display.isVisible {
            recordUndo(visible ? "Show Ch \(i + 1)" : "Hide Ch \(i + 1)")
        }
        preSoloVisibility = nil
        mutateChannel(i) { d, _ in d.isVisible = visible }
        if visible {
            selectedChannelID = targetID
        } else if effectiveSelectedID == targetID, let updated = bundle,
                  let nextVis = updated.channels.first(where: { $0.id != targetID && $0.display.isVisible }) {
            isAutoShiftingSelectedChannelOnHide = true
            selectedChannelID = nextVis.id
            isAutoShiftingSelectedChannelOnHide = false
        }
        invalidateSpotCaches(clearSpatialIndices: false, invalidateCompartmentAnalysis: spotSyncWithImageChannels)
    }

    func isSoloed(_ i: Int) -> Bool {
        guard let b = bundle, !b.isLabelMask, b.channels.count > 1, b.channels.indices.contains(i) else { return false }
        return b.channels.enumerated().allSatisfy { $0.offset == i ? $0.element.display.isVisible : !$0.element.display.isVisible }
    }

    /// Solo a channel; un-soloing restores the exact previous channel visibility mask.
    func solo(_ i: Int) {
        guard var b = bundle, !b.isLabelMask, b.channels.count > 1, b.channels.indices.contains(i) else { return }
        let wasSoloed = isSoloed(i)
        recordUndo("Solo Ch \(i + 1)")
        if wasSoloed {
            if let prev = preSoloVisibility, prev.count == b.channels.count, prev.contains(true) {
                for j in b.channels.indices { b.channels[j].display.isVisible = prev[j] }
            } else {
                for j in b.channels.indices { b.channels[j].display.isVisible = true }
            }
            preSoloVisibility = nil
            let effectiveSel = selectedChannelID ?? b.channels.first?.id
            if let sel = effectiveSel,
               let cur = b.channels.first(where: { $0.id == sel }),
               !cur.display.isVisible,
               let nextVis = b.channels.first(where: { $0.display.isVisible }) {
                isAutoShiftingSelectedChannelOnHide = true
                selectedChannelID = nextVis.id
                isAutoShiftingSelectedChannelOnHide = false
            }
        } else {
            let alreadySoloingAnother = b.channels.indices.contains { isSoloed($0) }
            if !alreadySoloingAnother {
                preSoloVisibility = b.channels.map(\.display.isVisible)
            }
            for j in b.channels.indices { b.channels[j].display.isVisible = (j == i) }
            selectedChannelID = b.channels[i].id
        }
        bundle = b
        syncLockedRecipeIfNeeded()
        invalidateSpotCaches(clearSpatialIndices: false, invalidateCompartmentAnalysis: spotSyncWithImageChannels)
        bumpDisplayRevision()
        requestRedraw()
    }

    // MARK: Export / copy

    private var exportScaleBar: Bool { showScaleBar && canShowScaleBar }

    var isDIPSStudioInstalled: Bool {
        isDIPSStudioInstalledCached
    }

    /// Hands off the active dataset (or explicit path) into the companion DIPS Studio app via `dipsstudio://`
    /// for full schema-driven pipeline composition, multi-folder batching, and Remote SSH/Slurm GPU execution.
    func openInDIPSStudio(
        stage: DIPSCommandKind? = nil,
        singleStageOnly: Bool = false,
        customPath: URL? = nil,
        options: DIPSCommandOptions? = nil
    ) {
        guard DIPSRunner.findDIPSStudioApp() != nil else {
            openRunner(stage)
            flashStatus("DIPS Studio not found in /Applications — opened built-in Quick Runner")
            return
        }
        let targetDir: URL? = {
            if let customPath {
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: customPath.path, isDirectory: &isDir) {
                    if isDir.boolValue { return customPath }
                    if stage == .zproject, ["tif", "tiff"].contains(customPath.pathExtension.lowercased()) {
                        return customPath
                    }
                    return customPath.deletingLastPathComponent()
                }
            }
            if stage == .zproject,
               let first = bundle?.sourceURLs.first,
               bundle?.sourceURLs.count == 1,
               ["tif", "tiff"].contains(first.pathExtension.lowercased()) {
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: first.path, isDirectory: &isDir), !isDir.boolValue {
                    return first
                }
            }
            if singleStageOnly,
               let stage,
               [.stitch, .segment, .stats, .zproject].contains(stage),
               let projRoot = bundle?.dipsOverview?.projectionRoot {
                return projRoot
            }
            if let expRoot = bundle?.dipsOverview?.experimentRoot {
                return expRoot
            }
            return bundle?.sourceDirectory
        }()
        let extraParams: [String: String] = {
            if stage == .denoise, let src = DIPSRunner.denoiseSourceFolder(for: bundle?.dipsOverview) {
                return ["source_folder": src]
            }
            return [:]
        }()
        guard let targetDir,
              let deepLink = DIPSRunner.dipsStudioDeepLink(
                path: targetDir,
                stage: stage,
                singleStageOnly: singleStageOnly,
                options: options,
                parameters: extraParams
              ) else {
            if let appURL = DIPSRunner.findDIPSStudioApp() {
                NSWorkspace.shared.open(appURL)
                flashStatus("Opened DIPS Studio")
            }
            return
        }
        if NSWorkspace.shared.open(deepLink) {
            let stageTag = stage.map { " (\($0.rawValue))" } ?? ""
            flashStatus("Opened \(targetDir.lastPathComponent) in DIPS Studio\(stageTag)")
        } else if let appURL = DIPSRunner.findDIPSStudioApp() {
            NSWorkspace.shared.open(appURL)
            flashStatus("Launched DIPS Studio")
        }
    }

    /// Hands off the active spatial dataset or `.fgspatial` bundle to DIPS Studio for a `dips spatial <subcommand>` task
    /// (`register`, `register-ims`, `audit`, `prioritize`, `export-view`).
    func openSpatialInDIPSStudio(subcommand: String) {
        let cleaned = subcommand.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !cleaned.isEmpty else { return }
        let stageKey = cleaned.hasPrefix("spatial ") ? cleaned : "spatial \(cleaned)"
        guard DIPSRunner.findDIPSStudioApp() != nil else {
            flashStatus("DIPS Studio not found in /Applications — install DIPSStudio.app to run `dips \(stageKey)`")
            return
        }
        let fm = FileManager.default
        let targetDir: URL? = spatialBundle?.bundleURL ?? bundle?.dipsOverview?.experimentRoot ?? bundle?.sourceDirectory
        let outRoot: URL? = spatialBundle?.bundleURL.deletingLastPathComponent() ?? bundle?.dipsOverview?.experimentRoot ?? bundle?.sourceDirectory
        let bundleStem: String = {
            let raw = spatialBundle?.bundleURL.deletingPathExtension().lastPathComponent
                ?? (bundle?.title as NSString?)?.deletingPathExtension
                ?? "study"
            let sanitized = raw
                .replacingOccurrences(of: "[^A-Za-z0-9._-]+", with: "_", options: .regularExpression)
                .trimmingCharacters(in: CharacterSet(charactersIn: "._- "))
            return sanitized.isEmpty ? "study" : sanitized
        }()
        let resolvedPixelSizeUm: Double? = {
            if let px = spatialBundle?.manifest.pixelSizeUm, px.isFinite, px > 0 { return px }
            if let b = bundle, b.hasValidCalibration { return b.physicalSizeXUm }
            return nil
        }()

        let supportedMaskExts: Set<String> = ["tif", "tiff", "png", "npy"]
        func resolveDIPSCompatibleMaskPath(
            candidateURL: URL?,
            mask32: MaskPlane?,
            fallbackPlane16: TIFFPlane?,
            suffix: String
        ) -> String? {
            if let u = candidateURL,
               fm.fileExists(atPath: u.path),
               supportedMaskExts.contains(u.pathExtension.lowercased()) {
                return u.standardizedFileURL.path
            }
            let handoffDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
                .appendingPathComponent("FieldglassSpatialHandoff", isDirectory: true)
            let outURL = handoffDir.appendingPathComponent("\(bundleStem)_\(suffix).tif")
            if let m32 = mask32 {
                do {
                    try fm.createDirectory(at: handoffDir, withIntermediateDirectories: true)
                    try FieldglassProjectSession.writeUInt32LabelTIFF(
                        labels: m32.labels,
                        width: m32.width,
                        height: m32.height,
                        physicalSizeXUm: resolvedPixelSizeUm,
                        physicalSizeYUm: resolvedPixelSizeUm,
                        to: outURL
                    )
                    return outURL.path
                } catch {
                    return nil
                }
            }
            if let p16 = fallbackPlane16 {
                do {
                    try fm.createDirectory(at: handoffDir, withIntermediateDirectories: true)
                    try Self.writeUint16LabelTIFF(plane: p16, physicalSizeXUm: resolvedPixelSizeUm, to: outURL)
                    return outURL.path
                } catch {
                    return nil
                }
            }
            return nil
        }

        let primaryPath: String? = spatialBundle?.primaryImageURL?.path
            ?? bundle?.sourceURLs.first(where: { fm.fileExists(atPath: $0.path) })?.path
        let partnerPath: String? = spatialBundle?.partnerImageURL?.path
            ?? arbitraryPartnerURL?.path
            ?? compareBundle?.sourceURLs.first(where: { fm.fileExists(atPath: $0.path) })?.path

        let maskAPath: String? = {
            if let mA = spatialMaskA {
                return resolveDIPSCompatibleMaskPath(
                    candidateURL: mA.url,
                    mask32: mA,
                    fallbackPlane16: nil,
                    suffix: "mask_a"
                )
            }
            if let mA = spatialBundle?.maskA {
                return resolveDIPSCompatibleMaskPath(
                    candidateURL: mA.url,
                    mask32: mA,
                    fallbackPlane16: nil,
                    suffix: "mask_a"
                )
            }
            if let active = activeMaskLayer {
                let eff32 = effectiveMask32Plane(for: active)
                let useDirectURL = !dirtyMaskLayerIDs.contains(active.id) && active.excludedCellIDs.isEmpty ? active.url : nil
                return resolveDIPSCompatibleMaskPath(
                    candidateURL: useDirectURL,
                    mask32: eff32,
                    fallbackPlane16: active.effectivePlane(),
                    suffix: "mask_a"
                )
            }
            if let b = bundle {
                let active32 = activeMask32Plane(for: b)
                return resolveDIPSCompatibleMaskPath(
                    candidateURL: b.maskURL,
                    mask32: active32,
                    fallbackPlane16: b.maskPlane,
                    suffix: "mask_a"
                )
            }
            return nil
        }()

        let maskBPath: String? = {
            if let mB = spatialMaskB {
                return resolveDIPSCompatibleMaskPath(
                    candidateURL: mB.url,
                    mask32: mB,
                    fallbackPlane16: nil,
                    suffix: "mask_b"
                )
            }
            if let mB = spatialBundle?.maskB {
                return resolveDIPSCompatibleMaskPath(
                    candidateURL: mB.url,
                    mask32: mB,
                    fallbackPlane16: nil,
                    suffix: "mask_b"
                )
            }
            if let other = maskLayers.first(where: { $0.id != activeMaskLayer?.id }) {
                let eff32 = effectiveMask32Plane(for: other)
                let useDirectURL = !dirtyMaskLayerIDs.contains(other.id) && other.excludedCellIDs.isEmpty ? other.url : nil
                return resolveDIPSCompatibleMaskPath(
                    candidateURL: useDirectURL,
                    mask32: eff32,
                    fallbackPlane16: other.effectivePlane(),
                    suffix: "mask_b"
                )
            }
            return nil
        }()

        // `dips-spatial` CLI reads parquet/CSV/TSV transcripts (NEVER binary `.fgpts`).
        let supportedTranscriptExts: Set<String> = ["parquet", "csv", "tsv"]
        let transcriptsPath: String? = {
            guard let sb = spatialBundle,
                  let rel = sb.manifest.pointsPath?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rel.isEmpty else { return nil }
            let candidate = rel.hasPrefix("/")
                ? URL(fileURLWithPath: rel)
                : sb.bundleURL.appendingPathComponent(rel)
            guard supportedTranscriptExts.contains(candidate.pathExtension.lowercased()),
                  fm.fileExists(atPath: candidate.path) else {
                return nil
            }
            return candidate.standardizedFileURL.path
        }()

        func nonCollidingSiblingBundleURL(parent: URL, stem: String) -> URL {
            var candidate = parent.appendingPathComponent("\(stem)_view.fgspatial", isDirectory: true)
            var idx = 2
            while fm.fileExists(atPath: candidate.path) {
                candidate = parent.appendingPathComponent("\(stem)_view_\(idx).fgspatial", isDirectory: true)
                idx += 1
            }
            return candidate
        }

        var params: [String: String] = [:]
        switch stageKey {
        case "spatial audit":
            if let maskAPath { params["mask_a"] = maskAPath }
            if let maskBPath { params["mask_b"] = maskBPath }
            if let transcriptsPath { params["transcripts_path"] = transcriptsPath }
            if let outRoot {
                params["out_dir"] = outRoot.appendingPathComponent("spatial_audit", isDirectory: true).path
            }
        case "spatial prioritize":
            if let primaryPath { params["native_image"] = primaryPath }
            if let maskAPath { params["native_mask"] = maskAPath }
            if let sbURL = spatialBundle?.bundleURL {
                params["out_json"] = sbURL.appendingPathComponent("priority_rois.json").path
            } else if let outRoot {
                params["out_json"] = outRoot.appendingPathComponent("priority_rois.json").path
            }
        case "spatial export-view":
            if let primaryPath { params["primary"] = primaryPath }
            if let partnerPath { params["partner"] = partnerPath }
            if let maskAPath { params["mask_a"] = maskAPath }
            if let maskBPath { params["mask_b"] = maskBPath }
            if let regURL = spatialBundle?.registrationURL, fm.fileExists(atPath: regURL.path) {
                params["registration"] = regURL.standardizedFileURL.path
            }
            if let pxUm = resolvedPixelSizeUm {
                params["pixel_size_um"] = String(format: "%.6g", locale: Locale(identifier: "en_US_POSIX"), pxUm)
            }
            // NEVER point `out_bundle` at the currently open `.fgspatial` bundle (would wipe transcripts/genes/ROIs/registration!).
            if let sbURL = spatialBundle?.bundleURL {
                let sibling = nonCollidingSiblingBundleURL(
                    parent: sbURL.deletingLastPathComponent(),
                    stem: bundleStem
                )
                params["out_bundle"] = sibling.path
            } else if let outRoot {
                let sibling = nonCollidingSiblingBundleURL(parent: outRoot, stem: bundleStem)
                params["out_bundle"] = sibling.path
            }
        case "spatial register", "spatial register-ims":
            if let primaryPath { params["fixed_tif"] = primaryPath }
            if let partnerPath {
                if stageKey == "spatial register-ims" || partnerPath.lowercased().hasSuffix(".ims") {
                    params["moving_ims"] = partnerPath
                } else {
                    params["moving_tif"] = partnerPath
                }
            }
            if let outRoot {
                params["out_dir"] = outRoot.appendingPathComponent("spatial_registration", isDirectory: true).path
            }
        default:
            break
        }

        guard let targetDir,
              let deepLink = DIPSRunner.dipsStudioDeepLink(
                path: targetDir,
                stage: nil,
                singleStageOnly: true,
                parameters: params,
                stageNameOverride: stageKey
              ) else {
            if let appURL = DIPSRunner.findDIPSStudioApp() {
                NSWorkspace.shared.open(appURL)
                flashStatus("Opened DIPS Studio")
            }
            return
        }
        if NSWorkspace.shared.open(deepLink) {
            flashStatus("Opened \(targetDir.lastPathComponent) in DIPS Studio (\(stageKey))")
        } else if let appURL = DIPSRunner.findDIPSStudioApp() {
            NSWorkspace.shared.open(appURL)
            flashStatus("Launched DIPS Studio")
        }
    }

    /// Internal Undo/Redo helper so `AppModel+Undo.swift` restores `private(set)` state without leaking setters.
    func restoreUndoState(
        ruler newRuler: RulerLine?,
        channelDisplays: [ChannelDisplaySettings],
        showClipOverlay newClipOverlay: Bool? = nil,
        showRaw newShowRaw: Bool? = nil
    ) {
        ruler = newRuler
        rulerAwaitingSecondClick = false
        profileHoverIndex = nil
        profileCache = nil
        let displaysChanged: Bool = {
            guard let b = bundle, b.channels.count == channelDisplays.count else { return false }
            return b.channels.indices.contains { b.channels[$0].display != channelDisplays[$0] }
        }()
        let rawChanged = newShowRaw.map { (bundle?.hasAnyRawSibling == true || !$0) && showRaw != $0 } ?? false
        if displaysChanged || rawChanged {
            smartAutoChannels.removeAll()
            preSmartDisplay.removeAll()
            preFullDisplay.removeAll()
        }
        if let newClipOverlay {
            showClipOverlay = newClipOverlay
        }
        if let newShowRaw, bundle?.hasAnyRawSibling == true || !newShowRaw {
            showRaw = newShowRaw
            if rawChanged {
                lastMaskStats = nil
                lastParticleSummary = nil
                lastParticlePopulationMeanIntensity = nil
                lastColocalization = nil
                cachedCompartmentAnalysis = nil
                cachedInlineSpotPSFResults = []
            }
        }
        if displaysChanged, var b = bundle, b.channels.count == channelDisplays.count {
            for i in b.channels.indices {
                b.channels[i].display = channelDisplays[i]
            }
            bundle = b
        }
    }

    /// Builds multi-layer spot export specs mirroring the live canvas 1:1 (visible spot layers, marker style,
    /// color mode, A↔B comparison filter, and compartment highlight filter) — shared by live export & Export Studio.
    func buildLiveSpotLayerSpecs(ignoringImageSync: Bool = false) -> [ExportSpotLayerSpec] {
        let compartmentIDs = spotCompartmentHighlightIDs
        let compartmentRunID = spotCompartmentHighlightRunID

        if let cmp = activeSpotiflowComparison(), let runA = activeSpotiflowRun {
            var spotsA = filteredSpotiflowSpots(ignoringImageSync: ignoringImageSync)
            var onlyB = cmp.onlyInB
            if !ignoringImageSync, let runB = compareSpotiflowRun {
                let hiddenB = effectiveHiddenSpotChannelLabels(for: runB.dataset, ignoringImageSync: false)
                if !hiddenB.isEmpty {
                    onlyB = onlyB.filter { !hiddenB.contains($0.channelLabel) }
                }
            }
            if !compartmentIDs.isEmpty {
                if compartmentRunID == nil || compartmentRunID == runA.id {
                    spotsA = spotsA.filter { compartmentIDs.contains($0.id) }
                }
                if let runB = compareSpotiflowRun, compartmentRunID == nil || compartmentRunID == runB.id {
                    onlyB = onlyB.filter { compartmentIDs.contains($0.id) }
                }
            }
            return [
                ExportSpotLayerSpec(
                    name: spotLayerDisplayName(runA),
                    spots: spotsA,
                    layerColorARGB: spotLayerColorARGB(runA),
                    markerStyle: spotMarkerStyle,
                    colorModeRaw: spotColorMode.rawValue,
                    isActiveLayer: true,
                    compareSharedIDs: cmp.sharedIDsA,
                    compareOnlyBSpots: onlyB,
                    compareFilterRaw: spotCompareFilter.rawValue
                )
            ]
        }

        let runs: [SpotiflowRun] = {
            if !compartmentIDs.isEmpty, let targetID = compartmentRunID {
                return allSpotiflowRuns.filter { $0.id == targetID }
            }
            let visible = visibleSpotLayers
            if !visible.isEmpty { return visible }
            return !compartmentIDs.isEmpty ? allSpotiflowRuns : []
        }()

        let activeID = activeSpotiflowRun?.id
        var specs: [ExportSpotLayerSpec] = []
        specs.reserveCapacity(runs.count)
        for run in runs {
            let isActive = (run.id == activeID)
            var spots = isActive
                ? filteredSpotiflowSpots(ignoringImageSync: ignoringImageSync)
                : cachedFilteredSpots(for: run, ignoringImageSync: ignoringImageSync)
            if !compartmentIDs.isEmpty {
                spots = spots.filter { compartmentIDs.contains($0.id) }
            }
            specs.append(
                ExportSpotLayerSpec(
                    name: spotLayerDisplayName(run),
                    spots: spots,
                    layerColorARGB: spotLayerColorARGB(run),
                    markerStyle: spotMarkerStyle,
                    colorModeRaw: spotColorMode.rawValue,
                    isActiveLayer: isActive,
                    compareSharedIDs: nil,
                    compareOnlyBSpots: nil,
                    compareFilterRaw: nil
                )
            )
        }

        if specs.isEmpty, let ds = effectiveSpotiflow, !ds.spots.isEmpty {
            var spots = filteredSpotiflowSpots(ignoringImageSync: ignoringImageSync)
            if !compartmentIDs.isEmpty {
                spots = spots.filter { compartmentIDs.contains($0.id) }
            }
            specs.append(
                ExportSpotLayerSpec(
                    name: ds.modelName ?? "Spots",
                    spots: spots,
                    layerColorARGB: 0xFF34D399,
                    markerStyle: spotMarkerStyle,
                    colorModeRaw: spotColorMode.rawValue,
                    isActiveLayer: true,
                    compareSharedIDs: nil,
                    compareOnlyBSpots: nil,
                    compareFilterRaw: nil
                )
            )
        }
        return specs
    }

    /// Builds a registration-aware `ExportPartnerSpec` mirroring the live Metal compositor
    /// (attaching active TPS / bUnwarpJ `warpField`, `affineFit`, nudge, and partner channel settings)
    /// shared across Quick Export, Copy Composite, and Copy Cropped ROI.
    func makeExportPartnerSpec(
        for targetBundle: ChannelBundle? = nil,
        layout overrideLayout: ExportLayout? = nil,
        includePartnerInSplitGrid: Bool = true
    ) -> ExportPartnerSpec? {
        guard let b = targetBundle ?? bundle else { return nil }
        let resolvedLayout: ExportLayout = overrideLayout ?? {
            let isGrid = splitGrid && !b.isLabelMask && (b.channels.count >= 2 || compareBundle != nil)
            if isGrid { return .splitGrid }
            if activeCompare == .difference && (compareBundle != nil || b.hasAnyRawSibling) { return .stageDifference }
            return .composite
        }()
        let displays = partnerChannelStates.map {
            ChannelDisplaySettings(
                blackPoint: $0.blackPoint, whitePoint: $0.whitePoint, gamma: $0.gamma,
                tint: $0.tint, lut: $0.lut, isVisible: $0.isVisible,
                customLUTName: $0.customLUTName, customLUTPath: $0.customLUTPath
            )
        }
        let opacities = partnerChannelStates.map(\.opacity)
        let useRaw = (compareBundle == nil && b.hasAnyRawSibling && (compareSource == .rawSibling || resolvedLayout == .stageDifference))
        let mode: ExportPartnerMode? = {
            if resolvedLayout == .stageDifference {
                return .difference(gain: diffGain)
            }
            if showPartnerBlink && compareBundle != nil {
                return .blinkPartner
            }
            switch activeCompare {
            case .off:
                return (resolvedLayout == .splitGrid && includePartnerInSplitGrid && compareBundle != nil)
                    ? .partnerOverlay(opacity: partnerOverlayOpacity)
                    : nil
            case .wipe:
                return .wipe(position: wipePosition)
            case .anaglyph:
                return .anaglyph
            case .partnerOverlay:
                return .partnerOverlay(opacity: partnerOverlayOpacity)
            case .difference:
                return .difference(gain: diffGain)
            }
        }()
        guard let mode else { return nil }
        let isExternal = (compareSource == .externalPartner)
        let activeWarpFieldForExport: WarpDisplacementField? = (isExternal && isPartnerWarpFieldActive)
            ? activeWarpField
            : nil
        let activeAffineFitForExport: Affine2DFitResult? = (isExternal
            && (partnerLiveWarpMode == .landmarkAffine
                || (partnerLiveWarpMode == .landmarkTPS && activeWarpField == nil)))
            ? lastAffineFit
            : nil
        return ExportPartnerSpec(
            mode: mode,
            partnerNudge: partnerNudge,
            partnerChannelDisplay: displays,
            partnerChannelOpacities: opacities,
            useRawSiblingAsPartner: useRaw,
            fullImageWidth: b.width,
            fullImageHeight: b.height,
            warpField: activeWarpFieldForExport,
            affineFit: activeAffineFitForExport
        )
    }

    /// Builds a WYSIWYG `ExportConfiguration` mirroring every currently visible canvas layer & mode
    /// (Split Grid visible + partner channels, multi-layer masks + style, ROIs, Threshold, Ruler, Spotiflow, Partner compare).
    func buildLiveCanvasExportConfiguration(bundle b: ChannelBundle, layout overrideLayout: ExportLayout? = nil) -> ExportConfiguration {
        let isGrid = splitGrid && !b.isLabelMask && (b.channels.count >= 2 || compareBundle != nil)
        let resolvedLayout: ExportLayout = overrideLayout ?? {
            if isGrid { return .splitGrid }
            if activeCompare == .difference && (compareBundle != nil || b.hasAnyRawSibling) { return .stageDifference }
            return .composite
        }()

        let activeMaskSpecs: [ExportMaskLayerSpec] = {
            guard showMasks, !maskLayers.isEmpty else { return [] }
            let visible = maskLayers.filter(\.isVisible)
            let chosen = visible.isEmpty ? (activeMaskLayer.map { [$0] } ?? []) : visible
            return chosen.map { layer in
                let eff32 = effectiveMask32Plane(for: layer)
                return ExportMaskLayerSpec(
                    plane: cachedEffectiveMask16Plane(for: layer),
                    mask32: eff32,
                    colorARGB: (chosen.count > 1 || customColoredMaskLayerIDs.contains(layer.id)) ? layer.colorARGB : 0,
                    opacity: maskOpacity,
                    style: maskRenderStyle
                )
            }
        }()

        let threshSpec: ExportThresholdSpec? = {
            guard thresholdEnabled && !b.isLabelMask && !isDepthColorProjectionActive else { return nil }
            let resolvedROI = resolvedAnalysisROI
            let roiCrop = resolvedAnalysisROIRect.map {
                ExportCropRect(
                    x: Int($0.minX.rounded(.down)), y: Int($0.minY.rounded(.down)),
                    width: max(1, Int($0.width.rounded(.up))), height: max(1, Int($0.height.rounded(.up)))
                ).clamped(toWidth: b.width, height: b.height)
            }
            return ExportThresholdSpec(
                channelIndex: thresholdChannelIndex, lower: thresholdLower, upper: thresholdUpper,
                mode: thresholdOverlayMode, opacity: thresholdOpacity, roiBounds: roiCrop, roiShape: resolvedROI
            )
        }()

        let partnerSpec = makeExportPartnerSpec(
            for: b,
            layout: resolvedLayout,
            includePartnerInSplitGrid: compareBundle != nil
        )

        let cellFilterMode: Int = switch spotCellFilter {
        case .all: 0
        case .inCell: 1
        case .outsideCell: 2
        }
        let colocAllowed: Set<Int>? = (spotColocOnlyOverlay && !spotColocHighlightIDs.isEmpty) ? spotColocHighlightIDs : nil
        let rulerLabel: String? = rulerMeasurement.map { m in
            var parts: [String] = []
            if let um = m.um { parts.append(um >= 100 ? String(format: "%.1f µm", um) : String(format: "%.2f µm", um)) }
            parts.append(String(format: "%.1f px", m.px))
            if rulerLineWidthPx > 1 { parts.append("w=\(rulerLineWidthPx)") }
            parts.append(String(format: "%.1f°", m.angle))
            return parts.joined(separator: " · ")
        }
        let wantsSpots = showSpotiflowOverlay || !spotCompartmentHighlightIDs.isEmpty
        let liveSpotSpecs = wantsSpots ? buildLiveSpotLayerSpecs(ignoringImageSync: resolvedLayout == .splitGrid) : []
        let hasExportSpots = wantsSpots && (!liveSpotSpecs.isEmpty || effectiveSpotiflow?.spots.isEmpty == false)

        var cfg = ExportConfiguration(
            layout: resolvedLayout,
            format: .png,
            cropRect: nil,
            showRaw: showRaw,
            showClipOverlay: showClipOverlay,
            showMasks: showMasks && (!maskLayers.isEmpty || b.hasMaskOverlay || b.isLabelMask),
            showScaleBar: exportScaleBar,
            scaleBarCorner: .bottomRight,
            showScaleBarLabel: true,
            showStitchSeams: showStitchSeams,
            showSpotiflow: hasExportSpots,
            spotProbThreshold: spotProbThreshold,
            spotChannelThresholds: spotChannelThresholds,
            hiddenSpotChannels: effectiveSpotiflow.map { effectiveHiddenSpotChannelLabels(for: $0) } ?? [],
            overrideSpotiflow: effectiveSpotiflow,
            spotCellFilterMode: cellFilterMode,
            spotColocAllowedIDs: colocAllowed,
            showChannelLabels: resolvedLayout == .splitGrid,
            showChannelLegend: false,
            outputScale: 1,
            dpi: 300,
            diffGain: diffGain,
            splitGridVisibleOnly: splitGridVisibleOnly,
            splitGridIncludePartner: compareBundle != nil,
            maskLayers: activeMaskSpecs,
            showManagedROIs: showManagedROIs && !managedROIs.isEmpty,
            managedROIs: managedROIs,
            showROILabels: managedROIs.count <= 25,
            thresholdOverlay: threshSpec,
            showRuler: ruler != nil,
            rulerStart: ruler?.start,
            rulerEnd: ruler?.end,
            rulerWidthPx: rulerLineWidthPx,
            rulerLabel: rulerLabel,
            partnerSpec: partnerSpec
        )
        cfg.spotLayers = liveSpotSpecs
        cfg.manualHiddenSpotChannels = hiddenSpotChannels
        return cfg
    }

    func copyCompositeToPasteboard() {
        guard let b = bundle else { return }
        var cfg = buildLiveCanvasExportConfiguration(bundle: b)
        cfg.minOutputEdgePx = 560
        if min(b.width, b.height) < 520 {
            cfg.channelLegendPlacement = .bottomStrip
            cfg.scaleBarInExternalStrip = true
        }
        let finalCfg = cfg
        let partner = compareBundle
        Task {
            do {
                let (png, w, h) = try await Task.detached(priority: .userInitiated) { () throws -> (Data, Int, Int) in
                    let image = try HeadlessExporter.renderConfiguredCGImage(bundle: b, partner: partner, config: finalCfg)
                    guard let data = HeadlessExporter.encodePNGData(image, dpi: 300.0) else {
                        throw FieldglassError.exportFailed("PNG encoding failed")
                    }
                    return (data, image.width, image.height)
                }.value
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setData(png, forType: .png)
                flashStatus("Copied \(w) × \(h) \(finalCfg.layout == .splitGrid ? "split grid" : "composite") to clipboard")
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    func visibleImageRect() -> ExportCropRect? {
        guard let b = bundle, let r = currentViewportImageRect() else { return nil }
        return ExportCropRect(
            x: Int(r.minX.rounded(.down)),
            y: Int(r.minY.rounded(.down)),
            width: max(16, Int(r.width.rounded(.up))),
            height: max(16, Int(r.height.rounded(.up)))
        ).clamped(toWidth: b.width, height: b.height)
    }

    /// Opens Export (`⌘E`), pre-loading any drawn ROI box, selected Managed ROI, or selected cell
    /// without destroying existing Export settings if the window is already open.
    func presentExportPanel(scope explicitScope: ExportCropScope? = nil, mode explicitMode: ExportStudioMode? = nil) {
        guard bundle != nil else { return }
        let resolvedScope: ExportCropScope = {
            if let explicitScope { return explicitScope }
            if let ctx = activeRegionContext, ctx.rect.width >= 4, ctx.rect.height >= 4 {
                return .custom
            }
            return .full
        }()
        pendingExportInitialScope = resolvedScope
        pendingExportInitialMode = explicitMode
        exportRequestToken &+= 1
        presentSheet(.exportStudio(resolvedScope))
    }

    /// Direct 1-step Save Panel (`⇧⌘E`) for instant WYSIWYG PNG export without opening the Studio.
    func presentQuickExportPNGPanel() {
        guard let b = bundle else { return }
        let cfg = buildLiveCanvasExportConfiguration(bundle: b)
        let partner = compareBundle
        let isGrid = cfg.layout == .splitGrid
        let isDiff = cfg.layout == .stageDifference
        let panel = NSSavePanel()
        panel.title = isGrid ? "Export Split-Grid PNG" : (isDiff ? "Export Stage Residual PNG" : "Export Composite PNG")
        panel.allowedContentTypes = [.png]
        panel.canCreateDirectories = true
        panel.directoryURL = b.sourceDirectory
        let suffix = isGrid ? "_split_grid" : (isDiff ? "_residual" : (showRaw ? "_raw" : "_composite"))
        let safeStem = FilenameSlugifier.slug(from: b.title, fallback: "Fieldglass")
        panel.nameFieldStringValue = "\(safeStem)\(suffix).png"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            do {
                try await Task.detached(priority: .userInitiated) {
                    _ = try HeadlessExporter.exportConfigured(bundle: b, partner: partner, config: cfg, to: url)
                }.value
                flashStatus("Exported \(url.lastPathComponent)")
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

// MARK: - LUTs, presets, siblings, folder scrubbing, Fiji

enum WindowPreset: String, CaseIterable {
    case p1to99 = "1–99%"
    case p01to999 = "0.1–99.9%"
    case log = "Log"
    case full = "Full"

    static let logGamma: Float = 0.45
}

extension AppModel {
    var loadedFileURLs: [URL] { bundle?.channels.map(\.plane.url) ?? [] }

    /// Soloed channel if exactly one is soloed, otherwise every loaded channel file.
    var activeFileURLs: [URL] {
        guard let b = bundle else { return [] }
        if let i = b.channels.indices.first(where: { isSoloed($0) }) { return [b.channels[i].plane.url] }
        var seen = Set<String>()
        return b.channels.map(\.plane.url).filter { seen.insert($0.standardizedFileURL.path).inserted }
    }

    var canLoadSiblings: Bool {
        guard let b = bundle else { return false }
        return siblingChannelURLs.count > b.channels.count
    }

    func loadSiblingStack() {
        guard canLoadSiblings else {
            flashStatus("No additional same-folder wavelength siblings found")
            return
        }
        reload(urls: siblingChannelURLs)
    }

    /// LUT shared by every channel, or nil when channels differ or any custom Fiji `.lut` is active.
    var uniformLUT: ChannelLUT? {
        guard let channels = bundle?.channels, let first = channels.first?.display.lut else { return nil }
        if channels.contains(where: { $0.display.customLUTName != nil }) { return nil }
        return channels.allSatisfy { $0.display.lut == first } ? first : nil
    }

    var isLogGammaAll: Bool {
        guard let b = bundle, !b.channels.isEmpty else { return false }
        return b.channels.allSatisfy { abs($0.display.gamma - WindowPreset.logGamma) < 0.001 }
    }

    func mutateChannelDisplay(_ i: Int, _ body: (inout ChannelDisplaySettings) -> Void) {
        guard var b = bundle, b.channels.indices.contains(i) else { return }
        body(&b.channels[i].display)
        bundle = b
        bumpDisplayRevision()
        requestRedraw()
    }

    func mutateAllChannelDisplays(_ body: (Int, inout ChannelDisplaySettings) -> Void) {
        guard var b = bundle else { return }
        pendingPostWave1Recipe = nil
        for i in b.channels.indices {
            body(i, &b.channels[i].display)
        }
        bundle = b
        syncLockedRecipeIfNeeded()
        bumpDisplayRevision()
        requestRedraw()
    }

    func setLUT(_ i: Int, _ lut: ChannelLUT) {
        guard var b = bundle, b.channels.indices.contains(i) else { return }
        recordUndo("Change LUT")
        b.channels[i].display.lut = lut
        b.channels[i].display.customLUTName = nil
        b.channels[i].display.customLUTPath = nil
        bundle = b
        syncLockedRecipeIfNeeded()
        bumpDisplayRevision()
        requestRedraw()
    }

    func setLUTAll(_ lut: ChannelLUT) {
        guard var b = bundle else { return }
        recordUndo("Change LUT")
        for i in b.channels.indices {
            b.channels[i].display.lut = lut
            b.channels[i].display.customLUTName = nil
            b.channels[i].display.customLUTPath = nil
        }
        bundle = b
        syncLockedRecipeIfNeeded()
        bumpDisplayRevision()
        requestRedraw()
    }

    func applyColorHarmonyPalette(_ palette: ColorHarmonyPalette, neutralNuclear: Bool? = nil) {
        guard var b = bundle, !b.isLabelMask, !b.channels.isEmpty else { return }
        let hints = b.channels.map { ChannelOpticalHint(label: $0.label, wavelengthNm: $0.wavelengthNm) }
        let assigned = palette.assignTints(for: hints, neutralNuclear: neutralNuclear)
        recordUndo("Apply Color Palette")
        for i in b.channels.indices where i < assigned.count {
            b.channels[i].display.tint = assigned[i]
            b.channels[i].display.lut = (palette == .allGrayscale ? .grayscale : .tint)
            b.channels[i].display.customLUTName = nil
            b.channels[i].display.customLUTPath = nil
        }
        bundle = b
        syncLockedRecipeIfNeeded()
        bumpDisplayRevision()
        requestRedraw()
        flashStatus("Applied \(palette.displayName)")
    }

    func applyColorPalettePreset(_ presetID: String) {
        let harmony: ColorHarmonyPalette
        switch presetID {
        case "nuclearGrayCYM": harmony = .nuclearGrayCYM
        case "nuclearGrayGMO": harmony = .nuclearGrayGMO
        case "confocal": harmony = .classicConfocal
        case "okabeIto": harmony = .okabeItoColorblind
        case "cymg": harmony = .publicationCYMG
        case "highContrast": harmony = .highContrastMultiplex
        case "grayscale": harmony = .allGrayscale
        default:
            guard let direct = ColorHarmonyPalette(rawValue: presetID) else { return }
            harmony = direct
        }
        applyColorHarmonyPalette(harmony)
    }

    /// Tint → Gray → Fire → Viridis → Cyan Hot → Inv → Tint, applied to all channels.
    func cycleLUT() {
        guard let b = bundle, !b.isLabelMask else { return }
        let all = ChannelLUT.allCases
        let current = uniformLUT ?? .tint
        let next = all[(all.firstIndex(of: current)! + 1) % all.count]
        setLUTAll(next)
        flashStatus("LUT: \(next.shortLabel)")
    }

    private static func window(_ preset: WindowPreset, stats: ChannelStats) -> (black: UInt16, white: UInt16) {
        let w: (black: UInt16, white: UInt16)
        switch preset {
        case .p1to99, .log: w = HistogramMath.defaultWindow(for: stats)
        case .p01to999:
            w = stats.p999 > stats.p001 ? (stats.p001, stats.p999) : HistogramMath.fullRangeWindow(for: stats)
        case .full: w = HistogramMath.fullRangeWindow(for: stats)
        }
        return Self.safeWindow(w.black, w.white)
    }

    func applyPreset(_ preset: WindowPreset, channel i: Int) {
        guard var b = bundle, !b.isLabelMask, b.channels.indices.contains(i) else { return }
        recordUndo("\(preset.rawValue) Ch \(i + 1)")
        applyPresetNoUndo(preset, channel: i, in: &b)
        bundle = b
        syncLockedRecipeIfNeeded()
        bumpDisplayRevision()
        requestRedraw()
    }

    private func applyPresetNoUndo(_ preset: WindowPreset, channel i: Int, in b: inout ChannelBundle) {
        smartAutoChannels.remove(i)
        preSmartDisplay.removeValue(forKey: i)
        if preset == .log {
            // Per-channel Log ONLY toggles γ 0.45 ↔ 1.00 — never destroys custom B/W window!
            let isLog = abs(b.channels[i].display.gamma - WindowPreset.logGamma) < 0.005
            b.channels[i].display.gamma = isLog ? 1.0 : WindowPreset.logGamma
            return
        }
        if preset == .full, isPresetActive(.full, channel: i) {
            if let prev = preFullDisplay.removeValue(forKey: i) {
                let sw = Self.safeWindow(prev.black, prev.white)
                b.channels[i].display.blackPoint = sw.black
                b.channels[i].display.whitePoint = sw.white
                b.channels[i].display.gamma = prev.gamma
            } else {
                let rawW = HistogramMath.defaultWindow(for: b.channels[i].stats)
                let sw = Self.safeWindow(rawW.black, rawW.white)
                b.channels[i].display.blackPoint = sw.black
                b.channels[i].display.whitePoint = sw.white
                b.channels[i].display.gamma = 1.0
            }
            return
        }
        if preset == .full {
            let d = b.channels[i].display
            preFullDisplay[i] = (d.blackPoint, d.whitePoint, d.gamma)
        } else {
            preFullDisplay.removeValue(forKey: i)
        }
        let w = Self.window(preset, stats: b.channels[i].stats)
        b.channels[i].display.blackPoint = w.black
        b.channels[i].display.whitePoint = w.white
        b.channels[i].display.gamma = 1.0
    }

    func applyPresetAll(_ preset: WindowPreset) {
        guard var b = bundle, !b.isLabelMask else { return }
        if b.isStandardRGB, preset != .full {
            flashStatus("RGB photo kept linear — stretch individual R/G/B channels in the full window")
            return
        }
        if b.isStandardRGB {
            resetLinearAll()
            return
        }
        recordUndo("\(preset.rawValue) All")
        smartAutoChannels.removeAll()
        preSmartDisplay.removeAll()
        for i in b.channels.indices { applyPresetNoUndo(preset, channel: i, in: &b) }
        bundle = b
        syncLockedRecipeIfNeeded()
        bumpDisplayRevision()
        requestRedraw()
        flashStatus("\(preset.rawValue) applied to all channels")
    }

    /// L: toggle Log γ 0.45 ↔ 1.0 on all channels (window untouched).
    func toggleLogGamma() {
        guard var b = bundle, !b.isLabelMask else { return }
        if b.isStandardRGB {
            flashStatus("RGB photo kept linear — use a channel's γ slider to adjust explicitly")
            return
        }
        recordUndo("Toggle Log γ")
        smartAutoChannels.removeAll()
        preSmartDisplay.removeAll()
        let target: Float = isLogGammaAll ? 1.0 : WindowPreset.logGamma
        for i in b.channels.indices { b.channels[i].display.gamma = target }
        bundle = b
        syncLockedRecipeIfNeeded()
        bumpDisplayRevision()
        flashStatus(target == 1 ? "Linear γ 1.00" : "Log γ 0.45")
        requestRedraw()
    }

    /// True photo colours: 0–65535, γ 1 (undoes any stretch on a standard RGB TIFF).
    func resetLinear(_ i: Int) {
        guard var b = bundle, b.channels.indices.contains(i) else { return }
        recordUndo("Linear Ch \(i + 1)")
        smartAutoChannels.remove(i)
        preSmartDisplay.removeValue(forKey: i)
        preFullDisplay.removeValue(forKey: i)
        b.channels[i].display.blackPoint = 0
        b.channels[i].display.whitePoint = 65535
        b.channels[i].display.gamma = 1
        bundle = b
        bumpDisplayRevision()
        requestRedraw()
    }

    func resetLinearAll() {
        guard var b = bundle else { return }
        recordUndo("Linear 0–65535 All")
        smartAutoChannels.removeAll()
        preSmartDisplay.removeAll()
        preFullDisplay.removeAll()
        for i in b.channels.indices {
            b.channels[i].display.blackPoint = 0
            b.channels[i].display.whitePoint = 65535
            b.channels[i].display.gamma = 1
        }
        bundle = b
        bumpDisplayRevision()
        requestRedraw()
        flashStatus("Linear 0–65535 restored")
    }

    /// "3072 × 3072 · OME-TIFF · 4 ch · uint16 · 0.121 µm/px · 2D mask" or "4032 × 3024 · RGB TIFF".
    static func metadataLine(for b: ChannelBundle) -> String {
        var parts = ["\(b.width) × \(b.height)"]
        if b.isStandardRGB {
            parts.append("RGB TIFF")
        } else {
            if let format = b.fileFormat?.trimmingCharacters(in: .whitespaces), !format.isEmpty, format != "TIFF" {
                parts.append(format)
            }
            parts.append("\(b.channels.count) ch")
            let sourceType: String
            if b.channels.contains(where: { $0.plane.metadata.isFloat32Source || $0.plane.intensityCalibration.sourceType == "float32" }) {
                sourceType = "float32"
            } else if b.channels.contains(where: { $0.plane.metadata.isSignedInt16Source || $0.plane.intensityCalibration.sourceType == "int16" }) {
                sourceType = "int16"
            } else if !b.channels.isEmpty && b.channels.allSatisfy({ $0.plane.metadata.bitsPerSample == 8 }) {
                sourceType = "uint8"
            } else {
                sourceType = "uint16"
            }
            parts.append(sourceType)
        }
        if b.overviewDownsampleFactor > 1 {
            parts.append("1/\(b.overviewDownsampleFactor)× overview")
        }
        if b.hasValidCalibration, let x = b.physicalSizeXUm {
            if let y = b.physicalSizeYUm, y.isFinite, y > 0, abs(y - x) > x * 0.001 {
                parts.append(String(format: "%.3f × %.3f µm/px", x, y))
            } else {
                parts.append(String(format: "%.3f µm/px", x))
            }
        }
        if b.hasMaskOverlay, !b.isLabelMask, b.stackDimensions?.hasZ == true {
            parts.append("2D mask")
        }
        return parts.joined(separator: " · ")
    }

    var folderPositionLabel: String? {
        guard let idx = folderIndex, folderTIFFs.count > 1 else { return nil }
        return "\(idx + 1) / \(folderTIFFs.count)"
    }

    /// ← / →: open the previous / next image in the same folder or dropped queue (wraps around).
    func stepFolder(by delta: Int) {
        guard !folderTIFFs.isEmpty else { return }
        let count = folderTIFFs.count
        let stepDir = delta >= 0 ? 1 : -1
        let base: Int
        if let failedIdx = failedFolderStepIndex,
           failedFolderStepDirection == nil || failedFolderStepDirection == stepDir {
            let candidate = ((failedIdx + delta) % count + count) % count
            if candidate != folderIndex || count <= 2 {
                base = failedIdx
            } else {
                base = folderIndex ?? failedIdx
            }
        } else {
            base = folderIndex ?? (delta > 0 ? -1 : 0)
        }
        let next = ((base + delta) % count + count) % count
        openFolderImage(at: next, stepDirection: stepDir)
    }

    /// Jumps directly to `folderTIFFs[index]` (bounds-checked) for folder scrubber UI.
    func openFolderImage(at index: Int, stepDirection: Int? = nil) {
        guard folderTIFFs.indices.contains(index) else { return }
        if index == folderIndex && !isFolderStepLoading && errorMessage == nil { return }
        confirmDiscardUnsavedWorkIfNeeded(isFolderStep: true) { [weak self] in
            guard let self, self.folderTIFFs.indices.contains(index) else { return }
            if self.previousFolderIndexBeforeStep == nil {
                self.previousFolderIndexBeforeStep = self.folderIndex
            }
            self.pendingFolderStepDirection = stepDirection
            if stepDirection == nil {
                self.failedFolderStepIndex = nil
                self.failedFolderStepDirection = nil
            }
            self.folderIndex = index
            self.clearLastRequestedTracking()
            let target = self.folderTIFFs[index]
            if target.pathExtension.lowercased() == "fgspatial" {
                self.cancelPrefetch()
                self.openSpatialBundle(at: target, autoOpenWorkbench: false, isFolderStep: true)
                return
            }
            self.open(urls: [target], isFolderStep: true)
        }
    }

    func openActiveInFiji() {
        openActiveInFijiWithROIsAndWatch()
    }
}

// MARK: - DIPS: masks, Z/T hyperstack, pipeline stages

extension AppModel {
    /// 0 off, 1 single Cellpose / spatial UInt32 overlay, 2 standalone label mask, 3 live multi-layer / tinted RGBA8 mask composite.
    var maskOverlayMode: Int {
        guard let b = bundle else { return 0 }
        if b.isLabelMask { return 2 }
        if usesMultiLayerMaskComposite { return 3 }
        guard showMasks else { return 0 }
        if !maskLayers.isEmpty {
            return visibleMaskLayersForLiveComposite.isEmpty ? 0 : 1
        }
        return (b.hasMaskOverlay || spatialMaskA != nil) ? 1 : 0
    }

    func toggleMasks() {
        guard let b = bundle, !b.isLabelMask else { return }
        if let active = activeMaskLayer, b.hasMaskOverlay {
            let nextShow = !showMasks
            recordUndo(showMasks ? "Hide Masks" : "Show Masks")
            showMasks = nextShow
            var count = active.activeObjectCount
            if nextShow, !maskLayers.isEmpty, !maskLayers.contains(where: \.isVisible) {
                let targetIdx = maskLayers.firstIndex(where: { $0.id == active.id }) ?? 0
                maskLayers[targetIdx].isVisible = true
                count = maskLayers[targetIdx].activeObjectCount
                bumpMaskLayerVersion()
            }
            flashStatus(showMasks ? "Segmentation masks on (\(Fmt.grouped(count)) objects)" : "Segmentation masks off")
            requestRedraw()
            return
        }
        if let mA = spatialMaskA {
            let nextShow = !showMasks
            recordUndo(showMasks ? "Hide Masks" : "Show Masks")
            showMasks = nextShow
            if nextShow, !maskLayers.isEmpty, !maskLayers.contains(where: \.isVisible) {
                let targetIdx = activeMaskLayerID.flatMap { id in maskLayers.firstIndex(where: { $0.id == id }) } ?? 0
                maskLayers[targetIdx].isVisible = true
                bumpMaskLayerVersion()
            }
            flashStatus(showMasks ? "Spatial masks on (\(Fmt.grouped(mA.uniqueCellCount)) cells)" : "Spatial masks off")
            requestRedraw()
            return
        }
        if b.hasMaskOverlay {
            recordUndo(showMasks ? "Hide Masks" : "Show Masks")
            showMasks.toggle()
            flashStatus(showMasks ? "Segmentation masks on (\(b.maskCellCount) cells)" : "Segmentation masks off")
            requestRedraw()
            return
        }
        // If auto-discovered or imported mask layers exist without an attached primary maskPlane, activate one cleanly.
        if !maskLayers.isEmpty {
            recordUndo(showMasks ? "Hide Masks" : "Show Masks")
            if !showMasks {
                let targetIdx = maskLayers.firstIndex(where: \.isVisible)
                    ?? activeMaskLayerID.flatMap { id in maskLayers.firstIndex(where: { $0.id == id }) }
                    ?? 0
                if !maskLayers[targetIdx].isVisible {
                    maskLayers[targetIdx].isVisible = true
                    bumpMaskLayerVersion()
                }
                let target = maskLayers[targetIdx]
                showMasks = true
                selectMaskLayer(target.id)
                flashStatus("Segmentation masks on (\(Fmt.grouped(target.activeObjectCount)) objects)")
            } else {
                showMasks = false
                flashStatus("Segmentation masks off")
                requestRedraw()
            }
            return
        }
        // Lazy on-demand load for huge masks deferred on remote SMB shares.
        guard let maskURL = b.maskURL, !isMaskLoading else { return }
        isMaskLoading = true
        let token = loadToken
        flashStatus("Loading segmentation mask from share…")
        Task { [weak self] in
            let loaded = await Task.detached(priority: .userInitiated) { () -> (TIFFPlane, MaskPlane?, Int)? in
                if let m32 = try? TIFFReader.readMaskUInt32(url: maskURL) {
                    let plane = m32.toUInt16TIFFPlane()
                    let preserved32: MaskPlane? = m32.maxLabelID > UInt32(UInt16.max) ? m32 : nil
                    return (plane, preserved32, m32.uniqueCellCount)
                }
                guard let plane = try? TIFFReader.read(url: maskURL) else { return nil }
                return (plane, nil, DIPSInspector.countUniqueLabels(in: plane.pixels))
            }.value
            await MainActor.run {
                guard let self, self.loadToken == token, let cur = self.bundle else { return }
                self.isMaskLoading = false
                guard let (plane, mask32, cells) = loaded else {
                    self.flashStatus("Could not read mask file")
                    return
                }
                self.bundle = ChannelBundle(
                    title: cur.title, sourceDirectory: cur.sourceDirectory,
                    width: cur.width, height: cur.height, channels: cur.channels,
                    isStandardRGB: cur.isStandardRGB,
                    physicalSizeXUm: cur.physicalSizeXUm, physicalSizeYUm: cur.physicalSizeYUm,
                    fileFormat: cur.fileFormat, isLabelMask: cur.isLabelMask,
                    maskURL: cur.maskURL, maskPlane: plane, maskPlane32: mask32, maskCellCount: cells,
                    stackDimensions: cur.stackDimensions, sourceURLs: cur.sourceURLs,
                    dipsStages: cur.dipsStages, dipsInfo: cur.dipsInfo,
                    dipsOverview: cur.dipsOverview, stitchOverlay: cur.stitchOverlay,
                    cellTable: cur.cellTable, spotiflow: cur.spotiflow, spotiflowRuns: cur.spotiflowRuns,
                    overviewDownsampleFactor: cur.overviewDownsampleFactor,
                    originalWidth: cur.originalWidth, originalHeight: cur.originalHeight
                )
                self.showMasks = true
                self.bumpMaskLayerVersion()
                self.syncMaskLayersFromBundle()
                self.rebindSpotCellIDsToActiveMask()
                if !self.managedROIs.isEmpty { self.measureManagedROIs() }
                self.flashStatus("Segmentation masks on (\(cells) cells)")
                self.requestRedraw()
            }
        }
    }

    /// Attaches a decoded `TIFFPlane` (and optional lossless 32-bit `MaskPlane`) directly onto `bundle`
    /// and triggers immediate Metal mask upload (without bumping `textureGeneration`).
    func attachMaskPlane(
        _ plane: TIFFPlane,
        url: URL?,
        cellCount: Int,
        sourceLayerID: UUID? = nil,
        forceShowMasks: Bool = true,
        mask32: MaskPlane? = nil
    ) {
        guard let cur = bundle else { return }
        let resolvedMask32: MaskPlane? = mask32 ?? sourceLayerID.flatMap { lid in
            guard let layer = maskLayers.first(where: { $0.id == lid }) else { return nil }
            return effectiveMask32Plane(for: layer)
        }
        var updatedChannels = cur.channels
        if cur.isLabelMask && !updatedChannels.isEmpty {
            let c0 = updatedChannels[0]
            updatedChannels[0] = LoadedChannel(
                id: c0.id, index: c0.index, label: c0.label, wavelengthNm: c0.wavelengthNm,
                plane: plane, stats: HistogramMath.computeStats(pixels: plane.pixels),
                rawSiblingURL: c0.rawSiblingURL, rawPlane: c0.rawPlane, display: c0.display
            )
            profileCache = nil
        }
        bundle = ChannelBundle(
            title: cur.title, sourceDirectory: cur.sourceDirectory,
            width: cur.width, height: cur.height, channels: updatedChannels,
            isStandardRGB: cur.isStandardRGB,
            physicalSizeXUm: cur.physicalSizeXUm, physicalSizeYUm: cur.physicalSizeYUm,
            fileFormat: cur.fileFormat, isLabelMask: cur.isLabelMask,
            maskURL: url, maskPlane: plane, maskPlane32: resolvedMask32, maskCellCount: cellCount,
            stackDimensions: cur.stackDimensions, sourceURLs: cur.sourceURLs,
            dipsStages: cur.dipsStages, dipsInfo: cur.dipsInfo,
            dipsOverview: cur.dipsOverview, stitchOverlay: cur.stitchOverlay,
            cellTable: cur.cellTable, spotiflow: cur.spotiflow, spotiflowRuns: cur.spotiflowRuns,
            overviewDownsampleFactor: cur.overviewDownsampleFactor,
            originalWidth: cur.originalWidth, originalHeight: cur.originalHeight
        )
        bundleMaskSourceLayerID = sourceLayerID
        if forceShowMasks { showMasks = true }
        bumpMaskLayerVersion()
        if !managedROIs.isEmpty { measureManagedROIs() }
        requestRedraw()
    }

    /// Removes any attached mask plane from `bundle` and bumps `maskLayerVersionToken` so GPU overlay clears immediately.
    func clearMaskPlane() {
        guard let cur = bundle else { return }
        if cur.isLabelMask { profileCache = nil }
        bundle = ChannelBundle(
            title: cur.title, sourceDirectory: cur.sourceDirectory,
            width: cur.width, height: cur.height, channels: cur.channels,
            isStandardRGB: cur.isStandardRGB,
            physicalSizeXUm: cur.physicalSizeXUm, physicalSizeYUm: cur.physicalSizeYUm,
            fileFormat: cur.fileFormat, isLabelMask: cur.isLabelMask,
            maskURL: nil, maskPlane: nil, maskPlane32: nil, maskCellCount: 0,
            stackDimensions: cur.stackDimensions, sourceURLs: cur.sourceURLs,
            dipsStages: cur.dipsStages, dipsInfo: cur.dipsInfo,
            dipsOverview: cur.dipsOverview, stitchOverlay: cur.stitchOverlay,
            cellTable: cur.cellTable, spotiflow: cur.spotiflow, spotiflowRuns: cur.spotiflowRuns,
            overviewDownsampleFactor: cur.overviewDownsampleFactor,
            originalWidth: cur.originalWidth, originalHeight: cur.originalHeight
        )
        bundleMaskSourceLayerID = nil
        showMasks = false
        setSelectedCell(id32: nil)
        activeSignalProfileFilter = nil
        if gatedCellHighlightIDs != nil || cellHighlightSource != nil {
            gatedCellHighlightIDs = nil
            cellHighlightSource = nil
            gatedCellFilterToken &+= 1
        }
        clearCellCounterMaskHistory()
        if maskLayers.isEmpty && isCellCounterMode && cellCounterTarget == .masks {
            cellCounterTarget = .points
            showManagedROIs = true
            flashStatus("No mask layers left — Cell Counter switched to Points mode")
        }
        showPopulationPopover = false
        lastMaskStats = nil
        lastMaskStatsFingerprint = nil
        isExtractingMaskStats = false
        maskStatsRequestToken &+= 1
        let validMaskIDs = Set(maskLayers.map(\.id))
        if let pID = compartmentConfig.primaryMaskLayerID, !validMaskIDs.contains(pID) {
            compartmentConfig.primaryMaskLayerID = nil
        }
        if let sID = compartmentConfig.secondaryMaskLayerID, !validMaskIDs.contains(sID) {
            compartmentConfig.secondaryMaskLayerID = nil
        }
        if let selIDs = compartmentConfig.selectedMaskLayerIDs {
            let remaining = selIDs.intersection(validMaskIDs)
            compartmentConfig.selectedMaskLayerIDs = remaining.isEmpty ? nil : remaining
        }
        bumpMaskLayerVersion()
        rebindSpotCellIDsToActiveMask()
        if !managedROIs.isEmpty { measureManagedROIs() }
        bumpDisplayRevision()
        requestRedraw()
    }

    /// Applies a `.fgproject` session restore atomically after primary image installation,
    /// without mutating `lockedRecipe` or racing on sleeps.
    func applyProjectRestore(
        _ restore: PendingProjectRestore,
        isSpatialBundle: Bool
    ) {
        let session = restore.session
        let projectURL = restore.projectURL
        let restoredMasks = restore.restoredMasks
        let restoredSpots = restore.restoredSpots
        let restoredPlanes32 = restore.restoredMaskPlanes32ByID

        if var b = bundle, !b.isLabelMask, let recipe = session.primaryRecipe {
            b = recipe.applied(to: b)
            bundle = b
            showScaleBar = recipe.showScaleBar
            showClipOverlay = recipe.showClipOverlay
        }
        if let cals = session.channelCalibrations, !cals.isEmpty, var b = bundle {
            var updatedAny = false
            for i in b.channels.indices where i < cals.count {
                let cal = cals[i]
                if b.channels[i].plane.metadata.intensityCalibration != cal {
                    let ch = b.channels[i]
                    var meta = ch.plane.metadata
                    meta.intensityCalibration = cal
                    let updatedPlane = TIFFPlane(url: ch.plane.url, metadata: meta, pixels: ch.plane.pixels)
                    b.channels[i] = LoadedChannel(
                        id: ch.id,
                        index: ch.index,
                        label: ch.label,
                        wavelengthNm: ch.wavelengthNm,
                        plane: updatedPlane,
                        stats: ch.stats,
                        rawSiblingURL: ch.rawSiblingURL,
                        rawPlane: ch.rawPlane,
                        display: ch.display
                    )
                    updatedAny = true
                }
            }
            if updatedAny {
                bundle = b
            }
        }
        if session.calibrationExplicitlyCleared == true {
            setPhysicalCalibration(
                xyUm: nil,
                zSpacingUm: session.manualCalibrationZUm,
                recordUndo: false
            )
        } else if session.manualCalibrationXYUm != nil || session.manualCalibrationZUm != nil {
            setPhysicalCalibration(
                xyUm: session.manualCalibrationXYUm ?? bundle?.physicalSizeXUm,
                zSpacingUm: session.manualCalibrationZUm ?? effectivePhysicalSizeZUm,
                recordUndo: false
            )
        }

        // Schema v4 session state restoration (all fields optional for full v1–v3 backward compatibility)
        if let sumCfg = session.summaryConfig {
            sharedSummaryConfig = sumCfg
        }
        if let compCfg = session.compartmentConfig {
            compartmentConfig = compCfg
        }
        if let overlapR = session.spotOverlapRadiusPx, overlapR.isFinite, overlapR > 0 {
            spotOverlapRadiusPx = overlapR
        }
        if let matchR = session.spotMatchRadiusPx, matchR.isFinite, matchR > 0 {
            spotMatchRadiusPx = matchR
        }
        if let chThresh = session.spotChannelThresholds {
            spotChannelThresholds = chThresh
        }
        if let hiddenCh = session.hiddenSpotChannels {
            hiddenSpotChannels = Set(hiddenCh)
        }
        if let cellFilterRaw = session.spotCellFilterRaw, let cf = SpotCellFilter(rawValue: cellFilterRaw) {
            withImplicitUndoSuppressed {
                spotCellFilter = cf
            }
        }
        if let sync = session.spotSyncWithImageChannels {
            spotSyncWithImageChannels = sync
        }
        if let marker = session.spotMarkerStyle {
            spotMarkerStyle = min(max(marker, 0), 2)
        }
        if let colorRaw = session.spotColorModeRaw, let cm = SpotColorMode(rawValue: colorRaw) {
            spotColorMode = cm
        }
        if let mStyleRaw = session.maskRenderStyleRaw, let ms = Self.parseMaskRenderStyle(mStyleRaw) {
            maskRenderStyle = ms
        }
        if let mOp = session.maskOpacity, mOp.isFinite {
            maskOpacity = Float(min(max(mOp, 0.0), 1.0))
        }
        if let showROIs = session.showManagedROIs {
            showManagedROIs = showROIs
        }

        restoredProjectShowSpotOverlay = session.showSpotOverlay
        if let removedMasks = session.removedMaskLayerPaths {
            removedMaskLayerPaths = Set(removedMasks)
        }
        if let records = session.maskLayerRecords {
            didRestoreMasksFromProject = true
            restoredProjectMaskExternalPaths = Set(records.compactMap { rec in
                rec.externalPath.map { URL(fileURLWithPath: $0).standardizedFileURL.path }
            })
        }
        if !restoredSpots.isEmpty || session.spotLayerRecords != nil {
            didRestoreSpotsFromProject = true
        }

        if let b = bundle, !restoredMasks.isEmpty {
            let matching = restoredMasks.filter { $0.plane.width == b.width && $0.plane.height == b.height }
            if !matching.isEmpty {
                didRestoreMasksFromProject = true
                maskLayers = matching
                var filteredPlanes32: [UUID: MaskPlane] = [:]
                for m in matching {
                    if let p32 = restoredPlanes32[m.id], p32.width == b.width, p32.height == b.height {
                        filteredPlanes32[m.id] = p32
                    }
                }
                maskPlanes32ByID = filteredPlanes32
                effectiveMask32Cache = [:]
                effectiveMask16Cache = [:]
                let active = session.activeMaskLayerID.flatMap { id in
                    matching.first(where: { $0.id == id })
                } ?? session.activeMaskLayerName.flatMap { name in
                    matching.first(where: { $0.name == name })
                } ?? matching.first(where: \.isVisible) ?? matching[0]
                activeMaskLayerID = active.id
                // CRITICAL: Always attach effective plane (32-bit aware!) & `activeObjectCount` so excluded cells stay hidden!
                // Reuse precomputed effective plane from `openProjectSession`'s Task.detached when available (0 ms on @MainActor!).
                let effPlane: TIFFPlane = {
                    if let pre = restore.precomputedActiveMaskEffectivePlane,
                       pre.layerID == active.id,
                       pre.plane.width == b.width, pre.plane.height == b.height {
                        return pre.plane
                    }
                    return cachedEffectiveMask16Plane(for: active)
                }()
                let desiredShowMasks = session.primaryRecipe?.showMasks ?? active.isVisible
                attachMaskPlane(
                    effPlane,
                    url: active.url ?? active.plane.url,
                    cellCount: active.activeObjectCount,
                    sourceLayerID: active.id,
                    forceShowMasks: desiredShowMasks
                )
                showMasks = desiredShowMasks
            }
        } else if let recipe = session.primaryRecipe,
                  bundle?.hasMaskOverlay == true || !maskLayers.isEmpty {
            showMasks = recipe.showMasks
        }

        withImplicitUndoSuppressed {
            if let removedIDs = session.removedSpotLayerIDs {
                removedSpotLayerIDs = Set(removedIDs)
            }
            restoredProjectSpotExclusionIDScheme = session.spotExclusionIDScheme
            pendingLegacyExcludedSpotIDsByRunID = [:]
            if let rawExcl = session.excludedSpotIDsByRunID {
                let rawSets = rawExcl.mapValues { Set($0) }.filter { !$0.value.isEmpty }
                if session.spotExclusionIDScheme == nil {
                    var datasetsByRunID: [String: SpotiflowDataset] = [:]
                    for run in bundle?.spotiflowRuns ?? [] {
                        datasetsByRunID[run.id] = run.dataset
                    }
                    for run in customSpotiflowRuns {
                        datasetsByRunID[run.id] = run.dataset
                    }
                    for entry in restoredSpots {
                        datasetsByRunID[entry.run.id] = entry.run.dataset
                    }
                    var resolved: [String: Set<Int>] = [:]
                    var pendingLegacy: [String: Set<Int>] = [:]
                    for (runID, savedIDs) in rawSets {
                        if let ds = datasetsByRunID[runID] {
                            let mapped = ds.resolveLegacyExcludedSpotIDs(savedIDs).union(savedIDs.filter { $0 < 0 })
                            if !mapped.isEmpty {
                                resolved[runID] = mapped
                            }
                        } else {
                            resolved[runID] = savedIDs
                            pendingLegacy[runID] = savedIDs
                        }
                    }
                    excludedSpotIDsByRunID = resolved
                    pendingLegacyExcludedSpotIDsByRunID = pendingLegacy
                } else {
                    excludedSpotIDsByRunID = rawSets
                }
            }
            if let rawManual = session.manualAddedSpotsByRunID {
                manualAddedSpotsByRunID = rawManual.filter { !$0.value.isEmpty }
                // Recreate pure-manual spot layers that had 0 auto-detected spots (and thus no CSV file).
                let existingRunIDs = Set((bundle?.spotiflowRuns ?? []).map(\.id))
                    .union(customSpotiflowRuns.map(\.id))
                    .union(restoredSpots.map(\.run.id))
                let recordsByID = Dictionary((session.spotLayerRecords ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                for (runID, spots) in manualAddedSpotsByRunID where !spots.isEmpty && !existingRunIDs.contains(runID) {
                    let rec = recordsByID[runID]
                    let name = rec?.name ?? "Manual Spots"
                    let emptyDS = SpotiflowDataset(
                        sourceDirectory: bundle?.sourceDirectory ?? projectURL.deletingLastPathComponent(),
                        channels: [],
                        spots: [],
                        defaultThreshold: 0.0,
                        modelName: rec?.modelName ?? "Manual"
                    )
                    let manualRun = SpotiflowRun(
                        id: runID,
                        name: name,
                        modelName: rec?.modelName ?? "Manual",
                        directory: emptyDS.sourceDirectory,
                        dataset: emptyDS
                    )
                    customSpotiflowRuns.append(manualRun)
                    if let rec {
                        spotLayerCustomNames[runID] = rec.name
                        spotLayerColors[runID] = rec.colorARGB
                        if !rec.isVisible { hiddenSpotLayerIDs.insert(runID) }
                    }
                }
            }
            if session.excludedSpotIDsByRunID != nil || session.manualAddedSpotsByRunID != nil {
                curatedSpotRunsCache = nil
                spotCurationVersion &+= 1
            }
            if !restoredSpots.isEmpty {
                let existingBundleRunIDs = Set((bundle?.spotiflowRuns ?? []).map(\.id))
                var addedRunIDs = Set(customSpotiflowRuns.map(\.id))

                // Install already-parsed `entry.run` directly on @MainActor (ZERO synchronous 118k-spot CSV re-parse!),
                // then schedule background intensity + mask cell-ID rebinding off-main.
                var pendingRebindEntries: [(runID: String, name: String, modelName: String?, directory: URL, csvURL: URL)] = []
                for entry in restoredSpots {
                    let run = entry.run
                    if !existingBundleRunIDs.contains(run.id), addedRunIDs.insert(run.id).inserted {
                        customSpotiflowRuns.append(run)
                        pendingRebindEntries.append((
                            runID: run.id,
                            name: run.name,
                            modelName: entry.record.modelName ?? run.modelName,
                            directory: run.directory,
                            csvURL: entry.csvURL
                        ))
                    }
                    spotLayerCustomNames[run.id] = entry.record.name
                    spotLayerColors[run.id] = entry.record.colorARGB
                    if !entry.record.isVisible {
                        hiddenSpotLayerIDs.insert(run.id)
                    }
                }
                if let activeID = session.activeSpotLayerID,
                   let match = allSpotiflowRuns.first(where: { $0.id == activeID }) {
                    activeSpotiflowRunID = match.id
                } else if let activeName = session.activeSpotLayerName,
                          let match = allSpotiflowRuns.first(where: { spotLayerDisplayName($0) == activeName }) {
                    activeSpotiflowRunID = match.id
                } else {
                    activeSpotiflowRunID = allSpotiflowRuns.first?.id ?? restoredSpots.first?.run.id
                }
                if let thr = session.spotThreshold {
                    spotProbThreshold = min(max(thr, 0.0), 0.99)
                    userModifiedSpotThreshold = true
                }
                showSpotiflowOverlay = session.showSpotOverlay ?? true
                spotSpatialIndexCache = nil
                invalidateSpotCaches(clearSpatialIndices: false)
                for (runID, idx) in restore.prebuiltSpotSpatialIndices {
                    if let run = allSpotiflowRuns.first(where: { $0.id == runID }) {
                        let key = "\(textureGeneration)|\(run.id)|\(run.dataset.totalCount)"
                        perLayerSpotSpatialIndices[runID] = (key, idx)
                    }
                }

                // Off-main intensity & active-mask cell rebinding for restored spot layers.
                if let curBundle = bundle, !curBundle.channels.isEmpty, !pendingRebindEntries.isEmpty {
                    spotProjectRebindTask?.cancel()
                    spotProjectRebindToken &+= 1
                    let rebindToken = spotProjectRebindToken
                    let snapLoadToken = loadToken
                    let snapChannels = curBundle.channels
                    let snapMask = curBundle.maskPlane
                    let snapMask32 = activeMask32Plane(for: curBundle) ?? curBundle.maskPlane32
                    let snapW = curBundle.width
                    let snapH = curBundle.height
                    let snapEntries = pendingRebindEntries
                    spotProjectRebindTask = Task { [weak self] in
                        let rebound = await Task.detached(priority: .utility) { () -> [(run: SpotiflowRun, index: SpotiflowSpatialIndex)] in
                            var out: [(SpotiflowRun, SpotiflowSpatialIndex)] = []
                            out.reserveCapacity(snapEntries.count)
                            for e in snapEntries {
                                if Task.isCancelled { return [] }
                                // Project package `spots/*.csv` exports already store coordinates in active overview
                                // pixel space (written by `SpotiflowReader.exportFilteredCSV`), so keep 1.0 scale here.
                                guard let ds = SpotiflowReader.load(
                                    csvURLs: [e.csvURL],
                                    channels: snapChannels,
                                    maskPlane: snapMask,
                                    maskPlane32: snapMask32,
                                    width: snapW,
                                    height: snapH,
                                    overviewScaleX: 1.0,
                                    overviewScaleY: 1.0
                                ) else { continue }
                                let run = SpotiflowRun(
                                    id: e.runID,
                                    name: e.name,
                                    modelName: e.modelName ?? ds.modelName,
                                    directory: e.directory,
                                    dataset: ds
                                )
                                let idx = SpotiflowSpatialIndex(spots: ds.spots, cellSize: 32.0)
                                out.append((run, idx))
                            }
                            return out
                        }.value
                        guard !Task.isCancelled else { return }
                        await MainActor.run {
                            guard let self, self.loadToken == snapLoadToken, self.spotProjectRebindToken == rebindToken, !rebound.isEmpty else { return }
                            let byID = Dictionary(uniqueKeysWithValues: rebound.map { ($0.run.id, $0) })
                            self.withImplicitUndoSuppressed {
                                for i in self.customSpotiflowRuns.indices {
                                    let rid = self.customSpotiflowRuns[i].id
                                    if let hit = byID[rid] {
                                        self.customSpotiflowRuns[i] = hit.run
                                    }
                                }
                            }
                            self.invalidateSpotCaches(clearSpatialIndices: false)
                            for entry in rebound {
                                let key = "\(self.textureGeneration)|\(entry.run.id)|\(entry.run.dataset.totalCount)"
                                self.perLayerSpotSpatialIndices[entry.run.id] = (key, entry.index)
                            }
                            self.scheduleReactiveSpotStatsSync()
                            if !self.managedROIs.isEmpty { self.measureManagedROIs() }
                            self.requestRedraw()
                        }
                    }
                }
            } else {
                if let activeID = session.activeSpotLayerID,
                   allSpotiflowRuns.contains(where: { $0.id == activeID }) {
                    activeSpotiflowRunID = activeID
                }
                if let thr = session.spotThreshold {
                    spotProbThreshold = min(max(thr, 0.0), 0.99)
                    userModifiedSpotThreshold = true
                }
                if let show = session.showSpotOverlay {
                    showSpotiflowOverlay = show
                }
                invalidateSpotCaches()
            }

            if !session.managedROIs.isEmpty {
                managedROIs = session.managedROIs
                showManagedROIs = session.showManagedROIs ?? true
                selectedROIID = session.managedROIs.first?.id
                if let firstID = selectedROIID { selectedROIIDs = [firstID] }
                measureManagedROIs()
            }

            bigWarpLandmarks = session.bigWarpLandmarks
            if var sb = spatialBundle {
                sb.bigWarpLandmarks = session.bigWarpLandmarks
                spatialBundle = sb
            }
            if session.bigWarpLandmarks.isEmpty {
                lastAffineFit = nil
            } else {
                recomputeLandmarkAffineFit()
            }

            if let nudge = session.partnerNudge {
                partnerNudge = nudge
            }
        }
        clearUndoHistory()
        if let wp = session.wipePosition {
            wipePosition = min(max(wp, 0.05), 0.95)
        }

        if let cx = session.viewportCenterX, let cy = session.viewportCenterY, let vs = session.viewportScale,
           cx.isFinite, cy.isFinite, vs.isFinite, vs > 0 {
            scale = min(max(vs, minScale), maxScale)
            center = CGPoint(x: cx, y: cy)
            isFitMode = false
            clampCenter()
        }

        if let dims = bundle?.stackDimensions, dims.hasZ || dims.hasT {
            let targetZ = session.zIndex.map { min(max($0, 0), dims.sizeZ - 1) } ?? dims.currentZ
            let targetT = session.tIndex.map { min(max($0, 0), dims.sizeT - 1) } ?? dims.currentT
            let targetMIP = (session.isMIP ?? dims.isMIP) && dims.hasZ
            if targetZ != dims.currentZ || targetT != dims.currentT || targetMIP != dims.isMIP {
                requestSlice(z: targetZ, t: targetT, mip: targetMIP)
            }
        }

        var missingAssetWarnings: [String] = []
        if !isSpatialBundle,
           let spPath = session.spatialBundlePath,
           !spPath.isEmpty,
           !FileManager.default.fileExists(atPath: spPath) {
            let spName = URL(fileURLWithPath: spPath).lastPathComponent
            missingAssetWarnings.append("Missing spatial bundle “\(spName)”")
        }

        if !isSpatialBundle,
           let partnerURL = session.resolvedPartnerURL(projectURL: projectURL) {
            if FileManager.default.fileExists(atPath: partnerURL.path) {
                let mode = session.compareModeRaw.flatMap(StageCompareMode.init(rawValue:)) ?? .wipe
                loadExternalPartnerImage(
                    url: partnerURL,
                    label: session.partnerLabel,
                    defaultMode: mode,
                    preservedNudge: session.partnerNudge,
                    preservedLandmarks: session.bigWarpLandmarks
                )
            } else {
                missingAssetWarnings.append("Missing partner image “\(partnerURL.lastPathComponent)”")
            }
        } else if !isSpatialBundle, let rel = session.embeddedPartnerRelativePath, !rel.isEmpty {
            let name = URL(fileURLWithPath: rel).lastPathComponent
            missingAssetWarnings.append("Missing embedded partner image “\(name)”")
        } else if let raw = session.compareModeRaw,
                  let mode = StageCompareMode(rawValue: raw) {
            if mode == .off {
                setCompare(.off)
            } else if canCompare {
                setCompare(mode)
            }
        }

        var parts = [
            "\(session.managedROIs.count) ROIs",
            "\(restoredMasks.count) mask\(restoredMasks.count == 1 ? "" : "s")"
        ]
        if !restoredSpots.isEmpty {
            parts.append("\(restoredSpots.count) spot layer\(restoredSpots.count == 1 ? "" : "s")")
        }
        if session.embeddedPrimaryRelativePath != nil {
            parts.append("Embedded")
        }
        var allWarnings = restore.warnings
        for w in missingAssetWarnings where !allWarnings.contains(w) {
            allWarnings.append(w)
        }
        if allWarnings.isEmpty {
            flashStatus("Restored project \(projectURL.lastPathComponent) (\(parts.joined(separator: " · ")))")
        } else {
            let warnSummary = allWarnings.count == 1
                ? allWarnings[0]
                : "\(allWarnings.count) warnings (\(allWarnings[0]))"
            flashStatus("Restored project \(projectURL.lastPathComponent) (\(parts.joined(separator: " · "))) · ⚠ \(warnSummary)")
        }
        resolveWorkspaceModeIfAuto()
        bumpDisplayRevision()
        requestRedraw()
    }

    // MARK: Hyperstack

    var displayZ: Int { pendingZ ?? bundle?.stackDimensions?.currentZ ?? 0 }
    var displayT: Int { pendingT ?? bundle?.stackDimensions?.currentT ?? 0 }
    var isMIP: Bool { bundle?.stackDimensions?.isMIP ?? false }
    var hasHyperstack: Bool {
        guard let d = bundle?.stackDimensions else { return false }
        return d.hasZ || d.hasT
    }

    func stepZ(_ delta: Int) {
        guard let d = bundle?.stackDimensions, d.hasZ else { return }
        let newZ = min(max(displayZ + delta, 0), d.sizeZ - 1)
        guard newZ != displayZ || isMIP else { return }
        stopCine()
        requestSlice(z: newZ, t: displayT, mip: false)
        WindowSyncManager.shared.broadcastZ(from: self, zIndex: newZ)
    }

    func stepT(_ delta: Int) {
        guard let d = bundle?.stackDimensions, d.hasT else { return }
        let newT = min(max(displayT + delta, 0), d.sizeT - 1)
        guard newT != displayT else { return }
        cachedFocusCurve = nil
        stopCine()
        requestSlice(z: displayZ, t: newT, mip: isMIP)
        WindowSyncManager.shared.broadcastT(from: self, t: newT)
    }

    func setZ(_ z: Int) {
        guard let d = bundle?.stackDimensions, d.hasZ else { return }
        let clamped = min(max(z, 0), d.sizeZ - 1)
        guard clamped != displayZ || isMIP else { return }
        stopCine()
        requestSlice(z: clamped, t: displayT, mip: false)
        WindowSyncManager.shared.broadcastZ(from: self, zIndex: clamped)
    }

    func setT(_ t: Int) {
        guard let d = bundle?.stackDimensions, d.hasT else { return }
        let clamped = min(max(t, 0), d.sizeT - 1)
        guard clamped != displayT else { return }
        cachedFocusCurve = nil
        stopCine()
        requestSlice(z: displayZ, t: clamped, mip: isMIP)
        WindowSyncManager.shared.broadcastT(from: self, t: clamped)
    }

    var supportsZProjectionModes: Bool {
        guard let d = bundle?.stackDimensions, d.sizeZ > 1 else { return false }
        return true
    }

    func toggleMIP() {
        guard let d = bundle?.stackDimensions, d.hasZ, !isMIPComputing else { return }
        stopCine()
        let targetMIP = !d.isMIP
        requestSlice(
            z: displayZ,
            t: displayT,
            mip: targetMIP,
            projectionKind: zProjectionMode,
            zRange: targetMIP ? zProjectionRange : nil
        )
        WindowSyncManager.shared.broadcastMIP(from: self, isMIP: targetMIP, projectionKind: zProjectionMode)
    }

    func setZProjectionMode(_ kind: ZProjectionKind) {
        guard let d = bundle?.stackDimensions, d.sizeZ > 1, !isMIPComputing else { return }
        zProjectionMode = kind
        stopCine()
        requestSlice(
            z: displayZ,
            t: displayT,
            mip: true,
            projectionKind: kind,
            zRange: zProjectionRange
        )
        WindowSyncManager.shared.broadcastMIP(from: self, isMIP: true, projectionKind: kind)
        if let r = zProjectionRange {
            flashStatus("Z-Projection: \(kind.rawValue) (Z \(r.lowerBound + 1)–\(r.upperBound + 1))")
        } else {
            flashStatus("Z-Projection: \(kind.rawValue)")
        }
    }

    func setZProjectionRange(_ range: ClosedRange<Int>?) {
        guard let d = bundle?.stackDimensions, d.sizeZ > 1 else { return }
        let normalized: ClosedRange<Int>? = {
            guard let r = range else { return nil }
            let clamped = ZProjectionEngine.clampedRange(r, sliceCount: d.sizeZ)
            return (clamped.lowerBound == 0 && clamped.upperBound == d.sizeZ - 1) ? nil : clamped
        }()
        guard normalized != zProjectionRange else { return }
        zProjectionRange = normalized
        if isMIP {
            stopCine()
            requestSlice(
                z: displayZ,
                t: displayT,
                mip: true,
                projectionKind: zProjectionMode,
                zRange: normalized,
                debounceMs: 0
            )
            if let r = normalized {
                flashStatus("Z-Projection slab: Z \(r.lowerBound + 1)–\(r.upperBound + 1) of \(d.sizeZ)")
            } else {
                flashStatus("Z-Projection slab: Full Z (1–\(d.sizeZ))")
            }
        }
    }

    func resetZProjectionRange() {
        setZProjectionRange(nil)
    }

    func applySyncedMIP(isMIP targetMIP: Bool, projectionKind: ZProjectionKind) {
        guard supportsZProjectionModes, let d = bundle?.stackDimensions, d.hasZ, !isMIPComputing else { return }
        guard d.isMIP != targetMIP || (targetMIP && zProjectionMode != projectionKind) else { return }
        zProjectionMode = projectionKind
        stopCine()
        requestSlice(
            z: displayZ,
            t: displayT,
            mip: targetMIP,
            projectionKind: projectionKind,
            zRange: targetMIP ? zProjectionRange : nil
        )
    }

    /// Coalesced slice load: rapid scrubbing cancels superseded detached decodes and only installs the latest Z/T.
    /// Display windows, gamma, LUTs, visibility, zoom and pan are preserved.
    private func requestSlice(
        z: Int,
        t: Int,
        mip: Bool,
        projectionKind: ZProjectionKind? = nil,
        zRange: ClosedRange<Int>? = nil,
        debounceMs: Int = 24
    ) {
        guard bundle != nil else { return }
        let kind = projectionKind ?? zProjectionMode
        let effectiveRange = mip ? (zRange ?? zProjectionRange) : nil
        let isDepthColor = mip && kind == .depthColor
        // A Z/T/MIP change supersedes any in-flight stage switch (it would land at the old position).
        cancelStageLoad()
        sliceTask?.cancel()
        sliceTask = nil
        pendingZ = z
        pendingT = t
        isSliceLoading = true
        isMIPComputing = mip
        let token = nextSliceToken()
        sliceTask = Task { [weak self] in
            if debounceMs > 0 {
                try? await Task.sleep(for: .milliseconds(debounceMs)) // let a slider drag settle
            }
            guard !Task.isCancelled, let self, self.isCurrentSlice(token), let base = self.bundle else { return }
            let workTask = Task.detached(priority: .userInitiated) { () -> Result<ChannelBundle, any Error> in
                if Task.isCancelled { return .failure(CancellationError()) }
                return Result {
                    let loaded = try ChannelLoader.loadSlice(
                        of: base,
                        zIndex: z,
                        tIndex: t,
                        mip: mip,
                        projectionKind: kind,
                        zRange: effectiveRange
                    )
                    if Task.isCancelled { throw CancellationError() }
                    return loaded
                }
            }
            let result = await withTaskCancellationHandler {
                await workTask.value
            } onCancel: {
                workTask.cancel()
            }
            guard !Task.isCancelled, self.isCurrentSlice(token) else { return }
            self.sliceTask = nil
            self.finishSlice(result, isDepthColor: isDepthColor)
        }
    }

    // MARK: DIPS stages

    var currentStage: DIPSStageEntry? { bundle?.dipsStages.first(where: \.isCurrent) }

    /// Loads another DIPS stage of the same FOV, keeping the exact contrast + viewport; caches the current stage.
    func switchStage(to stage: DIPSStageEntry) {
        guard let b = bundle, !stage.isCurrent, !stage.urls.isEmpty else { return }
        if hasValidStageCache(for: stage.token) {
            swapWithStageCache()
            return
        }
        stopCine()
        // A stage switch supersedes any pending slice load (which would install the old stage).
        cancelSliceLoad()
        stageTask?.cancel()
        stageTask = nil
        stageToken += 1
        let token = stageToken
        isStageLoading = true
        let urls = stage.urls
        let z = b.stackDimensions?.hasZ == true ? displayZ : nil
        let t = displayT
        let mip = isMIP
        let projKind = zProjectionMode
        let projRange = zProjectionRange
        stageTask = Task { [weak self] in
            let workTask = Task.detached(priority: .userInitiated) { () -> (Result<ChannelBundle, any Error>, Bool) in
                if Task.isCancelled { return (.failure(CancellationError()), false) }
                do {
                    let loaded = try AppModel.loadStageBundle(
                        urls: urls,
                        zIndex: z,
                        tIndex: t,
                        mip: mip,
                        projectionKind: projKind,
                        zRange: projRange
                    )
                    return (.success(loaded.bundle), loaded.appliedDepthColor)
                } catch {
                    return (.failure(error), false)
                }
            }
            let outcome = await withTaskCancellationHandler {
                await workTask.value
            } onCancel: {
                workTask.cancel()
            }
            guard !Task.isCancelled, let self, token == self.stageToken else { return }
            self.stageTask = nil
            self.finishStage(outcome.0, displayName: stage.displayName, appliedDepthColor: outcome.1)
        }
    }

    /// The cached partner is only valid for the same stage at the same Z / T / MIP / projection as the current bundle.
    func hasValidStageCache(for token: String? = nil) -> Bool {
        guard let cached = stageCache, let b = bundle else { return false }
        if let token, cached.bundle.dipsStages.first(where: \.isCurrent)?.token != token { return false }
        let now = stageKey(for: b)
        return cached.key.z == now.z
            && cached.key.t == now.t
            && cached.key.isMIP == now.isMIP
            && cached.key.projectionKind == now.projectionKind
            && cached.key.zRange == now.zRange
            && cached.key.stageURLs != now.stageURLs
    }

    /// Space: instant blink between the current and the cached stage (or load the adjacent stage first).
    func stageBlink() {
        guard let b = bundle, b.dipsStages.count > 1 else { return }
        if hasValidStageCache() {
            swapWithStageCache()
            return
        }
        stageCache = nil
        let stages = b.dipsStages
        let idx = stages.firstIndex(where: \.isCurrent) ?? 0
        let partner = idx > 0 ? stages[idx - 1] : stages[min(idx + 1, stages.count - 1)]
        switchStage(to: partner)
    }

    // MARK: Cine playback (Z / T · Loop / Bounce · 1–30 fps)

    /// Active Cine playback axis for the current hyperstack (`.time` when only T, `.z` when only Z, user-selectable when both).
    var effectiveCineAxis: CineAxis {
        guard let d = bundle?.stackDimensions else { return .time }
        if d.hasT && d.hasZ { return cineAxis }
        return d.hasT ? .time : .z
    }

    var canPlayCine: Bool {
        guard let d = bundle?.stackDimensions else { return false }
        if d.hasT && d.hasZ { return true }
        return d.hasT || (d.hasZ && !d.isMIP)
    }

    func toggleCine() {
        if isPlaying { stopCine() } else { startCine() }
    }

    func setCineFPS(_ fps: Int) {
        cineFPS = min(max(fps, 1), 30)
        UserDefaults.standard.set(cineFPS, forKey: Keys.cineFPS)
        NotificationCenter.default.post(name: .fieldglassPreferencesDidChange, object: self)
    }

    func setCineAxis(_ axis: CineAxis) {
        guard let d = bundle?.stackDimensions else { return }
        let resolved: CineAxis = {
            switch axis {
            case .time: return d.hasT ? .time : (d.hasZ ? .z : .time)
            case .z: return d.hasZ ? .z : (d.hasT ? .time : .z)
            }
        }()
        cineAxis = resolved
        cineDirection = 1
        if resolved == .z && isMIP {
            requestSlice(z: displayZ, t: displayT, mip: false, debounceMs: 0)
        }
    }

    func setCineBounce(_ enabled: Bool) {
        cineBounce = enabled
        cineDirection = 1
        UserDefaults.standard.set(enabled, forKey: Keys.cineBounce)
        NotificationCenter.default.post(name: .fieldglassPreferencesDidChange, object: self)
    }

    func stopCine() {
        cineToken += 1
        if isPlaying { isPlaying = false }
    }

    /// Plays along the active `effectiveCineAxis` (`T` or `Z`), supporting loop or bounce (ping-pong)
    /// and zero-debounce slice transitions so 15/24/30 fps playback stays smooth.
    func startCine() {
        guard canPlayCine else { return }
        if effectiveCineAxis == .z && isMIP {
            requestSlice(z: displayZ, t: displayT, mip: false, debounceMs: 0)
        }
        cineDirection = 1
        cineToken += 1
        let token = cineToken
        isPlaying = true
        Task { [weak self] in
            while true {
                let fps = self?.cineFPS ?? 8
                let intervalMs = max(Int((1000.0 / Double(max(fps, 1))).rounded()), 16)
                try? await Task.sleep(for: .milliseconds(intervalMs))
                guard let model = self, model.cineToken == token else { return }
                while model.isSliceLoading {
                    try? await Task.sleep(for: .milliseconds(4))
                    guard model.cineToken == token else { return }
                }
                guard model.advanceCineFrame() else {
                    model.stopCine()
                    return
                }
            }
        }
    }

    private func nextCineIndex(current: Int, size: Int) -> Int {
        guard size > 1 else { return 0 }
        if !cineBounce {
            return (current + 1) % size
        }
        var next = current + cineDirection
        if next >= size {
            cineDirection = -1
            next = max(0, size - 2)
        } else if next < 0 {
            cineDirection = 1
            next = min(size - 1, 1)
        }
        return next
    }

    private func advanceCineFrame() -> Bool {
        guard let d = bundle?.stackDimensions else { return false }
        switch effectiveCineAxis {
        case .time:
            guard d.hasT else { return false }
            focusCurveTask?.cancel()
            focusCurveTask = nil
            focusCurveToken &+= 1
            cachedFocusCurve = nil
            isComputingFocusCurve = false
            let nextT = nextCineIndex(current: displayT, size: d.sizeT)
            requestSlice(z: displayZ, t: nextT, mip: isMIP, zRange: isMIP ? zProjectionRange : nil, debounceMs: 0)
            WindowSyncManager.shared.broadcastT(from: self, t: nextT)
            return true
        case .z:
            guard d.hasZ else { return false }
            let nextZ = nextCineIndex(current: displayZ, size: d.sizeZ)
            requestSlice(z: nextZ, t: displayT, mip: false, debounceMs: 0)
            WindowSyncManager.shared.broadcastZ(from: self, zIndex: nextZ)
            return true
        }
    }

    // MARK: Formatting

    static func stageLabel(_ b: ChannelBundle) -> String {
        (b.dipsStages.first(where: \.isCurrent)?.displayName ?? b.dipsInfo?.stageName ?? "Stage").uppercased()
    }
}

// MARK: - Formatting helpers

enum Fmt {
    /// Locale-independent thousands grouping ("1,543") for tabular readouts.
    static func grouped(_ v: Int) -> String {
        let s = String(v.magnitude)
        var out = ""
        for (i, c) in s.enumerated() {
            if i > 0, (s.count - i) % 3 == 0 { out.append(",") }
            out.append(c)
        }
        return v < 0 ? "-" + out : out
    }

    static func grouped(_ v: UInt16) -> String { grouped(Int(v)) }

    /// Locale-independent thousands grouping for fixed-precision decimals ("13,829.4").
    static func groupedDecimal(_ value: Double, decimals: Int = 1) -> String {
        guard value.isFinite else { return "—" }
        let raw = String(format: "%.\(decimals)f", value)
        let isNegative = raw.hasPrefix("-")
        let body = isNegative ? raw.dropFirst() : raw[...]
        let dotIdx = body.firstIndex(of: ".")
        let intPart = dotIdx.map { body[..<$0] } ?? body
        guard intPart.count >= 4, intPart.allSatisfy(\.isASCII), intPart.allSatisfy(\.isNumber) else {
            return raw
        }
        var out = String()
        out.reserveCapacity(raw.count + (intPart.count - 1) / 3)
        if isNegative { out.append("-") }
        for (offset, ch) in intPart.enumerated() {
            if offset > 0 && (intPart.count - offset) % 3 == 0 {
                out.append(",")
            }
            out.append(ch)
        }
        if let dotIdx {
            out.append(contentsOf: body[dotIdx...])
        }
        return out
    }
}

extension ChannelTint {
    var color: Color { Color(red: Double(r), green: Double(g), blue: Double(b)) }
}
