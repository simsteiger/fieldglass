import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - Publication Export & Crop Configuration

public enum ExportLayout: String, CaseIterable, Sendable, Identifiable {
    case composite = "Composite"
    case splitGrid = "Split Grid"
    case figureInset = "Overview + Inset"
    case individualChannels = "Per-Channel"
    case stageDifference = "Residual Diff"

    public var id: String { rawValue }
}

public enum ExportFormat: String, CaseIterable, Sendable, Identifiable {
    case png = "PNG"
    case tiffRGB = "TIFF (RGB)"
    case jpeg = "JPEG"
    case rawTIFF16 = "Raw 16-bit TIFF"

    public var id: String { rawValue }

    public var fileExtension: String {
        switch self {
        case .png: return "png"
        case .tiffRGB, .rawTIFF16: return "tif"
        case .jpeg: return "jpg"
        }
    }

    public var utType: UTType {
        switch self {
        case .png: return .png
        case .tiffRGB, .rawTIFF16: return .tiff
        case .jpeg: return .jpeg
        }
    }

    public var subtitle: String {
        switch self {
        case .png: return "Lossless 8-bit sRGB · slides & manuscripts"
        case .tiffRGB: return "Lossless LZW 8-bit RGB with journal DPI tag"
        case .jpeg: return "Compact 92% sRGB · Slack, email & quick sharing"
        case .rawTIFF16: return "Exact unmodified uint16 pixels · Fiji / ImageJ calibrated"
        }
    }
}

public enum ExportScaleBarCorner: String, CaseIterable, Sendable, Identifiable {
    case bottomRight = "Bottom-Right"
    case bottomLeft = "Bottom-Left"
    case topRight = "Top-Right"
    case topLeft = "Top-Left"

    public var id: String { rawValue }
}

public struct ExportCropRect: Sendable, Equatable {
    public var x: Int
    public var y: Int
    public var width: Int
    public var height: Int

    public init(x: Int, y: Int, width: Int, height: Int) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public func clamped(toWidth maxW: Int, height maxH: Int) -> ExportCropRect {
        guard maxW > 0, maxH > 0 else { return ExportCropRect(x: 0, y: 0, width: 1, height: 1) }
        let cx = min(max(0, x), maxW - 1)
        let cy = min(max(0, y), maxH - 1)
        let cw = min(max(1, width), maxW - cx)
        let ch = min(max(1, height), maxH - cy)
        return ExportCropRect(x: cx, y: cy, width: cw, height: ch)
    }

    public func coversFullImage(width maxW: Int, height maxH: Int) -> Bool {
        let c = clamped(toWidth: maxW, height: maxH)
        return c.x == 0 && c.y == 0 && c.width == maxW && c.height == maxH
    }
}

public struct ExportConfiguration: Sendable, Equatable {
    public var layout: ExportLayout
    public var format: ExportFormat
    public var cropRect: ExportCropRect?
    public var showRaw: Bool
    public var showClipOverlay: Bool
    public var showMasks: Bool
    public var showScaleBar: Bool
    public var scaleBarCorner: ExportScaleBarCorner
    public var showScaleBarLabel: Bool
    public var showStitchSeams: Bool
    public var showSpotiflow: Bool
    public var spotProbThreshold: Double
    public var spotChannelThresholds: [String: Double]
    public var hiddenSpotChannels: Set<String>
    /// Active Spotiflow dataset override (custom CSV or selected multi-run) so export matches the live canvas 1:1.
    public var overrideSpotiflow: SpotiflowDataset?
    /// 0 = all, 1 = in cells only, 2 = outside cells only.
    public var spotCellFilterMode: Int
    /// Optional colocalized-only spot ID filter matching "Show Only Overlap on Image".
    public var spotColocAllowedIDs: Set<Int>?
    public var showChannelLabels: Bool
    /// Burns a publication-ready color-coded channel legend (`● 405 nm  ● 488 nm  ● 637 nm` or custom marker names like `DAPI · m6A · C23`) into exported composites/crops.
    public var showChannelLegend: Bool
    public var channelLegendCorner: ExportScaleBarCorner
    /// Optional custom publication names keyed by channel index (e.g., `[0: "DAPI", 1: "m6A", 2: "C23"]`).
    public var customChannelNames: [Int: String]
    /// Pixel-crisp nearest-neighbor magnification (`1`, `2`, `3`, `4`) for small cell crops.
    public var outputScale: Int
    /// Optional downscale ceiling for massive mosaics (`nil` = native).
    public var maxOutputEdge: Int?
    /// Journal print DPI metadata embedded into PNG / TIFF / JPEG (`72`, `300`, `600`).
    public var dpi: Int
    public var saveRecipeSidecar: Bool
    public var diffGain: Float

    public init(
        layout: ExportLayout = .composite,
        format: ExportFormat = .png,
        cropRect: ExportCropRect? = nil,
        showRaw: Bool = false,
        showClipOverlay: Bool = false,
        showMasks: Bool = false,
        showScaleBar: Bool = true,
        scaleBarCorner: ExportScaleBarCorner = .bottomRight,
        showScaleBarLabel: Bool = true,
        showStitchSeams: Bool = false,
        showSpotiflow: Bool = false,
        spotProbThreshold: Double = 0.5,
        spotChannelThresholds: [String: Double] = [:],
        hiddenSpotChannels: Set<String> = [],
        overrideSpotiflow: SpotiflowDataset? = nil,
        spotCellFilterMode: Int = 0,
        spotColocAllowedIDs: Set<Int>? = nil,
        showChannelLabels: Bool = true,
        showChannelLegend: Bool = false,
        channelLegendCorner: ExportScaleBarCorner = .topLeft,
        customChannelNames: [Int: String] = [:],
        outputScale: Int = 1,
        maxOutputEdge: Int? = nil,
        dpi: Int = 300,
        saveRecipeSidecar: Bool = false,
        diffGain: Float = 3.0
    ) {
        self.layout = layout
        self.format = format
        self.cropRect = cropRect
        self.showRaw = showRaw
        self.showClipOverlay = showClipOverlay
        self.showMasks = showMasks
        self.showScaleBar = showScaleBar
        self.scaleBarCorner = scaleBarCorner
        self.showScaleBarLabel = showScaleBarLabel
        self.showStitchSeams = showStitchSeams
        self.showSpotiflow = showSpotiflow
        self.spotProbThreshold = spotProbThreshold
        self.spotChannelThresholds = spotChannelThresholds
        self.hiddenSpotChannels = hiddenSpotChannels
        self.overrideSpotiflow = overrideSpotiflow
        self.spotCellFilterMode = spotCellFilterMode
        self.spotColocAllowedIDs = spotColocAllowedIDs
        self.showChannelLabels = showChannelLabels
        self.showChannelLegend = showChannelLegend
        self.channelLegendCorner = channelLegendCorner
        self.customChannelNames = customChannelNames
        self.outputScale = min(max(outputScale, 1), 4)
        self.maxOutputEdge = maxOutputEdge
        self.dpi = max(72, dpi)
        self.saveRecipeSidecar = saveRecipeSidecar
        self.diffGain = diffGain
    }
}

// MARK: - Cropping, Multi-Format Export & Publication Figure Layouts

extension HeadlessExporter {
    /// Slices every channel plane, optional raw sibling, optional Cellpose mask, and Spotiflow coordinates
    /// to an exact pixel sub-rectangle while preserving calibration and display settings.
    public static func cropBundle(_ bundle: ChannelBundle, to rawCrop: ExportCropRect) -> ChannelBundle {
        let crop = rawCrop.clamped(toWidth: bundle.width, height: bundle.height)
        if crop.coversFullImage(width: bundle.width, height: bundle.height) {
            return bundle
        }

        let croppedChannels: [LoadedChannel] = bundle.channels.map { ch in
            let p = cropPlane(ch.plane, crop: crop)
            let rp = ch.rawPlane.map { cropPlane($0, crop: crop) }
            return LoadedChannel(
                id: ch.id,
                index: ch.index,
                label: ch.label,
                wavelengthNm: ch.wavelengthNm,
                plane: p,
                stats: ch.stats,
                rawSiblingURL: ch.rawSiblingURL,
                rawPlane: rp,
                display: ch.display
            )
        }

        let croppedMask = bundle.maskPlane.map { cropPlane($0, crop: crop) }
        let croppedMaskCount: Int = {
            guard let m = croppedMask else { return 0 }
            var seen = Set<UInt16>()
            for v in m.pixels where v != 0 { seen.insert(v) }
            return seen.count
        }()

        let croppedSpots: SpotiflowDataset? = bundle.spotiflow.map { ds in
            let x0 = Double(crop.x), y0 = Double(crop.y)
            let x1 = Double(crop.x + crop.width), y1 = Double(crop.y + crop.height)
            let kept = ds.spots.compactMap { s -> SpotiflowSpot? in
                guard s.xPx >= x0, s.xPx < x1, s.yPx >= y0, s.yPx < y1 else { return nil }
                return SpotiflowSpot(
                    id: s.id, xPx: s.xPx - x0, yPx: s.yPx - y0, zPx: s.zPx,
                    probability: s.probability, wavelengthNm: s.wavelengthNm,
                    channelLabel: s.channelLabel, cellID: s.cellID, peakIntensity: s.peakIntensity
                )
            }
            return SpotiflowDataset(
                sourceDirectory: ds.sourceDirectory,
                channels: ds.channels,
                spots: kept,
                defaultThreshold: ds.defaultThreshold,
                spotsPerCell: ds.spotsPerCell,
                totalSpotsPerCell: ds.totalSpotsPerCell,
                denseCluster: nil,
                modelName: ds.modelName
            )
        }

        return ChannelBundle(
            title: bundle.title,
            sourceDirectory: bundle.sourceDirectory,
            width: crop.width,
            height: crop.height,
            channels: croppedChannels,
            isStandardRGB: bundle.isStandardRGB,
            physicalSizeXUm: bundle.physicalSizeXUm,
            physicalSizeYUm: bundle.physicalSizeYUm,
            fileFormat: bundle.fileFormat,
            isLabelMask: bundle.isLabelMask,
            maskURL: bundle.maskURL,
            maskPlane: croppedMask,
            maskCellCount: croppedMaskCount,
            stackDimensions: bundle.stackDimensions,
            sourceURLs: bundle.sourceURLs,
            dipsStages: bundle.dipsStages,
            dipsInfo: bundle.dipsInfo,
            dipsOverview: bundle.dipsOverview,
            stitchOverlay: nil,
            cellTable: bundle.cellTable,
            spotiflow: croppedSpots,
            spotiflowRuns: croppedSpots.map { [SpotiflowRun(id: "crop", name: $0.modelName ?? "crop", modelName: $0.modelName, directory: $0.sourceDirectory, dataset: $0)] } ?? []
        )
    }

    private static func cropPlane(_ plane: TIFFPlane, crop: ExportCropRect) -> TIFFPlane {
        let srcW = plane.width
        let dstW = crop.width
        let dstH = crop.height
        var out = [UInt16](repeating: 0, count: dstW * dstH)
        plane.pixels.withUnsafeBufferPointer { src in
            out.withUnsafeMutableBufferPointer { dst in
                guard let sBase = src.baseAddress, let dBase = dst.baseAddress else { return }
                for row in 0..<dstH {
                    let srcOffset = (crop.y + row) * srcW + crop.x
                    let dstOffset = row * dstW
                    dBase.advanced(by: dstOffset).update(from: sBase.advanced(by: srcOffset), count: dstW)
                }
            }
        }
        let m = plane.metadata
        let meta = TIFFMetadata(
            width: dstW, height: dstH,
            bitsPerSample: m.bitsPerSample, samplesPerPixel: m.samplesPerPixel,
            compression: m.compression, photometricInterpretation: m.photometricInterpretation,
            isBigEndian: m.isBigEndian, ifdOffset: m.ifdOffset,
            imageDescription: m.imageDescription, pageIndex: m.pageIndex, totalPages: m.totalPages,
            channelName: m.channelName, omeColorRGBA: m.omeColorRGBA,
            physicalSizeXUm: m.physicalSizeXUm, physicalSizeYUm: m.physicalSizeYUm,
            fileFormat: m.fileFormat, isFloat32Source: m.isFloat32Source,
            floatMin: m.floatMin, floatMax: m.floatMax
        )
        return TIFFPlane(url: plane.url, metadata: meta, pixels: out)
    }

    /// Renders a display-ready `CGImage` for any `ExportConfiguration` (Composite, Split Grid,
    /// Overview + Zoom Inset, Stage Residual), honoring crop, Spotiflow burn-in, scale bar placement,
    /// pixel-crisp upscaling, and max-edge constraints.
    private static func bundleWithSpotOverride(_ bundle: ChannelBundle, config: ExportConfiguration) -> ChannelBundle {
        guard let override = config.overrideSpotiflow else { return bundle }
        return ChannelBundle(
            title: bundle.title, sourceDirectory: bundle.sourceDirectory,
            width: bundle.width, height: bundle.height, channels: bundle.channels,
            isStandardRGB: bundle.isStandardRGB,
            physicalSizeXUm: bundle.physicalSizeXUm, physicalSizeYUm: bundle.physicalSizeYUm,
            fileFormat: bundle.fileFormat, isLabelMask: bundle.isLabelMask,
            maskURL: bundle.maskURL, maskPlane: bundle.maskPlane, maskCellCount: bundle.maskCellCount,
            stackDimensions: bundle.stackDimensions, sourceURLs: bundle.sourceURLs,
            dipsStages: bundle.dipsStages, dipsInfo: bundle.dipsInfo, dipsOverview: bundle.dipsOverview,
            stitchOverlay: bundle.stitchOverlay, cellTable: bundle.cellTable,
            spotiflow: override, spotiflowRuns: bundle.spotiflowRuns
        )
    }

    public static func renderConfiguredCGImage(
        bundle rawBundle: ChannelBundle,
        partner: ChannelBundle? = nil,
        config: ExportConfiguration
    ) throws -> CGImage {
        let bundle = bundleWithSpotOverride(rawBundle, config: config)
        let activeCrop = config.cropRect?.clamped(toWidth: bundle.width, height: bundle.height)
        let isCropped = activeCrop.map { !$0.coversFullImage(width: bundle.width, height: bundle.height) } ?? false

        if config.layout == .figureInset, let crop = activeCrop, isCropped {
            let insetImg = try renderFigureInsetCGImage(fullBundle: bundle, crop: crop, config: config)
            return applyOutputScaling(insetImg, outputScale: 1, maxEdge: config.maxOutputEdge)
        }

        let target = activeCrop.map { cropBundle(bundle, to: $0) } ?? bundle
        let targetPartner = (partner != nil && activeCrop != nil) ? cropBundle(partner!, to: activeCrop!) : partner
        let seamsAllowed = config.showStitchSeams && !isCropped

        let baseImage: CGImage
        switch config.layout {
        case .stageDifference:
            if let p = targetPartner {
                baseImage = try renderStageDifferenceCGImage(current: target, partner: p, gain: config.diffGain, showScaleBar: false)
            } else {
                baseImage = try renderCGImage(bundle: target, showRaw: config.showRaw, showClipOverlay: config.showClipOverlay,
                                              showMasks: config.showMasks, showScaleBar: false, showStitchSeams: seamsAllowed)
            }
        case .splitGrid where target.channels.count >= 2 && !target.isLabelMask:
            return try renderConfiguredSplitGrid(bundle: target, config: config)
        case .composite, .splitGrid, .figureInset, .individualChannels:
            baseImage = try renderCGImage(bundle: target, showRaw: config.showRaw, showClipOverlay: config.showClipOverlay,
                                          showMasks: config.showMasks, showScaleBar: false, showStitchSeams: seamsAllowed)
        }

        // Scale pixels FIRST so vector overlays (scale bar text + subpixel Spotiflow rings) render razor-sharp at final output resolution!
        let scaled = applyOutputScaling(baseImage, outputScale: config.outputScale, maxEdge: config.maxOutputEdge)
        let effectiveScale = Double(scaled.width) / Double(max(1, target.width))
        return try decorateImage(
            scaled,
            bundle: target,
            spotChannelFilter: nil,
            config: config,
            drawBar: config.showScaleBar,
            pxScale: effectiveScale
        )
    }

    private static func renderConfiguredSplitGrid(bundle: ChannelBundle, config: ExportConfiguration) throws -> CGImage {
        let tileCount = bundle.channels.count + 1
        let cols = tileCount <= 3 ? tileCount : (tileCount <= 4 ? 2 : (tileCount <= 6 ? 3 : 4))
        let rows = (tileCount + cols - 1) / cols
        let rawTileW = bundle.width * config.outputScale
        let rawTileH = bundle.height * config.outputScale
        var tileScale = Double(config.outputScale)
        if let maxEdge = config.maxOutputEdge, maxEdge >= 64 {
            let unscaledTotal = max(cols * rawTileW, rows * rawTileH)
            if unscaledTotal > maxEdge {
                tileScale *= Double(maxEdge) / Double(unscaledTotal)
            }
        }
        let tileW = max(16, Int((Double(bundle.width) * tileScale).rounded()))
        let tileH = max(16, Int((Double(bundle.height) * tileScale).rounded()))
        let effScale = Double(tileW) / Double(max(1, bundle.width))
        let gap = max(4, tileW / 160)
        let totalW = cols * tileW + (cols - 1) * gap
        let totalH = rows * tileH + (rows - 1) * gap

        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: totalW, height: totalH, bitsPerComponent: 8,
                                  bytesPerRow: totalW * 4, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        else { throw FieldglassError.exportFailed("Could not allocate split-grid canvas.") }
        ctx.setFillColor(red: 0.0431, green: 0.0549, blue: 0.0745, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: totalW, height: totalH))

        for tileIndex in 0..<tileCount {
            let isComposite = tileIndex == bundle.channels.count
            var tileBundle = bundle
            if !isComposite {
                for i in tileBundle.channels.indices {
                    tileBundle.channels[i].display.isVisible = (i == tileIndex)
                }
            }
            let rawTile = try renderCGImage(
                bundle: tileBundle,
                showRaw: config.showRaw,
                showClipOverlay: config.showClipOverlay,
                showMasks: isComposite && config.showMasks,
                showScaleBar: false
            )
            let scaledTile = resizeImage(rawTile, toWidth: tileW, toHeight: tileH, crisp: effScale > 1.05)
            let channelFilter: LoadedChannel? = isComposite ? nil : bundle.channels[tileIndex]
            let tileImg = try decorateImage(
                scaledTile,
                bundle: tileBundle,
                spotChannelFilter: channelFilter,
                config: config,
                drawBar: isComposite && config.showScaleBar,
                pxScale: effScale
            )
            let col = tileIndex % cols
            let rowFromTop = tileIndex / cols
            let rowFromBottom = (rows - 1) - rowFromTop
            let rect = CGRect(x: col * (tileW + gap), y: rowFromBottom * (tileH + gap), width: tileW, height: tileH)
            ctx.draw(tileImg, in: rect)

            if config.showChannelLabels {
                let custom = (!isComposite ? config.customChannelNames[tileIndex]?.trimmingCharacters(in: .whitespaces) : nil)
                let title = isComposite ? "Composite" : ((custom?.isEmpty == false ? custom! : nil) ?? bundle.channels[tileIndex].label)
                let tint = isComposite ? ChannelTint.gray : bundle.channels[tileIndex].display.tint
                drawTileBadge(ctx, in: rect, title: title, tint: tint, isComposite: isComposite)
            }
        }
        guard let out = ctx.makeImage() else {
            throw FieldglassError.exportFailed("Could not finalize split-grid image.")
        }
        return out
    }

    /// Publication-ready Overview + Zoom Inset figure: full image with crisp crop box on the left,
    /// nearest-neighbor zoomed crop panel on the right, each with its own calibrated scale bar.
    private static func renderFigureInsetCGImage(
        fullBundle: ChannelBundle,
        crop: ExportCropRect,
        config: ExportConfiguration
    ) throws -> CGImage {
        let overviewRaw = try renderCGImage(
            bundle: fullBundle,
            showRaw: config.showRaw,
            showClipOverlay: config.showClipOverlay,
            showMasks: config.showMasks,
            showScaleBar: false,
            showStitchSeams: config.showStitchSeams
        )
        let overviewImg = try decorateImage(
            overviewRaw,
            bundle: fullBundle,
            spotChannelFilter: nil,
            config: config,
            drawBar: config.showScaleBar
        )

        let cropped = cropBundle(fullBundle, to: crop)
        let insetRaw = try renderCGImage(
            bundle: cropped,
            showRaw: config.showRaw,
            showClipOverlay: config.showClipOverlay,
            showMasks: config.showMasks,
            showScaleBar: false
        )
        let insetDecorated = try decorateImage(
            insetRaw,
            bundle: cropped,
            spotChannelFilter: nil,
            config: config,
            drawBar: false
        )

        // Match panel height to overview height (capped sensibly so huge stitches stay brisk)
        let panelH = min(max(overviewImg.height, 420), 1600)
        let ovScale = Double(panelH) / Double(max(1, overviewImg.height))
        let ovW = max(1, Int((Double(overviewImg.width) * ovScale).rounded()))
        let insetScale = Double(panelH) / Double(max(1, insetDecorated.height))
        let insetW = max(1, Int((Double(insetDecorated.width) * insetScale).rounded()))
        let gap = max(6, panelH / 90)
        let totalW = ovW + gap + insetW

        var data = Data(count: totalW * panelH * 4)
        let outImg: CGImage? = try data.withUnsafeMutableBytes { bytes in
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let ctx = CGContext(data: bytes.baseAddress, width: totalW, height: panelH,
                                      bitsPerComponent: 8, bytesPerRow: totalW * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
            else { throw FieldglassError.exportFailed("Could not allocate figure-inset canvas.") }
            ctx.setFillColor(red: 0.0431, green: 0.0549, blue: 0.0745, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: totalW, height: panelH))

            // Draw Overview (left)
            let ovRect = CGRect(x: 0, y: 0, width: ovW, height: panelH)
            ctx.interpolationQuality = .high
            ctx.draw(overviewImg, in: ovRect)

            // Draw crisp crop box callout on Overview (CGContext Y is flipped relative to image top-left!)
            let boxX = Double(crop.x) * ovScale
            let boxY = Double(fullBundle.height - crop.y - crop.height) * ovScale
            let boxW = Double(crop.width) * ovScale
            let boxH = Double(crop.height) * ovScale
            let boxRect = CGRect(x: boxX, y: boxY, width: boxW, height: boxH)
            let strokeW = max(2.0, CGFloat(panelH) / 360.0)
            ctx.setStrokeColor(red: 0, green: 0, blue: 0, alpha: 0.78)
            ctx.setLineWidth(strokeW + 2.0)
            ctx.stroke(boxRect)
            ctx.setStrokeColor(red: 0.22, green: 0.90, blue: 0.58, alpha: 1)
            ctx.setLineWidth(strokeW)
            ctx.stroke(boxRect)

            // Draw Zoom Inset (right) using crisp pixel-exact interpolation
            let inRect = CGRect(x: ovW + gap, y: 0, width: insetW, height: panelH)
            ctx.interpolationQuality = .none
            ctx.draw(insetDecorated, in: inRect)
            ctx.setStrokeColor(red: 0.22, green: 0.90, blue: 0.58, alpha: 0.85)
            ctx.setLineWidth(strokeW)
            ctx.stroke(inRect.insetBy(dx: strokeW * 0.5, dy: strokeW * 0.5))

            if config.showChannelLabels {
                drawTileBadge(ctx, in: ovRect, title: "Overview", tint: .gray, isComposite: true)
                let umNote: String
                if let um = fullBundle.physicalSizeXUm, um > 0 {
                    umNote = String(format: "Inset · %.1f × %.1f µm", Double(crop.width) * um, Double(crop.height) * um)
                } else {
                    umNote = "Inset · \(crop.width) × \(crop.height) px"
                }
                drawTileBadge(ctx, in: inRect, title: umNote, tint: .green, isComposite: true)
            }

            // Burn publication color-coded channel legend on the Overview panel (bottom-left or opposite scale bar)
            if config.showChannelLegend, !fullBundle.isLabelMask, !fullBundle.isStandardRGB {
                let visibleChs = fullBundle.channels.enumerated().filter { $0.element.display.isVisible }
                if !visibleChs.isEmpty {
                    let legendCorner: ExportScaleBarCorner = (config.showChannelLabels && config.channelLegendCorner == .topLeft)
                        ? .bottomLeft : config.channelLegendCorner
                    drawChannelLegend(ctx: ctx, in: ovRect, channels: visibleChs,
                                      customNames: config.customChannelNames, corner: legendCorner)
                }
            }

            // Draw calibrated scale bar specifically sized for the zoomed inset panel!
            if config.showScaleBar,
               let spec = ScaleBarMath.compute(viewportWidthPx: Double(insetW), scalePxPerImagePx: insetScale,
                                               physicalSizeXUm: fullBundle.physicalSizeXUm) {
                let insetMargin = max(12.0, CGFloat(panelH) / 48.0).rounded()
                let size = min(36, max(11, (CGFloat(insetW) / 42).rounded()))
                let thickness = max(3, (size / 3).rounded())
                let length = min(CGFloat(insetW) * 0.45, spec.lengthDisplayPixels.rounded())
                let barX: CGFloat = (config.scaleBarCorner == .bottomLeft || config.scaleBarCorner == .topLeft)
                    ? (inRect.minX + insetMargin) : (inRect.maxX - insetMargin - length)
                let barY: CGFloat = (config.scaleBarCorner == .topLeft || config.scaleBarCorner == .topRight)
                    ? (inRect.maxY - insetMargin - thickness - (config.showScaleBarLabel ? (size * 1.45).rounded() : 0))
                    : (inRect.minY + insetMargin)
                let bar = CGRect(x: barX, y: barY, width: length, height: thickness)
                let path = CGPath(roundedRect: bar, cornerWidth: thickness / 2, cornerHeight: thickness / 2, transform: nil)
                ctx.setStrokeColor(CGColor(gray: 0, alpha: 0.86))
                ctx.setLineWidth(3)
                ctx.addPath(path); ctx.strokePath()
                ctx.setFillColor(CGColor(gray: 1, alpha: 1))
                ctx.addPath(path); ctx.fillPath()
                if config.showScaleBarLabel {
                    let font = CTFontCreateWithName("Menlo-Bold" as CFString, size, nil)
                    let label = NSAttributedString(string: spec.label, attributes: [
                        NSAttributedString.Key(kCTFontAttributeName as String): font,
                        NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true
                    ])
                    let line = CTLineCreateWithAttributedString(label)
                    let labelW = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
                    let x = max(inRect.minX + insetMargin, min(bar.midX - labelW / 2, inRect.maxX - labelW - insetMargin))
                    let baseline = CGPoint(x: x.rounded(), y: bar.maxY + (size * 0.45).rounded())
                    ctx.setLineJoin(.round)
                    ctx.setTextDrawingMode(.stroke); ctx.textPosition = baseline; CTLineDraw(line, ctx)
                    ctx.setTextDrawingMode(.fill); ctx.textPosition = baseline; CTLineDraw(line, ctx)
                }
            }

            return ctx.makeImage()
        }
        guard let outImg else {
            throw FieldglassError.exportFailed("Could not finalize figure inset.")
        }
        return outImg
    }

    private static func decorateImage(
        _ image: CGImage,
        bundle: ChannelBundle,
        spotChannelFilter: LoadedChannel?,
        config: ExportConfiguration,
        drawBar: Bool,
        pxScale: Double = 1.0
    ) throws -> CGImage {
        let needSpots = config.showSpotiflow && (bundle.spotiflow?.spots.isEmpty == false)
        let needBar = drawBar && bundle.hasValidCalibration
        let needLegend = config.showChannelLegend && spotChannelFilter == nil && !bundle.isLabelMask && !bundle.isStandardRGB
            && bundle.channels.contains(where: \.display.isVisible)
        let needSingleLegend = config.showChannelLegend && spotChannelFilter != nil && !bundle.isLabelMask && !bundle.isStandardRGB
        guard needSpots || needBar || needLegend || needSingleLegend else { return image }

        let width = image.width, height = image.height
        var data = Data(count: width * height * 4)
        try data.withUnsafeMutableBytes { bytes in
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let ctx = CGContext(data: bytes.baseAddress, width: width, height: height,
                                      bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
            else { throw FieldglassError.exportFailed("Could not create decoration context.") }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

            if needSpots, let sf = bundle.spotiflow {
                drawSpotiflowRings(ctx: ctx, sf: sf, bundle: bundle, channelFilter: spotChannelFilter,
                                   width: width, height: height, pxScale: pxScale, config: config)
            }
            if needLegend || needSingleLegend {
                let entries: [(offset: Int, element: LoadedChannel)]
                if let single = spotChannelFilter {
                    let idx = bundle.channels.firstIndex(where: { $0.id == single.id }) ?? 0
                    entries = [(idx, single)]
                } else {
                    entries = bundle.channels.enumerated().filter { $0.element.display.isVisible }
                }
                if !entries.isEmpty {
                    // Auto-avoid colliding with the scale bar if both pick the same corner!
                    var corner = config.channelLegendCorner
                    if needBar && corner == config.scaleBarCorner {
                        corner = (corner == .bottomRight || corner == .bottomLeft) ? .topLeft : .bottomLeft
                    }
                    drawChannelLegend(ctx: ctx, in: CGRect(x: 0, y: 0, width: width, height: height),
                                      channels: entries, customNames: config.customChannelNames, corner: corner)
                }
            }
        }
        if needBar,
           let spec = ScaleBarMath.compute(viewportWidthPx: Double(width), scalePxPerImagePx: pxScale,
                                           physicalSizeXUm: bundle.physicalSizeXUm) {
            try drawScaleBar(spec, width: width, height: height, data: &data,
                             corner: config.scaleBarCorner, showLabel: config.showScaleBarLabel)
        }
        guard let provider = CGDataProvider(data: data as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let out = CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
              ) else {
            throw FieldglassError.exportFailed("Could not finalize decorated image.")
        }
        return out
    }

    /// Draws a publication-ready color-coded channel legend (`● DAPI  ● m6A  ● C23` or `● 405 nm  ● 488 nm  ● 637 nm`)
    /// directly onto the exported figure in the chosen corner.
    private static func drawChannelLegend(
        ctx: CGContext,
        in rect: CGRect,
        channels: [(offset: Int, element: LoadedChannel)],
        customNames: [Int: String],
        corner: ExportScaleBarCorner
    ) {
        let minSide = min(rect.width, rect.height)
        let fontSize = min(30.0, max(11.0, (minSide / 38.0).rounded()))
        let margin = max(8.0, (fontSize * 0.72).rounded())
        let padX = (fontSize * 0.60).rounded()
        let padY = (fontSize * 0.36).rounded()
        let dotR = max(3.0, (fontSize * 0.28).rounded())
        let dotGap = (fontSize * 0.36).rounded()
        let itemGap = (fontSize * 0.85).rounded()
        let font = CTFontCreateWithName("HelveticaNeue-Bold" as CFString, fontSize, nil)

        struct Entry {
            let line: CTLine
            let textW: CGFloat
            let color: CGColor
        }
        let entries: [Entry] = channels.map { idx, ch in
            let custom = customNames[idx]?.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = (custom?.isEmpty == false ? custom! : nil) ?? ch.label
            let rgb: (CGFloat, CGFloat, CGFloat) = {
                switch ch.display.lut {
                case .tint: return (CGFloat(ch.display.tint.r), CGFloat(ch.display.tint.g), CGFloat(ch.display.tint.b))
                case .grayscale, .invertedGray: return (0.94, 0.94, 0.96)
                case .fire: return (1.0, 0.64, 0.18)
                case .viridis: return (0.28, 0.88, 0.56)
                case .cyanHot: return (0.20, 0.90, 1.0)
                }
            }()
            let col = CGColor(red: rgb.0, green: rgb.1, blue: rgb.2, alpha: 1.0)
            let attr = NSAttributedString(string: name, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): col
            ])
            let line = CTLineCreateWithAttributedString(attr)
            let w = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
            return Entry(line: line, textW: w, color: col)
        }

        let totalInlineW = entries.reduce(CGFloat(0)) { $0 + dotR * 2 + dotGap + $1.textW }
            + CGFloat(max(0, entries.count - 1)) * itemGap + padX * 2
        let useStacked = totalInlineW > rect.width * 0.78 && entries.count > 1

        let pillW: CGFloat
        let pillH: CGFloat
        let rowH = (fontSize * 1.38).rounded()
        if useStacked {
            let maxRowW = entries.map { dotR * 2 + dotGap + $0.textW }.max() ?? 40
            pillW = min(rect.width - margin * 2, maxRowW + padX * 2)
            pillH = CGFloat(entries.count) * rowH + padY * 2
        } else {
            pillW = min(rect.width - margin * 2, totalInlineW)
            pillH = rowH + padY * 2
        }

        let x: CGFloat = (corner == .topRight || corner == .bottomRight)
            ? (rect.maxX - margin - pillW) : (rect.minX + margin)
        let y: CGFloat = (corner == .topLeft || corner == .topRight)
            ? (rect.maxY - margin - pillH) : (rect.minY + margin)
        let pill = CGRect(x: x.rounded(), y: y.rounded(), width: pillW.rounded(), height: pillH.rounded())

        ctx.saveGState()
        let cornerR = min(pillH * 0.35, 10.0)
        let path = CGPath(roundedRect: pill, cornerWidth: cornerR, cornerHeight: cornerR, transform: nil)
        ctx.setFillColor(red: 0.03, green: 0.045, blue: 0.068, alpha: 0.80)
        ctx.addPath(path); ctx.fillPath()
        ctx.setStrokeColor(red: 1, green: 1, blue: 1, alpha: 0.16)
        ctx.setLineWidth(max(1.0, fontSize * 0.06))
        ctx.addPath(path); ctx.strokePath()

        if useStacked {
            for (i, e) in entries.enumerated() {
                let rowBottom = pill.maxY - padY - CGFloat(i + 1) * rowH
                let midY = rowBottom + rowH * 0.5
                let dotX = pill.minX + padX + dotR
                ctx.setFillColor(e.color)
                ctx.fillEllipse(in: CGRect(x: dotX - dotR, y: midY - dotR, width: dotR * 2, height: dotR * 2))
                ctx.textPosition = CGPoint(x: dotX + dotR + dotGap, y: rowBottom + fontSize * 0.28)
                CTLineDraw(e.line, ctx)
            }
        } else {
            var curX = pill.minX + padX
            let midY = pill.midY
            let baseY = pill.minY + padY + fontSize * 0.28
            for e in entries {
                ctx.setFillColor(e.color)
                ctx.fillEllipse(in: CGRect(x: curX, y: midY - dotR, width: dotR * 2, height: dotR * 2))
                curX += dotR * 2 + dotGap
                ctx.textPosition = CGPoint(x: curX, y: baseY)
                CTLineDraw(e.line, ctx)
                curX += e.textW + itemGap
            }
        }
        ctx.restoreGState()
    }

    private static func drawSpotiflowRings(
        ctx: CGContext,
        sf: SpotiflowDataset,
        bundle: ChannelBundle,
        channelFilter: LoadedChannel?,
        width: Int,
        height: Int,
        pxScale: Double,
        config: ExportConfiguration
    ) {
        let radius = max(2.8, min(7.5, CGFloat(max(width, height)) / 320.0))
        let lw = max(1.1, radius * 0.32)
        var tintByNm: [Int: ChannelTint] = [:]
        for ch in bundle.channels {
            if let nm = ch.wavelengthNm { tintByNm[nm] = ch.display.tint }
        }
        let s = CGFloat(pxScale)
        ctx.setLineWidth(lw)
        for spot in sf.spots {
            let effThresh = config.spotChannelThresholds[spot.channelLabel] ?? config.spotProbThreshold
            guard spot.probability >= effThresh else { continue }
            if let allowed = config.spotColocAllowedIDs, !allowed.contains(spot.id) { continue }
            if config.spotCellFilterMode == 1 && !spot.isInsideCell { continue }
            if config.spotCellFilterMode == 2 && spot.isInsideCell { continue }
            if let filter = channelFilter {
                guard SpotiflowReader.spotMatchesChannel(spot, channel: filter) else { continue }
            } else if config.hiddenSpotChannels.contains(spot.channelLabel) {
                continue
            }
            // Match Metal shader & PSF loupe pixel-center convention (+0.5)!
            let cx = CGFloat(spot.xPx + 0.5) * s
            let cy = CGFloat(height) - CGFloat(spot.yPx + 0.5) * s
            let tint: ChannelTint = bundle.channels.first(where: { SpotiflowReader.spotMatchesChannel(spot, channel: $0) })?.display.tint
                ?? (spot.wavelengthNm.flatMap { tintByNm[$0] })
                ?? .yellow
            let rect = CGRect(x: cx - radius, y: cy - radius, width: radius * 2, height: radius * 2)
            ctx.setStrokeColor(red: CGFloat(tint.r), green: CGFloat(tint.g), blue: CGFloat(tint.b), alpha: 0.92)
            ctx.strokeEllipse(in: rect)
        }
    }

    private static func resizeImage(_ image: CGImage, toWidth targetW: Int, toHeight targetH: Int, crisp: Bool) -> CGImage {
        guard targetW != image.width || targetH != image.height else { return image }
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: targetW, height: targetH, bitsPerComponent: 8,
                                  bytesPerRow: targetW * 4, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        else { return image }
        ctx.interpolationQuality = crisp ? .none : .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))
        return ctx.makeImage() ?? image
    }

    private static func applyOutputScaling(_ image: CGImage, outputScale: Int, maxEdge: Int?) -> CGImage {
        let s = min(max(outputScale, 1), 4)
        var targetW = image.width * s
        var targetH = image.height * s
        var crisp = s > 1
        if let maxEdge, maxEdge >= 64, max(targetW, targetH) > maxEdge {
            let ratio = Double(maxEdge) / Double(max(targetW, targetH))
            targetW = max(1, Int((Double(targetW) * ratio).rounded()))
            targetH = max(1, Int((Double(targetH) * ratio).rounded()))
            crisp = false
        }
        return resizeImage(image, toWidth: targetW, toHeight: targetH, crisp: crisp)
    }

    // MARK: - Multi-Format Writing (PNG / LZW RGB TIFF / JPEG / Lossless 16-bit ImageJ TIFF)

    /// Executes any `ExportConfiguration` and returns all files written (multiple files for `.individualChannels`
    /// and/or `.fieldglass.json` recipe sidecar).
    @discardableResult
    public static func exportConfigured(
        bundle rawBundle: ChannelBundle,
        partner: ChannelBundle? = nil,
        config: ExportConfiguration,
        to outputURL: URL
    ) throws -> [URL] {
        var written: [URL] = []
        let bundle = bundleWithSpotOverride(rawBundle, config: config)
        let activeCrop = config.cropRect?.clamped(toWidth: bundle.width, height: bundle.height)
        let cropped = activeCrop.map { cropBundle(bundle, to: $0) } ?? bundle

        if config.format == .rawTIFF16 {
            let visible = cropped.channels.filter(\.display.isVisible)
            let chosen = visible.isEmpty ? cropped.channels : visible
            if config.layout == .individualChannels && chosen.count > 1 {
                let baseDir = outputURL.deletingLastPathComponent()
                let stem = outputURL.deletingPathExtension().lastPathComponent
                try FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
                for ch in chosen {
                    let safeName = sanitizeFilenameComponent(ch.label)
                    let fileURL = baseDir.appendingPathComponent("\(stem)_\(safeName).tif")
                    var single = cropped
                    single.channels = [ch]
                    try writeRaw16BitTIFF(bundle: single, to: fileURL, showRaw: config.showRaw)
                    written.append(fileURL)
                }
            } else {
                try writeRaw16BitTIFF(bundle: cropped, to: outputURL, showRaw: config.showRaw)
                written.append(outputURL)
            }
        } else if config.layout == .individualChannels && cropped.channels.count > 1 && !cropped.isLabelMask {
            let baseDir = outputURL.deletingLastPathComponent()
            let stem = outputURL.deletingPathExtension().lastPathComponent
            let ext = config.format.fileExtension
            try FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
            for (idx, ch) in cropped.channels.enumerated() {
                var single = cropped
                for j in single.channels.indices { single.channels[j].display.isVisible = (j == idx) }
                let rawImg = try renderCGImage(bundle: single, showRaw: config.showRaw,
                                               showClipOverlay: config.showClipOverlay, showMasks: false, showScaleBar: false)
                let scaled = applyOutputScaling(rawImg, outputScale: config.outputScale, maxEdge: config.maxOutputEdge)
                let effScale = Double(scaled.width) / Double(max(1, single.width))
                let dec = try decorateImage(scaled, bundle: single, spotChannelFilter: ch,
                                            config: config, drawBar: config.showScaleBar, pxScale: effScale)
                let safeName = sanitizeFilenameComponent(ch.label)
                let chURL = baseDir.appendingPathComponent("\(stem)_\(safeName).\(ext)")
                try writeDisplayImage(dec, format: config.format, dpi: config.dpi, to: chURL)
                written.append(chURL)
            }
            // Also export the merged composite alongside the per-channel files!
            var compCfg = config
            compCfg.layout = .composite
            let compImg = try renderConfiguredCGImage(bundle: bundle, partner: partner, config: compCfg)
            let compURL = baseDir.appendingPathComponent("\(stem)_composite.\(ext)")
            try writeDisplayImage(compImg, format: config.format, dpi: config.dpi, to: compURL)
            written.append(compURL)
        } else {
            let img = try renderConfiguredCGImage(bundle: bundle, partner: partner, config: config)
            try writeDisplayImage(img, format: config.format, dpi: config.dpi, to: outputURL)
            written.append(outputURL)
        }

        if config.saveRecipeSidecar {
            let recipeURL = outputURL.deletingPathExtension().appendingPathExtension("fieldglass.json")
            let recipe = DisplayRecipe.capture(
                from: bundle,
                showScaleBar: config.showScaleBar,
                showMasks: config.showMasks,
                showClipOverlay: config.showClipOverlay
            )
            try recipe.save(to: recipeURL)
            written.append(recipeURL)
        }
        return written
    }

    public static func writeDisplayImage(_ image: CGImage, format: ExportFormat, dpi: Int, to outputURL: URL) throws {
        do {
            try FileManager.default.createDirectory(at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        } catch {
            throw FieldglassError.exportFailed(error.localizedDescription)
        }
        guard let dest = CGImageDestinationCreateWithURL(outputURL as CFURL, format.utType.identifier as CFString, 1, nil) else {
            throw FieldglassError.exportFailed("Could not create \(outputURL.lastPathComponent).")
        }
        var props: [CFString: Any] = [
            kCGImagePropertyDPIWidth: dpi,
            kCGImagePropertyDPIHeight: dpi
        ]
        switch format {
        case .png:
            props[kCGImagePropertyPNGDictionary] = [kCGImagePropertyPNGCompressionFilter: IMAGEIO_PNG_FILTER_NONE]
        case .tiffRGB:
            props[kCGImagePropertyTIFFDictionary] = [
                kCGImagePropertyTIFFCompression: 5, // LZW lossless
                kCGImagePropertyTIFFXResolution: dpi,
                kCGImagePropertyTIFFYResolution: dpi
            ]
        case .jpeg:
            props[kCGImageDestinationLossyCompressionQuality] = 0.92
        case .rawTIFF16:
            break
        }
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw FieldglassError.exportFailed("Could not write \(outputURL.lastPathComponent).")
        }
    }

    /// Writes a lossless, ImageJ-compatible uncompressed 16-bit grayscale multi-page TIFF containing
    /// exact unmodified `uint16` sample values and calibrated `µm/px` resolution tags.
    public static func writeRaw16BitTIFF(bundle: ChannelBundle, to outputURL: URL, showRaw: Bool = false) throws {
        let channelsToWrite: [LoadedChannel] = {
            let visible = bundle.channels.filter(\.display.isVisible)
            return visible.isEmpty ? bundle.channels : visible
        }()
        guard !channelsToWrite.isEmpty else { throw FieldglassError.emptyInput }
        let width = bundle.width
        let height = bundle.height
        let planeBytes = width * height * 2
        let totalPixelBytes = UInt64(planeBytes) * UInt64(channelsToWrite.count)
        guard width > 0, height > 0, totalPixelBytes < 3_900_000_000 else {
            throw FieldglassError.exportFailed("16-bit TIFF exceeds 4 GB classic TIFF limit; crop a smaller ROI or export per-channel.")
        }

        try FileManager.default.createDirectory(at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        var descLines = [
            "ImageJ=1.54",
            "images=\(channelsToWrite.count)",
            "channels=\(channelsToWrite.count)",
            "slices=1",
            "frames=1",
            "hyperstack=true",
            "mode=composite"
        ]
        if let um = bundle.physicalSizeXUm, um.isFinite, um > 0 {
            descLines.append("unit=um")
        }
        let descBytes = Array((descLines.joined(separator: "\n") + "\n\0").utf8)

        // Resolution rational: pixels per µm when calibrated, else 1/1
        let resNum: UInt32
        let resDen: UInt32
        if let um = bundle.physicalSizeXUm, um.isFinite, um > 0 {
            resDen = 1_000_000
            resNum = UInt32(min(Double(UInt32.max - 1), max(1.0, (Double(resDen) / um).rounded())))
        } else {
            resNum = 1
            resDen = 1
        }

        // Layout:
        // [0..<8]       TIFF Header ("II", 42, firstIFDOffset)
        // [8 ..]        For each page p: [pixel data (planeBytes)]
        // [after data]  Shared description bytes + XRes/YRes rationals (16 bytes)
        // [after extra] IFDs (one per page, chained via nextIFDOffset)
        var data = Data()
        let numPages = channelsToWrite.count
        let pixelStart: UInt32 = 8
        let afterPixels = pixelStart + UInt32(planeBytes * numPages)
        let descOffset = afterPixels
        let xResOffset = descOffset + UInt32(descBytes.count)
        let yResOffset = xResOffset + 8
        let firstIFDOffset = yResOffset + 8
        let tagCount = 13
        let ifdSize = UInt32(2 + tagCount * 12 + 4)

        data.reserveCapacity(Int(firstIFDOffset + ifdSize * UInt32(numPages)))

        func appendU16(_ v: UInt16) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        func appendU32(_ v: UInt32) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        func appendTag(_ tag: UInt16, type: UInt16, count: UInt32, value: UInt32) {
            appendU16(tag); appendU16(type); appendU32(count); appendU32(value)
        }

        // Header
        data.append(contentsOf: [0x49, 0x49]) // "II" little-endian
        appendU16(42)
        appendU32(firstIFDOffset)

        // Pixel payloads (uncompressed uint16 little-endian)
        for ch in channelsToWrite {
            let plane = (showRaw ? ch.rawPlane : nil) ?? ch.plane
            guard plane.pixels.count == width * height else {
                throw FieldglassError.exportFailed("Plane buffer size mismatch for \(ch.label).")
            }
            plane.pixels.withUnsafeBytes { raw in
                data.append(contentsOf: raw)
            }
        }

        // Extra payload: ImageDescription + XResolution + YResolution rationals
        data.append(contentsOf: descBytes)
        appendU32(resNum); appendU32(resDen)
        appendU32(resNum); appendU32(resDen)

        // IFDs (tags MUST be strictly sorted by ascending tag ID per TIFF 6.0 spec!)
        for page in 0..<numPages {
            let stripOffset = pixelStart + UInt32(page * planeBytes)
            let nextIFD: UInt32 = (page + 1 < numPages) ? (firstIFDOffset + UInt32(page + 1) * ifdSize) : 0
            appendU16(UInt16(tagCount))
            appendTag(256, type: 4, count: 1, value: UInt32(width))             // ImageWidth
            appendTag(257, type: 4, count: 1, value: UInt32(height))            // ImageLength
            appendTag(258, type: 3, count: 1, value: 16)                        // BitsPerSample = 16
            appendTag(259, type: 3, count: 1, value: 1)                         // Compression = None
            appendTag(262, type: 3, count: 1, value: 1)                         // Photometric = BlackIsZero
            appendTag(270, type: 2, count: UInt32(descBytes.count), value: descOffset) // ImageDescription
            appendTag(273, type: 4, count: 1, value: stripOffset)               // StripOffsets
            appendTag(277, type: 3, count: 1, value: 1)                         // SamplesPerPixel = 1
            appendTag(278, type: 4, count: 1, value: UInt32(height))            // RowsPerStrip
            appendTag(279, type: 4, count: 1, value: UInt32(planeBytes))        // StripByteCounts
            appendTag(282, type: 5, count: 1, value: xResOffset)                // XResolution (RATIONAL)
            appendTag(283, type: 5, count: 1, value: yResOffset)                // YResolution (RATIONAL)
            appendTag(296, type: 3, count: 1, value: 1)                         // ResolutionUnit = None (ImageJ µm)
            appendU32(nextIFD)
        }

        try data.write(to: outputURL, options: .atomic)
    }

    private static func sanitizeFilenameComponent(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let cleaned = raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        let s = String(cleaned).replacingOccurrences(of: "__", with: "_")
        return s.trimmingCharacters(in: CharacterSet(charactersIn: "_")).isEmpty ? "ch" : s.trimmingCharacters(in: CharacterSet(charactersIn: "_"))
    }
}
