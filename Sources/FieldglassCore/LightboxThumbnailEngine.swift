import CoreGraphics
import Foundation
import ImageIO
import simd

// MARK: - Recipe-Aware Lightbox Thumbnail Engine

public struct LightboxThumbnailResult: Sendable {
    public let url: URL
    public let cgImage: CGImage
    public let widthPx: Int
    public let heightPx: Int
    public let channelCount: Int
    public let physicalSizeXUm: Double?
    public let fileSizeBytes: Int64
    public let saturatedFraction: Double

    public init(
        url: URL,
        cgImage: CGImage,
        widthPx: Int,
        heightPx: Int,
        channelCount: Int,
        physicalSizeXUm: Double?,
        fileSizeBytes: Int64,
        saturatedFraction: Double
    ) {
        self.url = url
        self.cgImage = cgImage
        self.widthPx = widthPx
        self.heightPx = heightPx
        self.channelCount = channelCount
        self.physicalSizeXUm = physicalSizeXUm
        self.fileSizeBytes = fileSizeBytes
        self.saturatedFraction = saturatedFraction
    }
}

public actor LightboxThumbnailEngine {
    public static let shared = LightboxThumbnailEngine()

    private struct CacheEntry: Sendable {
        let result: LightboxThumbnailResult
        var accessTick: UInt64
    }

    private enum WaiterState {
        case pending
        case waiting(CheckedContinuation<Bool, Never>)
        case cancelled
    }

    private let maxCacheEntries: Int
    private let maxConcurrentRenders: Int
    private var cache: [String: CacheEntry] = [:]
    private var tickCounter: UInt64 = 0

    private var activeRenders = 0
    private var waiterStates: [UUID: WaiterState] = [:]
    private var waiterOrder: [UUID] = []

    public init(maxCacheEntries: Int = 250, maxConcurrentRenders: Int = 4) {
        self.maxCacheEntries = max(16, maxCacheEntries)
        self.maxConcurrentRenders = max(1, maxConcurrentRenders)
    }

    public func clearCache() {
        cache.removeAll()
        tickCounter = 0
    }

    /// Deterministic cache key summarizing `recipe`'s channel display settings.
    public static func cacheKey(for recipe: DisplayRecipe?) -> String {
        guard let recipe else { return "" }
        return recipe.channels.map { ch in
            let nm = ch.wavelengthNm.map(String.init) ?? "-"
            let lut = ch.customLUTPath ?? ch.customLUTName ?? ch.lut.rawValue
            let vis = ch.isVisible ? "1" : "0"
            let gammaBits = ch.gamma.bitPattern
            return "\(ch.index):\(nm):\(ch.blackPoint):\(ch.whitePoint):\(gammaBits):\(ch.tint.r.bitPattern),\(ch.tint.g.bitPattern),\(ch.tint.b.bitPattern):\(lut):\(vis)"
        }.joined(separator: ";")
    }

    /// Render (or fetch from bounded memory cache) a composite sRGB CGImage thumbnail (`maxEdgePx`, default 320)
    /// for `url`. If `lockedRecipe != nil`, applies the EXACT same B/W/γ/LUT/visibility across every FOV!
    /// Otherwise uses fast 1–99% auto-contrast per FOV. Uses QuickLookRenderer / TIFFReader / IMSReader / ChannelLoader
    /// safely off-main.
    public func thumbnail(
        for url: URL,
        maxEdgePx: Int = 320,
        lockedRecipe: DisplayRecipe? = nil,
        recipeCacheKey: String = ""
    ) async -> LightboxThumbnailResult? {
        let clampedEdge = max(32, min(2048, maxEdgePx))
        let effectiveRecipeKey: String
        if !recipeCacheKey.isEmpty {
            effectiveRecipeKey = recipeCacheKey
        } else if let lockedRecipe {
            effectiveRecipeKey = Self.cacheKey(for: lockedRecipe)
        } else {
            effectiveRecipeKey = ""
        }
        let key = "\(url.path)|\(clampedEdge)|\(effectiveRecipeKey)"

        if var hit = cache[key] {
            tickCounter &+= 1
            hit.accessTick = tickCounter
            cache[key] = hit
            return hit.result
        }

        guard !Task.isCancelled else { return nil }
        let acquired = await acquirePermit()
        guard acquired else { return nil }

        let rendered: LightboxThumbnailResult?
        if Task.isCancelled {
            rendered = nil
        } else {
            let worker = Task.detached(priority: .utility) { () -> LightboxThumbnailResult? in
                guard !Task.isCancelled else { return nil }
                return Self.renderOffMain(url: url, maxEdgePx: clampedEdge, lockedRecipe: lockedRecipe)
            }
            rendered = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
        }

        releasePermit()

        guard !Task.isCancelled else { return nil }
        if let rendered {
            storeInCache(rendered, forKey: key)
        }
        return rendered
    }

    // MARK: - Bounded LRU Cache & Concurrency Permits

    private func storeInCache(_ result: LightboxThumbnailResult, forKey key: String) {
        tickCounter &+= 1
        cache[key] = CacheEntry(result: result, accessTick: tickCounter)
        if cache.count > maxCacheEntries {
            evictLeastRecentlyUsed()
        }
    }

    private func evictLeastRecentlyUsed() {
        while cache.count > maxCacheEntries {
            var oldestKey: String?
            var oldestTick = UInt64.max
            for (k, entry) in cache where entry.accessTick < oldestTick {
                oldestTick = entry.accessTick
                oldestKey = k
            }
            if let oldestKey {
                cache.removeValue(forKey: oldestKey)
            } else {
                break
            }
        }
    }

    private func acquirePermit() async -> Bool {
        if Task.isCancelled { return false }
        if activeRenders < maxConcurrentRenders {
            activeRenders += 1
            return true
        }
        let waiterID = UUID()
        waiterStates[waiterID] = .pending
        let acquired = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                self.enqueueWaiter(id: waiterID, continuation: continuation)
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: waiterID) }
        }
        if !acquired {
            waiterStates.removeValue(forKey: waiterID)
        }
        return acquired
    }

    private func enqueueWaiter(id: UUID, continuation: CheckedContinuation<Bool, Never>) {
        if case .cancelled = waiterStates[id] {
            waiterStates.removeValue(forKey: id)
            continuation.resume(returning: false)
            return
        }
        waiterStates[id] = .waiting(continuation)
        waiterOrder.append(id)
    }

    private func cancelWaiter(id: UUID) {
        switch waiterStates[id] {
        case .pending:
            waiterStates[id] = .cancelled
        case .waiting(let continuation):
            waiterStates.removeValue(forKey: id)
            continuation.resume(returning: false)
        case .cancelled, nil:
            break
        }
    }

    private func releasePermit() {
        while !waiterOrder.isEmpty {
            let nextID = waiterOrder.removeFirst()
            if case .waiting(let continuation) = waiterStates.removeValue(forKey: nextID) {
                continuation.resume(returning: true)
                return
            }
        }
        activeRenders = max(0, activeRenders - 1)
    }

    // MARK: - Off-Main Reader & Recipe-Aware Composite Rasterizer

    private struct RenderChannel {
        let index: Int
        let label: String
        let wavelengthNm: Int?
        let plane: TIFFPlane
        let isStandardRGB: Bool
    }

    private static let maxCompositeChannels = 8

    private static func renderOffMain(
        url: URL,
        maxEdgePx: Int,
        lockedRecipe: DisplayRecipe?
    ) -> LightboxThumbnailResult? {
        guard !Task.isCancelled else { return nil }
        let fileSizeBytes = VolumeProbe.fileSize(url) ?? 0
        let isRemote = VolumeProbe.isRemoteVolume(url)
        let format = UniversalFormatKind.detect(url)

        switch format {
        case .standardImage:
            return renderStandardImage(
                url: url,
                maxEdgePx: maxEdgePx,
                lockedRecipe: lockedRecipe,
                fileSizeBytes: fileSizeBytes
            )
        case .omeZarr:
            return renderOMEZarr(
                url: url,
                maxEdgePx: maxEdgePx,
                lockedRecipe: lockedRecipe,
                fileSizeBytes: fileSizeBytes
            )
        case .numpy, .nrrd, .bioFormats:
            return renderViaChannelLoader(
                url: url,
                maxEdgePx: maxEdgePx,
                lockedRecipe: lockedRecipe,
                fileSizeBytes: fileSizeBytes
            )
        case .tiffOrIMS:
            if url.pathExtension.lowercased() == "ims" {
                return renderIMS(
                    url: url,
                    maxEdgePx: maxEdgePx,
                    lockedRecipe: lockedRecipe,
                    fileSizeBytes: fileSizeBytes,
                    isRemote: isRemote
                )
            }
            return renderTIFF(
                url: url,
                maxEdgePx: maxEdgePx,
                lockedRecipe: lockedRecipe,
                fileSizeBytes: fileSizeBytes,
                isRemote: isRemote
            )
        }
    }

    // MARK: Format-Specific Fast Paths

    private static func renderIMS(
        url: URL,
        maxEdgePx: Int,
        lockedRecipe: DisplayRecipe?,
        fileSizeBytes: Int64,
        isRemote: Bool
    ) -> LightboxThumbnailResult? {
        let maxCh = max(maxCompositeChannels, lockedRecipe?.channels.count ?? maxCompositeChannels)
        if let (index, planes) = try? IMSReader.readQuickLookCompositePlanes(
            url: url,
            targetMaxEdge: maxEdgePx,
            maxChannels: min(16, maxCh),
            remoteShare: isRemote
        ), !planes.isEmpty {
            let channels: [RenderChannel] = planes.enumerated().map { c, plane in
                let rawName = index.channelNames.indices.contains(c) ? index.channelNames[c] : nil
                let nm = plane.metadata.channelName.flatMap(ChannelLoader.parseWavelengthNm)
                    ?? rawName.flatMap(ChannelLoader.parseWavelengthNm)
                let label = resolvedChannelLabel(
                    embeddedName: rawName ?? plane.metadata.channelName,
                    wavelengthNm: nm,
                    index: c,
                    channelCount: index.sizeC,
                    url: url
                )
                return RenderChannel(
                    index: c,
                    label: label,
                    wavelengthNm: nm,
                    plane: plane,
                    isStandardRGB: false
                )
            }
            return compositeThumbnail(
                url: url,
                channels: channels,
                nativeWidth: index.width,
                nativeHeight: index.height,
                totalChannelCount: index.sizeC,
                physicalSizeXUm: index.physicalSizeXUm,
                fileSizeBytes: fileSizeBytes,
                maxEdgePx: maxEdgePx,
                lockedRecipe: lockedRecipe
            )
        }

        // Fallback for giant remote IMS without pyramid when no locked recipe requires raw intensities.
        if lockedRecipe == nil, let embedded = IMSReader.readEmbeddedThumbnail(url: url) {
            let info = try? IMSReader.inspectStack(url: url)
            return LightboxThumbnailResult(
                url: url,
                cgImage: embedded,
                widthPx: info?.width ?? embedded.width,
                heightPx: info?.height ?? embedded.height,
                channelCount: info?.sizeC ?? 1,
                physicalSizeXUm: info?.physicalSizeXUm,
                fileSizeBytes: fileSizeBytes,
                saturatedFraction: 0.0
            )
        }

        return renderViaChannelLoader(
            url: url,
            maxEdgePx: maxEdgePx,
            lockedRecipe: lockedRecipe,
            fileSizeBytes: fileSizeBytes
        )
    }

    private static func renderTIFF(
        url: URL,
        maxEdgePx: Int,
        lockedRecipe: DisplayRecipe?,
        fileSizeBytes: Int64,
        isRemote: Bool
    ) -> LightboxThumbnailResult? {
        // Standalone segmentation label masks keep crisp per-cell golden-angle colors.
        if DIPSInspector.isLabelMaskFilename(url.path) {
            if let plane = try? TIFFReader.read(url: url),
               let image = renderLabelMaskThumbnail(plane: plane, maxEdgePx: maxEdgePx) {
                return LightboxThumbnailResult(
                    url: url,
                    cgImage: image,
                    widthPx: plane.width,
                    heightPx: plane.height,
                    channelCount: 1,
                    physicalSizeXUm: plane.metadata.physicalSizeXUm,
                    fileSizeBytes: fileSizeBytes,
                    saturatedFraction: 0.0
                )
            }
        }

        // Network-share protection: avoid walking hundreds of IFDs or pulling 200 MB flat TIFFs over SMB.
        if isRemote, fileSizeBytes > 128_000_000 {
            if let plane = try? TIFFReader.readFirstPageIfWithinBudget(url: url, pixelLimit: 12_000_000) {
                let nm = plane.metadata.channelName.flatMap(ChannelLoader.parseWavelengthNm)
                    ?? ChannelLoader.parseWavelengthNm(from: url.lastPathComponent)
                    ?? ChannelLoader.folderWavelength(url.deletingLastPathComponent())
                let label = resolvedChannelLabel(
                    embeddedName: plane.metadata.channelName,
                    wavelengthNm: nm,
                    index: 0,
                    channelCount: 1,
                    url: url
                )
                return compositeThumbnail(
                    url: url,
                    channels: [RenderChannel(index: 0, label: label, wavelengthNm: nm, plane: plane, isStandardRGB: false)],
                    nativeWidth: plane.width,
                    nativeHeight: plane.height,
                    totalChannelCount: 1,
                    physicalSizeXUm: plane.metadata.physicalSizeXUm,
                    fileSizeBytes: fileSizeBytes,
                    maxEdgePx: maxEdgePx,
                    lockedRecipe: lockedRecipe
                )
            }
            return nil
        }

        do {
            let index = try TIFFReader.inspectStack(url: url)
            guard !Task.isCancelled else { return nil }

            // Fast native pyramid selection for large single-channel pyramidal OME-TIFFs (e.g. Xenium whole slides).
            if index.sizeC == 1, max(index.width, index.height) > 4096,
               let levels = try? TIFFReader.inspectPyramidLevels(url: url),
               levels.count > 1 {
                let chosen = levels.last(where: { max($0.width, $0.height) >= maxEdgePx }) ?? levels.last!
                if chosen.levelIndex > 0,
                   let pyrPlane = try? TIFFReader.readPyramidLevel(url: url, levelIndex: chosen.levelIndex) {
                    let nm = pyrPlane.metadata.channelName.flatMap(ChannelLoader.parseWavelengthNm)
                        ?? ChannelLoader.parseWavelengthNm(from: url.lastPathComponent)
                        ?? ChannelLoader.folderWavelength(url.deletingLastPathComponent())
                    let label = resolvedChannelLabel(
                        embeddedName: pyrPlane.metadata.channelName,
                        wavelengthNm: nm,
                        index: 0,
                        channelCount: 1,
                        url: url
                    )
                    return compositeThumbnail(
                        url: url,
                        channels: [RenderChannel(index: 0, label: label, wavelengthNm: nm, plane: pyrPlane, isStandardRGB: false)],
                        nativeWidth: index.width,
                        nativeHeight: index.height,
                        totalChannelCount: 1,
                        physicalSizeXUm: index.physicalSizeXUm,
                        fileSizeBytes: fileSizeBytes,
                        maxEdgePx: maxEdgePx,
                        lockedRecipe: lockedRecipe
                    )
                }
            }

            let dims = StackDimensions(
                sizeC: index.sizeC,
                sizeZ: index.sizeZ,
                sizeT: index.sizeT,
                currentZ: index.sizeZ / 2,
                currentT: 0,
                spacingZUm: index.spacingZUm,
                isMIP: false
            )
            let readCount = min(index.sizeC, min(16, max(maxCompositeChannels, lockedRecipe?.channels.count ?? maxCompositeChannels)))
            let planes = try TIFFReader.withReader(index: index, dims: dims) { readChannel in
                var out: [TIFFPlane] = []
                out.reserveCapacity(readCount)
                for c in 0..<readCount {
                    if Task.isCancelled { throw CancellationError() }
                    out.append(try readChannel(c))
                }
                return out
            }
            guard !planes.isEmpty else { return nil }

            // Drop mismatched thumbnail/pyramid IFDs treated as extra channels.
            let sameDimPlanes: [TIFFPlane]
            if planes.count > 1 && planes.contains(where: { $0.width != index.width || $0.height != index.height }) {
                sameDimPlanes = [planes[0]]
            } else {
                sameDimPlanes = planes
            }

            let singleChannel = sameDimPlanes.count == 1
            let channels: [RenderChannel] = sameDimPlanes.enumerated().map { c, plane in
                let nm = plane.metadata.channelName.flatMap(ChannelLoader.parseWavelengthNm)
                    ?? (singleChannel
                        ? (ChannelLoader.parseWavelengthNm(from: url.lastPathComponent)
                            ?? ChannelLoader.folderWavelength(url.deletingLastPathComponent()))
                        : nil)
                let label = resolvedChannelLabel(
                    embeddedName: plane.metadata.channelName,
                    wavelengthNm: nm,
                    index: c,
                    channelCount: sameDimPlanes.count,
                    url: url
                )
                return RenderChannel(index: c, label: label, wavelengthNm: nm, plane: plane, isStandardRGB: false)
            }
            return compositeThumbnail(
                url: url,
                channels: channels,
                nativeWidth: index.width,
                nativeHeight: index.height,
                totalChannelCount: sameDimPlanes.count == 1 ? 1 : index.sizeC,
                physicalSizeXUm: index.physicalSizeXUm ?? sameDimPlanes[0].metadata.physicalSizeXUm,
                fileSizeBytes: fileSizeBytes,
                maxEdgePx: maxEdgePx,
                lockedRecipe: lockedRecipe
            )
        } catch is CancellationError {
            return nil
        } catch FieldglassError.unsupportedTIFFFormat {
            // RGB / Palette TIFF fallback
            if lockedRecipe != nil, let rgbPlanes = try? TIFFReader.readStandardRGB(url: url), !rgbPlanes.isEmpty {
                let rgbLabels = ["Red", "Green", "Blue"]
                let channels = rgbPlanes.enumerated().map { c, plane in
                    RenderChannel(
                        index: c,
                        label: c < rgbLabels.count ? rgbLabels[c] : "Channel \(c + 1)",
                        wavelengthNm: nil,
                        plane: plane,
                        isStandardRGB: true
                    )
                }
                return compositeThumbnail(
                    url: url,
                    channels: channels,
                    nativeWidth: rgbPlanes[0].width,
                    nativeHeight: rgbPlanes[0].height,
                    totalChannelCount: rgbPlanes.count,
                    physicalSizeXUm: rgbPlanes[0].metadata.physicalSizeXUm,
                    fileSizeBytes: fileSizeBytes,
                    maxEdgePx: maxEdgePx,
                    lockedRecipe: lockedRecipe
                )
            }
            return renderImageIOThumbnail(url: url, maxEdgePx: maxEdgePx, fileSizeBytes: fileSizeBytes)
        } catch {
            if lockedRecipe == nil, let cg = try? QuickLookRenderer.renderThumbnailCGImage(url: url, maxPixelDimension: maxEdgePx) {
                return LightboxThumbnailResult(
                    url: url,
                    cgImage: cg,
                    widthPx: cg.width,
                    heightPx: cg.height,
                    channelCount: 1,
                    physicalSizeXUm: nil,
                    fileSizeBytes: fileSizeBytes,
                    saturatedFraction: 0.0
                )
            }
            return nil
        }
    }

    private static func renderOMEZarr(
        url: URL,
        maxEdgePx: Int,
        lockedRecipe: DisplayRecipe?,
        fileSizeBytes: Int64
    ) -> LightboxThumbnailResult? {
        guard let bundle = try? OMEZarrReader.load(url: url, zIndex: nil, tIndex: 0, maxEdge: max(maxEdgePx * 2, 512)) else {
            return nil
        }
        return renderBundleThumbnail(
            url: url,
            bundle: bundle,
            fileSizeBytes: fileSizeBytes,
            maxEdgePx: maxEdgePx,
            lockedRecipe: lockedRecipe
        )
    }

    private static func renderStandardImage(
        url: URL,
        maxEdgePx: Int,
        lockedRecipe: DisplayRecipe?,
        fileSizeBytes: Int64
    ) -> LightboxThumbnailResult? {
        // Standalone PNG label mask
        if DIPSInspector.isLabelMaskFilename(url.path),
           let mask = try? MaskReader.read(url: url),
           let image = renderLabelMaskThumbnail(plane: mask.toUInt16TIFFPlane(), maxEdgePx: maxEdgePx) {
            return LightboxThumbnailResult(
                url: url,
                cgImage: image,
                widthPx: mask.width,
                heightPx: mask.height,
                channelCount: 1,
                physicalSizeXUm: nil,
                fileSizeBytes: fileSizeBytes,
                saturatedFraction: 0.0
            )
        }

        // Check whether this is a 16-bit scientific grayscale PNG (needs contrast stretching even when unlocked).
        var is16BitGray = false
        if let src = CGImageSourceCreateWithURL(url as CFURL, nil),
           let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] {
            let depth = props[kCGImagePropertyDepth] as? Int ?? 8
            let colorModel = props[kCGImagePropertyColorModel] as? String
            is16BitGray = (depth == 16 && colorModel == (kCGImagePropertyColorModelGray as String))
        }

        if lockedRecipe != nil || is16BitGray {
            if let bundle = try? StandardImageReader.load(url: url) {
                return renderBundleThumbnail(
                    url: url,
                    bundle: bundle,
                    fileSizeBytes: fileSizeBytes,
                    maxEdgePx: maxEdgePx,
                    lockedRecipe: lockedRecipe
                )
            }
        }

        return renderImageIOThumbnail(url: url, maxEdgePx: maxEdgePx, fileSizeBytes: fileSizeBytes)
    }

    private static func renderViaChannelLoader(
        url: URL,
        maxEdgePx: Int,
        lockedRecipe: DisplayRecipe?,
        fileSizeBytes: Int64
    ) -> LightboxThumbnailResult? {
        guard let bundle = try? ChannelLoader.load(urls: [url], includeDIPSContext: false) else {
            return nil
        }
        return renderBundleThumbnail(
            url: url,
            bundle: bundle,
            fileSizeBytes: fileSizeBytes,
            maxEdgePx: maxEdgePx,
            lockedRecipe: lockedRecipe
        )
    }

    private static func renderBundleThumbnail(
        url: URL,
        bundle: ChannelBundle,
        fileSizeBytes: Int64,
        maxEdgePx: Int,
        lockedRecipe: DisplayRecipe?
    ) -> LightboxThumbnailResult? {
        if bundle.isLabelMask, let plane = bundle.channels.first?.plane,
           let image = renderLabelMaskThumbnail(plane: plane, maxEdgePx: maxEdgePx) {
            return LightboxThumbnailResult(
                url: url,
                cgImage: image,
                widthPx: bundle.originalWidth ?? bundle.width,
                heightPx: bundle.originalHeight ?? bundle.height,
                channelCount: 1,
                physicalSizeXUm: bundle.physicalSizeXUm,
                fileSizeBytes: fileSizeBytes,
                saturatedFraction: 0.0
            )
        }
        let channels = bundle.channels.map { ch in
            RenderChannel(
                index: ch.index,
                label: ch.label,
                wavelengthNm: ch.wavelengthNm,
                plane: ch.plane,
                isStandardRGB: bundle.isStandardRGB
            )
        }
        return compositeThumbnail(
            url: url,
            channels: channels,
            nativeWidth: bundle.originalWidth ?? bundle.width,
            nativeHeight: bundle.originalHeight ?? bundle.height,
            totalChannelCount: bundle.channels.count,
            physicalSizeXUm: bundle.physicalSizeXUm,
            fileSizeBytes: fileSizeBytes,
            maxEdgePx: maxEdgePx,
            lockedRecipe: lockedRecipe
        )
    }

    private static func renderImageIOThumbnail(
        url: URL,
        maxEdgePx: Int,
        fileSizeBytes: Int64
    ) -> LightboxThumbnailResult? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let nativeW = props?[kCGImagePropertyPixelWidth] as? Int
        let nativeH = props?[kCGImagePropertyPixelHeight] as? Int
        let colorModel = props?[kCGImagePropertyColorModel] as? String
        let channelCount = (colorModel == (kCGImagePropertyColorModelGray as String)) ? 1 : 3

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, maxEdgePx)
        ]
        guard let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return LightboxThumbnailResult(
            url: url,
            cgImage: thumb,
            widthPx: nativeW ?? thumb.width,
            heightPx: nativeH ?? thumb.height,
            channelCount: channelCount,
            physicalSizeXUm: nil,
            fileSizeBytes: fileSizeBytes,
            saturatedFraction: 0.0
        )
    }

    // MARK: - Composite Rasterizer (Exact DisplayRecipe Parity + Fast Auto-Contrast)

    private static func compositeThumbnail(
        url: URL,
        channels: [RenderChannel],
        nativeWidth: Int,
        nativeHeight: Int,
        totalChannelCount: Int,
        physicalSizeXUm: Double?,
        fileSizeBytes: Int64,
        maxEdgePx: Int,
        lockedRecipe: DisplayRecipe?
    ) -> LightboxThumbnailResult? {
        guard let first = channels.first, first.plane.width > 0, first.plane.height > 0 else {
            return nil
        }

        let pw = first.plane.width
        let ph = first.plane.height
        let ratio = min(1.0, Double(maxEdgePx) / Double(max(pw, ph)))
        let outW = max(1, Int((Double(pw) * ratio).rounded()))
        let outH = max(1, Int((Double(ph) * ratio).rounded()))
        let outCount = outW * outH

        // Resolve default tints cleanly when unlocked or when a channel has no matching entry in `lockedRecipe`.
        let presentNm = Set(channels.compactMap(\.wavelengthNm))
        let farRedPrefersMagenta = presentNm.contains(405) && presentNm.contains(488)
            && !presentNm.contains(561) && !presentNm.contains(594)
        var usedTints = Set<ChannelTint>()

        var maxSaturatedFraction = 0.0
        var normalAccum = [SIMD3<Float>](repeating: .zero, count: outCount)
        var invAccum = [Float](repeating: 0, count: outCount)
        var visibleCount = 0
        var invertedCount = 0

        for ch in channels {
            if Task.isCancelled { return nil }
            let plane = ch.plane
            guard plane.width > 0, plane.height > 0, plane.pixels.count == plane.width * plane.height else {
                continue
            }

            let recipeMatch = lockedRecipe.flatMap { matchRecipeChannel(recipe: $0, channel: ch) }
            let settings: ChannelDisplaySettings

            if let match = recipeMatch {
                settings = match.displaySettings
                // Fast saturation probe without needing a full 65k histogram pass.
                if !plane.metadata.isFloat32Source && !ch.isStandardRGB {
                    let sat = computeSaturatedFraction(pixels: plane.pixels)
                    if sat > maxSaturatedFraction { maxSaturatedFraction = sat }
                }
            } else {
                let stats = HistogramMath.computeStats(pixels: plane.pixels, parallel: false)
                if !plane.metadata.isFloat32Source && !ch.isStandardRGB {
                    if stats.clippedHighFraction > maxSaturatedFraction {
                        maxSaturatedFraction = stats.clippedHighFraction
                    }
                }
                let window: (black: UInt16, white: UInt16) = ch.isStandardRGB
                    ? (0, 65535)
                    : HistogramMath.defaultWindow(for: stats)
                let tint = defaultTint(
                    for: ch,
                    farRedPrefersMagenta: farRedPrefersMagenta,
                    used: &usedTints
                )
                settings = ChannelDisplaySettings(
                    blackPoint: window.black,
                    whitePoint: window.white,
                    gamma: 1.0,
                    tint: tint,
                    lut: .tint,
                    isVisible: true
                )
            }

            guard settings.isVisible else { continue }
            visibleCount += 1

            let sampled = downsamplePlaneBoxMean(plane: plane, outW: outW, outH: outH)
            let customLUT = FijiLUTLibrary.lookup(name: settings.customLUTName, path: settings.customLUTPath)
            let isInverted = (customLUT == nil && settings.lut == .invertedGray)
            if isInverted { invertedCount += 1 }

            let black = Float(settings.blackPoint)
            let invRange = 1.0 / max(1.0, Float(settings.whitePoint) - black)
            let gamma: Float = (settings.gamma.isFinite && settings.gamma > 0.01) ? settings.gamma : 1.0
            let isLinear = abs(gamma - 1.0) < 0.0001
            let rgbTint = SIMD3<Float>(settings.tint.r, settings.tint.g, settings.tint.b)

            // Build a 65,536 LUT only when nonlinear AND thumbnail pixel count exceeds 65,536.
            let nonlinearLUT: [Float]? = (!isLinear && outCount > 65_536)
                ? (0...65_535).map { v in
                    let t = min(1.0, max(0.0, (Float(v) - black) * invRange))
                    return pow(t, gamma)
                }
                : nil

            sampled.withUnsafeBufferPointer { srcBuf in
                guard let src = srcBuf.baseAddress else { return }
                if isInverted {
                    invAccum.withUnsafeMutableBufferPointer { dstBuf in
                        guard let dst = dstBuf.baseAddress else { return }
                        for i in 0..<outCount {
                            let v = src[i]
                            let g: Float
                            if let lut = nonlinearLUT {
                                g = lut[Int(v)]
                            } else {
                                let t = min(1.0, max(0.0, (Float(v) - black) * invRange))
                                g = isLinear ? t : pow(t, gamma)
                            }
                            dst[i] += g
                        }
                    }
                } else {
                    normalAccum.withUnsafeMutableBufferPointer { dstBuf in
                        guard let dst = dstBuf.baseAddress else { return }
                        for i in 0..<outCount {
                            let v = src[i]
                            let g: Float
                            if let lut = nonlinearLUT {
                                g = lut[Int(v)]
                            } else {
                                let t = min(1.0, max(0.0, (Float(v) - black) * invRange))
                                g = isLinear ? t : pow(t, gamma)
                            }
                            if let customLUT {
                                dst[i] += customLUT.sample(g)
                            } else {
                                switch settings.lut {
                                case .tint:
                                    dst[i] += rgbTint * g
                                case .grayscale, .invertedGray:
                                    dst[i] += SIMD3(repeating: g)
                                case .fire:
                                    dst[i] += ChannelLUT.evaluateFire(g)
                                case .viridis:
                                    dst[i] += ChannelLUT.evaluateViridis(g)
                                case .cyanHot:
                                    dst[i] += ChannelLUT.evaluateCyanHot(g)
                                }
                            }
                        }
                    }
                }
            }
        }

        // Convert composite float buffer into opaque sRGB RGBA8 CGImage.
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: nil,
                width: outW,
                height: outH,
                bitsPerComponent: 8,
                bytesPerRow: outW * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
              ),
              let rawData = context.data else {
            return nil
        }

        let outPtr = rawData.bindMemory(to: SIMD4<UInt8>.self, capacity: outCount)
        let pureInverted = (visibleCount > 0 && invertedCount == visibleCount)

        if pureInverted {
            for i in 0..<outCount {
                let v = 1.0 - min(1.0, max(0.0, invAccum[i]))
                let b = UInt8(v * 255.0 + 0.5)
                outPtr[i] = SIMD4(b, b, b, 255)
            }
        } else if invertedCount > 0 {
            for i in 0..<outCount {
                let c = simd_clamp(normalAccum[i] + SIMD3(repeating: invAccum[i]), .zero, SIMD3(repeating: 1))
                outPtr[i] = SIMD4(SIMD3<UInt8>(c * 255.0 + 0.5), 255)
            }
        } else {
            for i in 0..<outCount {
                let c = simd_clamp(normalAccum[i], .zero, SIMD3(repeating: 1))
                outPtr[i] = SIMD4(SIMD3<UInt8>(c * 255.0 + 0.5), 255)
            }
        }

        guard let cgImage = context.makeImage() else { return nil }
        return LightboxThumbnailResult(
            url: url,
            cgImage: cgImage,
            widthPx: nativeWidth,
            heightPx: nativeHeight,
            channelCount: totalChannelCount,
            physicalSizeXUm: physicalSizeXUm,
            fileSizeBytes: fileSizeBytes,
            saturatedFraction: maxSaturatedFraction
        )
    }

    /// Matches a display recipe channel to `channel`:
    /// exact wavelength first, then label or channel index when either side lacks wavelength metadata
    /// (never overwriting a known wavelength with a different known wavelength).
    private static func matchRecipeChannel(
        recipe: DisplayRecipe,
        channel: RenderChannel
    ) -> DisplayRecipeChannel? {
        if let nm = channel.wavelengthNm,
           let byNm = recipe.channels.first(where: { $0.wavelengthNm == nm }) {
            return byNm
        }
        if !channel.label.isEmpty,
           let byLabel = recipe.channels.first(where: {
               (channel.wavelengthNm == nil || $0.wavelengthNm == nil)
                   && !$0.label.isEmpty && $0.label == channel.label
           }) {
            return byLabel
        }
        if let byIndex = recipe.channels.first(where: {
            $0.index == channel.index && (channel.wavelengthNm == nil || $0.wavelengthNm == nil)
        }) {
            return byIndex
        }
        if recipe.channels.indices.contains(channel.index) {
            let candidate = recipe.channels[channel.index]
            if channel.wavelengthNm == nil || candidate.wavelengthNm == nil {
                return candidate
            }
        }
        return nil
    }

    private static func defaultTint(
        for ch: RenderChannel,
        farRedPrefersMagenta: Bool,
        used: inout Set<ChannelTint>
    ) -> ChannelTint {
        if ch.isStandardRGB {
            return ChannelTint(
                name: ch.label,
                r: ch.index == 0 ? 1 : 0,
                g: ch.index == 1 ? 1 : 0,
                b: ch.index == 2 ? 1 : 0
            )
        }
        var tint: ChannelTint
        if ch.wavelengthNm == nil, let rgba = ch.plane.metadata.omeColorRGBA {
            tint = ChannelLoader.metadataTint(rgba)
        } else if farRedPrefersMagenta, let nm = ch.wavelengthNm, [637, 640, 647].contains(nm), !used.contains(.magenta) {
            tint = .magenta
        } else {
            tint = ChannelLoader.defaultTint(forWavelengthNm: ch.wavelengthNm, fallbackIndex: ch.index)
            if used.contains(tint) {
                tint = ChannelTint.presets.first { !used.contains($0) } ?? tint
            }
        }
        used.insert(tint)
        return tint
    }

    private static func resolvedChannelLabel(
        embeddedName: String?,
        wavelengthNm: Int?,
        index: Int,
        channelCount: Int,
        url: URL
    ) -> String {
        let trimmed = embeddedName?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmed, !trimmed.isEmpty,
           wavelengthNm == nil || trimmed.lowercased().wholeMatch(of: /[0-9]+\s*(?:nm)?/) == nil {
            return trimmed
        }
        if let wavelengthNm {
            return "\(wavelengthNm) nm"
        }
        return channelCount > 1 ? "Channel \(index + 1)" : DIPSInspector.tiffStem(of: url)
    }

    /// Anti-aliased fast box downsample (2×2 sub-cell mean for large strides) preserving exact local intensity.
    private static func downsamplePlaneBoxMean(plane: TIFFPlane, outW: Int, outH: Int) -> [UInt16] {
        let pw = plane.width
        let ph = plane.height
        if pw == outW && ph == outH {
            return plane.pixels
        }
        var out = [UInt16](repeating: 0, count: outW * outH)
        let scaleX = Double(pw) / Double(outW)
        let scaleY = Double(ph) / Double(outH)

        // Precompute two interior X sample offsets per output column for fast 4-tap area averaging.
        var x0Table = [Int](repeating: 0, count: outW)
        var x1Table = [Int](repeating: 0, count: outW)
        for x in 0..<outW {
            let fx0 = (Double(x) + 0.25) * scaleX
            let fx1 = (Double(x) + 0.75) * scaleX
            x0Table[x] = min(pw - 1, max(0, Int(fx0)))
            x1Table[x] = min(pw - 1, max(0, Int(fx1)))
        }

        plane.pixels.withUnsafeBufferPointer { srcBuf in
            guard let src = srcBuf.baseAddress else { return }
            out.withUnsafeMutableBufferPointer { dstBuf in
                guard let dst = dstBuf.baseAddress else { return }
                for y in 0..<outH {
                    let y0 = min(ph - 1, max(0, Int((Double(y) + 0.25) * scaleY)))
                    let y1 = min(ph - 1, max(0, Int((Double(y) + 0.75) * scaleY)))
                    let r0 = y0 * pw
                    let r1 = y1 * pw
                    let dstRow = y * outW
                    for x in 0..<outW {
                        let cx0 = x0Table[x]
                        let cx1 = x1Table[x]
                        let sum = Int(src[r0 + cx0]) + Int(src[r0 + cx1])
                            + Int(src[r1 + cx0]) + Int(src[r1 + cx1])
                        dst[dstRow + x] = UInt16((sum + 2) >> 2)
                    }
                }
            }
        }
        return out
    }

    private static func computeSaturatedFraction(pixels: [UInt16]) -> Double {
        let total = pixels.count
        guard total > 0 else { return 0.0 }
        let strideStep = total > 8_388_608 ? max(1, total / 4_194_304) : 1
        var clipped = 0
        var sampled = 0
        pixels.withUnsafeBufferPointer { buf in
            guard let ptr = buf.baseAddress else { return }
            var i = 0
            while i < total {
                if ptr[i] == 65535 { clipped += 1 }
                sampled += 1
                i += strideStep
            }
        }
        return sampled > 0 ? Double(clipped) / Double(sampled) : 0.0
    }

    private static func renderLabelMaskThumbnail(plane: TIFFPlane, maxEdgePx: Int) -> CGImage? {
        guard plane.width > 0, plane.height > 0, plane.pixels.count == plane.width * plane.height else {
            return nil
        }
        let ratio = min(1.0, Double(maxEdgePx) / Double(max(plane.width, plane.height)))
        let width = max(1, Int((Double(plane.width) * ratio).rounded()))
        let height = max(1, Int((Double(plane.height) * ratio).rounded()))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
              ),
              let data = context.data else {
            return nil
        }
        let output = data.bindMemory(to: SIMD4<UInt8>.self, capacity: width * height)
        let columns = (0..<width).map { min(plane.width - 1, (2 * $0 + 1) * plane.width / (2 * width)) }
        for y in 0..<height {
            let row = min(plane.height - 1, (2 * y + 1) * plane.height / (2 * height)) * plane.width
            let dstRow = y * width
            for x in 0..<width {
                output[dstRow + x] = HeadlessExporter.labelPixel(plane.pixels, at: row + columns[x], width: plane.width)
            }
        }
        return context.makeImage()
    }
}
