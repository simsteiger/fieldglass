import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - Multi-FOV Publication Figure Composer Types

public enum MultiFOVLayoutMode: String, CaseIterable, Identifiable, Sendable {
    case horizontalStrip = "1 × N Strip"
    case grid = "2 × N Grid"
    case conditionByChannels = "FOV × Channels + Merge"

    public var id: String { rawValue }
}

public enum FigureBackgroundTheme: String, CaseIterable, Identifiable, Sendable {
    case dark = "Dark (Slides)"
    case white = "White (Print)"

    public var id: String { rawValue }
}

/// Backwards-compatible alias for `ZProjectionKind` used by `MultiFOVPanelItem`.
public typealias ZProjectionMode = ZProjectionKind

public struct MultiFOVPanelItem: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let url: URL
    public var title: String            // e.g. "Control", "Treated (10 µM)"
    public var panelLetter: String      // "A", "B", "C"...
    /// Optional multi-file channel URLs for split-file FOVs (defaults to `[url]` when empty).
    public var sourceURLs: [URL]
    /// Optional 0-based Z slice index to load for hyperstacks.
    public var sliceZ: Int?
    /// Optional 0-based T frame index to load for time-series hyperstacks.
    public var sliceT: Int?
    /// Optional Z-projection mode (`nil` loads single Z plane; non-nil projects across Z).
    public var zProjectionMode: ZProjectionMode?
    /// Optional 0-based inclusive Z-slab substack range (`nil` projects across full `0...(sizeZ - 1)`).
    public var zProjectionRange: ClosedRange<Int>?
    /// Optional pixel crop rectangle in full-FOV image coordinates (`nil` = full image).
    public var cropRect: ExportCropRect?
    /// Optional human-readable crop/ROI label (e.g. `"ROI-001"`, `"Cell #42"`, `"Center 50%"`).
    public var cropLabel: String?

    public init(
        id: UUID = UUID(),
        url: URL,
        title: String,
        panelLetter: String,
        sourceURLs: [URL] = [],
        sliceZ: Int? = nil,
        sliceT: Int? = nil,
        zProjectionMode: ZProjectionMode? = nil,
        zProjectionRange: ClosedRange<Int>? = nil,
        cropRect: ExportCropRect? = nil,
        cropLabel: String? = nil
    ) {
        self.id = id
        self.url = url
        self.title = title
        self.panelLetter = panelLetter
        self.sourceURLs = sourceURLs
        self.sliceZ = sliceZ
        self.sliceT = sliceT
        self.zProjectionMode = zProjectionMode
        self.zProjectionRange = zProjectionRange
        self.cropRect = cropRect
        self.cropLabel = cropLabel
    }
}

public struct MultiFOVFigureConfig: Equatable, Sendable {
    public var layout: MultiFOVLayoutMode = .horizontalStrip
    public var theme: FigureBackgroundTheme = .white
    public var lockContrast: Bool = true
    public var showPanelLetters: Bool = true
    public var showTitles: Bool = true
    public var showChannelLegend: Bool = true
    public var showScaleBar: Bool = true
    public var scaleBarOnAllPanels: Bool = false // false = last/first panel only, true = every panel
    public var tileEdgePx: Int = 640             // Output pixels per panel edge (preview 320, export 640/1024)
    public var dpi: Int = 300
    public var gapPx: Int = 14
    public var showCropCalloutBoxes: Bool = true

    public init(
        layout: MultiFOVLayoutMode = .horizontalStrip,
        theme: FigureBackgroundTheme = .white,
        lockContrast: Bool = true,
        showPanelLetters: Bool = true,
        showTitles: Bool = true,
        showChannelLegend: Bool = true,
        showScaleBar: Bool = true,
        scaleBarOnAllPanels: Bool = false,
        tileEdgePx: Int = 640,
        dpi: Int = 300,
        gapPx: Int = 14,
        showCropCalloutBoxes: Bool = true
    ) {
        self.layout = layout
        self.theme = theme
        self.lockContrast = lockContrast
        self.showPanelLetters = showPanelLetters
        self.showTitles = showTitles
        self.showChannelLegend = showChannelLegend
        self.showScaleBar = showScaleBar
        self.scaleBarOnAllPanels = scaleBarOnAllPanels
        self.tileEdgePx = tileEdgePx
        self.dpi = dpi
        self.gapPx = gapPx
        self.showCropCalloutBoxes = showCropCalloutBoxes
    }
}

// MARK: - Multi-FOV Publication Figure Engine (PNG & Vector-Crisp PDF)

public enum MultiFOVFigureEngine {
    public static let maxPanels = 8

    /// Decodes `items` (bounded to 1...8 FOVs), applies `referenceRecipe` identically when `config.lockContrast == true`,
    /// and composites them into a crisp `CGImage` (for preview & PNG export).
    public static func renderFigureCGImage(
        items: [MultiFOVPanelItem],
        referenceRecipe: DisplayRecipe?,
        config: MultiFOVFigureConfig,
        onProgress: (@Sendable (Int, Int, String) -> Void)? = nil
    ) async throws -> CGImage {
        let bounded = Array(items.prefix(maxPanels))
        guard !bounded.isEmpty else {
            throw FieldglassError.emptyInput
        }

        let scene = try await prepareScene(
            items: bounded,
            referenceRecipe: referenceRecipe,
            config: config,
            onProgress: onProgress
        )

        try Task.checkCancellation()
        onProgress?(bounded.count, bounded.count, "Compositing publication figure…")

        return try await runDetachedCancellable(priority: .userInitiated) {
            try renderSceneToCGImage(scene)
        }
    }

    /// Renders the exact same publication figure as a vector-crisp PDF document (true vector typography, scale bars,
    /// panel letters, and embedded lossless imagery at target `config.dpi`!) ready for Illustrator / Affinity / Nature!
    public static func renderFigurePDFData(
        items: [MultiFOVPanelItem],
        referenceRecipe: DisplayRecipe?,
        config: MultiFOVFigureConfig,
        onProgress: (@Sendable (Int, Int, String) -> Void)? = nil
    ) async throws -> Data {
        let bounded = Array(items.prefix(maxPanels))
        guard !bounded.isEmpty else {
            throw FieldglassError.emptyInput
        }

        let scene = try await prepareScene(
            items: bounded,
            referenceRecipe: referenceRecipe,
            config: config,
            onProgress: onProgress
        )

        try Task.checkCancellation()
        onProgress?(bounded.count, bounded.count, "Generating vector PDF…")

        return try await runDetachedCancellable(priority: .userInitiated) {
            try renderSceneToPDFData(scene)
        }
    }

    /// Clears the in-memory decoded FOV bundle cache (e.g. after external files change on disk).
    public static func clearDecodedFOVCache() {
        decodedFOVCache.clear()
    }

    // MARK: - Internal Prepared Scene Structures

    private struct LegendChannelEntry: Sendable {
        let index: Int
        let wavelengthNm: Int?
        let label: String
        let columnTitle: String
        let display: ChannelDisplaySettings
    }

    private struct ScaleBarPlacement: Sendable {
        let spec: ScaleBarSpec
        let scalePxPerImagePx: Double
        let physicalSizeXUm: Double
        let invertedLightBackground: Bool
    }

    private struct CropCalloutBox: Sendable {
        let rect: ExportCropRect
        let label: String
        let fullWidth: Int
        let fullHeight: Int
    }

    private struct TileSlot: Sendable {
        let frame: CGRect
        let imageDrawRect: CGRect
        let image: CGImage?
        let headerLetter: String?
        let headerTitle: String?
        let scaleBar: ScaleBarPlacement?
        let calloutBoxes: [CropCalloutBox]
    }

    private struct ColumnHeaderSlot: Sendable {
        let rect: CGRect
        let title: String
        let isComposite: Bool
        let display: ChannelDisplaySettings?
    }

    private struct RowHeaderSlot: Sendable {
        let rect: CGRect
        let letter: String?
        let title: String?
    }

    private struct PreparedScene: Sendable {
        let canvasWidth: Int
        let canvasHeight: Int
        let config: MultiFOVFigureConfig
        let tiles: [TileSlot]
        let columnHeaders: [ColumnHeaderSlot]
        let rowHeaders: [RowHeaderSlot]
        let legendEntries: [LegendChannelEntry]
        let legendRect: CGRect?
        let contrastNote: String?
    }

    private struct LoadedFOV: Sendable {
        let item: MultiFOVPanelItem
        let bundle: ChannelBundle
        let matchedRecipeIndices: Set<Int>
        let appliedCrop: ExportCropRect?
        let fullWidth: Int
        let fullHeight: Int
        let canonicalSourcePaths: [String]
    }

    internal struct FOVCacheKey: Hashable, Sendable {
        let paths: [String]
        let stamps: [String]
        let sliceZ: Int?
        let sliceT: Int
        let zProjectionMode: ZProjectionMode?
        let zProjectionRange: ClosedRange<Int>?
    }

    internal final class DecodedFOVCache: @unchecked Sendable {
        static let defaultMaxTotalBytes = 512 * 1024 * 1024 // 512 MB strict memory budget

        private struct CacheEntry {
            let bundle: ChannelBundle
            let byteCount: Int
        }

        private let lock = NSLock()
        private var entries: [FOVCacheKey: CacheEntry] = [:]
        private var lruOrder: [FOVCacheKey] = []
        private var totalBytes: Int = 0
        private let capacity: Int
        let maxTotalBytes: Int

        init(capacity: Int = 16, maxTotalBytes: Int = DecodedFOVCache.defaultMaxTotalBytes) {
            self.capacity = max(1, capacity)
            self.maxTotalBytes = max(1, maxTotalBytes)
        }

        static func estimatedByteCount(for bundle: ChannelBundle) -> Int {
            var bytes = 0
            for ch in bundle.channels {
                bytes += ch.plane.pixels.count * MemoryLayout<UInt16>.stride
                if let raw = ch.rawPlane {
                    bytes += raw.pixels.count * MemoryLayout<UInt16>.stride
                }
            }
            if let mask16 = bundle.maskPlane {
                bytes += mask16.pixels.count * MemoryLayout<UInt16>.stride
            }
            if let mask32 = bundle.maskPlane32 {
                bytes += mask32.labels.count * MemoryLayout<UInt32>.stride
            }
            return bytes
        }

        var currentTotalBytes: Int {
            lock.lock()
            defer { lock.unlock() }
            return totalBytes
        }

        var count: Int {
            lock.lock()
            defer { lock.unlock() }
            return entries.count
        }

        func get(_ key: FOVCacheKey) -> ChannelBundle? {
            lock.lock()
            defer { lock.unlock() }
            guard let hit = entries[key] else { return nil }
            if let idx = lruOrder.firstIndex(of: key) {
                lruOrder.remove(at: idx)
                lruOrder.append(key)
            }
            return hit.bundle
        }

        func set(_ bundle: ChannelBundle, for key: FOVCacheKey) {
            let entryBytes = Self.estimatedByteCount(for: bundle)
            lock.lock()
            defer { lock.unlock() }

            if let existing = entries.removeValue(forKey: key) {
                totalBytes = max(0, totalBytes - existing.byteCount)
                if let idx = lruOrder.firstIndex(of: key) {
                    lruOrder.remove(at: idx)
                }
            }

            // Never hoard past the strict memory budget: if a single huge bundle exceeds maxTotalBytes,
            // evict stale entries to free memory and skip retaining the oversized bundle.
            if entryBytes > maxTotalBytes {
                entries.removeAll()
                lruOrder.removeAll()
                totalBytes = 0
                return
            }

            // Evict LRU entries whenever inserting would exceed capacity or maxTotalBytes.
            while !lruOrder.isEmpty && (lruOrder.count >= capacity || totalBytes + entryBytes > maxTotalBytes) {
                let oldest = lruOrder.removeFirst()
                if let removed = entries.removeValue(forKey: oldest) {
                    totalBytes = max(0, totalBytes - removed.byteCount)
                }
            }

            entries[key] = CacheEntry(bundle: bundle, byteCount: entryBytes)
            lruOrder.append(key)
            totalBytes += entryBytes
        }

        func clear() {
            lock.lock()
            defer { lock.unlock() }
            entries.removeAll()
            lruOrder.removeAll()
            totalBytes = 0
        }
    }

    private static let decodedFOVCache = DecodedFOVCache()

    private static func runDetachedCancellable<T: Sendable>(
        priority: TaskPriority = .userInitiated,
        _ operation: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        let worker = Task.detached(priority: priority) {
            try Task.checkCancellation()
            return try operation()
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    private static func canonicalSourcePaths(for item: MultiFOVPanelItem) -> [String] {
        let effectiveURLs = item.sourceURLs.isEmpty ? [item.url] : item.sourceURLs
        return effectiveURLs.map { $0.standardizedFileURL.resolvingSymlinksInPath().path }
    }

    private static func cacheKey(for item: MultiFOVPanelItem) -> (key: FOVCacheKey, urls: [URL], tIndex: Int) {
        let effectiveURLs = item.sourceURLs.isEmpty ? [item.url] : item.sourceURLs
        let tIndex = max(0, item.sliceT ?? 0)
        let fm = FileManager.default
        let paths = canonicalSourcePaths(for: item)
        var stamps: [String] = []
        stamps.reserveCapacity(paths.count)
        for stdPath in paths {
            if let attrs = try? fm.attributesOfItem(atPath: stdPath) {
                let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSinceReferenceDate ?? 0
                let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
                stamps.append("\(mtime.bitPattern):\(size)")
            } else {
                stamps.append("missing")
            }
        }
        let key = FOVCacheKey(
            paths: paths,
            stamps: stamps,
            sliceZ: item.sliceZ,
            sliceT: tIndex,
            zProjectionMode: item.zProjectionMode,
            zProjectionRange: item.zProjectionMode != nil ? item.zProjectionRange : nil
        )
        return (key, effectiveURLs, tIndex)
    }

    private static func loadCachedRawBundle(for item: MultiFOVPanelItem) throws -> ChannelBundle {
        if Task.isCancelled { throw CancellationError() }
        let info = cacheKey(for: item)
        if let cached = decodedFOVCache.get(info.key) {
            return cached
        }
        if Task.isCancelled { throw CancellationError() }

        let rawBundle: ChannelBundle
        if let proj = item.zProjectionMode {
            if proj == .max && item.zProjectionRange == nil {
                rawBundle = try ChannelLoader.load(
                    urls: info.urls,
                    zIndex: item.sliceZ,
                    tIndex: info.tIndex,
                    mip: true,
                    includeDIPSContext: false
                )
            } else {
                let base = try ChannelLoader.load(
                    urls: info.urls,
                    zIndex: item.sliceZ,
                    tIndex: info.tIndex,
                    mip: false,
                    includeDIPSContext: false
                )
                if Task.isCancelled { throw CancellationError() }
                if let dims = base.stackDimensions, dims.sizeZ > 1 {
                    rawBundle = try ChannelLoader.loadSlice(
                        of: base,
                        zIndex: item.sliceZ ?? dims.currentZ,
                        tIndex: info.tIndex,
                        mip: true,
                        projectionKind: proj,
                        zRange: item.zProjectionRange
                    )
                } else {
                    rawBundle = base
                }
            }
        } else {
            rawBundle = try ChannelLoader.load(
                urls: info.urls,
                zIndex: item.sliceZ,
                tIndex: info.tIndex,
                mip: false,
                includeDIPSContext: false
            )
        }

        if Task.isCancelled { throw CancellationError() }
        decodedFOVCache.set(rawBundle, for: info.key)
        return rawBundle
    }

    // MARK: - Step 1: Decode, Contrast Lock & Layout Planning

    private static func prepareScene(
        items: [MultiFOVPanelItem],
        referenceRecipe: DisplayRecipe?,
        config: MultiFOVFigureConfig,
        onProgress: (@Sendable (Int, Int, String) -> Void)?
    ) async throws -> PreparedScene {
        let total = items.count
        return try await runDetachedCancellable(priority: .userInitiated) {
            var loaded: [LoadedFOV] = []
            loaded.reserveCapacity(total)

            var effectiveRecipe = referenceRecipe

            for (idx, item) in items.enumerated() {
                if Task.isCancelled { throw CancellationError() }
                let label = item.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? item.url.lastPathComponent
                    : item.title
                onProgress?(idx, total, "Loading \(label) (\(idx + 1)/\(total))…")

                let rawBundle = try loadCachedRawBundle(for: item)
                if Task.isCancelled { throw CancellationError() }
                if effectiveRecipe == nil && config.lockContrast {
                    effectiveRecipe = DisplayRecipe.capture(from: rawBundle)
                }

                let applied = applyDisplayPolicy(
                    to: rawBundle,
                    recipe: effectiveRecipe,
                    lockContrast: config.lockContrast
                )
                let fullWidth = applied.bundle.width
                let fullHeight = applied.bundle.height
                let finalBundle: ChannelBundle
                let appliedCrop: ExportCropRect?
                if let rawCrop = item.cropRect {
                    let clamped = rawCrop.clamped(toWidth: fullWidth, height: fullHeight)
                    if !clamped.coversFullImage(width: fullWidth, height: fullHeight) {
                        finalBundle = HeadlessExporter.cropBundle(applied.bundle, to: clamped, recomputeStats: false)
                        appliedCrop = clamped
                    } else {
                        finalBundle = applied.bundle
                        appliedCrop = nil
                    }
                } else {
                    finalBundle = applied.bundle
                    appliedCrop = nil
                }

                loaded.append(LoadedFOV(
                    item: item,
                    bundle: finalBundle,
                    matchedRecipeIndices: applied.matchedIndices,
                    appliedCrop: appliedCrop,
                    fullWidth: fullWidth,
                    fullHeight: fullHeight,
                    canonicalSourcePaths: canonicalSourcePaths(for: item)
                ))
            }

            if Task.isCancelled { throw CancellationError() }
            onProgress?(total, total, "Rendering panels…")
            return try buildPreparedScene(loaded: loaded, config: config)
        }
    }

    private static func applyDisplayPolicy(
        to bundle: ChannelBundle,
        recipe: DisplayRecipe?,
        lockContrast: Bool
    ) -> (bundle: ChannelBundle, matchedIndices: Set<Int>) {
        guard !bundle.isLabelMask else { return (bundle, []) }

        if lockContrast, let recipe {
            var applied = bundle
            var matchedIndices = Set<Int>()
            for i in applied.channels.indices {
                let original = bundle.channels[i]
                if let match = matchRecipeChannel(for: original, at: i, in: recipe) {
                    applied.channels[i].display = match.displaySettings
                    matchedIndices.insert(i)
                }
            }
            return (applied, matchedIndices)
        }

        // Unlocked per-FOV auto-contrast (1–99%), preserving recipe tints, LUTs & channel visibility when available
        var out = bundle
        for i in out.channels.indices {
            let ch = out.channels[i]
            if let recipe {
                let match = matchRecipeChannel(for: ch, at: i, in: recipe)
                if let match {
                    out.channels[i].display.tint = match.tint
                    out.channels[i].display.lut = match.lut
                    out.channels[i].display.isVisible = match.isVisible
                    out.channels[i].display.customLUTName = match.customLUTName
                    out.channels[i].display.customLUTPath = match.customLUTPath
                }
            }
            if !out.isStandardRGB {
                let lo = ch.stats.p01
                let hi = ch.stats.p99 > lo ? ch.stats.p99 : max(ch.stats.maxValue, min(65534, lo) + 1)
                out.channels[i].display.blackPoint = lo
                out.channels[i].display.whitePoint = max(hi, min(65534, lo) + 1)
                out.channels[i].display.gamma = 1.0
            }
        }
        return (out, [])
    }

    private static func matchRecipeChannel(
        for channel: LoadedChannel,
        at index: Int,
        in recipe: DisplayRecipe
    ) -> DisplayRecipeChannel? {
        if let nm = channel.wavelengthNm {
            if let byNm = recipe.channels.first(where: { $0.wavelengthNm == nm }) {
                return byNm
            }
            // When both target and recipe have known wavelengths and none match, never fall back across fluorophores.
            if recipe.channels.contains(where: { $0.wavelengthNm != nil }) {
                return nil
            }
        }
        if !channel.label.isEmpty,
           let byLabel = recipe.channels.first(where: {
               ($0.wavelengthNm == nil || channel.wavelengthNm == nil || $0.wavelengthNm == channel.wavelengthNm)
                   && !$0.label.isEmpty && $0.label == channel.label
           }) {
            return byLabel
        }
        if recipe.channels.indices.contains(index),
           (channel.wavelengthNm == nil || recipe.channels[index].wavelengthNm == nil) {
            return recipe.channels[index]
        }
        return nil
    }

    private static func buildPreparedScene(
        loaded: [LoadedFOV],
        config: MultiFOVFigureConfig
    ) throws -> PreparedScene {
        guard let first = loaded.first else {
            throw FieldglassError.emptyInput
        }

        let tileEdge = max(128, min(2048, config.tileEdgePx))
        let gap = max(4, min(64, config.gapPx))
        let outerPad = max(16, Int((Double(tileEdge) * 0.045).rounded()))

        // Determine canonical tile aspect ratio from the first FOV
        let firstW = max(1, first.bundle.width)
        let firstH = max(1, first.bundle.height)
        let aspect = Double(firstW) / Double(firstH)
        let tileW: Int
        let tileH: Int
        if aspect >= 1.0 {
            tileW = tileEdge
            tileH = max(96, Int((Double(tileEdge) / min(aspect, 2.5)).rounded()))
        } else {
            tileH = tileEdge
            tileW = max(96, Int((Double(tileEdge) * max(aspect, 0.4)).rounded()))
        }

        // Canonical visible channel descriptors for legend and Conditions × Channels mode
        let legendEntries = extractLegendChannels(from: first.bundle)

        // Typography scale derived cleanly from tile size
        let scaleRef = CGFloat(min(tileW, tileH))
        let panelHeaderH: CGFloat = (config.showPanelLetters || config.showTitles)
            ? max(24.0, (scaleRef * 0.072).rounded())
            : 0.0
        let colHeaderH: CGFloat = max(26.0, (scaleRef * 0.074).rounded())

        let showLegendBar = config.showChannelLegend && !legendEntries.isEmpty

        // Only claim "Identical contrast (B/W/γ locked)" when EVERY drawn channel across the
        // figure actually matched the shared locked display recipe (and >= 2 FOVs drew matched imagery).
        let allDrawnChannelsMatched: Bool = {
            guard loaded.count >= 2, config.lockContrast else { return false }

            func drawnIndices(in bundle: ChannelBundle) -> [Int] {
                guard !bundle.isLabelMask, !bundle.isStandardRGB else { return [] }
                let vis = bundle.channels.indices.filter { bundle.channels[$0].display.isVisible }
                return vis.isEmpty ? Array(bundle.channels.indices) : vis
            }

            switch config.layout {
            case .horizontalStrip, .grid:
                var matchedFOVCount = 0
                for fov in loaded {
                    let drawn = drawnIndices(in: fov.bundle)
                    guard !drawn.isEmpty else { return false }
                    if !drawn.allSatisfy({ fov.matchedRecipeIndices.contains($0) }) {
                        return false
                    }
                    matchedFOVCount += 1
                }
                return matchedFOVCount >= 2

            case .conditionByChannels:
                if legendEntries.isEmpty {
                    var matchedFOVCount = 0
                    for fov in loaded {
                        let drawn = drawnIndices(in: fov.bundle)
                        guard !drawn.isEmpty else { return false }
                        if !drawn.allSatisfy({ fov.matchedRecipeIndices.contains($0) }) {
                            return false
                        }
                        matchedFOVCount += 1
                    }
                    return matchedFOVCount >= 2
                }
                let includeMerge = legendEntries.count >= 2 && !first.bundle.isLabelMask && !first.bundle.isStandardRGB
                var matchedFOVCount = 0
                for fov in loaded {
                    var fovDrewMatched = false
                    for chEntry in legendEntries {
                        if let matchIdx = matchBundleChannelIndex(for: chEntry, in: fov.bundle) {
                            guard fov.matchedRecipeIndices.contains(matchIdx) else { return false }
                            fovDrewMatched = true
                        }
                    }
                    if includeMerge {
                        let mergeDrawn = drawnIndices(in: fov.bundle)
                        guard !mergeDrawn.isEmpty else { return false }
                        if !mergeDrawn.allSatisfy({ fov.matchedRecipeIndices.contains($0) }) {
                            return false
                        }
                        fovDrewMatched = true
                    }
                    if fovDrewMatched { matchedFOVCount += 1 }
                }
                return matchedFOVCount >= 2
            }
        }()

        let contrastNote: String? = allDrawnChannelsMatched
            ? "Identical contrast (B/W/γ locked)"
            : nil

        switch config.layout {
        case .horizontalStrip, .grid:
            let n = loaded.count
            let cols: Int
            let rows: Int
            if config.layout == .horizontalStrip {
                cols = n
                rows = 1
            } else {
                if n <= 1 { cols = 1; rows = 1 }
                else if n == 2 { cols = 2; rows = 1 }
                else if n <= 4 { cols = 2; rows = 2 }
                else if n <= 6 { cols = 3; rows = 2 }
                else { cols = 4; rows = 2 }
            }

            let gridW = cols * tileW + max(0, cols - 1) * gap
            let cellBlockH = Int(panelHeaderH.rounded(.up)) + tileH
            let rowGap = gap + (panelHeaderH > 0 ? max(4, gap / 3) : 0)
            let gridH = rows * cellBlockH + max(0, rows - 1) * rowGap

            let legendMetrics = showLegendBar
                ? measureLegendFooter(entries: legendEntries, maxWidth: CGFloat(gridW), scaleRef: scaleRef, contrastNote: contrastNote)
                : (height: CGFloat(0), gapTop: CGFloat(0))
            let legendH = Int(legendMetrics.height.rounded(.up))
            let legendGap = Int(legendMetrics.gapTop.rounded(.up))

            let canvasW = outerPad * 2 + gridW
            let canvasH = outerPad * 2 + gridH + (showLegendBar ? (legendGap + legendH) : 0)

            // Choose which panel(s) receive calibrated scale bars
            let defaultScaleIdx: Int? = loaded.lastIndex(where: { $0.bundle.hasValidCalibration })
            let panelsHaveDifferentScale = panelsHaveDifferentPhysicalScale(
                loaded: loaded,
                tileWidth: tileW,
                tileHeight: tileH
            )

            var tiles: [TileSlot] = []
            tiles.reserveCapacity(n)

            for (idx, fov) in loaded.enumerated() {
                try Task.checkCancellation()
                let col = idx % cols
                let rowFromTop = idx / cols

                let fullImg = try HeadlessExporter.renderCGImage(
                    bundle: fov.bundle,
                    showRaw: false,
                    showClipOverlay: false,
                    showMasks: false,
                    showScaleBar: false,
                    showStitchSeams: false
                )

                let cellX = CGFloat(outerPad + col * (tileW + gap))
                // Top-down layout converted cleanly to CoreGraphics bottom-left coordinates
                let topOfRow = CGFloat(canvasH - outerPad) - CGFloat(rowFromTop) * CGFloat(cellBlockH + rowGap)
                let tileY = topOfRow - panelHeaderH - CGFloat(tileH)
                let tileRect = CGRect(x: cellX, y: tileY, width: CGFloat(tileW), height: CGFloat(tileH))
                let drawRect = aspectFitRect(imageWidth: fov.bundle.width, imageHeight: fov.bundle.height, in: tileRect)
                let resampled = resampleCGImage(fullImg, targetWidth: Int(drawRect.width.rounded()), targetHeight: Int(drawRect.height.rounded()))

                let wantsBar = config.showScaleBar && (config.scaleBarOnAllPanels || panelsHaveDifferentScale || idx == defaultScaleIdx)
                let barPlacement = wantsBar
                    ? makeScaleBarPlacement(bundle: fov.bundle, singleChannel: nil, drawRect: drawRect)
                    : nil
                let callouts = calloutBoxesForOverview(at: idx, in: loaded, config: config)

                let letter: String? = config.showPanelLetters && !fov.item.panelLetter.isEmpty ? fov.item.panelLetter : nil
                let title: String? = config.showTitles && !fov.item.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? fov.item.title.trimmingCharacters(in: .whitespacesAndNewlines)
                    : nil

                tiles.append(TileSlot(
                    frame: tileRect,
                    imageDrawRect: drawRect,
                    image: resampled,
                    headerLetter: letter,
                    headerTitle: title,
                    scaleBar: barPlacement,
                    calloutBoxes: callouts
                ))
            }

            let legendRect: CGRect? = showLegendBar
                ? CGRect(
                    x: CGFloat(outerPad),
                    y: CGFloat(outerPad),
                    width: CGFloat(gridW),
                    height: CGFloat(legendH)
                )
                : nil

            return PreparedScene(
                canvasWidth: canvasW,
                canvasHeight: canvasH,
                config: config,
                tiles: tiles,
                columnHeaders: [],
                rowHeaders: [],
                legendEntries: legendEntries,
                legendRect: legendRect,
                contrastNote: contrastNote
            )

        case .conditionByChannels:
            let channelCols = legendEntries
            let includeMerge = channelCols.count >= 2 && !first.bundle.isLabelMask && !first.bundle.isStandardRGB
            let totalCols = max(1, channelCols.count + (includeMerge ? 1 : 0))
            let rows = loaded.count

            // Measure left row label rail when panel letters or titles are enabled
            let showRowRail = config.showPanelLetters || config.showTitles
            let rowRailW: Int = {
                guard showRowRail else { return 0 }
                let titleFontSz = max(12.0, (scaleRef * 0.044).rounded())
                let letterFontSz = max(14.0, (scaleRef * 0.056).rounded())
                var maxTextW: CGFloat = 0
                for fov in loaded {
                    let t = config.showTitles ? fov.item.title.trimmingCharacters(in: .whitespacesAndNewlines) : ""
                    let wTitle = t.isEmpty ? 0 : measureTextWidth(t, fontName: "HelveticaNeue-Medium", size: titleFontSz)
                    let wLetter = config.showPanelLetters ? measureTextWidth(fov.item.panelLetter, fontName: "HelveticaNeue-Bold", size: letterFontSz) : 0
                    maxTextW = max(maxTextW, max(wTitle, wLetter))
                }
                let rawRail = Int((maxTextW + 24.0).rounded(.up))
                let minRail = max(56, Int((Double(tileW) * 0.16).rounded()))
                let maxRail = max(140, Int((Double(tileW) * 0.42).rounded()))
                return min(maxRail, max(minRail, rawRail))
            }()
            let railGap = showRowRail ? gap : 0

            let gridW = totalCols * tileW + max(0, totalCols - 1) * gap
            let contentW = rowRailW + railGap + gridW
            let colHeaderGap = max(6, gap / 2)
            let gridH = rows * tileH + max(0, rows - 1) * gap
            let topHeaderBlock = Int(colHeaderH.rounded(.up)) + colHeaderGap

            let legendMetrics = showLegendBar
                ? measureLegendFooter(entries: legendEntries, maxWidth: CGFloat(contentW), scaleRef: scaleRef, contrastNote: contrastNote)
                : (height: CGFloat(0), gapTop: CGFloat(0))
            let legendH = Int(legendMetrics.height.rounded(.up))
            let legendGap = Int(legendMetrics.gapTop.rounded(.up))

            let canvasW = outerPad * 2 + contentW
            let canvasH = outerPad * 2 + topHeaderBlock + gridH + (showLegendBar ? (legendGap + legendH) : 0)

            let gridOriginX = CGFloat(outerPad + rowRailW + railGap)
            let gridTopY = CGFloat(canvasH - outerPad - topHeaderBlock)

            // Column headers across the top
            var colHeaders: [ColumnHeaderSlot] = []
            colHeaders.reserveCapacity(totalCols)
            if channelCols.isEmpty {
                let rect = CGRect(x: gridOriginX, y: gridTopY + CGFloat(colHeaderGap), width: CGFloat(tileW), height: colHeaderH)
                colHeaders.append(ColumnHeaderSlot(rect: rect, title: "Composite", isComposite: true, display: nil))
            } else {
                for (cIdx, chEntry) in channelCols.enumerated() {
                    let x = gridOriginX + CGFloat(cIdx * (tileW + gap))
                    let rect = CGRect(x: x, y: gridTopY + CGFloat(colHeaderGap), width: CGFloat(tileW), height: colHeaderH)
                    colHeaders.append(ColumnHeaderSlot(
                        rect: rect,
                        title: chEntry.columnTitle,
                        isComposite: false,
                        display: chEntry.display
                    ))
                }
                if includeMerge {
                    let x = gridOriginX + CGFloat(channelCols.count * (tileW + gap))
                    let rect = CGRect(x: x, y: gridTopY + CGFloat(colHeaderGap), width: CGFloat(tileW), height: colHeaderH)
                    colHeaders.append(ColumnHeaderSlot(rect: rect, title: "Merge", isComposite: true, display: nil))
                }
            }

            let lastCalibratedRow = loaded.lastIndex(where: { $0.bundle.hasValidCalibration })
            let rowsHaveDifferentScale = panelsHaveDifferentPhysicalScale(
                loaded: loaded,
                tileWidth: tileW,
                tileHeight: tileH
            )

            var rowHeaders: [RowHeaderSlot] = []
            var tiles: [TileSlot] = []
            tiles.reserveCapacity(rows * totalCols)

            for (rIdx, fov) in loaded.enumerated() {
                try Task.checkCancellation()
                let tileY = gridTopY - CGFloat(rIdx * (tileH + gap) + tileH)
                let rowCallouts = calloutBoxesForOverview(at: rIdx, in: loaded, config: config)

                if showRowRail {
                    let railRect = CGRect(x: CGFloat(outerPad), y: tileY, width: CGFloat(rowRailW), height: CGFloat(tileH))
                    let letter: String? = config.showPanelLetters && !fov.item.panelLetter.isEmpty ? fov.item.panelLetter : nil
                    let title: String? = config.showTitles && !fov.item.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? fov.item.title.trimmingCharacters(in: .whitespacesAndNewlines)
                        : nil
                    rowHeaders.append(RowHeaderSlot(rect: railRect, letter: letter, title: title))
                }

                if channelCols.isEmpty {
                    let fullImg = try HeadlessExporter.renderCGImage(
                        bundle: fov.bundle,
                        showRaw: false,
                        showClipOverlay: false,
                        showMasks: false,
                        showScaleBar: false,
                        showStitchSeams: false
                    )
                    let tileRect = CGRect(x: gridOriginX, y: tileY, width: CGFloat(tileW), height: CGFloat(tileH))
                    let drawRect = aspectFitRect(imageWidth: fov.bundle.width, imageHeight: fov.bundle.height, in: tileRect)
                    let resampled = resampleCGImage(fullImg, targetWidth: Int(drawRect.width.rounded()), targetHeight: Int(drawRect.height.rounded()))
                    let wantsBar = config.showScaleBar && (config.scaleBarOnAllPanels || rowsHaveDifferentScale || rIdx == lastCalibratedRow)
                    let barPlacement = wantsBar
                        ? makeScaleBarPlacement(bundle: fov.bundle, singleChannel: nil, drawRect: drawRect)
                        : nil
                    tiles.append(TileSlot(
                        frame: tileRect,
                        imageDrawRect: drawRect,
                        image: resampled,
                        headerLetter: nil,
                        headerTitle: nil,
                        scaleBar: barPlacement,
                        calloutBoxes: rowCallouts
                    ))
                    continue
                }

                // Single-channel columns
                for (cIdx, chEntry) in channelCols.enumerated() {
                    try Task.checkCancellation()
                    let x = gridOriginX + CGFloat(cIdx * (tileW + gap))
                    let tileRect = CGRect(x: x, y: tileY, width: CGFloat(tileW), height: CGFloat(tileH))

                    if let matchIdx = matchBundleChannelIndex(for: chEntry, in: fov.bundle) {
                        var singleBundle = fov.bundle
                        for k in singleBundle.channels.indices {
                            singleBundle.channels[k].display.isVisible = (k == matchIdx)
                        }
                        let fullImg = try HeadlessExporter.renderCGImage(
                            bundle: singleBundle,
                            showRaw: false,
                            showClipOverlay: false,
                            showMasks: false,
                            showScaleBar: false,
                            showStitchSeams: false
                        )
                        let drawRect = aspectFitRect(imageWidth: fov.bundle.width, imageHeight: fov.bundle.height, in: tileRect)
                        let resampled = resampleCGImage(fullImg, targetWidth: Int(drawRect.width.rounded()), targetHeight: Int(drawRect.height.rounded()))
                        let isOnlyColumn = !includeMerge && cIdx == channelCols.count - 1
                        let wantsBar = config.showScaleBar && isOnlyColumn && (config.scaleBarOnAllPanels || rowsHaveDifferentScale || rIdx == lastCalibratedRow)
                        let barPlacement = wantsBar
                            ? makeScaleBarPlacement(bundle: singleBundle, singleChannel: singleBundle.channels[matchIdx], drawRect: drawRect)
                            : nil
                        tiles.append(TileSlot(
                            frame: tileRect,
                            imageDrawRect: drawRect,
                            image: resampled,
                            headerLetter: nil,
                            headerTitle: nil,
                            scaleBar: barPlacement,
                            calloutBoxes: isOnlyColumn ? rowCallouts : []
                        ))
                    } else {
                        tiles.append(TileSlot(
                            frame: tileRect,
                            imageDrawRect: tileRect,
                            image: nil,
                            headerLetter: nil,
                            headerTitle: nil,
                            scaleBar: nil,
                            calloutBoxes: []
                        ))
                    }
                }

                // Merge column
                if includeMerge {
                    let x = gridOriginX + CGFloat(channelCols.count * (tileW + gap))
                    let tileRect = CGRect(x: x, y: tileY, width: CGFloat(tileW), height: CGFloat(tileH))
                    let fullImg = try HeadlessExporter.renderCGImage(
                        bundle: fov.bundle,
                        showRaw: false,
                        showClipOverlay: false,
                        showMasks: false,
                        showScaleBar: false,
                        showStitchSeams: false
                    )
                    let drawRect = aspectFitRect(imageWidth: fov.bundle.width, imageHeight: fov.bundle.height, in: tileRect)
                    let resampled = resampleCGImage(fullImg, targetWidth: Int(drawRect.width.rounded()), targetHeight: Int(drawRect.height.rounded()))
                    let wantsBar = config.showScaleBar && (config.scaleBarOnAllPanels || rowsHaveDifferentScale || rIdx == lastCalibratedRow)
                    let barPlacement = wantsBar
                        ? makeScaleBarPlacement(bundle: fov.bundle, singleChannel: nil, drawRect: drawRect)
                        : nil
                    tiles.append(TileSlot(
                        frame: tileRect,
                        imageDrawRect: drawRect,
                        image: resampled,
                        headerLetter: nil,
                        headerTitle: nil,
                        scaleBar: barPlacement,
                        calloutBoxes: rowCallouts
                    ))
                }
            }

            let legendRect: CGRect? = showLegendBar
                ? CGRect(
                    x: CGFloat(outerPad),
                    y: CGFloat(outerPad),
                    width: CGFloat(contentW),
                    height: CGFloat(legendH)
                )
                : nil

            return PreparedScene(
                canvasWidth: canvasW,
                canvasHeight: canvasH,
                config: config,
                tiles: tiles,
                columnHeaders: colHeaders,
                rowHeaders: rowHeaders,
                legendEntries: legendEntries,
                legendRect: legendRect,
                contrastNote: contrastNote
            )
        }
    }

    private static func panelsHaveDifferentPhysicalScale(
        loaded: [LoadedFOV],
        tileWidth: Int,
        tileHeight: Int
    ) -> Bool {
        let unitTile = CGRect(x: 0, y: 0, width: CGFloat(tileWidth), height: CGFloat(tileHeight))
        var minCanvasPxPerUm = Double.infinity
        var maxCanvasPxPerUm = 0.0
        var minPxScale = Double.infinity
        var maxPxScale = 0.0
        var calibratedCount = 0

        for fov in loaded {
            guard fov.bundle.hasValidCalibration,
                  let um = fov.bundle.physicalSizeXUm,
                  um.isFinite, um > 0,
                  fov.bundle.width > 0 else { continue }
            let drawRect = aspectFitRect(imageWidth: fov.bundle.width, imageHeight: fov.bundle.height, in: unitTile)
            let pxScale = Double(drawRect.width) / Double(fov.bundle.width)
            let canvasPxPerUm = pxScale / um
            guard pxScale > 0, canvasPxPerUm.isFinite, canvasPxPerUm > 0 else { continue }
            calibratedCount += 1
            minPxScale = min(minPxScale, pxScale)
            maxPxScale = max(maxPxScale, pxScale)
            minCanvasPxPerUm = min(minCanvasPxPerUm, canvasPxPerUm)
            maxCanvasPxPerUm = max(maxCanvasPxPerUm, canvasPxPerUm)
        }

        guard calibratedCount >= 2 else { return false }
        let relCanvas = (maxCanvasPxPerUm - minCanvasPxPerUm) / max(minCanvasPxPerUm, 1e-12)
        let relPx = (maxPxScale - minPxScale) / max(minPxScale, 1e-12)
        return relCanvas > 0.02 || relPx > 0.02
    }

    private static func calloutBoxesForOverview(
        at idx: Int,
        in loaded: [LoadedFOV],
        config: MultiFOVFigureConfig
    ) -> [CropCalloutBox] {
        guard config.showCropCalloutBoxes, loaded.indices.contains(idx) else { return [] }
        let overview = loaded[idx]
        guard overview.appliedCrop == nil else { return [] }

        let overviewT = max(0, overview.item.sliceT ?? 0)
        let overviewRange = overview.item.zProjectionMode != nil ? overview.item.zProjectionRange : nil

        var boxes: [CropCalloutBox] = []
        for (otherIdx, other) in loaded.enumerated() where otherIdx != idx {
            guard let crop = other.appliedCrop else { continue }
            guard other.canonicalSourcePaths == overview.canonicalSourcePaths else { continue }
            guard other.item.sliceZ == overview.item.sliceZ else { continue }
            guard max(0, other.item.sliceT ?? 0) == overviewT else { continue }
            guard other.item.zProjectionMode == overview.item.zProjectionMode else { continue }
            let otherRange = other.item.zProjectionMode != nil ? other.item.zProjectionRange : nil
            guard otherRange == overviewRange else { continue }

            let letter = other.item.panelLetter.trimmingCharacters(in: .whitespacesAndNewlines)
            let cropLbl = other.item.cropLabel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let titleLbl = other.item.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let label: String = {
                if config.showPanelLetters && !letter.isEmpty {
                    return letter
                }
                if !cropLbl.isEmpty {
                    return cropLbl
                }
                if !titleLbl.isEmpty {
                    return titleLbl
                }
                return letter
            }()

            boxes.append(CropCalloutBox(
                rect: crop,
                label: label,
                fullWidth: overview.fullWidth,
                fullHeight: overview.fullHeight
            ))
        }
        return boxes
    }

    private static func extractLegendChannels(from bundle: ChannelBundle) -> [LegendChannelEntry] {
        guard !bundle.isLabelMask, !bundle.isStandardRGB else { return [] }
        let visible = bundle.channels.filter(\.display.isVisible)
        let source = visible.isEmpty ? bundle.channels : visible
        return source.map { ch in
            let colTitle: String = {
                if let nm = ch.wavelengthNm, nm > 0, !ch.label.contains("\(nm)") {
                    return "\(nm) nm · \(ch.label)"
                }
                return ch.label
            }()
            return LegendChannelEntry(
                index: ch.index,
                wavelengthNm: ch.wavelengthNm,
                label: ch.label,
                columnTitle: colTitle,
                display: ch.display
            )
        }
    }

    private static func matchBundleChannelIndex(for entry: LegendChannelEntry, in bundle: ChannelBundle) -> Int? {
        if let nm = entry.wavelengthNm {
            if let idx = bundle.channels.firstIndex(where: { $0.wavelengthNm == nm }) {
                return idx
            }
            // When BOTH target wavelength and candidate wavelengths are known and none match,
            // NEVER fall back to label or channel index (draw the empty "—" tile instead!).
            if bundle.channels.contains(where: { $0.wavelengthNm != nil }) {
                return nil
            }
        }
        if !entry.label.isEmpty,
           let idx = bundle.channels.firstIndex(where: { ch in
               let compatibleNm = (entry.wavelengthNm == nil || ch.wavelengthNm == nil || entry.wavelengthNm == ch.wavelengthNm)
               return compatibleNm && ch.label == entry.label
           }) {
            return idx
        }
        if bundle.channels.indices.contains(entry.index) {
            let candidate = bundle.channels[entry.index]
            if let targetNm = entry.wavelengthNm, let candNm = candidate.wavelengthNm, targetNm != candNm {
                return nil
            }
            return entry.index
        }
        return nil
    }

    private static func aspectFitRect(imageWidth: Int, imageHeight: Int, in container: CGRect) -> CGRect {
        let iw = CGFloat(max(1, imageWidth))
        let ih = CGFloat(max(1, imageHeight))
        let scale = min(container.width / iw, container.height / ih)
        let drawW = max(1.0, (iw * scale).rounded())
        let drawH = max(1.0, (ih * scale).rounded())
        let dx = (container.minX + (container.width - drawW) * 0.5).rounded()
        let dy = (container.minY + (container.height - drawH) * 0.5).rounded()
        return CGRect(x: dx, y: dy, width: drawW, height: drawH)
    }

    private static func makeScaleBarPlacement(
        bundle: ChannelBundle,
        singleChannel: LoadedChannel?,
        drawRect: CGRect
    ) -> ScaleBarPlacement? {
        guard let umPerPx = bundle.physicalSizeXUm, umPerPx.isFinite, umPerPx > 0, bundle.width > 0 else {
            return nil
        }
        let pxScale = Double(drawRect.width) / Double(bundle.width)
        guard let spec = HeadlessExporter.computeAdaptiveScaleBar(
            viewportWidthPx: Double(drawRect.width),
            scalePxPerImagePx: pxScale,
            physicalSizeXUm: umPerPx,
            maxFraction: 0.24
        ) else {
            return nil
        }
        let invLight = HeadlessExporter.isPureInvertedGray(bundle: bundle, singleChannel: singleChannel)
        return ScaleBarPlacement(
            spec: spec,
            scalePxPerImagePx: pxScale,
            physicalSizeXUm: umPerPx,
            invertedLightBackground: invLight
        )
    }

    private static func resampleCGImage(_ image: CGImage, targetWidth: Int, targetHeight: Int) -> CGImage {
        let tw = max(1, targetWidth)
        let th = max(1, targetHeight)
        if image.width == tw && image.height == th {
            return image
        }
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil,
                width: tw,
                height: th,
                bitsPerComponent: 8,
                bytesPerRow: tw * 4,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
              ) else {
            return image
        }
        let isUpscaling = tw > image.width || th > image.height
        ctx.interpolationQuality = isUpscaling ? .none : .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: tw, height: th))
        return ctx.makeImage() ?? image
    }

    // MARK: - Step 2: Shared Vector CoreGraphics + CoreText Renderer

    private static func renderSceneToCGImage(_ scene: PreparedScene) throws -> CGImage {
        let w = scene.canvasWidth
        let h = scene.canvasHeight
        guard w > 0, h > 0, w <= 32768, h <= 32768,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: w * 4,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
              ) else {
            throw FieldglassError.exportFailed("Could not allocate figure bitmap canvas (\(w)×\(h)).")
        }
        drawScene(into: ctx, scene: scene)
        guard let img = ctx.makeImage() else {
            throw FieldglassError.exportFailed("Could not finalize multi-FOV figure image.")
        }
        return img
    }

    private static func renderSceneToPDFData(_ scene: PreparedScene) throws -> Data {
        let pdfData = NSMutableData()
        let safeDPI = Double(max(72, min(1200, scene.config.dpi)))
        let ptScale = 72.0 / safeDPI
        var mediaBox = CGRect(
            x: 0,
            y: 0,
            width: CGFloat(Double(scene.canvasWidth) * ptScale),
            height: CGFloat(Double(scene.canvasHeight) * ptScale)
        )
        let auxInfo: [CFString: Any] = [
            kCGPDFContextCreator: "Fieldglass Multi-FOV Figure Composer" as CFString,
            kCGPDFContextTitle: "Multi-FOV Publication Figure" as CFString
        ]
        guard let consumer = CGDataConsumer(data: pdfData as CFMutableData),
              let pdfCtx = CGContext(consumer: consumer, mediaBox: &mediaBox, auxInfo as CFDictionary) else {
            throw FieldglassError.exportFailed("Could not create vector PDF graphics context.")
        }
        pdfCtx.beginPDFPage(nil)
        pdfCtx.saveGState()
        pdfCtx.scaleBy(x: CGFloat(ptScale), y: CGFloat(ptScale))
        drawScene(into: pdfCtx, scene: scene)
        pdfCtx.restoreGState()
        pdfCtx.endPDFPage()
        pdfCtx.closePDF()
        return pdfData as Data
    }

    private struct ThemePalette {
        let bg: CGColor
        let tileWell: CGColor
        let primaryInk: CGColor
        let secondaryInk: CGColor
        let hairline: CGColor
        let isLight: Bool
    }

    private static func palette(for theme: FigureBackgroundTheme) -> ThemePalette {
        switch theme {
        case .white:
            return ThemePalette(
                bg: CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0),
                tileWell: CGColor(red: 0.04, green: 0.045, blue: 0.055, alpha: 1.0),
                primaryInk: CGColor(red: 0.07, green: 0.08, blue: 0.10, alpha: 1.0),
                secondaryInk: CGColor(red: 0.36, green: 0.39, blue: 0.45, alpha: 1.0),
                hairline: CGColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 0.12),
                isLight: true
            )
        case .dark:
            return ThemePalette(
                bg: CGColor(red: 0.055, green: 0.060, blue: 0.072, alpha: 1.0),
                tileWell: CGColor(red: 0.02, green: 0.025, blue: 0.035, alpha: 1.0),
                primaryInk: CGColor(red: 0.95, green: 0.96, blue: 0.98, alpha: 1.0),
                secondaryInk: CGColor(red: 0.65, green: 0.68, blue: 0.74, alpha: 1.0),
                hairline: CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.14),
                isLight: false
            )
        }
    }

    private static func drawScene(into ctx: CGContext, scene: PreparedScene) {
        let pal = palette(for: scene.config.theme)
        let canvasRect = CGRect(x: 0, y: 0, width: CGFloat(scene.canvasWidth), height: CGFloat(scene.canvasHeight))

        ctx.saveGState()
        ctx.setFillColor(pal.bg)
        ctx.fill(canvasRect)

        // Compute consistent typography sizes from tile dimensions
        let sampleTile = scene.tiles.first?.frame ?? CGRect(x: 0, y: 0, width: 480, height: 480)
        let scaleRef = min(sampleTile.width, sampleTile.height)
        let letterFontSize = max(13.0, (scaleRef * 0.054).rounded())
        let titleFontSize = max(11.5, (scaleRef * 0.041).rounded())
        let headerGap = max(6.0, (scaleRef * 0.020).rounded())

        // 1. Column headers (FOV × Channels + Merge mode)
        for colHeader in scene.columnHeaders {
            drawColumnHeader(ctx: ctx, slot: colHeader, palette: pal, fontSize: titleFontSize)
        }

        // 2. Row headers (FOV × Channels + Merge mode)
        for rowHeader in scene.rowHeaders {
            drawRowHeader(
                ctx: ctx,
                slot: rowHeader,
                palette: pal,
                letterFontSize: letterFontSize,
                titleFontSize: titleFontSize
            )
        }

        // 3. Panel images, per-tile headers (1×N & 2×N), borders & calibrated vector scale bars
        for tile in scene.tiles {
            // Optional above-tile panel letter & condition title
            if tile.headerLetter != nil || tile.headerTitle != nil {
                let headerBottom = tile.frame.maxY + max(5.0, (scaleRef * 0.014).rounded())
                var cursorX = tile.frame.minX

                if let letter = tile.headerLetter {
                    let letterLine = makeCTLine(
                        text: letter,
                        fontName: "HelveticaNeue-Bold",
                        size: letterFontSize,
                        color: pal.primaryInk
                    )
                    ctx.textPosition = CGPoint(x: cursorX.rounded(), y: headerBottom.rounded())
                    CTLineDraw(letterLine.line, ctx)
                    cursorX += letterLine.width + headerGap
                }

                if let title = tile.headerTitle {
                    let availW = max(20.0, tile.frame.maxX - cursorX)
                    let titleLine = makeTruncatedCTLine(
                        text: title,
                        fontName: "HelveticaNeue-Medium",
                        size: titleFontSize,
                        color: pal.primaryInk,
                        maxWidth: availW
                    )
                    ctx.textPosition = CGPoint(x: cursorX.rounded(), y: headerBottom.rounded())
                    CTLineDraw(titleLine.line, ctx)
                }
            }

            // Darkroom tile backing well
            ctx.setFillColor(pal.tileWell)
            ctx.fill(tile.frame)

            // Embedded lossless image tile
            if let img = tile.image {
                ctx.saveGState()
                ctx.interpolationQuality = .high
                ctx.draw(img, in: tile.imageDrawRect)
                ctx.restoreGState()
            } else {
                // Graceful missing-channel placeholder
                let dash = makeCTLine(
                    text: "—",
                    fontName: "HelveticaNeue-Medium",
                    size: titleFontSize,
                    color: CGColor(gray: 0.45, alpha: 1.0)
                )
                ctx.textPosition = CGPoint(
                    x: (tile.frame.midX - dash.width * 0.5).rounded(),
                    y: (tile.frame.midY - (dash.ascent - dash.descent) * 0.5).rounded()
                )
                CTLineDraw(dash.line, ctx)
            }

            // Overview crop callout boxes (vector crisp in both PNG and PDF)
            if scene.config.showCropCalloutBoxes && !tile.calloutBoxes.isEmpty {
                drawCropCalloutBoxes(
                    ctx: ctx,
                    boxes: tile.calloutBoxes,
                    in: tile.imageDrawRect,
                    scaleRef: scaleRef
                )
            }

            // Crisp calibrated vector scale bar
            if let bar = tile.scaleBar {
                _ = HeadlessExporter.drawScaleBar(
                    ctx: ctx,
                    spec: bar.spec,
                    in: tile.imageDrawRect,
                    scalePxPerImagePx: bar.scalePxPerImagePx,
                    physicalSizeXUm: bar.physicalSizeXUm,
                    corner: .bottomRight,
                    showLabel: true,
                    labelSize: .standard,
                    invertedLightBackground: bar.invertedLightBackground
                )
            }

            // Subtle crisp hairline frame around each panel
            ctx.setStrokeColor(pal.hairline)
            ctx.setLineWidth(1.0)
            ctx.stroke(tile.frame.insetBy(dx: 0.5, dy: 0.5))
        }

        // 4. Unified Channel Legend Footer Strip
        if let legendRect = scene.legendRect, !scene.legendEntries.isEmpty {
            drawLegendFooter(
                ctx: ctx,
                in: legendRect,
                entries: scene.legendEntries,
                contrastNote: scene.contrastNote,
                scaleRef: scaleRef,
                palette: pal
            )
        }

        ctx.restoreGState()
    }

    private static func drawCropCalloutBoxes(
        ctx: CGContext,
        boxes: [CropCalloutBox],
        in imageDrawRect: CGRect,
        scaleRef: CGFloat
    ) {
        guard !boxes.isEmpty, imageDrawRect.width > 2.0, imageDrawRect.height > 2.0 else { return }

        let lineScale = max(1.0, scaleRef / 420.0)
        let shadowLineW: CGFloat = 2.5 * lineScale
        let whiteLineW: CGFloat = 1.5 * lineScale
        let badgeFontSize: CGFloat = max(10.0, (scaleRef * 0.036).rounded())
        let padX: CGFloat = max(4.0, (badgeFontSize * 0.36).rounded())
        let padY: CGFloat = max(2.0, (badgeFontSize * 0.16).rounded())
        let badgeInset: CGFloat = max(2.0, (lineScale * 2.0).rounded())

        struct MappedBox {
            let rect: CGRect
            let label: String
        }

        let mapped: [MappedBox] = boxes.compactMap { box in
            guard box.fullWidth > 0, box.fullHeight > 0 else { return nil }
            let scaleX = imageDrawRect.width / CGFloat(box.fullWidth)
            let scaleY = imageDrawRect.height / CGFloat(box.fullHeight)
            let bx = imageDrawRect.minX + CGFloat(box.rect.x) * scaleX
            let bw = max(2.0, CGFloat(box.rect.width) * scaleX)
            let bh = max(2.0, CGFloat(box.rect.height) * scaleY)
            // Flip top-left image pixel space into CoreGraphics bottom-left coordinates.
            let by = imageDrawRect.minY + CGFloat(box.fullHeight - box.rect.y - box.rect.height) * scaleY
            return MappedBox(rect: CGRect(x: bx, y: by, width: bw, height: bh), label: box.label)
        }
        guard !mapped.isEmpty else { return }

        ctx.saveGState()
        ctx.clip(to: imageDrawRect)

        // Pass 1: Dark-haloed crisp white hairline boxes
        for item in mapped {
            let strokeRect = item.rect.insetBy(dx: 0.5, dy: 0.5)
            ctx.setStrokeColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 0.45)
            ctx.setLineWidth(shadowLineW)
            ctx.stroke(strokeRect)

            ctx.setStrokeColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.96)
            ctx.setLineWidth(whiteLineW)
            ctx.stroke(strokeRect)
        }

        // Pass 2: Compact top-left pill badges with target panel letter / label
        let safeBounds = imageDrawRect.insetBy(dx: badgeInset, dy: badgeInset)
        for item in mapped where !item.label.isEmpty {
            let textLine = makeTruncatedCTLine(
                text: item.label,
                fontName: "HelveticaNeue-Bold",
                size: badgeFontSize,
                color: CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.98),
                maxWidth: max(20.0, safeBounds.width * 0.45)
            )
            let pillW = max(badgeFontSize + padX * 1.4, textLine.width + padX * 2.0)
            let pillH = textLine.ascent + textLine.descent + padY * 2.0
            let radius = min(4.0 * lineScale, pillH * 0.30, pillW * 0.30)

            let fitsInside = (item.rect.width >= pillW + badgeInset * 2.0) && (item.rect.height >= pillH + badgeInset * 2.0)
            var pillX: CGFloat
            var pillY: CGFloat
            if fitsInside {
                pillX = item.rect.minX + badgeInset
                pillY = item.rect.maxY - pillH - badgeInset
            } else if item.rect.maxY + badgeInset + pillH <= safeBounds.maxY {
                pillX = item.rect.minX
                pillY = item.rect.maxY + badgeInset
            } else if item.rect.minY - badgeInset - pillH >= safeBounds.minY {
                pillX = item.rect.minX
                pillY = item.rect.minY - badgeInset - pillH
            } else {
                pillX = item.rect.minX + badgeInset
                pillY = item.rect.maxY - pillH - badgeInset
            }

            pillX = max(safeBounds.minX, min(safeBounds.maxX - pillW, pillX))
            pillY = max(safeBounds.minY, min(safeBounds.maxY - pillH, pillY))

            let pillRect = CGRect(x: pillX.rounded(), y: pillY.rounded(), width: pillW.rounded(), height: pillH.rounded())
            let pillPath = CGPath(roundedRect: pillRect, cornerWidth: radius, cornerHeight: radius, transform: nil)

            ctx.saveGState()
            ctx.addPath(pillPath)
            ctx.setFillColor(red: 0.05, green: 0.06, blue: 0.08, alpha: 0.78)
            ctx.fillPath()

            ctx.addPath(pillPath)
            ctx.setStrokeColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.80)
            ctx.setLineWidth(max(0.75, 0.75 * lineScale))
            ctx.strokePath()

            let textX = pillRect.midX - textLine.width * 0.5
            let textBaselineY = pillRect.midY - (textLine.ascent - textLine.descent) * 0.5
            ctx.textPosition = CGPoint(x: textX.rounded(), y: textBaselineY.rounded())
            CTLineDraw(textLine.line, ctx)
            ctx.restoreGState()
        }

        ctx.restoreGState()
    }

    private static func drawColumnHeader(
        ctx: CGContext,
        slot: ColumnHeaderSlot,
        palette: ThemePalette,
        fontSize: CGFloat
    ) {
        ctx.saveGState()
        let swatchW: CGFloat = {
            if slot.isComposite { return 0 }
            return (slot.display?.usesGradientLUT == true) ? (fontSize * 1.4) : max(7.0, (fontSize * 0.60).rounded())
        }()
        let swatchGap: CGFloat = slot.isComposite ? 0 : max(5.0, (fontSize * 0.36).rounded())
        let maxTextW = max(20.0, slot.rect.width - swatchW - swatchGap - 8.0)

        let textColor = resolvedChannelInk(display: slot.display, isComposite: slot.isComposite, palette: palette)
        let textLine = makeTruncatedCTLine(
            text: slot.title,
            fontName: slot.isComposite ? "HelveticaNeue-Bold" : "HelveticaNeue-Medium",
            size: fontSize,
            color: textColor,
            maxWidth: maxTextW
        )

        let totalW = swatchW + swatchGap + textLine.width
        let startX = (slot.rect.midX - totalW * 0.5).rounded()
        let centerY = slot.rect.midY

        if !slot.isComposite, let disp = slot.display {
            drawChannelSwatch(ctx: ctx, display: disp, x: startX, centerY: centerY, width: swatchW, fontSize: fontSize, isLightTheme: palette.isLight)
        }

        let baselineY = centerY - (textLine.ascent - textLine.descent) * 0.5
        ctx.textPosition = CGPoint(x: (startX + swatchW + swatchGap).rounded(), y: baselineY.rounded())
        CTLineDraw(textLine.line, ctx)
        ctx.restoreGState()
    }

    private static func drawRowHeader(
        ctx: CGContext,
        slot: RowHeaderSlot,
        palette: ThemePalette,
        letterFontSize: CGFloat,
        titleFontSize: CGFloat
    ) {
        ctx.saveGState()
        let padRight: CGFloat = 4.0
        let maxW = max(24.0, slot.rect.width - padRight)

        // Panel letter anchored neatly at the top-left of the row (classic Nature / Cell style)
        var nextTopY = slot.rect.maxY - 2.0
        if let letter = slot.letter {
            let line = makeCTLine(text: letter, fontName: "HelveticaNeue-Bold", size: letterFontSize, color: palette.primaryInk)
            let baselineY = nextTopY - line.ascent
            ctx.textPosition = CGPoint(x: slot.rect.minX.rounded(), y: baselineY.rounded())
            CTLineDraw(line.line, ctx)
            nextTopY = baselineY - line.descent - max(6.0, (titleFontSize * 0.5).rounded())
        }

        // Condition title cleanly wrapped (up to 2 lines) vertically centered or below letter
        if let title = slot.title {
            let lines = wrapLines(text: title, fontName: "HelveticaNeue-Medium", size: titleFontSize, maxWidth: maxW, maxLines: 2)
            let lineSpacing = (titleFontSize * 1.32).rounded()
            let blockH = CGFloat(lines.count) * lineSpacing
            let idealCenterTop = slot.rect.midY + blockH * 0.5
            var topY = min(nextTopY, idealCenterTop)
            topY = max(slot.rect.minY + blockH, topY)

            for text in lines {
                let ct = makeTruncatedCTLine(text: text, fontName: "HelveticaNeue-Medium", size: titleFontSize, color: palette.primaryInk, maxWidth: maxW)
                let baselineY = topY - ct.ascent
                ctx.textPosition = CGPoint(x: slot.rect.minX.rounded(), y: baselineY.rounded())
                CTLineDraw(ct.line, ctx)
                topY -= lineSpacing
            }
        }
        ctx.restoreGState()
    }

    private static func measureLegendFooter(
        entries: [LegendChannelEntry],
        maxWidth: CGFloat,
        scaleRef: CGFloat,
        contrastNote: String?
    ) -> (height: CGFloat, gapTop: CGFloat) {
        let fontSize = max(10.5, (scaleRef * 0.036).rounded())
        let rowH = (fontSize * 1.65).rounded()
        let rows = layoutLegendRows(entries: entries, maxWidth: maxWidth, fontSize: fontSize)
        var totalH = CGFloat(max(1, rows.count)) * rowH + 6.0
        if let note = contrastNote, !note.isEmpty {
            let noteW = measureTextWidth(note, fontName: "Menlo-Regular", size: max(9.5, (fontSize * 0.84).rounded()))
            let lastRowW = rows.last?.totalWidth ?? 0
            if lastRowW + noteW + 20.0 > maxWidth {
                totalH += (fontSize * 1.35).rounded()
            }
        }
        let gapTop = max(10.0, (scaleRef * 0.028).rounded())
        return (height: CGFloat(totalH), gapTop: CGFloat(gapTop))
    }

    private struct LegendRowLayout {
        let items: [(entry: LegendChannelEntry, swatchW: CGFloat, textW: CGFloat)]
        let totalWidth: CGFloat
    }

    private static func layoutLegendRows(
        entries: [LegendChannelEntry],
        maxWidth: CGFloat,
        fontSize: CGFloat
    ) -> [LegendRowLayout] {
        let swatchGap = max(4.5, (fontSize * 0.36).rounded())
        let itemGap = max(12.0, (fontSize * 1.15).rounded())
        var rows: [LegendRowLayout] = []
        var currentItems: [(entry: LegendChannelEntry, swatchW: CGFloat, textW: CGFloat)] = []
        var currentW: CGFloat = 0

        for entry in entries {
            let sw: CGFloat = entry.display.usesGradientLUT ? (fontSize * 1.45).rounded() : max(7.0, (fontSize * 0.62).rounded())
            let tw = measureTextWidth(entry.columnTitle, fontName: "HelveticaNeue-Medium", size: fontSize)
            let itemW = sw + swatchGap + tw
            let proposed = currentItems.isEmpty ? itemW : (currentW + itemGap + itemW)
            if !currentItems.isEmpty && proposed > maxWidth {
                rows.append(LegendRowLayout(items: currentItems, totalWidth: currentW))
                currentItems = [(entry, sw, tw)]
                currentW = itemW
            } else {
                currentItems.append((entry, sw, tw))
                currentW = proposed
            }
        }
        if !currentItems.isEmpty {
            rows.append(LegendRowLayout(items: currentItems, totalWidth: currentW))
        }
        return rows
    }

    private static func drawLegendFooter(
        ctx: CGContext,
        in rect: CGRect,
        entries: [LegendChannelEntry],
        contrastNote: String?,
        scaleRef: CGFloat,
        palette: ThemePalette
    ) {
        ctx.saveGState()

        // Subtle separator line above legend
        ctx.setFillColor(palette.hairline)
        ctx.fill(CGRect(x: rect.minX, y: rect.maxY - 1.0, width: rect.width, height: 1.0))

        let fontSize = max(10.5, (scaleRef * 0.036).rounded())
        let swatchGap = max(4.5, (fontSize * 0.36).rounded())
        let itemGap = max(12.0, (fontSize * 1.15).rounded())
        let rowH = (fontSize * 1.65).rounded()
        let rows = layoutLegendRows(entries: entries, maxWidth: rect.width, fontSize: fontSize)

        var rowTopY = rect.maxY - 5.0
        for row in rows {
            let centerY = rowTopY - rowH * 0.5
            var x = rect.minX
            for item in row.items {
                drawChannelSwatch(
                    ctx: ctx,
                    display: item.entry.display,
                    x: x,
                    centerY: centerY,
                    width: item.swatchW,
                    fontSize: fontSize,
                    isLightTheme: palette.isLight
                )
                let ink = resolvedChannelInk(display: item.entry.display, isComposite: false, palette: palette)
                let ct = makeTruncatedCTLine(
                    text: item.entry.columnTitle,
                    fontName: "HelveticaNeue-Medium",
                    size: fontSize,
                    color: ink,
                    maxWidth: max(20.0, rect.maxX - (x + item.swatchW + swatchGap))
                )
                let baselineY = centerY - (ct.ascent - ct.descent) * 0.5
                ctx.textPosition = CGPoint(x: (x + item.swatchW + swatchGap).rounded(), y: baselineY.rounded())
                CTLineDraw(ct.line, ctx)
                x += item.swatchW + swatchGap + ct.width + itemGap
            }
            rowTopY -= rowH
        }

        if let note = contrastNote, !note.isEmpty {
            let noteFont = max(9.5, (fontSize * 0.84).rounded())
            let noteLine = makeTruncatedCTLine(
                text: note,
                fontName: "Menlo-Regular",
                size: noteFont,
                color: palette.secondaryInk,
                maxWidth: rect.width
            )
            let lastRowW = rows.last?.totalWidth ?? 0
            let fitsInline = (lastRowW + noteLine.width + 20.0 <= rect.width)
            let noteX = fitsInline ? (rect.maxX - noteLine.width) : rect.minX
            let noteCenterY = fitsInline
                ? (rect.maxY - 5.0 - CGFloat(max(0, rows.count - 1)) * rowH - rowH * 0.5)
                : (rowTopY - noteFont * 0.65)
            let baselineY = noteCenterY - (noteLine.ascent - noteLine.descent) * 0.5
            ctx.textPosition = CGPoint(x: noteX.rounded(), y: max(rect.minY, baselineY).rounded())
            CTLineDraw(noteLine.line, ctx)
        }

        ctx.restoreGState()
    }

    private static func drawChannelSwatch(
        ctx: CGContext,
        display: ChannelDisplaySettings,
        x: CGFloat,
        centerY: CGFloat,
        width: CGFloat,
        fontSize: CGFloat,
        isLightTheme: Bool
    ) {
        if display.usesGradientLUT {
            let barH = max(5.0, (fontSize * 0.48).rounded())
            let barRect = CGRect(x: x.rounded(), y: (centerY - barH * 0.5).rounded(), width: width.rounded(), height: barH)
            HeadlessExporter.drawMiniGradientSwatch(ctx, in: barRect, stops: display.gradientStopsRGB(count: 8))
            if isLightTheme {
                ctx.saveGState()
                ctx.setStrokeColor(red: 0, green: 0, blue: 0, alpha: 0.25)
                ctx.setLineWidth(0.75)
                ctx.stroke(barRect)
                ctx.restoreGState()
            }
        } else {
            let rgb = display.representativeRGB()
            let dotD = max(6.5, min(width, (fontSize * 0.62).rounded()))
            let dotRect = CGRect(
                x: x.rounded(),
                y: (centerY - dotD * 0.5).rounded(),
                width: dotD,
                height: dotD
            )
            ctx.saveGState()
            ctx.setFillColor(red: rgb.r, green: rgb.g, blue: rgb.b, alpha: 1.0)
            ctx.fillEllipse(in: dotRect)
            if isLightTheme {
                ctx.setStrokeColor(red: 0, green: 0, blue: 0, alpha: 0.24)
                ctx.setLineWidth(0.75)
                ctx.strokeEllipse(in: dotRect)
            }
            ctx.restoreGState()
        }
    }

    private static func resolvedChannelInk(
        display: ChannelDisplaySettings?,
        isComposite: Bool,
        palette: ThemePalette
    ) -> CGColor {
        if palette.isLight || isComposite || display == nil {
            return palette.primaryInk
        }
        // On dark slides, use legible high-luminance channel-tinted text (lifting deep blues for clarity)
        guard let rgb = display?.representativeRGB() else { return palette.primaryInk }
        let lum = 0.2126 * rgb.r + 0.7152 * rgb.g + 0.0722 * rgb.b
        if lum < 0.36 {
            let lift = min(1.0, (0.42 - lum) * 1.4)
            return CGColor(
                red: min(1.0, rgb.r + lift),
                green: min(1.0, rgb.g + lift),
                blue: min(1.0, rgb.b + lift),
                alpha: 1.0
            )
        }
        return CGColor(red: rgb.r, green: rgb.g, blue: rgb.b, alpha: 1.0)
    }

    // MARK: - CoreText Measurement & Wrapping Helpers

    private static func makeCTLine(
        text: String,
        fontName: String,
        size: CGFloat,
        color: CGColor
    ) -> (line: CTLine, width: CGFloat, ascent: CGFloat, descent: CGFloat) {
        let font = CTFontCreateWithName(fontName as CFString, size, nil)
        let attr = NSAttributedString(string: text, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color
        ])
        let line = CTLineCreateWithAttributedString(attr)
        var asc: CGFloat = 0
        var desc: CGFloat = 0
        let w = CGFloat(CTLineGetTypographicBounds(line, &asc, &desc, nil))
        return (line, CGFloat(w), CGFloat(asc), CGFloat(desc))
    }

    private static func makeTruncatedCTLine(
        text: String,
        fontName: String,
        size: CGFloat,
        color: CGColor,
        maxWidth: CGFloat
    ) -> (line: CTLine, width: CGFloat, ascent: CGFloat, descent: CGFloat) {
        let base = makeCTLine(text: text, fontName: fontName, size: size, color: color)
        guard base.width > maxWidth, maxWidth > 12.0 else { return base }
        let ellipsis = makeCTLine(text: "…", fontName: fontName, size: size, color: color)
        guard let truncated = CTLineCreateTruncatedLine(base.line, Double(maxWidth), .end, ellipsis.line) else {
            return base
        }
        var asc: CGFloat = 0
        var desc: CGFloat = 0
        let w = CGFloat(CTLineGetTypographicBounds(truncated, &asc, &desc, nil))
        return (truncated, CGFloat(w), CGFloat(asc), CGFloat(desc))
    }

    private static func measureTextWidth(_ text: String, fontName: String, size: CGFloat) -> CGFloat {
        let font = CTFontCreateWithName(fontName as CFString, size, nil)
        let attr = NSAttributedString(string: text, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font
        ])
        let line = CTLineCreateWithAttributedString(attr)
        return CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
    }

    private static func wrapLines(
        text: String,
        fontName: String,
        size: CGFloat,
        maxWidth: CGFloat,
        maxLines: Int
    ) -> [String] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        if measureTextWidth(trimmed, fontName: fontName, size: size) <= maxWidth || maxLines <= 1 {
            return [trimmed]
        }
        let words = trimmed.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard words.count > 1 else { return [trimmed] }

        var result: [String] = []
        var current = ""
        for (idx, word) in words.enumerated() {
            let candidate = current.isEmpty ? word : "\(current) \(word)"
            if measureTextWidth(candidate, fontName: fontName, size: size) <= maxWidth {
                current = candidate
            } else {
                if !current.isEmpty {
                    result.append(current)
                }
                if result.count == maxLines - 1 {
                    let remainder = words[idx...].joined(separator: " ")
                    result.append(remainder)
                    return result
                }
                current = word
            }
        }
        if !current.isEmpty {
            result.append(current)
        }
        return Array(result.prefix(maxLines))
    }
}
