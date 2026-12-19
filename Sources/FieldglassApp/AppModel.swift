import AppKit
import Foundation
import ImageIO
import Observation
import SwiftUI
import UniformTypeIdentifiers
import FieldglassCore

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
}

/// Distance ruler endpoints in continuous image-pixel coordinates (snapped to pixel centres).
struct RulerLine: Equatable {
    var start: CGPoint
    var end: CGPoint
}

/// Split-channel grid geometry: `count` tiles (N channels + 1 composite) laid out `cols × rows`.
struct GridLayout: Equatable {
    let cols: Int
    let rows: Int
    let count: Int
}

/// One render tile in drawable pixels; `channelIndex == -1` renders the composite.
struct RenderTile: Equatable {
    let rect: CGRect
    let channelIndex: Int
}

/// Raw uint16 samples along the ruler (Bresenham), one series per loaded channel.
struct LineProfile: Equatable {
    let points: [PixelCoord]
    /// `values[c][i]` = channel `c` at `points[i]`.
    let values: [[UInt16]]
}

@MainActor
@Observable
final class AppModel {
    static let maxChannels = 6
    static let maxTextureDimension = 16384
    static let zoomLadder: [Double] = [0.0625, 0.125, 0.25, 0.5, 1.0, 2.0, 4.0, 8.0, 16.0, 32.0]

    private enum Keys {
        static let scaleBar = "FGShowScaleBar"
        static let pixelGrid = "FGShowPixelGrid"
        static let peakMip = "FGPeakPreservingMip"
        static let cineFPS = "FGCineFPS"
    }

    // MARK: Data & view state

    private(set) var bundle: ChannelBundle?
    private(set) var isLoading = false
    var errorMessage: String?
    private(set) var statusMessage: String?

    private(set) var showRaw = false
    private(set) var showClipOverlay = false
    private(set) var cleanView = false
    private(set) var cursor: PixelCoord?

    /// Same-shape wavelength siblings next to the first loaded channel (Load Siblings / Stack all N ch).
    private(set) var siblingChannelURLs: [URL] = []
    /// All TIFFs in the first channel's folder, for QuickView ◀ ▶ scrubbing.
    private(set) var folderTIFFs: [URL] = []
    private(set) var folderIndex: Int?
    /// One-line hint (QuickView: Finder selection empty / Automation not granted, …).
    var hint: String?
    /// Channels whose histogram uses the fixed 0–65535 axis instead of the data-adaptive one.
    /// Keyed by a stable channel key (index + wavelength) so the choice survives stage switches and Z/T scrubbing.
    private(set) var fullAxisChannels: Set<String> = []

    // MARK: Microscopy overlays

    /// Calibrated scale bar (B). Defaults ON when unset; hidden automatically on uncalibrated images.
    private(set) var showScaleBar = (UserDefaults.standard.object(forKey: Keys.scaleBar) as? Bool) ?? true
    /// 1-device-px pixel grid at ≥ 800 % (never in PNG export).
    private(set) var showPixelGrid = (UserDefaults.standard.object(forKey: Keys.pixelGrid) as? Bool) ?? true
    /// Max-mip (peak preserving) instead of mean-mip downsampling when zoomed out.
    private(set) var peakPreservingMip = UserDefaults.standard.bool(forKey: Keys.peakMip)
    /// 2×2 split-channel grid (G): every channel + composite, synchronized pan/zoom.
    private(set) var splitGrid = false
    /// Ruler mode (R): click-drag measures instead of panning.
    private(set) var rulerMode = false
    private(set) var ruler: RulerLine?
    /// Hovered sample index on the line profile panel (dot on the canvas line).
    var profileHoverIndex: Int?
    @ObservationIgnored private var profileCache: (ruler: RulerLine, generation: Int, raw: Bool, profile: LineProfile)?

    // MARK: Cine playback

    private(set) var isPlaying = false
    private(set) var cineFPS: Int = {
        let v = UserDefaults.standard.integer(forKey: Keys.cineFPS)
        return [4, 8, 15].contains(v) ? v : 8
    }()
    @ObservationIgnored private var cineToken = 0

    // MARK: DIPS: masks, hyperstack slices, pipeline stages

    /// Cellpose mask overlay visibility (only meaningful when `bundle.hasMaskOverlay`).
    private(set) var showMasks = true
    let maskOpacity: Float = 0.85

    // MARK: DIPS workbench state (stage compare, cell inspector, seams, runner)

    /// W / D stage comparison (GPU split-curtain wipe or signed residual).
    var compareMode: StageCompareMode = .off
    /// Normalized canvas X of the wipe curtain, clamped to [0.05, 0.95].
    var wipePosition: Double = 0.5
    /// Residual amplification for difference mode (1×–10×).
    var diffGain: Float = 3.0
    /// Partner stage decoded for comparison (never shown as the main display).
    var compareBundle: ChannelBundle?
    /// Where the partner planes come from.
    var compareSource: CompareSource?
    var isCompareLoading = false
    /// Locked display recipe applied automatically across newly opened FOVs (⌘K).
    var lockedRecipe: DisplayRecipe?
    /// Bumped whenever the partner planes change so the renderer re-uploads them exactly once.
    var compareGeneration = 0
    @ObservationIgnored var compareToken = 0
    /// Clicked Cellpose label (nil = none).
    var selectedCellID: UInt16?
    /// Signal-profile filter from the population strip (e.g. "405+ 488+").
    var activeSignalProfileFilter: String?
    var showStitchSeams = false
    /// Interactive Stitch Graph & Pre-Stitch Seam Inspector sheet state.
    var showStitchInspector = false
    var inspectedSeamID: Int?
    /// Pre-stitch raw `.ims` multi-tile stage grid visualizer.
    var showIMSTileGrid = false
    var imsTileGridURLs: [URL] = []
    /// Spotiflow subpixel spot overlay & interactive investigator.
    var showSpotiflowOverlay = false
    var showSpotiflowInvestigator = false
    var customSpotiflow: SpotiflowDataset?
    var spotProbThreshold: Double = 0.5
    var spotCellFilter: SpotCellFilter = .all
    var spotColorMode: SpotColorMode = .channel
    var hiddenSpotChannels: Set<String> = []
    var selectedSpotID: Int?
    /// Pipeline runner sheet presentation + pre-selected step.
    var showRunnerSheet = false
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
    @ObservationIgnored private var stageHUDToken = 0

    /// Identity of a decoded stage bundle: the stage files plus the exact Z/T/MIP it was decoded at.
    struct StageCacheKey: Equatable {
        let stageURLs: [String]
        let z: Int
        let t: Int
        let isMIP: Bool
    }

    /// One-stage blink cache: the previously shown DIPS stage, fully decoded (zero disk I/O on Space).
    @ObservationIgnored var stageCache: (key: StageCacheKey, bundle: ChannelBundle)?

    static func stageKey(_ b: ChannelBundle) -> StageCacheKey {
        let urls = b.dipsStages.first(where: \.isCurrent)?.urls ?? b.sourceURLs
        let d = b.stackDimensions
        return StageCacheKey(stageURLs: urls.map(\.standardizedFileURL.path).sorted(),
                             z: d?.currentZ ?? 0, t: d?.currentT ?? 0, isMIP: d?.isMIP ?? false)
    }

    fileprivate func nextSliceToken() -> Int {
        sliceToken += 1
        return sliceToken
    }

    fileprivate func isCurrentSlice(_ token: Int) -> Bool { token == sliceToken }

    /// Cancels any in-flight Z/T slice load and resets its spinners.
    func cancelSliceLoad() {
        sliceToken += 1
        isSliceLoading = false
        isMIPComputing = false
        pendingZ = nil
        pendingT = nil
    }

    /// Cancels any in-flight DIPS stage switch and resets its spinner.
    func cancelStageLoad() {
        stageToken += 1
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
    func installPreservingView(_ loaded: ChannelBundle) {
        let old = bundle
        var next = loaded
        if let old { next = Self.preservingDisplay(loaded, from: old) }
        if next.channels.count > Self.maxChannels { next.channels = Array(next.channels.prefix(Self.maxChannels)) }
        let sameShape = old.map { $0.width == next.width && $0.height == next.height } ?? false
        bundle = next
        textureGeneration += 1
        if !sameShape {
            ruler = nil
            fit()
        } else {
            clampCenter()
        }
        if !canSplitGrid { splitGrid = false }
        window?.title = "Fieldglass — \(next.title)"
        refreshCompareAfterInstall()
        requestRedraw()
    }

    fileprivate func finishSlice(_ result: Result<ChannelBundle, any Error>) {
        isSliceLoading = false
        isMIPComputing = false
        pendingZ = nil
        pendingT = nil
        switch result {
        case .success(let loaded):
            // Z, T or MIP changed: the cached partner stage is now at the wrong position.
            stageCache = nil
            installPreservingView(loaded)
        case .failure(let error):
            stopCine()
            errorMessage = error.localizedDescription
        }
    }

    fileprivate func finishStage(_ result: Result<ChannelBundle, any Error>, displayName: String) {
        isStageLoading = false
        switch result {
        case .success(let loaded):
            if let current = bundle { stageCache = (Self.stageKey(current), current) }
            installPreservingView(loaded)
            flashStageHUD(displayName.uppercased())
        case .failure(let error):
            errorMessage = error.localizedDescription
        }
    }

    fileprivate func swapWithStageCache() {
        guard let cached = stageCache, let current = bundle else { return }
        // An in-flight slice or stage load must never overwrite the blink.
        cancelSliceLoad()
        cancelStageLoad()
        stageCache = (Self.stageKey(current), current)
        installPreservingView(cached.bundle)
        if let b = bundle { flashStageHUD(Self.stageLabel(b)) }
    }

    private func flashStageHUD(_ text: String) {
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
    /// Exact drawable size of the canvas in device pixels (reported by CompositorMTKView).
    private(set) var viewportPixelSize: CGSize = .zero
    /// Device pixels per point of the canvas' window.
    private(set) var backingScale: Double = 2
    /// Live `dips` runner session (console, options, process) behind the ⇧⌘D sheet.
    @ObservationIgnored let runner = DIPSRunnerSession()
    @ObservationIgnored weak var canvas: CompositorMTKView?
    @ObservationIgnored weak var window: NSWindow?
    @ObservationIgnored private var lastRequestedPaths: [String] = []
    @ObservationIgnored private var loadToken = 0
    @ObservationIgnored private var statusToken = 0

    // MARK: Clearing

    /// Drops every trace of the current image: in-flight loads, decoded bundles, caches and GPU textures.
    /// Called when the window / QuickView closes so nothing stale can ever reappear.
    func clear(purgeCaches: Bool = false) {
        stopCine()
        loadToken += 1
        sliceToken += 1
        stageToken += 1
        statusToken += 1
        stageHUDToken += 1
        bundle = nil
        stageCache = nil
        lastRequestedPaths = []
        isLoading = false
        isSliceLoading = false
        isStageLoading = false
        isMIPComputing = false
        pendingZ = nil
        pendingT = nil
        cursor = nil
        cursorDeviceAnchor = nil
        errorMessage = nil
        statusMessage = nil
        hint = nil
        stageHUD = nil
        siblingChannelURLs = []
        folderTIFFs = []
        folderIndex = nil
        showRaw = false
        ruler = nil
        rulerMode = false
        splitGrid = false
        profileCache = nil
        profileHoverIndex = nil
        lockedRecipe = nil
        resetWorkbenchState()
        canvas?.purgeGPUBuffers()
        textureGeneration += 1
        window?.title = "Fieldglass"
        if purgeCaches { ChannelLoader.invalidateCaches() }
    }

    // MARK: Loading

    func open(urls rawURLs: [URL]) {
        let urls = rawURLs.map(\.standardizedFileURL)
        guard !urls.isEmpty else { return }
        let key = urls.map(\.path).sorted()
        // AppKit may deliver the same CLI paths both via argv and application(_:open:).
        if key == lastRequestedPaths, isLoading || bundle != nil { return }
        lastRequestedPaths = key
        // A fresh image never shows (or flashes) the previous one: drop it before decoding starts.
        stopCine()
        bundle = nil
        stageCache = nil
        ruler = nil
        cursor = nil
        showRaw = false
        cancelSliceLoad()
        cancelStageLoad()
        stageHUDToken += 1
        stageHUD = nil
        profileCache = nil
        profileHoverIndex = nil
        lockedRecipe = nil
        resetWorkbenchState()
        canvas?.purgeGPUBuffers()
        textureGeneration += 1
        isLoading = true
        errorMessage = nil
        loadToken += 1
        let token = loadToken

        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) { () -> Result<ChannelBundle, any Error> in
                Result { try ChannelLoader.load(urls: urls) }
            }.value
            self?.finishLoad(result, token: token)
        }
    }

    private func finishLoad(_ result: Result<ChannelBundle, any Error>, token: Int) {
        guard token == loadToken else { return }
        isLoading = false
        isSliceLoading = false
        isStageLoading = false
        isMIPComputing = false
        pendingZ = nil
        pendingT = nil
        switch result {
        case .failure(let error):
            lastRequestedPaths = []
            errorMessage = error.localizedDescription
        case .success(var loaded):
            guard loaded.width <= Self.maxTextureDimension, loaded.height <= Self.maxTextureDimension else {
                lastRequestedPaths = []
                errorMessage = "Image is \(loaded.width) × \(loaded.height); the GPU compositor supports up to \(Self.maxTextureDimension) × \(Self.maxTextureDimension)."
                return
            }
            guard !loaded.channels.isEmpty else {
                lastRequestedPaths = []
                errorMessage = FieldglassError.emptyInput.localizedDescription
                return
            }
            if loaded.channels.count > Self.maxChannels {
                let total = loaded.channels.count
                loaded.channels = Array(loaded.channels.prefix(Self.maxChannels))
                flashStatus("Showing first \(Self.maxChannels) of \(total) channels")
            }
            if loaded.isStandardRGB {
                // A photo is shown as-is: linear 0–65535, γ 1, never percentile-stretched on load.
                for i in loaded.channels.indices {
                    loaded.channels[i].display.blackPoint = 0
                    loaded.channels[i].display.whitePoint = 65535
                    loaded.channels[i].display.gamma = 1
                }
            } else if !loaded.isLabelMask, let locked = lockedRecipe {
                loaded = locked.applied(to: loaded)
            }
            stageCache = nil
            resetWorkbenchState()
            if let sf = loaded.spotiflow {
                spotProbThreshold = sf.defaultThreshold
                showSpotiflowOverlay = true
            }
            stopCine()
            bundle = loaded
            showRaw = false
            sliceToken += 1
            stageToken += 1
            ruler = nil
            profileCache = nil
            profileHoverIndex = nil
            if !canSplitGrid { splitGrid = false }
            cleanView = false // a freshly opened/promoted bundle always shows its controls
            cursor = nil
            textureGeneration += 1
            isFitMode = true
            fit()
            window?.title = "Fieldglass — \(loaded.title)"
            hint = nil
            refreshNeighbours()
            requestRedraw()
        }
    }

    /// Takes over an already-decoded bundle and its full view state (QuickView → full window) without re-reading disk.
    func adopt(_ state: ViewStateSnapshot) {
        let loaded = state.bundle
        loadToken += 1
        stageHUDToken += 1
        stageHUD = nil
        isLoading = false
        errorMessage = nil
        lastRequestedPaths = loaded.channels.map { $0.plane.url.standardizedFileURL.path }.sorted()
        showClipOverlay = state.showClipOverlay
        showMasks = state.showMasks
        if state.showScaleBar != showScaleBar { toggleScaleBarPreference() }
        cleanView = false
        finishLoad(.success(loaded), token: loadToken)
        guard bundle != nil else { return }
        showRaw = state.showRaw && loaded.hasAnyRawSibling
        splitGrid = state.splitGrid && canSplitGrid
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
            self.requestRedraw()
        }
    }

    /// Forces a reload even if the same paths were opened before.
    func reload(urls: [URL]) {
        lastRequestedPaths = []
        open(urls: urls)
    }

    private func refreshNeighbours() {
        guard let first = bundle?.channels.first?.plane.url else {
            siblingChannelURLs = []
            folderTIFFs = []
            folderIndex = nil
            return
        }
        siblingChannelURLs = []
        folderTIFFs = []
        folderIndex = nil
        let token = loadToken
        // Sibling discovery reads TIFF headers across the folder: keep it off the main thread.
        Task { [weak self] in
            let (siblings, list) = await Task.detached(priority: .utility) {
                (ChannelLoader.findSiblingChannelURLs(for: first), ChannelLoader.listTIFFsInDirectory(of: first))
            }.value
            guard let self, token == self.loadToken else { return }
            self.siblingChannelURLs = siblings
            self.folderTIFFs = list
            let path = first.standardizedFileURL.resolvingSymlinksInPath().path
            self.folderIndex = list.firstIndex { $0.standardizedFileURL.resolvingSymlinksInPath().path == path }
        }
    }

    func presentOpenPanel() {
        let panel = NSOpenPanel()
        panel.title = "Open Channels"
        panel.message = "Choose TIFF / OME-TIFF / Imaris .ims files or a folder containing them"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [UTType.tiff, UTType.folder, UTType(filenameExtension: "ims")].compactMap { $0 }
        if panel.runModal() == .OK {
            lastRequestedPaths = [] // explicit re-open always reloads
            open(urls: panel.urls)
        }
    }

    // MARK: Status

    func dismissError() { errorMessage = nil }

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
        canvas?.needsDisplay = true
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

    var canSplitGrid: Bool {
        guard let b = bundle else { return false }
        return b.channels.count >= 2 && !b.isLabelMask
    }

    var gridLayout: GridLayout? {
        guard splitGrid, canSplitGrid, let b = bundle else { return nil }
        let n = b.channels.count + 1
        let wide = viewportPixelSize.height > 0 && viewportPixelSize.width / viewportPixelSize.height >= 1.5
        switch n {
        case ...3: return wide ? GridLayout(cols: 3, rows: 1, count: n) : GridLayout(cols: 2, rows: 2, count: n)
        case 4: return GridLayout(cols: 2, rows: 2, count: n)
        case 5, 6: return GridLayout(cols: 3, rows: 2, count: n)
        default: return GridLayout(cols: 4, rows: 2, count: n)
        }
    }

    /// Size of one image viewport in device pixels (a tile in split grid, else the whole canvas).
    var contentPixelSize: CGSize {
        guard let g = gridLayout else { return viewportPixelSize }
        return CGSize(width: (viewportPixelSize.width / Double(g.cols)).rounded(.down),
                      height: (viewportPixelSize.height / Double(g.rows)).rounded(.down))
    }

    func tileOrigin(_ index: Int) -> CGPoint {
        guard let g = gridLayout else { return .zero }
        let c = contentPixelSize
        return CGPoint(x: Double(index % g.cols) * c.width, y: Double(index / g.cols) * c.height)
    }

    /// Tiles to render this frame (drawable pixels, top-left origin).
    var renderTiles: [RenderTile] {
        guard let g = gridLayout else {
            return [RenderTile(rect: CGRect(origin: .zero, size: viewportPixelSize), channelIndex: -1)]
        }
        let c = contentPixelSize
        return (0..<g.count).map { i in
            RenderTile(rect: CGRect(origin: tileOrigin(i), size: c), channelIndex: i < g.count - 1 ? i : -1)
        }
    }

    /// Splits a device point into (tile index, tile-local device point). Tile index is nil on an empty grid cell.
    func localize(_ p: CGPoint) -> (tile: Int?, local: CGPoint) {
        guard let g = gridLayout else { return (0, p) }
        let c = contentPixelSize
        guard c.width > 0, c.height > 0 else { return (nil, p) }
        let col = min(max(Int(p.x / c.width), 0), g.cols - 1)
        let row = min(max(Int(p.y / c.height), 0), g.rows - 1)
        let index = row * g.cols + col
        let local = CGPoint(x: p.x - Double(col) * c.width, y: p.y - Double(row) * c.height)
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

    private var minScale: Double { min(0.02, fitScale * 0.5) }
    private let maxScale: Double = 32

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
        scale = fitScale
        center = CGPoint(x: Double(b.width) / 2, y: Double(b.height) / 2)
        requestRedraw()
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
    }

    private func setScale(_ newScale: Double, anchor: CGPoint) {
        guard bundle != nil, viewportPixelSize.width > 0 else { return }
        let s = min(max(newScale, minScale), maxScale)
        let local = localize(anchor).local
        let anchorImage = imagePoint(fromLocal: local)
        let c = contentPixelSize
        scale = s
        center = CGPoint(x: anchorImage.x - (local.x - c.width / 2) / s,
                         y: anchorImage.y - (local.y - c.height / 2) / s)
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

    func updateCursor(device p: CGPoint?) {
        cursorDeviceAnchor = p
        var next: PixelCoord?
        if let p, let b = bundle, localize(p).tile != nil {
            let ip = imagePoint(fromDevice: p)
            let x = Int(ip.x.rounded(.down))
            let y = Int(ip.y.rounded(.down))
            if x >= 0, y >= 0, x < b.width, y < b.height { next = PixelCoord(x: x, y: y) }
        }
        if next != cursor { cursor = next }
    }

    // MARK: Cursor readout

    func samples(at p: PixelCoord) -> [ChannelSample] {
        guard let b = bundle else { return [] }
        return b.channels.map { ch in
            let useRaw = showRaw && ch.rawPlane != nil
            let plane = useRaw ? ch.rawPlane! : ch.plane
            return ChannelSample(id: ch.id, label: ch.label, tint: ch.display.tint,
                                 value: plane.sample(x: p.x, y: p.y) ?? 0, isRaw: useRaw,
                                 isVisible: ch.display.isVisible)
        }
    }

    /// Cellpose label under the cursor (standalone label mask, or overlay mask while visible).
    func labelID(at p: PixelCoord) -> UInt16? {
        guard let b = bundle else { return nil }
        if b.isLabelMask { return b.channels.first?.plane.sample(x: p.x, y: p.y) }
        if showMasks, let mask = b.maskPlane { return mask.sample(x: p.x, y: p.y) }
        return nil
    }

    // MARK: Toggles

    func toggleClipOverlay() {
        guard bundle != nil else { return }
        showClipOverlay.toggle()
        requestRedraw()
    }

    func toggleRawBlink() {
        guard bundle?.hasAnyRawSibling == true else { return }
        showRaw.toggle()
        requestRedraw()
    }

    func toggleCleanView() {
        cleanView.toggle()
    }

    func setCleanView(_ on: Bool) {
        if cleanView != on { cleanView = on }
    }

    /// Space: DIPS stage blink when sibling stages exist, else raw ↔ corrected blink.
    /// Clean View lives on Tab so controls never vanish on an accidental Space press.
    func spaceAction() {
        guard let b = bundle else { return }
        if b.dipsStages.count > 1 {
            stageBlink()
        } else if b.hasAnyRawSibling {
            toggleRawBlink()
        }
    }

    var canSpaceBlink: Bool {
        guard let b = bundle else { return false }
        return b.dipsStages.count > 1 || b.hasAnyRawSibling
    }

    // MARK: Scale bar, pixel grid, mip mode, split grid

    var canShowScaleBar: Bool { bundle?.hasValidCalibration == true }

    private func toggleScaleBarPreference() {
        showScaleBar.toggle()
        UserDefaults.standard.set(showScaleBar, forKey: Keys.scaleBar)
    }

    func toggleScaleBar() {
        guard canShowScaleBar else {
            flashStatus("No physical pixel size in this file — scale bar unavailable")
            return
        }
        toggleScaleBarPreference()
        flashStatus(showScaleBar ? "Scale bar on" : "Scale bar off")
    }

    func togglePixelGrid() {
        showPixelGrid.toggle()
        UserDefaults.standard.set(showPixelGrid, forKey: Keys.pixelGrid)
        requestRedraw()
    }

    func togglePeakPreservingMip() {
        peakPreservingMip.toggle()
        UserDefaults.standard.set(peakPreservingMip, forKey: Keys.peakMip)
        flashStatus(peakPreservingMip ? "Zoomed-out view: peak-preserving max downsampling" : "Zoomed-out view: mean downsampling")
        requestRedraw()
    }

    func toggleSplitGrid() {
        guard canSplitGrid else { return }
        splitGrid.toggle()
        if splitGrid {
            rulerMode = false
            ruler = nil
        }
        cursor = nil
        if isFitMode { fit() } else { clampCenter() }
        requestRedraw()
    }

    /// Label for a split-grid tile ("488 nm", channel label, or "Composite").
    func tileLabel(_ channelIndex: Int) -> String {
        guard let b = bundle, b.channels.indices.contains(channelIndex) else { return "Composite" }
        let ch = b.channels[channelIndex]
        if let nm = ch.wavelengthNm { return "\(nm) nm" }
        return ch.label
    }

    // MARK: Ruler & line profile

    func toggleRulerMode() {
        guard bundle != nil else { return }
        if splitGrid {
            flashStatus("Ruler is unavailable in Split Grid — press G to leave the grid")
            return
        }
        rulerMode.toggle()
        if !rulerMode {
            ruler = nil
            profileHoverIndex = nil
        }
        flashStatus(rulerMode ? "Ruler: drag to measure · ⌥/Space-drag pans · Esc clears" : "Ruler off")
    }

    /// Clamps to the image and snaps to the pixel centre.
    private func rulerPoint(_ device: CGPoint) -> CGPoint? {
        guard let b = bundle else { return nil }
        let ip = imagePoint(fromDevice: device)
        let x = min(max(ip.x.rounded(.down), 0), Double(b.width - 1)) + 0.5
        let y = min(max(ip.y.rounded(.down), 0), Double(b.height - 1)) + 0.5
        return CGPoint(x: x, y: y)
    }

    func rulerBegin(device p: CGPoint) {
        guard rulerMode, let ip = rulerPoint(p) else { return }
        ruler = RulerLine(start: ip, end: ip)
        profileHoverIndex = nil
    }

    func rulerDrag(device p: CGPoint) {
        guard rulerMode, ruler != nil, let ip = rulerPoint(p) else { return }
        if ruler?.end != ip { ruler?.end = ip }
    }

    /// Esc: clear the ruler line, else leave ruler mode. Returns true when it consumed the key.
    @discardableResult
    func escapeAction() -> Bool {
        if ruler != nil {
            ruler = nil
            profileHoverIndex = nil
            return true
        }
        if rulerMode {
            rulerMode = false
            return true
        }
        if compareMode != .off {
            setCompare(.off)
            return true
        }
        if selectedCellID != nil {
            selectCell(id: nil)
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
        var um: Double?
        if b.hasValidCalibration, let sx = b.physicalSizeXUm, let sy = b.effectivePhysicalSizeYUm, sy.isFinite, sy > 0 {
            um = ((dx * sx) * (dx * sx) + (dy * sy) * (dy * sy)).squareRoot()
        }
        let angle = px > 0 ? atan2(-dy, dx) * 180 / .pi : 0
        return (px, um, angle)
    }

    /// Raw uint16 samples along the ruler (integer Bresenham walk over the displayed planes).
    var lineProfile: LineProfile? {
        guard let r = ruler, let b = bundle, !b.isLabelMask else { return nil }
        if let c = profileCache, c.ruler == r, c.generation == textureGeneration, c.raw == showRaw { return c.profile }
        let points = Self.bresenham(from: PixelCoord(x: Int(r.start.x), y: Int(r.start.y)),
                                    to: PixelCoord(x: Int(r.end.x), y: Int(r.end.y)))
        let values = b.channels.map { ch -> [UInt16] in
            let plane = (showRaw ? ch.rawPlane : nil) ?? ch.plane
            return points.map { plane.sample(x: $0.x, y: $0.y) ?? 0 }
        }
        let profile = LineProfile(points: points, values: values)
        profileCache = (r, textureGeneration, showRaw, profile)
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
        var lines = ["index,x,y," + b.channels.map { "\"\($0.label.replacingOccurrences(of: "\"", with: "'"))\"" }.joined(separator: ",")]
        lines.reserveCapacity(p.points.count + 1)
        for (i, pt) in p.points.enumerated() {
            lines.append("\(i),\(pt.x),\(pt.y)," + p.values.map { String($0[i]) }.joined(separator: ","))
        }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(lines.joined(separator: "\n") + "\n", forType: .string)
        flashStatus("Copied \(p.points.count)-point line profile as CSV")
    }

    // MARK: Per-channel display edits

    private func mutateChannel(_ i: Int, _ body: (inout ChannelDisplaySettings, LoadedChannel) -> Void) {
        guard var b = bundle, b.channels.indices.contains(i) else { return }
        body(&b.channels[i].display, b.channels[i])
        bundle = b
        requestRedraw()
    }

    func setWindow(_ i: Int, black: UInt16, white: UInt16) {
        mutateChannel(i) { d, _ in
            var lo = black
            var hi = white
            if hi <= lo {
                if lo == 65535 { lo = 65534; hi = 65535 } else { hi = lo + 1 }
            }
            d.blackPoint = lo
            d.whitePoint = hi
        }
    }

    func setGamma(_ i: Int, _ gamma: Float) {
        mutateChannel(i) { d, _ in d.gamma = min(max(gamma, 0.25), 3.0) }
    }

    func setTint(_ i: Int, _ tint: ChannelTint) {
        mutateChannel(i) { d, _ in d.tint = tint }
    }

    func autoWindow(_ i: Int) {
        mutateChannel(i) { d, ch in
            let w = HistogramMath.defaultWindow(for: ch.stats)
            d.blackPoint = w.black
            d.whitePoint = max(w.white, w.black &+ 1)
        }
    }

    func fullWindow(_ i: Int) {
        mutateChannel(i) { d, ch in
            let w = HistogramMath.fullRangeWindow(for: ch.stats)
            d.blackPoint = w.black
            d.whitePoint = max(w.white, w.black &+ 1)
        }
    }

    func autoWindowAll() {
        guard var b = bundle else { return }
        if b.isStandardRGB {
            flashStatus("RGB photo kept linear — use a channel's 1–99% to stretch it explicitly")
            return
        }
        for i in b.channels.indices {
            let w = HistogramMath.defaultWindow(for: b.channels[i].stats)
            b.channels[i].display.blackPoint = w.black
            b.channels[i].display.whitePoint = max(w.white, w.black &+ 1)
            b.channels[i].display.gamma = 1.0
        }
        bundle = b
        flashStatus("Auto 1–99% applied to all channels")
        requestRedraw()
    }

    func toggleVisibility(_ i: Int) {
        mutateChannel(i) { d, _ in d.isVisible.toggle() }
    }

    func isSoloed(_ i: Int) -> Bool {
        guard let b = bundle, b.channels.count > 1, b.channels.indices.contains(i) else { return false }
        return b.channels.enumerated().allSatisfy { $0.offset == i ? $0.element.display.isVisible : !$0.element.display.isVisible }
    }

    /// Solo a channel; soloing the already-soloed channel restores all channels.
    func solo(_ i: Int) {
        guard var b = bundle, b.channels.indices.contains(i) else { return }
        let restore = isSoloed(i)
        for j in b.channels.indices { b.channels[j].display.isVisible = restore || j == i }
        bundle = b
        requestRedraw()
    }

    // MARK: Export / copy

    private var exportScaleBar: Bool { showScaleBar && canShowScaleBar }

    func copyCompositeToPasteboard() {
        guard let b = bundle else { return }
        let raw = showRaw
        let clip = showClipOverlay
        let masks = showMasks && (b.hasMaskOverlay || b.isLabelMask)
        let bar = exportScaleBar
        Task {
            do {
                // Render AND PNG-encode off the main thread; only the pasteboard write happens on the main actor.
                let (png, w, h) = try await Task.detached(priority: .userInitiated) { () throws -> (Data, Int, Int) in
                    let image = try HeadlessExporter.renderCGImage(bundle: b, showRaw: raw, showClipOverlay: clip,
                                                                   showMasks: masks, showScaleBar: bar)
                    let data = NSMutableData()
                    guard let dest = CGImageDestinationCreateWithData(data as CFMutableData, UTType.png.identifier as CFString, 1, nil) else {
                        throw FieldglassError.exportFailed("PNG encoding failed")
                    }
                    CGImageDestinationAddImage(dest, image, nil)
                    guard CGImageDestinationFinalize(dest) else { throw FieldglassError.exportFailed("PNG encoding failed") }
                    return (data as Data, image.width, image.height)
                }.value
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setData(png, forType: .png)
                flashStatus("Copied \(w) × \(h) composite to clipboard")
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    func presentExportPanel() {
        guard let b = bundle else { return }
        let isGrid = splitGrid && b.channels.count >= 2 && !b.isLabelMask
        let diffPartner = activeCompare == .difference ? compareBundle : nil
        let panel = NSSavePanel()
        panel.title = isGrid ? "Export Split-Grid PNG" : (diffPartner != nil ? "Export Stage Residual PNG" : "Export Composite PNG")
        panel.allowedContentTypes = [.png]
        panel.canCreateDirectories = true
        panel.directoryURL = b.sourceDirectory
        let suffix = isGrid ? "_split_grid" : (diffPartner != nil ? "_residual" : (showRaw ? "_raw" : "_composite"))
        panel.nameFieldStringValue = "\(b.title)\(suffix).png"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let raw = showRaw
        let clip = showClipOverlay
        let masks = showMasks && (b.hasMaskOverlay || b.isLabelMask)
        let bar = exportScaleBar
        let seams = showStitchSeams
        let gain = diffGain
        Task {
            do {
                try await Task.detached(priority: .userInitiated) {
                    if isGrid {
                        try HeadlessExporter.exportSplitGridPNG(bundle: b, to: url, showRaw: raw,
                                                                showClipOverlay: clip, showMasks: masks, showScaleBar: bar)
                    } else if let partner = diffPartner {
                        try HeadlessExporter.exportStageDifferencePNG(current: b, partner: partner, to: url,
                                                                      gain: gain, showScaleBar: bar)
                    } else {
                        try HeadlessExporter.exportPNG(bundle: b, to: url, showRaw: raw, showClipOverlay: clip,
                                                       showMasks: masks, showScaleBar: bar, showStitchSeams: seams)
                    }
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

    /// LUT shared by every channel, or nil when channels differ.
    var uniformLUT: ChannelLUT? {
        guard let luts = bundle?.channels.map(\.display.lut), let first = luts.first else { return nil }
        return luts.allSatisfy { $0 == first } ? first : nil
    }

    var isLogGammaAll: Bool {
        guard let b = bundle, !b.channels.isEmpty else { return false }
        return b.channels.allSatisfy { abs($0.display.gamma - WindowPreset.logGamma) < 0.001 }
    }

    func setLUT(_ i: Int, _ lut: ChannelLUT) {
        guard var b = bundle, b.channels.indices.contains(i) else { return }
        b.channels[i].display.lut = lut
        bundle = b
        requestRedraw()
    }

    func setLUTAll(_ lut: ChannelLUT) {
        guard var b = bundle else { return }
        for i in b.channels.indices { b.channels[i].display.lut = lut }
        bundle = b
        requestRedraw()
    }

    /// Tint → Gray → Fire → Viridis → Cyan Hot → Inv → Tint, applied to all channels.
    func cycleLUT() {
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
        return (w.black, max(w.white, w.black &+ 1))
    }

    func applyPreset(_ preset: WindowPreset, channel i: Int) {
        guard var b = bundle, b.channels.indices.contains(i) else { return }
        let w = Self.window(preset, stats: b.channels[i].stats)
        b.channels[i].display.blackPoint = w.black
        b.channels[i].display.whitePoint = w.white
        b.channels[i].display.gamma = preset == .log ? WindowPreset.logGamma : 1.0
        bundle = b
        requestRedraw()
    }

    func applyPresetAll(_ preset: WindowPreset) {
        guard let b = bundle else { return }
        if b.isStandardRGB, preset != .full {
            flashStatus("RGB photo kept linear — stretch individual R/G/B channels in the full window")
            return
        }
        if b.isStandardRGB {
            resetLinearAll()
            return
        }
        for i in b.channels.indices { applyPreset(preset, channel: i) }
        flashStatus("\(preset.rawValue) applied to all channels")
    }

    /// L: toggle Log γ 0.45 ↔ 1.0 on all channels (window untouched).
    func toggleLogGamma() {
        guard var b = bundle else { return }
        let target: Float = isLogGammaAll ? 1.0 : WindowPreset.logGamma
        for i in b.channels.indices { b.channels[i].display.gamma = target }
        bundle = b
        flashStatus(target == 1 ? "Linear γ 1.00" : "Log γ 0.45")
        requestRedraw()
    }

    /// True photo colours: 0–65535, γ 1 (undoes any stretch on a standard RGB TIFF).
    func resetLinear(_ i: Int) {
        guard var b = bundle, b.channels.indices.contains(i) else { return }
        b.channels[i].display.blackPoint = 0
        b.channels[i].display.whitePoint = 65535
        b.channels[i].display.gamma = 1
        bundle = b
        requestRedraw()
    }

    func resetLinearAll() {
        guard let b = bundle else { return }
        for i in b.channels.indices { resetLinear(i) }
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
            parts.append("uint16")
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

    /// ← / →: open the previous / next TIFF in the same folder (wraps around).
    func stepFolder(by delta: Int) {
        guard !folderTIFFs.isEmpty else { return }
        let count = folderTIFFs.count
        let base = folderIndex ?? (delta > 0 ? -1 : 0)
        let next = ((base + delta) % count + count) % count
        guard next != folderIndex else { return }
        reload(urls: [folderTIFFs[next]])
    }

    func openActiveInFiji() {
        let urls = activeFileURLs
        guard !urls.isEmpty, let b = bundle else {
            flashStatus("Nothing loaded to send to Fiji")
            return
        }
        let soloIdx = b.channels.indices.first(where: { isSoloed($0) })
        let activeChannels = soloIdx.map { [b.channels[$0]] } ?? b.channels
        let specs = activeChannels.map { ch -> FijiOpenRequest.ChannelSpec in
            let info = FijiOpenRequest.lutInfo(for: ch.display)
            return FijiOpenRequest.ChannelSpec(
                black: ch.display.blackPoint,
                white: ch.display.whitePoint,
                lutName: info.name,
                mergeSlot: info.mergeSlot,
                isVisible: ch.display.isVisible
            )
        }
        let request = FijiOpenRequest(
            urls: urls,
            title: b.title,
            channels: specs,
            physicalSizeXUm: b.physicalSizeXUm,
            currentZOneBased: b.stackDimensions?.hasZ == true && !isMIP ? (displayZ + 1) : nil,
            isLabelMask: b.isLabelMask
        )
        FijiBridge.open(request: request) { [weak self] message, isError in
            if isError { self?.errorMessage = message } else { self?.flashStatus(message) }
        }
    }
}

// MARK: - DIPS: masks, Z/T hyperstack, pipeline stages

extension AppModel {
    /// 0 off, 1 Cellpose overlay on fluorescence, 2 standalone label mask.
    var maskOverlayMode: Int {
        guard let b = bundle else { return 0 }
        if b.isLabelMask { return 2 }
        return b.hasMaskOverlay && showMasks ? 1 : 0
    }

    func toggleMasks() {
        guard let b = bundle, b.hasMaskOverlay else { return }
        showMasks.toggle()
        flashStatus(showMasks ? "Segmentation masks on (\(b.maskCellCount) cells)" : "Segmentation masks off")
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
        stopCine()
        requestSlice(z: min(max(displayZ + delta, 0), d.sizeZ - 1), t: displayT, mip: false)
    }

    func stepT(_ delta: Int) {
        guard let d = bundle?.stackDimensions, d.hasT else { return }
        stopCine()
        requestSlice(z: displayZ, t: min(max(displayT + delta, 0), d.sizeT - 1), mip: isMIP)
    }

    func setZ(_ z: Int) {
        guard let d = bundle?.stackDimensions, d.hasZ else { return }
        let clamped = min(max(z, 0), d.sizeZ - 1)
        guard clamped != displayZ || isMIP else { return }
        stopCine()
        requestSlice(z: clamped, t: displayT, mip: false)
    }

    func setT(_ t: Int) {
        guard let d = bundle?.stackDimensions, d.hasT else { return }
        let clamped = min(max(t, 0), d.sizeT - 1)
        guard clamped != displayT else { return }
        stopCine()
        requestSlice(z: displayZ, t: clamped, mip: isMIP)
    }

    func toggleMIP() {
        guard let d = bundle?.stackDimensions, d.hasZ else { return }
        stopCine()
        requestSlice(z: displayZ, t: displayT, mip: !d.isMIP)
    }

    /// Coalesced slice load: rapid scrubbing only ever installs the latest requested Z/T.
    /// Display windows, gamma, LUTs, visibility, zoom and pan are preserved.
    private func requestSlice(z: Int, t: Int, mip: Bool) {
        guard bundle != nil else { return }
        // A Z/T/MIP change supersedes any in-flight stage switch (it would land at the old position).
        cancelStageLoad()
        pendingZ = z
        pendingT = t
        isSliceLoading = true
        isMIPComputing = mip
        let token = nextSliceToken()
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(24)) // let a slider drag settle
            guard let self, self.isCurrentSlice(token), let base = self.bundle else { return }
            let result = await Task.detached(priority: .userInitiated) { () -> Result<ChannelBundle, any Error> in
                Result { try ChannelLoader.loadSlice(of: base, zIndex: z, tIndex: t, mip: mip) }
            }.value
            guard self.isCurrentSlice(token) else { return }
            self.finishSlice(result)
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
        stageToken += 1
        let token = stageToken
        isStageLoading = true
        let urls = stage.urls
        let z = b.stackDimensions?.hasZ == true ? displayZ : nil
        let t = displayT
        let mip = isMIP
        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) { () -> Result<ChannelBundle, any Error> in
                Result { try ChannelLoader.load(urls: urls, zIndex: z, tIndex: t, mip: mip) }
            }.value
            guard let self, token == self.stageToken else { return }
            self.finishStage(result, displayName: stage.displayName)
        }
    }

    /// The cached partner is only valid for the same stage at the same Z / T / MIP as the current bundle.
    func hasValidStageCache(for token: String? = nil) -> Bool {
        guard let cached = stageCache, let b = bundle else { return false }
        if let token, cached.bundle.dipsStages.first(where: \.isCurrent)?.token != token { return false }
        let now = Self.stageKey(b)
        return cached.key.z == now.z && cached.key.t == now.t && cached.key.isMIP == now.isMIP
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

    // MARK: Cine playback (Z / T)

    var canPlayCine: Bool {
        guard let d = bundle?.stackDimensions else { return false }
        return d.hasT || (d.hasZ && !d.isMIP)
    }

    func toggleCine() {
        if isPlaying { stopCine() } else { startCine() }
    }

    func setCineFPS(_ fps: Int) {
        cineFPS = min(max(fps, 1), 30)
        UserDefaults.standard.set(cineFPS, forKey: "FGCineFPS")
    }

    func stopCine() {
        cineToken += 1
        if isPlaying { isPlaying = false }
    }

    /// Plays T (or Z when there is no T). Each frame waits for the previous slice to be installed,
    /// so slow disks drop the frame rate instead of piling up decode tasks.
    func startCine() {
        guard canPlayCine else { return }
        cineToken += 1
        let token = cineToken
        isPlaying = true
        Task { [weak self] in
            while true {
                let fps = self?.cineFPS ?? 8
                try? await Task.sleep(for: .milliseconds(max(1000 / max(fps, 1), 16)))
                guard let model = self, model.cineToken == token else { return }
                while model.isSliceLoading {
                    try? await Task.sleep(for: .milliseconds(6))
                    guard model.cineToken == token else { return }
                }
                guard model.advanceCineFrame() else {
                    model.stopCine()
                    return
                }
            }
        }
    }

    private func advanceCineFrame() -> Bool {
        guard let d = bundle?.stackDimensions else { return false }
        if d.hasT {
            requestSlice(z: displayZ, t: (displayT + 1) % d.sizeT, mip: isMIP)
            return true
        }
        if d.hasZ, !isMIP {
            requestSlice(z: (displayZ + 1) % d.sizeZ, t: displayT, mip: false)
            return true
        }
        return false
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
}

extension ChannelTint {
    var color: Color { Color(red: Double(r), green: Double(g), blue: Double(b)) }
}
