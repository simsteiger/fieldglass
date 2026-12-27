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

    var isTop: Bool { self == .topLeft || self == .topRight }
    var isLeft: Bool { self == .topLeft || self == .bottomLeft }

    var oppositeHorizontal: ExportScaleBarCorner {
        switch self {
        case .topLeft: return .topRight
        case .topRight: return .topLeft
        case .bottomLeft: return .bottomRight
        case .bottomRight: return .bottomLeft
        }
    }

    var oppositeVertical: ExportScaleBarCorner {
        switch self {
        case .topLeft: return .bottomLeft
        case .topRight: return .bottomRight
        case .bottomLeft: return .topLeft
        case .bottomRight: return .topRight
        }
    }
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
    /// Burns a publication-ready color-coded channel legend (`● 405 nm  ● 488 nm  ● 637 nm` or custom marker names) into exported composites/crops.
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

    // MARK: Canvas-Parity & Adaptive Layout Extensions (all defaulted for 100% backward compatibility)
    public var labelSize: ExportLabelSize
    public var splitGridVisibleOnly: Bool
    public var splitGridIncludePartner: Bool
    public var raw16PreserveAllChannels: Bool
    public var maskLayers: [ExportMaskLayerSpec]
    public var showManagedROIs: Bool
    public var managedROIs: [ImageJROI]
    public var showROILabels: Bool
    public var thresholdOverlay: ExportThresholdSpec?
    public var showRuler: Bool
    public var rulerStart: CGPoint?
    public var rulerEnd: CGPoint?
    public var rulerWidthPx: Int
    public var rulerLabel: String?
    public var partnerSpec: ExportPartnerSpec?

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
        diffGain: Float = 3.0,
        labelSize: ExportLabelSize = .standard,
        splitGridVisibleOnly: Bool = true,
        splitGridIncludePartner: Bool = true,
        raw16PreserveAllChannels: Bool = false,
        maskLayers: [ExportMaskLayerSpec] = [],
        showManagedROIs: Bool = false,
        managedROIs: [ImageJROI] = [],
        showROILabels: Bool = true,
        thresholdOverlay: ExportThresholdSpec? = nil,
        showRuler: Bool = false,
        rulerStart: CGPoint? = nil,
        rulerEnd: CGPoint? = nil,
        rulerWidthPx: Int = 1,
        rulerLabel: String? = nil,
        partnerSpec: ExportPartnerSpec? = nil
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
        self.labelSize = labelSize
        self.splitGridVisibleOnly = splitGridVisibleOnly
        self.splitGridIncludePartner = splitGridIncludePartner
        self.raw16PreserveAllChannels = raw16PreserveAllChannels
        self.maskLayers = maskLayers
        self.showManagedROIs = showManagedROIs
        self.managedROIs = managedROIs
        self.showROILabels = showROILabels
        self.thresholdOverlay = thresholdOverlay
        self.showRuler = showRuler
        self.rulerStart = rulerStart
        self.rulerEnd = rulerEnd
        self.rulerWidthPx = max(1, rulerWidthPx)
        self.rulerLabel = rulerLabel
        self.partnerSpec = partnerSpec
    }
}

// MARK: - Collision-Free Corner Reservation Allocator

/// Tracks occupied corner rectangles (`topLeft`, `topRight`, `bottomLeft`, `bottomRight`) in CGContext coordinates
/// across Panel Badge → Scale Bar → Channel Legend, catching BOTH same-corner AND same-horizontal-edge overlaps.
public struct ExportCornerAllocator: Sendable {
    public let bounds: CGRect
    public let margin: CGFloat
    public private(set) var occupied: [ExportScaleBarCorner: CGRect] = [:]

    public init(bounds: CGRect, margin: CGFloat) {
        self.bounds = bounds
        self.margin = max(2.0, margin)
    }

    public mutating func reserve(_ corner: ExportScaleBarCorner, rect: CGRect) {
        if let existing = occupied[corner] {
            occupied[corner] = existing.union(rect)
        } else {
            occupied[corner] = rect
        }
    }

    public func rectFor(size: CGSize, in corner: ExportScaleBarCorner) -> CGRect {
        let x: CGFloat = corner.isLeft
            ? (bounds.minX + margin)
            : (bounds.maxX - margin - size.width)
        let y: CGFloat = corner.isTop
            ? (bounds.maxY - margin - size.height)
            : (bounds.minY + margin)
        return CGRect(x: x.rounded(), y: y.rounded(), width: size.width.rounded(), height: size.height.rounded())
    }

    public func fits(_ candidate: CGRect, in corner: ExportScaleBarCorner) -> Bool {
        if occupied[corner] != nil { return false }
        let padded = candidate.insetBy(dx: -margin * 0.6, dy: -margin * 0.6)
        for (_, existing) in occupied {
            if padded.intersects(existing) { return false }
        }
        // Explicitly guard same-horizontal-edge collision (`leftRect.maxX + margin > rightRect.minX`)
        if let opp = occupied[corner.oppositeHorizontal] {
            if corner.isLeft {
                if candidate.maxX + margin > opp.minX { return false }
            } else {
                if opp.maxX + margin > candidate.minX { return false }
            }
        }
        return true
    }

    public func availableWidth(at corner: ExportScaleBarCorner) -> CGFloat {
        let fullW = max(24.0, bounds.width - margin * 2.0)
        if let opp = occupied[corner.oppositeHorizontal] {
            if corner.isLeft {
                return max(24.0, opp.minX - margin - (bounds.minX + margin))
            } else {
                return max(24.0, (bounds.maxX - margin) - (opp.maxX + margin))
            }
        }
        return fullW
    }

    public func chooseCorner(preferred: ExportScaleBarCorner, size: CGSize) -> (corner: ExportScaleBarCorner, fitsCleanly: Bool) {
        let order: [ExportScaleBarCorner] = [
            preferred,
            preferred.oppositeVertical,
            preferred.oppositeHorizontal,
            preferred.oppositeHorizontal.oppositeVertical
        ]
        var seen = Set<ExportScaleBarCorner>()
        let unique = order.filter { seen.insert($0).inserted }
        for c in unique {
            let r = rectFor(size: size, in: c)
            if fits(r, in: c) { return (c, true) }
        }
        // Fallback: prefer an unoccupied corner even if tight
        if let free = unique.first(where: { occupied[$0] == nil }) {
            return (free, false)
        }
        return (preferred, false)
    }
}

// MARK: - Cropping, Multi-Format Export & Publication Figure Layouts

extension HeadlessExporter {
    /// Slices every channel plane, optional raw sibling, optional Cellpose mask, and Spotiflow coordinates
    /// to an exact pixel sub-rectangle while preserving calibration and display settings.
    public static func cropBundle(_ bundle: ChannelBundle, to rawCrop: ExportCropRect, recomputeStats: Bool = false) -> ChannelBundle {
        let crop = rawCrop.clamped(toWidth: bundle.width, height: bundle.height)
        if crop.coversFullImage(width: bundle.width, height: bundle.height) {
            return bundle
        }

        let croppedChannels: [LoadedChannel] = bundle.channels.map { ch in
            let p = cropPlane(ch.plane, crop: crop)
            let rp = ch.rawPlane.map { cropPlane($0, crop: crop) }
            let st = recomputeStats ? HistogramMath.computeStats(pixels: p.pixels) : ch.stats
            return LoadedChannel(
                id: ch.id,
                index: ch.index,
                label: ch.label,
                wavelengthNm: ch.wavelengthNm,
                plane: p,
                stats: st,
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
        let clamped = crop.clamped(toWidth: plane.width, height: plane.height)
        let srcW = plane.width
        let dstW = clamped.width
        let dstH = clamped.height
        var out = [UInt16](repeating: 0, count: dstW * dstH)
        plane.pixels.withUnsafeBufferPointer { src in
            out.withUnsafeMutableBufferPointer { dst in
                guard let sBase = src.baseAddress, let dBase = dst.baseAddress else { return }
                for row in 0..<dstH {
                    let srcOffset = (clamped.y + row) * srcW + clamped.x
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

    private static func cropMaskLayers(_ layers: [ExportMaskLayerSpec], to crop: ExportCropRect?) -> [ExportMaskLayerSpec] {
        guard let crop else { return layers }
        return layers.map { layer in
            var copy = layer
            copy.plane = cropPlane(layer.plane, crop: crop)
            if let m32 = layer.mask32 {
                let c = crop.clamped(toWidth: m32.width, height: m32.height)
                var out = [UInt32](repeating: 0, count: c.width * c.height)
                m32.labels.withUnsafeBufferPointer { src in
                    out.withUnsafeMutableBufferPointer { dst in
                        guard let sp = src.baseAddress, let dp = dst.baseAddress else { return }
                        for row in 0..<c.height {
                            let sOff = (c.y + row) * m32.width + c.x
                            let dOff = row * c.width
                            dp.advanced(by: dOff).update(from: sp.advanced(by: sOff), count: c.width)
                        }
                    }
                }
                copy.mask32 = MaskPlane(
                    url: m32.url,
                    width: c.width,
                    height: c.height,
                    labels: out,
                    sourceFormat: m32.sourceFormat
                )
            }
            return copy
        }
    }

    private static func adjustThresholdSpec(_ spec: ExportThresholdSpec?, to crop: ExportCropRect?) -> ExportThresholdSpec? {
        guard var s = spec else { return nil }
        guard let crop else { return s }
        if let roi = s.roiBounds {
            let ix0 = max(roi.x, crop.x)
            let iy0 = max(roi.y, crop.y)
            let ix1 = min(roi.x + roi.width, crop.x + crop.width)
            let iy1 = min(roi.y + roi.height, crop.y + crop.height)
            guard ix1 > ix0 && iy1 > iy0 else { return nil }
            s.roiBounds = ExportCropRect(x: ix0 - crop.x, y: iy0 - crop.y, width: ix1 - ix0, height: iy1 - iy0)
        }
        return s
    }

    private static func adjustPartnerSpec(
        _ spec: ExportPartnerSpec?,
        crop: ExportCropRect?,
        fullWidth: Int,
        fullHeight: Int
    ) -> ExportPartnerSpec? {
        guard var s = spec else { return nil }
        if s.fullImageWidth == nil { s.fullImageWidth = fullWidth }
        if s.fullImageHeight == nil { s.fullImageHeight = fullHeight }
        if let crop {
            s.cropOriginX = crop.x
            s.cropOriginY = crop.y
        }
        return s
    }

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

    /// Renders a display-ready `CGImage` for any `ExportConfiguration` (Composite, Split Grid,
    /// Overview + Zoom Inset, Stage Residual), honoring crop, multi-layer masks, live threshold,
    /// partner compare modes + nudge, Spotiflow burn-in, managed ROIs, ruler, scale bar, and adaptive label sizes.
    public static func renderConfiguredCGImage(
        bundle rawBundle: ChannelBundle,
        partner: ChannelBundle? = nil,
        config: ExportConfiguration
    ) throws -> CGImage {
        let bundle = bundleWithSpotOverride(rawBundle, config: config)
        let activeCrop = config.cropRect?.clamped(toWidth: bundle.width, height: bundle.height)
        let isCropped = activeCrop.map { !$0.coversFullImage(width: bundle.width, height: bundle.height) } ?? false
        let cropOrigin = isCropped ? CGPoint(x: activeCrop!.x, y: activeCrop!.y) : .zero

        if config.layout == .figureInset, let crop = activeCrop, isCropped {
            return try renderFigureInsetCGImage(fullBundle: bundle, partner: partner, crop: crop, config: config)
        }

        let target = isCropped ? cropBundle(bundle, to: activeCrop!) : bundle
        let croppedMasks = cropMaskLayers(config.maskLayers, to: isCropped ? activeCrop : nil)
        let croppedThreshold = adjustThresholdSpec(config.thresholdOverlay, to: isCropped ? activeCrop : nil)
        let effectivePartnerSpec = adjustPartnerSpec(
            config.partnerSpec,
            crop: isCropped ? activeCrop : nil,
            fullWidth: bundle.width,
            fullHeight: bundle.height
        )
        // If partner has a non-identity manual nudge, pass uncropped partner so rotated/shifted edges stay intact!
        let useUncroppedPartner = (effectivePartnerSpec?.partnerNudge.isIdentity == false)
        let targetPartner: ChannelBundle? = {
            guard let p = partner else { return nil }
            if isCropped && !useUncroppedPartner { return cropBundle(p, to: activeCrop!) }
            return p
        }()
        let seamsAllowed = config.showStitchSeams && !isCropped
        let canSplit = !target.isLabelMask && (target.channels.count >= 2 || (targetPartner != nil && config.splitGridIncludePartner))

        let baseImage: CGImage
        switch config.layout {
        case .stageDifference:
            if let p = targetPartner {
                var diffSpec = effectivePartnerSpec ?? ExportPartnerSpec(mode: .difference(gain: config.diffGain))
                diffSpec.mode = .difference(gain: config.diffGain)
                baseImage = try renderCGImage(
                    bundle: target, showRaw: config.showRaw, showClipOverlay: false,
                    showMasks: config.showMasks, showScaleBar: false, showStitchSeams: false,
                    maskLayers: croppedMasks, thresholdOverlay: croppedThreshold,
                    partner: p, partnerSpec: diffSpec, labelSize: config.labelSize
                )
            } else if target.hasAnyRawSibling {
                let rawSpec = ExportPartnerSpec(mode: .difference(gain: config.diffGain), useRawSiblingAsPartner: true)
                baseImage = try renderCGImage(
                    bundle: target, showRaw: false, showClipOverlay: false,
                    showMasks: config.showMasks, showScaleBar: false, showStitchSeams: false,
                    maskLayers: croppedMasks, thresholdOverlay: croppedThreshold,
                    partner: nil, partnerSpec: rawSpec, labelSize: config.labelSize
                )
            } else {
                baseImage = try renderCGImage(
                    bundle: target, showRaw: config.showRaw, showClipOverlay: config.showClipOverlay,
                    showMasks: config.showMasks, showScaleBar: false, showStitchSeams: seamsAllowed,
                    maskLayers: croppedMasks, thresholdOverlay: croppedThreshold,
                    partner: targetPartner, partnerSpec: effectivePartnerSpec, labelSize: config.labelSize
                )
            }
        case .splitGrid where canSplit:
            return try renderConfiguredSplitGrid(
                bundle: target,
                partner: targetPartner,
                cropOrigin: cropOrigin,
                croppedMasks: croppedMasks,
                croppedThreshold: croppedThreshold,
                partnerSpec: effectivePartnerSpec,
                config: config
            )
        case .composite, .splitGrid, .figureInset, .individualChannels:
            baseImage = try renderCGImage(
                bundle: target, showRaw: config.showRaw, showClipOverlay: config.showClipOverlay,
                showMasks: config.showMasks, showScaleBar: false, showStitchSeams: seamsAllowed,
                maskLayers: croppedMasks, thresholdOverlay: croppedThreshold,
                partner: targetPartner, partnerSpec: effectivePartnerSpec, labelSize: config.labelSize
            )
        }

        // Scale pixels FIRST so vector overlays (scale bar, ROIs, ruler, Spotiflow rings, legend) render razor-sharp at final resolution!
        let scaled = applyOutputScaling(baseImage, outputScale: config.outputScale, maxEdge: config.maxOutputEdge)
        let effectiveScale = Double(scaled.width) / Double(max(1, target.width))
        return try decorateImage(
            scaled,
            bundle: target,
            spotChannelFilter: nil,
            config: config,
            drawBar: config.showScaleBar,
            pxScale: effectiveScale,
            cropOrigin: cropOrigin,
            allowLegend: config.showChannelLegend,
            reservedCorners: [:]
        )
    }

    // MARK: - Split-Channel Grid (Visible-Only Default, Partner Support & Zero Top-Left Collision)

    private struct SplitTileDescriptor {
        let title: String
        let tint: ChannelTint
        let display: ChannelDisplaySettings?
        let isComposite: Bool
        let isPartnerTile: Bool
        let channelIndex: Int
        let spotFilter: LoadedChannel?
    }

    private static func renderConfiguredSplitGrid(
        bundle: ChannelBundle,
        partner: ChannelBundle?,
        cropOrigin: CGPoint,
        croppedMasks: [ExportMaskLayerSpec],
        croppedThreshold: ExportThresholdSpec?,
        partnerSpec: ExportPartnerSpec?,
        config: ExportConfiguration
    ) throws -> CGImage {
        let visiblePrimaryIndices: [Int] = {
            if config.splitGridVisibleOnly {
                let vis = bundle.channels.indices.filter { bundle.channels[$0].display.isVisible }
                if !vis.isEmpty { return vis }
            }
            return Array(bundle.channels.indices)
        }()

        let includePartner = (partner != nil && config.splitGridIncludePartner)
        let visiblePartnerIndices: [Int] = {
            guard includePartner, let p = partner else { return [] }
            let displays = partnerSpec?.partnerChannelDisplay ?? []
            if config.splitGridVisibleOnly {
                let vis = p.channels.indices.filter { idx in
                    idx < displays.count ? displays[idx].isVisible : p.channels[idx].display.isVisible
                }
                if !vis.isEmpty { return vis }
            }
            return Array(p.channels.indices)
        }()

        var tiles: [SplitTileDescriptor] = []
        for idx in visiblePrimaryIndices {
            let ch = bundle.channels[idx]
            let custom = config.customChannelNames[idx]?.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = (custom?.isEmpty == false ? custom! : nil) ?? ch.label
            tiles.append(SplitTileDescriptor(
                title: name,
                tint: ch.display.tint,
                display: ch.display,
                isComposite: false,
                isPartnerTile: false,
                channelIndex: idx,
                spotFilter: ch
            ))
        }
        if includePartner, let p = partner {
            let displays = partnerSpec?.partnerChannelDisplay ?? []
            for idx in visiblePartnerIndices {
                let ch = p.channels[idx]
                let disp = idx < displays.count ? displays[idx] : ch.display
                tiles.append(SplitTileDescriptor(
                    title: ch.label,
                    tint: disp.tint,
                    display: disp,
                    isComposite: false,
                    isPartnerTile: true,
                    channelIndex: idx,
                    spotFilter: nil
                ))
            }
        }
        tiles.append(SplitTileDescriptor(
            title: includePartner ? "Merged Composite" : "Composite",
            tint: .gray,
            display: nil,
            isComposite: true,
            isPartnerTile: false,
            channelIndex: -1,
            spotFilter: nil
        ))

        let tileCount = tiles.count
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

        for (tileIndex, desc) in tiles.enumerated() {
            let rawTile: CGImage
            var tileBundle = bundle

            if desc.isComposite {
                let compPartnerSpec: ExportPartnerSpec? = {
                    guard includePartner, let p = partner else { return nil }
                    if let existing = partnerSpec { return existing }
                    let displays = p.channels.map(\.display)
                    return ExportPartnerSpec(mode: .partnerOverlay(opacity: 0.85), partnerChannelDisplay: displays)
                }()
                rawTile = try renderCGImage(
                    bundle: bundle,
                    showRaw: config.showRaw,
                    showClipOverlay: config.showClipOverlay,
                    showMasks: config.showMasks,
                    showScaleBar: false,
                    showStitchSeams: config.showStitchSeams && config.cropRect == nil,
                    maskLayers: croppedMasks,
                    thresholdOverlay: croppedThreshold,
                    partner: includePartner ? partner : nil,
                    partnerSpec: compPartnerSpec,
                    labelSize: config.labelSize
                )
            } else if desc.isPartnerTile, let p = partner {
                var soloDisplays: [ChannelDisplaySettings] = p.channels.enumerated().map { idx, ch in
                    var d = (partnerSpec != nil && idx < partnerSpec!.partnerChannelDisplay.count)
                        ? partnerSpec!.partnerChannelDisplay[idx]
                        : ch.display
                    d.isVisible = (idx == desc.channelIndex)
                    return d
                }
                if soloDisplays.indices.contains(desc.channelIndex) {
                    soloDisplays[desc.channelIndex].isVisible = true
                }
                let soloSpec = ExportPartnerSpec(
                    mode: .blinkPartner,
                    partnerNudge: partnerSpec?.partnerNudge ?? .identity,
                    partnerChannelDisplay: soloDisplays,
                    partnerChannelOpacities: Array(repeating: 1.0, count: p.channels.count),
                    useRawSiblingAsPartner: false,
                    fullImageWidth: partnerSpec?.fullImageWidth,
                    fullImageHeight: partnerSpec?.fullImageHeight,
                    cropOriginX: partnerSpec?.cropOriginX ?? 0,
                    cropOriginY: partnerSpec?.cropOriginY ?? 0
                )
                rawTile = try renderCGImage(
                    bundle: bundle,
                    showRaw: config.showRaw,
                    showClipOverlay: false,
                    showMasks: false,
                    showScaleBar: false,
                    showStitchSeams: false,
                    maskLayers: [],
                    thresholdOverlay: nil,
                    partner: p,
                    partnerSpec: soloSpec,
                    labelSize: config.labelSize
                )
            } else {
                for i in tileBundle.channels.indices {
                    tileBundle.channels[i].display.isVisible = (i == desc.channelIndex)
                }
                let tileThreshold: ExportThresholdSpec? = (croppedThreshold?.channelIndex == desc.channelIndex) ? croppedThreshold : nil
                rawTile = try renderCGImage(
                    bundle: tileBundle,
                    showRaw: config.showRaw,
                    showClipOverlay: config.showClipOverlay,
                    showMasks: false,
                    showScaleBar: false,
                    showStitchSeams: false,
                    maskLayers: [],
                    thresholdOverlay: tileThreshold,
                    partner: nil,
                    partnerSpec: nil,
                    labelSize: config.labelSize
                )
            }

            let scaledTile = resizeImage(rawTile, toWidth: tileW, toHeight: tileH, crisp: effScale > 1.05)

            // Reserve top-left for the tile badge so Scale Bar & Channel Legend NEVER collide with it!
            let tileLocalRect = CGRect(x: 0, y: 0, width: tileW, height: tileH)
            var reserved: [ExportScaleBarCorner: CGRect] = [:]
            if config.showChannelLabels {
                let m = ExportOverlayMetrics(width: tileW, height: tileH, labelSize: config.labelSize)
                let estBadgeH = (m.badgeFont * 1.75).rounded()
                let estBadgeW = min(tileLocalRect.width - m.margin * 2.0, max(CGFloat(desc.title.count) * m.badgeFont * 0.68 + m.badgeFont * 2.6, 48))
                reserved[.topLeft] = CGRect(
                    x: m.margin,
                    y: tileLocalRect.maxY - m.margin - estBadgeH,
                    width: estBadgeW,
                    height: estBadgeH
                )
            }

            // On individual channel tiles with Panel Labels ON, NEVER duplicate a single-channel legend on top of the badge!
            let allowLegendOnTile: Bool = desc.isComposite
                ? config.showChannelLegend
                : (config.showChannelLegend && !config.showChannelLabels && !desc.isPartnerTile)

            let tileImg = try decorateImage(
                scaledTile,
                bundle: desc.isComposite ? bundle : tileBundle,
                spotChannelFilter: desc.isPartnerTile ? nil : desc.spotFilter,
                config: config,
                drawBar: desc.isComposite && config.showScaleBar,
                pxScale: effScale,
                cropOrigin: cropOrigin,
                allowLegend: allowLegendOnTile,
                reservedCorners: reserved,
                allowSpots: !desc.isPartnerTile,
                allowROIsAndRuler: desc.isComposite
            )

            let col = tileIndex % cols
            let rowFromTop = tileIndex / cols
            let rowFromBottom = (rows - 1) - rowFromTop
            let rect = CGRect(x: col * (tileW + gap), y: rowFromBottom * (tileH + gap), width: tileW, height: tileH)
            ctx.draw(tileImg, in: rect)

            if config.showChannelLabels {
                drawTileBadge(
                    ctx,
                    in: rect,
                    title: desc.title,
                    tint: desc.tint,
                    isComposite: desc.isComposite,
                    display: desc.display,
                    labelSize: config.labelSize
                )
            }
        }
        guard let out = ctx.makeImage() else {
            throw FieldglassError.exportFailed("Could not finalize split-grid image.")
        }
        return out
    }

    // MARK: - Overview + Zoom Inset Figure (Render Raw First, Burn Vector Overlays ONCE at Final Resolution)

    private static func renderFigureInsetCGImage(
        fullBundle: ChannelBundle,
        partner: ChannelBundle?,
        crop: ExportCropRect,
        config: ExportConfiguration
    ) throws -> CGImage {
        let fullPartnerSpec = adjustPartnerSpec(
            config.partnerSpec,
            crop: nil,
            fullWidth: fullBundle.width,
            fullHeight: fullBundle.height
        )
        let overviewRaw = try renderCGImage(
            bundle: fullBundle,
            showRaw: config.showRaw,
            showClipOverlay: config.showClipOverlay,
            showMasks: config.showMasks,
            showScaleBar: false,
            showStitchSeams: config.showStitchSeams,
            maskLayers: config.maskLayers,
            thresholdOverlay: config.thresholdOverlay,
            partner: partner,
            partnerSpec: fullPartnerSpec,
            labelSize: config.labelSize
        )

        let cropped = cropBundle(fullBundle, to: crop)
        let croppedMasks = cropMaskLayers(config.maskLayers, to: crop)
        let croppedThreshold = adjustThresholdSpec(config.thresholdOverlay, to: crop)
        let insetPartnerSpec = adjustPartnerSpec(
            config.partnerSpec,
            crop: crop,
            fullWidth: fullBundle.width,
            fullHeight: fullBundle.height
        )
        let useUncroppedPartner = (insetPartnerSpec?.partnerNudge.isIdentity == false)
        let insetPartner: ChannelBundle? = {
            guard let p = partner else { return nil }
            return useUncroppedPartner ? p : cropBundle(p, to: crop)
        }()
        let insetRaw = try renderCGImage(
            bundle: cropped,
            showRaw: config.showRaw,
            showClipOverlay: config.showClipOverlay,
            showMasks: config.showMasks,
            showScaleBar: false,
            showStitchSeams: false,
            maskLayers: croppedMasks,
            thresholdOverlay: croppedThreshold,
            partner: insetPartner,
            partnerSpec: insetPartnerSpec,
            labelSize: config.labelSize
        )

        // Compute final panel sizes respecting maxOutputEdge / outputScale WITHOUT an artificial 1600 cap when Native!
        let baseH = max(overviewRaw.height * max(1, config.outputScale), 420)
        var panelH = baseH
        func computeLayout(forH h: Int) -> (ovW: Int, insetPanelW: Int, insetDrawW: Int, insetDrawH: Int, ovScale: Double, insetScale: Double, gap: Int, totalW: Int) {
            let ovScale = Double(h) / Double(max(1, overviewRaw.height))
            let ovW = max(16, Int((Double(overviewRaw.width) * ovScale).rounded()))
            let rawInsetScale = Double(h) / Double(max(1, insetRaw.height))
            let rawInsetW = Double(insetRaw.width) * rawInsetScale
            // Guard extreme aspect ratios so wide strip crops never explode figure width!
            let maxInsetW = max(Double(ovW) * 1.6, 512.0)
            let insetScale: Double
            let insetDrawW: Int
            let insetDrawH: Int
            if rawInsetW > maxInsetW {
                insetScale = maxInsetW / Double(max(1, insetRaw.width))
                insetDrawW = max(16, Int(maxInsetW.rounded()))
                insetDrawH = max(16, Int((Double(insetRaw.height) * insetScale).rounded()))
            } else {
                insetScale = rawInsetScale
                insetDrawW = max(16, Int(rawInsetW.rounded()))
                insetDrawH = h
            }
            let gap = max(6, h / 90)
            let totalW = ovW + gap + insetDrawW
            return (ovW, insetDrawW, insetDrawW, insetDrawH, ovScale, insetScale, gap, totalW)
        }

        var geom = computeLayout(forH: panelH)
        if let maxEdge = config.maxOutputEdge, maxEdge >= 64, max(geom.totalW, panelH) > maxEdge {
            let ratio = Double(maxEdge) / Double(max(geom.totalW, panelH))
            panelH = max(64, Int((Double(panelH) * ratio).rounded()))
            geom = computeLayout(forH: panelH)
        }

        let totalW = geom.totalW
        var data = Data(count: totalW * panelH * 4)
        let outImg: CGImage? = try data.withUnsafeMutableBytes { bytes in
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let ctx = CGContext(data: bytes.baseAddress, width: totalW, height: panelH,
                                      bitsPerComponent: 8, bytesPerRow: totalW * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
            else { throw FieldglassError.exportFailed("Could not allocate figure-inset canvas.") }
            ctx.setFillColor(red: 0.0431, green: 0.0549, blue: 0.0745, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: totalW, height: panelH))

            let ovRect = CGRect(x: 0, y: 0, width: geom.ovW, height: panelH)
            let inPanelRect = CGRect(x: geom.ovW + geom.gap, y: 0, width: geom.insetPanelW, height: panelH)
            let inDrawY = (CGFloat(panelH) - CGFloat(geom.insetDrawH)) * 0.5
            let inImgRect = CGRect(x: inPanelRect.minX, y: inDrawY.rounded(), width: CGFloat(geom.insetDrawW), height: CGFloat(geom.insetDrawH))

            // 1. Draw scaled raw pixels FIRST
            ctx.interpolationQuality = geom.ovScale > 1.05 ? .none : .high
            ctx.draw(overviewRaw, in: ovRect)

            ctx.interpolationQuality = geom.insetScale > 1.05 ? .none : .high
            ctx.draw(insetRaw, in: inImgRect)

            // 2. Burn ALL vector overlays ONCE at final output resolution!
            let strokeW = max(2.0, CGFloat(panelH) / 360.0)

            // Overview vector overlays: Spotiflow, ROIs, Ruler, Crop Box callout
            if config.showSpotiflow, let sf = fullBundle.spotiflow, !sf.spots.isEmpty {
                drawSpotiflowRings(
                    ctx: ctx, sf: sf, bundle: fullBundle, channelFilter: nil,
                    canvasRect: ovRect, pxScale: geom.ovScale, config: config
                )
            }
            if config.showManagedROIs && !config.managedROIs.isEmpty {
                drawManagedROIs(
                    ctx: ctx, rois: config.managedROIs, cropOrigin: .zero,
                    pxScale: geom.ovScale, canvasRect: ovRect,
                    showLabels: config.showROILabels, labelSize: config.labelSize
                )
            }
            if config.showRuler, let rs = config.rulerStart, let re = config.rulerEnd {
                drawRuler(
                    ctx: ctx, start: rs, end: re, widthPx: config.rulerWidthPx,
                    label: config.rulerLabel, cropOrigin: .zero,
                    pxScale: geom.ovScale, canvasRect: ovRect,
                    physicalSizeXUm: fullBundle.physicalSizeXUm,
                    physicalSizeYUm: fullBundle.effectivePhysicalSizeYUm,
                    labelSize: config.labelSize
                )
            }

            // Crisp crop box callout on Overview (CGContext Y is flipped relative to image top-left!)
            let boxRect = CGRect(
                x: Double(crop.x) * geom.ovScale,
                y: Double(fullBundle.height - crop.y - crop.height) * geom.ovScale,
                width: Double(crop.width) * geom.ovScale,
                height: Double(crop.height) * geom.ovScale
            )
            ctx.setStrokeColor(red: 0, green: 0, blue: 0, alpha: 0.78)
            ctx.setLineWidth(strokeW + 2.0)
            ctx.stroke(boxRect)
            ctx.setStrokeColor(red: 0.22, green: 0.90, blue: 0.58, alpha: 1)
            ctx.setLineWidth(strokeW)
            ctx.stroke(boxRect)

            // Inset vector overlays: Spotiflow (cropped), ROIs (shifted), Ruler (shifted), emerald border
            if config.showSpotiflow, let sf = cropped.spotiflow, !sf.spots.isEmpty {
                drawSpotiflowRings(
                    ctx: ctx, sf: sf, bundle: cropped, channelFilter: nil,
                    canvasRect: inImgRect, pxScale: geom.insetScale, config: config
                )
            }
            let cropOrigin = CGPoint(x: crop.x, y: crop.y)
            if config.showManagedROIs && !config.managedROIs.isEmpty {
                drawManagedROIs(
                    ctx: ctx, rois: config.managedROIs, cropOrigin: cropOrigin,
                    pxScale: geom.insetScale, canvasRect: inImgRect,
                    showLabels: config.showROILabels, labelSize: config.labelSize
                )
            }
            if config.showRuler, let rs = config.rulerStart, let re = config.rulerEnd {
                drawRuler(
                    ctx: ctx, start: rs, end: re, widthPx: config.rulerWidthPx,
                    label: config.rulerLabel, cropOrigin: cropOrigin,
                    pxScale: geom.insetScale, canvasRect: inImgRect,
                    physicalSizeXUm: fullBundle.physicalSizeXUm,
                    physicalSizeYUm: fullBundle.effectivePhysicalSizeYUm,
                    labelSize: config.labelSize
                )
            }
            ctx.setStrokeColor(red: 0.22, green: 0.90, blue: 0.58, alpha: 0.85)
            ctx.setLineWidth(strokeW)
            ctx.stroke(inImgRect.insetBy(dx: strokeW * 0.5, dy: strokeW * 0.5))

            // 3. Collision-free corner annotations on Overview (Badge -> Scale Bar -> ONE Channel Legend!)
            let ovMetrics = ExportOverlayMetrics(width: ovRect.width, height: ovRect.height, labelSize: config.labelSize)
            var ovAlloc = ExportCornerAllocator(bounds: ovRect, margin: ovMetrics.margin)
            if config.showChannelLabels {
                let badgeRect = drawTileBadge(ctx, in: ovRect, title: "Overview", tint: .gray, isComposite: true, labelSize: config.labelSize)
                ovAlloc.reserve(.topLeft, rect: badgeRect)
            }
            if config.showScaleBar, fullBundle.hasValidCalibration,
               let ovSpec = computeAdaptiveScaleBar(
                   viewportWidthPx: Double(ovRect.width),
                   scalePxPerImagePx: geom.ovScale,
                   physicalSizeXUm: fullBundle.physicalSizeXUm
               ) {
                let estRect = measureScaleBarRect(ovSpec, in: ovRect, corner: config.scaleBarCorner, showLabel: config.showScaleBarLabel, labelSize: config.labelSize)
                let chosen = ovAlloc.chooseCorner(preferred: config.scaleBarCorner, size: estRect.size).corner
                let drawn = drawScaleBar(
                    ctx: ctx, spec: ovSpec, in: ovRect,
                    scalePxPerImagePx: geom.ovScale, physicalSizeXUm: fullBundle.physicalSizeXUm,
                    corner: chosen, showLabel: config.showScaleBarLabel, labelSize: config.labelSize
                )
                ovAlloc.reserve(chosen, rect: drawn)
            }
            if config.showChannelLegend, !fullBundle.isLabelMask, !fullBundle.isStandardRGB {
                let visibleChs = fullBundle.channels.enumerated().filter { $0.element.display.isVisible }
                if !visibleChs.isEmpty {
                    drawChannelLegend(
                        ctx: ctx,
                        in: ovRect,
                        channels: visibleChs,
                        customNames: config.customChannelNames,
                        preferredCorner: config.channelLegendCorner,
                        labelSize: config.labelSize,
                        allocator: &ovAlloc
                    )
                }
            }

            // 4. Collision-free corner annotations on Inset (Badge -> Calibrated Inset Scale Bar)
            let inMetrics = ExportOverlayMetrics(width: inPanelRect.width, height: inPanelRect.height, labelSize: config.labelSize)
            var inAlloc = ExportCornerAllocator(bounds: inPanelRect, margin: inMetrics.margin)
            if config.showChannelLabels {
                let umNote: String
                if let um = fullBundle.physicalSizeXUm, um > 0 {
                    umNote = String(format: "Inset · %.1f × %.1f µm", Double(crop.width) * um, Double(crop.height) * um)
                } else {
                    umNote = "Inset · \(crop.width) × \(crop.height) px"
                }
                let badgeRect = drawTileBadge(ctx, in: inPanelRect, title: umNote, tint: .green, isComposite: true, labelSize: config.labelSize)
                inAlloc.reserve(.topLeft, rect: badgeRect)
            }
            if config.showScaleBar, fullBundle.hasValidCalibration,
               let inSpec = computeAdaptiveScaleBar(
                   viewportWidthPx: Double(inImgRect.width),
                   scalePxPerImagePx: geom.insetScale,
                   physicalSizeXUm: fullBundle.physicalSizeXUm
               ) {
                let estRect = measureScaleBarRect(inSpec, in: inPanelRect, corner: config.scaleBarCorner, showLabel: config.showScaleBarLabel, labelSize: config.labelSize)
                let chosen = inAlloc.chooseCorner(preferred: config.scaleBarCorner, size: estRect.size).corner
                let drawn = drawScaleBar(
                    ctx: ctx, spec: inSpec, in: inPanelRect,
                    scalePxPerImagePx: geom.insetScale, physicalSizeXUm: fullBundle.physicalSizeXUm,
                    corner: chosen, showLabel: config.showScaleBarLabel, labelSize: config.labelSize
                )
                inAlloc.reserve(chosen, rect: drawn)
            }

            return ctx.makeImage()
        }
        guard let outImg else {
            throw FieldglassError.exportFailed("Could not finalize figure inset.")
        }
        return outImg
    }

    // MARK: - Unified Decoration Pass (Spots, ROIs, Ruler, Scale Bar, Collision-Free Channel Legend)

    private static func decorateImage(
        _ image: CGImage,
        bundle: ChannelBundle,
        spotChannelFilter: LoadedChannel?,
        config: ExportConfiguration,
        drawBar: Bool,
        pxScale: Double = 1.0,
        cropOrigin: CGPoint = .zero,
        allowLegend: Bool = true,
        reservedCorners: [ExportScaleBarCorner: CGRect] = [:],
        allowSpots: Bool = true,
        allowROIsAndRuler: Bool = true
    ) throws -> CGImage {
        let needSpots = allowSpots && config.showSpotiflow && (bundle.spotiflow?.spots.isEmpty == false)
        let needROIs = allowROIsAndRuler && config.showManagedROIs && !config.managedROIs.isEmpty
        let needRuler = allowROIsAndRuler && config.showRuler && config.rulerStart != nil && config.rulerEnd != nil
        let needBar = drawBar && bundle.hasValidCalibration
        let needLegend = allowLegend && config.showChannelLegend && spotChannelFilter == nil && !bundle.isLabelMask && !bundle.isStandardRGB
            && bundle.channels.contains(where: \.display.isVisible)
        let needSingleLegend = allowLegend && config.showChannelLegend && spotChannelFilter != nil && !bundle.isLabelMask && !bundle.isStandardRGB
        guard needSpots || needROIs || needRuler || needBar || needLegend || needSingleLegend else { return image }

        let width = image.width, height = image.height
        let fullRect = CGRect(x: 0, y: 0, width: width, height: height)
        var data = Data(count: width * height * 4)
        try data.withUnsafeMutableBytes { bytes in
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let ctx = CGContext(data: bytes.baseAddress, width: width, height: height,
                                      bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
            else { throw FieldglassError.exportFailed("Could not create decoration context.") }
            ctx.draw(image, in: fullRect)

            if needSpots, let sf = bundle.spotiflow {
                drawSpotiflowRings(
                    ctx: ctx, sf: sf, bundle: bundle, channelFilter: spotChannelFilter,
                    canvasRect: fullRect, pxScale: pxScale, config: config
                )
            }
            if needROIs {
                drawManagedROIs(
                    ctx: ctx, rois: config.managedROIs, cropOrigin: cropOrigin,
                    pxScale: pxScale, canvasRect: fullRect,
                    showLabels: config.showROILabels, labelSize: config.labelSize
                )
            }
            if needRuler, let rs = config.rulerStart, let re = config.rulerEnd {
                drawRuler(
                    ctx: ctx, start: rs, end: re, widthPx: config.rulerWidthPx,
                    label: config.rulerLabel, cropOrigin: cropOrigin,
                    pxScale: pxScale, canvasRect: fullRect,
                    physicalSizeXUm: bundle.physicalSizeXUm,
                    physicalSizeYUm: bundle.effectivePhysicalSizeYUm,
                    labelSize: config.labelSize
                )
            }

            // Priority order: Reserved Panel Badges -> Scale Bar -> Channel Legend!
            let metrics = ExportOverlayMetrics(width: width, height: height, labelSize: config.labelSize)
            var allocator = ExportCornerAllocator(bounds: fullRect, margin: metrics.margin)
            for (c, r) in reservedCorners {
                allocator.reserve(c, rect: r)
            }

            if needBar,
               let spec = computeAdaptiveScaleBar(
                   viewportWidthPx: Double(width),
                   scalePxPerImagePx: pxScale,
                   physicalSizeXUm: bundle.physicalSizeXUm
               ) {
                let estRect = measureScaleBarRect(spec, in: fullRect, corner: config.scaleBarCorner, showLabel: config.showScaleBarLabel, labelSize: config.labelSize)
                let chosen = allocator.chooseCorner(preferred: config.scaleBarCorner, size: estRect.size).corner
                let drawn = drawScaleBar(
                    ctx: ctx, spec: spec, in: fullRect,
                    scalePxPerImagePx: pxScale, physicalSizeXUm: bundle.physicalSizeXUm,
                    corner: chosen, showLabel: config.showScaleBarLabel, labelSize: config.labelSize
                )
                allocator.reserve(chosen, rect: drawn)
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
                    drawChannelLegend(
                        ctx: ctx,
                        in: fullRect,
                        channels: entries,
                        customNames: config.customChannelNames,
                        preferredCorner: config.channelLegendCorner,
                        labelSize: config.labelSize,
                        allocator: &allocator
                    )
                }
            }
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

    // MARK: - Collision-Free Channel Legend (True LUT Colors + Mini Gradient Swatches + Adaptive Compact Stacking)

    private static func drawChannelLegend(
        ctx: CGContext,
        in rect: CGRect,
        channels: [(offset: Int, element: LoadedChannel)],
        customNames: [Int: String],
        preferredCorner: ExportScaleBarCorner,
        labelSize: ExportLabelSize,
        allocator: inout ExportCornerAllocator
    ) {
        let m = ExportOverlayMetrics(width: rect.width, height: rect.height, labelSize: labelSize)
        var fontSize = m.legendFont
        let margin = m.margin
        let maxHeight = max(24.0, rect.height * 0.34)

        struct Entry {
            let name: String
            let line: CTLine
            let textW: CGFloat
            let color: CGColor
            let display: ChannelDisplaySettings
            let useGrad: Bool
        }

        func buildEntries(size sz: CGFloat) -> [Entry] {
            let font = CTFontCreateWithName("HelveticaNeue-Bold" as CFString, sz, nil)
            return channels.map { idx, ch in
                let custom = customNames[idx]?.trimmingCharacters(in: .whitespacesAndNewlines)
                let name = (custom?.isEmpty == false ? custom! : nil) ?? ch.label
                let rgb = ch.display.representativeRGB()
                let col = CGColor(red: rgb.r, green: rgb.g, blue: rgb.b, alpha: 1.0)
                let attr = NSAttributedString(string: name, attributes: [
                    NSAttributedString.Key(kCTFontAttributeName as String): font,
                    NSAttributedString.Key(kCTForegroundColorAttributeName as String): col
                ])
                let line = CTLineCreateWithAttributedString(attr)
                let w = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
                return Entry(name: name, line: line, textW: w, color: col, display: ch.display, useGrad: ch.display.usesGradientLUT)
            }
        }

        func swatchWidth(for e: Entry, sz: CGFloat) -> CGFloat {
            e.useGrad ? (sz * 1.45).rounded() : max(6.0, (sz * 0.56).rounded())
        }

        var entries = buildEntries(size: fontSize)
        var padX = max(4.0, (fontSize * 0.56).rounded())
        var padY = max(3.0, (fontSize * 0.34).rounded())
        var swatchGap = max(3.0, (fontSize * 0.34).rounded())
        var itemGap = max(5.0, (fontSize * 0.80).rounded())
        var rowH = (fontSize * 1.38).rounded()

        func inlineSize() -> CGSize {
            let w = entries.reduce(CGFloat(0)) { $0 + swatchWidth(for: $1, sz: fontSize) + swatchGap + $1.textW }
                + CGFloat(max(0, entries.count - 1)) * itemGap + padX * 2.0
            let h = rowH + padY * 2.0
            return CGSize(width: w.rounded(), height: h.rounded())
        }

        func stackedSize() -> CGSize {
            let maxRowW = entries.map { swatchWidth(for: $0, sz: fontSize) + swatchGap + $0.textW }.max() ?? 40
            let w = maxRowW + padX * 2.0
            let h = CGFloat(entries.count) * rowH + padY * 2.0
            return CGSize(width: w.rounded(), height: h.rounded())
        }

        // First try inline layout across corners; if inline collides horizontally with another corner, try stacked!
        var useStacked = false
        let inSz = inlineSize()
        let inlinePick = allocator.chooseCorner(preferred: preferredCorner, size: inSz)
        let availInlineW = allocator.availableWidth(at: inlinePick.corner)
        var chosenCorner = inlinePick.corner

        if !inlinePick.fitsCleanly || inSz.width > min(rect.width * 0.78, availInlineW) {
            if entries.count > 1 {
                useStacked = true
                // Shrink font slightly if stacked legend would exceed ~32% of image height on tiny crops
                while stackedSize().height > maxHeight && fontSize > 7.5 {
                    fontSize = max(7.5, fontSize * 0.86)
                    entries = buildEntries(size: fontSize)
                    padX = max(4.0, (fontSize * 0.54).rounded())
                    padY = max(2.5, (fontSize * 0.30).rounded())
                    swatchGap = max(2.5, (fontSize * 0.32).rounded())
                    itemGap = max(4.0, (fontSize * 0.72).rounded())
                    rowH = (fontSize * 1.32).rounded()
                }
                let stPick = allocator.chooseCorner(preferred: preferredCorner, size: stackedSize())
                chosenCorner = stPick.corner
            }
        }

        let maxAllowedW = max(32.0, min(rect.width - margin * 2.0, allocator.availableWidth(at: chosenCorner)))
        let rawSize = useStacked ? stackedSize() : inlineSize()
        let pillW = min(maxAllowedW, rawSize.width)
        let pillH = min(maxHeight, rawSize.height)
        let pill = allocator.rectFor(size: CGSize(width: pillW, height: pillH), in: chosenCorner)
        allocator.reserve(chosenCorner, rect: pill)

        ctx.saveGState()
        let cornerR = min(pillH * 0.34, max(6.0, fontSize * 0.42))
        let path = CGPath(roundedRect: pill, cornerWidth: cornerR, cornerHeight: cornerR, transform: nil)
        ctx.setFillColor(red: 0.03, green: 0.045, blue: 0.068, alpha: 0.82)
        ctx.addPath(path)
        ctx.fillPath()
        ctx.setStrokeColor(red: 1, green: 1, blue: 1, alpha: 0.16)
        ctx.setLineWidth(max(0.8, fontSize * 0.055))
        ctx.addPath(path)
        ctx.strokePath()

        // Clip cleanly to pill interior so narrow tiles can never spill text outside the pill!
        ctx.addPath(path)
        ctx.clip()

        let truncFont = CTFontCreateWithName("HelveticaNeue-Bold" as CFString, fontSize, nil)

        func drawSwatch(_ e: Entry, x: CGFloat, midY: CGFloat, sw: CGFloat) {
            if e.useGrad {
                let barH = max(4.0, (fontSize * 0.48).rounded())
                let r = CGRect(x: x, y: midY - barH * 0.5, width: sw, height: barH)
                drawMiniGradientSwatch(ctx, in: r, stops: e.display.gradientStopsRGB(count: 8))
            } else {
                let dotR = sw * 0.46
                ctx.setFillColor(e.color)
                ctx.fillEllipse(in: CGRect(x: x, y: midY - dotR, width: dotR * 2, height: dotR * 2))
            }
        }

        if useStacked {
            for (i, e) in entries.enumerated() {
                let rowBottom = pill.maxY - padY - CGFloat(i + 1) * rowH
                let midY = rowBottom + rowH * 0.5
                let sw = swatchWidth(for: e, sz: fontSize)
                let startX = pill.minX + padX
                drawSwatch(e, x: startX, midY: midY, sw: sw)
                let textX = startX + sw + swatchGap
                let maxTextW = max(8.0, pill.maxX - padX - textX)
                var drawLine = e.line
                if e.textW > maxTextW {
                    let ellipsis = CTLineCreateWithAttributedString(NSAttributedString(string: "…", attributes: [
                        NSAttributedString.Key(kCTFontAttributeName as String): truncFont,
                        NSAttributedString.Key(kCTForegroundColorAttributeName as String): e.color
                    ]))
                    drawLine = CTLineCreateTruncatedLine(e.line, Double(maxTextW), .end, ellipsis) ?? e.line
                }
                ctx.textPosition = CGPoint(x: textX, y: (rowBottom + fontSize * 0.26).rounded())
                CTLineDraw(drawLine, ctx)
            }
        } else {
            var curX = pill.minX + padX
            let midY = pill.midY
            let baseY = (pill.minY + padY + fontSize * 0.26).rounded()
            for e in entries {
                let sw = swatchWidth(for: e, sz: fontSize)
                drawSwatch(e, x: curX, midY: midY, sw: sw)
                curX += sw + swatchGap
                let remW = max(8.0, pill.maxX - padX - curX)
                var drawLine = e.line
                if e.textW > remW {
                    let ellipsis = CTLineCreateWithAttributedString(NSAttributedString(string: "…", attributes: [
                        NSAttributedString.Key(kCTFontAttributeName as String): truncFont,
                        NSAttributedString.Key(kCTForegroundColorAttributeName as String): e.color
                    ]))
                    drawLine = CTLineCreateTruncatedLine(e.line, Double(remW), .end, ellipsis) ?? e.line
                }
                ctx.textPosition = CGPoint(x: curX, y: baseY)
                CTLineDraw(drawLine, ctx)
                curX += e.textW + itemGap
            }
        }
        ctx.restoreGState()
    }

    // MARK: - Vector Managed ROIs & Calibrated Ruler Burn-In

    private static func drawManagedROIs(
        ctx: CGContext,
        rois: [ImageJROI],
        cropOrigin: CGPoint,
        pxScale: Double,
        canvasRect: CGRect,
        showLabels: Bool,
        labelSize: ExportLabelSize
    ) {
        let visibleROIs = rois.filter(\.isVisible)
        guard !visibleROIs.isEmpty else { return }

        let s = CGFloat(pxScale)
        let m = ExportOverlayMetrics(width: canvasRect.width, height: canvasRect.height, labelSize: labelSize)
        let labelFontSize = max(8.5, (m.badgeFont * 0.78).rounded())
        let labelFont = CTFontCreateWithName("Menlo-Bold" as CFString, labelFontSize, nil)

        func mapPoint(_ p: CGPoint) -> CGPoint {
            CGPoint(
                x: canvasRect.minX + (p.x - cropOrigin.x) * s,
                y: canvasRect.maxY - (p.y - cropOrigin.y) * s
            )
        }

        func mapRect(_ r: CGRect) -> CGRect {
            let x = canvasRect.minX + (r.minX - cropOrigin.x) * s
            let y = canvasRect.maxY - (r.maxY - cropOrigin.y) * s
            return CGRect(x: x, y: y, width: r.width * s, height: r.height * s)
        }

        ctx.saveGState()
        ctx.clip(to: canvasRect)
        ctx.setLineJoin(.round)
        ctx.setLineCap(.round)

        for roi in visibleROIs {
            let r = CGFloat((roi.strokeColorARGB >> 16) & 0xFF) / 255.0
            let g = CGFloat((roi.strokeColorARGB >> 8) & 0xFF) / 255.0
            let b = CGFloat(roi.strokeColorARGB & 0xFF) / 255.0
            let strokeCol = CGColor(red: r, green: g, blue: b, alpha: 0.96)
            let haloCol = CGColor(red: 0, green: 0, blue: 0, alpha: 0.82)
            let lw = max(1.5, min(6.0, max(CGFloat(roi.strokeWidth), m.strokeHalo * 0.85)))

            let mappedBounds = mapRect(roi.bounds)
            // Skip ROIs completely outside this panel/crop
            if !mappedBounds.insetBy(dx: -16, dy: -16).intersects(canvasRect) { continue }

            let path = CGMutablePath()
            switch roi.type {
            case .rect:
                path.addRect(mappedBounds)
            case .oval:
                path.addEllipse(in: mappedBounds)
            case .polygon, .freehand, .traced:
                if roi.points.count >= 2 {
                    path.move(to: mapPoint(roi.points[0]))
                    for pt in roi.points.dropFirst() { path.addLine(to: mapPoint(pt)) }
                    path.closeSubpath()
                } else {
                    path.addRect(mappedBounds)
                }
            case .line:
                let a = roi.lineStart ?? CGPoint(x: roi.bounds.minX, y: roi.bounds.minY)
                let b = roi.lineEnd ?? CGPoint(x: roi.bounds.maxX, y: roi.bounds.maxY)
                path.move(to: mapPoint(a))
                path.addLine(to: mapPoint(b))
            case .polyline, .freeline, .angle:
                if roi.points.count >= 2 {
                    path.move(to: mapPoint(roi.points[0]))
                    for pt in roi.points.dropFirst() { path.addLine(to: mapPoint(pt)) }
                }
            case .point:
                let pts = roi.points.isEmpty ? [roi.centroid] : roi.points
                let arm = max(4.0, m.spotRingRadius * 1.4)
                for pt in pts {
                    let mp = mapPoint(pt)
                    path.move(to: CGPoint(x: mp.x - arm, y: mp.y))
                    path.addLine(to: CGPoint(x: mp.x + arm, y: mp.y))
                    path.move(to: CGPoint(x: mp.x, y: mp.y - arm))
                    path.addLine(to: CGPoint(x: mp.x, y: mp.y + arm))
                    path.addEllipse(in: CGRect(x: mp.x - arm * 0.55, y: mp.y - arm * 0.55, width: arm * 1.1, height: arm * 1.1))
                }
            case .noRoi:
                continue
            }

            // Subtle interior tint for closed area ROIs
            if roi.type.isClosedArea {
                ctx.setFillColor(red: r, green: g, blue: b, alpha: 0.08)
                ctx.addPath(path)
                ctx.fillPath()
            }
            // Black halo + vivid ROI stroke
            ctx.setStrokeColor(haloCol)
            ctx.setLineWidth(lw + 2.0)
            ctx.addPath(path)
            ctx.strokePath()
            ctx.setStrokeColor(strokeCol)
            ctx.setLineWidth(lw)
            ctx.addPath(path)
            ctx.strokePath()

            if showLabels, !roi.name.isEmpty {
                let attr = NSAttributedString(string: roi.name, attributes: [
                    NSAttributedString.Key(kCTFontAttributeName as String): labelFont,
                    NSAttributedString.Key(kCTForegroundColorAttributeName as String): strokeCol
                ])
                let line = CTLineCreateWithAttributedString(attr)
                var asc: CGFloat = 0, desc: CGFloat = 0
                let tw = CGFloat(CTLineGetTypographicBounds(line, &asc, &desc, nil))
                let padX = max(4.0, (labelFontSize * 0.42).rounded())
                let pillW = tw + padX * 2.0
                let pillH = (asc + desc + labelFontSize * 0.45).rounded()
                let anchorX = max(canvasRect.minX + 3, min(mappedBounds.minX, canvasRect.maxX - pillW - 3))
                var anchorY = mappedBounds.maxY + 3
                if anchorY + pillH > canvasRect.maxY - 3 {
                    anchorY = max(canvasRect.minY + 3, mappedBounds.maxY - pillH - 3)
                }
                let pill = CGRect(x: anchorX.rounded(), y: anchorY.rounded(), width: pillW.rounded(), height: pillH)
                let pillPath = CGPath(roundedRect: pill, cornerWidth: 4, cornerHeight: 4, transform: nil)
                ctx.setFillColor(red: 0.03, green: 0.045, blue: 0.068, alpha: 0.80)
                ctx.addPath(pillPath)
                ctx.fillPath()
                ctx.setStrokeColor(red: r, green: g, blue: b, alpha: 0.55)
                ctx.setLineWidth(0.9)
                ctx.addPath(pillPath)
                ctx.strokePath()
                ctx.textPosition = CGPoint(x: pill.minX + padX, y: (pill.midY - (asc - desc) * 0.5).rounded())
                CTLineDraw(line, ctx)
            }
        }
        ctx.restoreGState()
    }

    private static func drawRuler(
        ctx: CGContext,
        start: CGPoint,
        end: CGPoint,
        widthPx: Int,
        label explicitLabel: String?,
        cropOrigin: CGPoint,
        pxScale: Double,
        canvasRect: CGRect,
        physicalSizeXUm: Double?,
        physicalSizeYUm: Double?,
        labelSize: ExportLabelSize
    ) {
        let s = CGFloat(pxScale)
        let a = CGPoint(
            x: canvasRect.minX + (start.x - cropOrigin.x) * s,
            y: canvasRect.maxY - (start.y - cropOrigin.y) * s
        )
        let b = CGPoint(
            x: canvasRect.minX + (end.x - cropOrigin.x) * s,
            y: canvasRect.maxY - (end.y - cropOrigin.y) * s
        )
        let dx = b.x - a.x
        let dy = b.y - a.y
        let len = hypot(dx, dy)
        guard len >= 1.0 else { return }

        let ux = dx / len, uy = dy / len
        let nx = -uy, ny = ux
        let m = ExportOverlayMetrics(width: canvasRect.width, height: canvasRect.height, labelSize: labelSize)
        let lw = max(1.6, m.strokeHalo * 0.85)
        let tickLen = max(5.0, lw * 3.0)

        ctx.saveGState()
        ctx.clip(to: canvasRect)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        // Optional perpendicular width corridor when rulerWidthPx > 1
        if widthPx > 1 {
            let halfBand = CGFloat(Double(widthPx) * 0.5) * s
            let bx = nx * halfBand, by = ny * halfBand
            let bandPath = CGMutablePath()
            bandPath.move(to: CGPoint(x: a.x - bx, y: a.y - by))
            bandPath.addLine(to: CGPoint(x: b.x - bx, y: b.y - by))
            bandPath.addLine(to: CGPoint(x: b.x + bx, y: b.y + by))
            bandPath.addLine(to: CGPoint(x: a.x + bx, y: a.y + by))
            bandPath.closeSubpath()
            ctx.setFillColor(red: 1.0, green: 0.78, blue: 0.22, alpha: 0.14)
            ctx.addPath(bandPath)
            ctx.fillPath()
            ctx.saveGState()
            ctx.setStrokeColor(red: 1.0, green: 0.78, blue: 0.22, alpha: 0.65)
            ctx.setLineWidth(max(1.0, lw * 0.6))
            ctx.setLineDash(phase: 0, lengths: [5, 4])
            ctx.addPath(bandPath)
            ctx.strokePath()
            ctx.restoreGState()
        }

        // Main line + end ticks with dark halo
        let linePath = CGMutablePath()
        linePath.move(to: a); linePath.addLine(to: b)
        linePath.move(to: CGPoint(x: a.x - nx * tickLen, y: a.y - ny * tickLen))
        linePath.addLine(to: CGPoint(x: a.x + nx * tickLen, y: a.y + ny * tickLen))
        linePath.move(to: CGPoint(x: b.x - nx * tickLen, y: b.y - ny * tickLen))
        linePath.addLine(to: CGPoint(x: b.x + nx * tickLen, y: b.y + ny * tickLen))

        ctx.setStrokeColor(red: 0, green: 0, blue: 0, alpha: 0.84)
        ctx.setLineWidth(lw + 2.2)
        ctx.addPath(linePath)
        ctx.strokePath()

        ctx.setStrokeColor(red: 1.0, green: 0.80, blue: 0.24, alpha: 0.98)
        ctx.setLineWidth(lw)
        ctx.addPath(linePath)
        ctx.strokePath()

        // Endpoint dots
        let dotR = max(2.5, lw * 1.4)
        for pt in [a, b] {
            let dr = CGRect(x: pt.x - dotR, y: pt.y - dotR, width: dotR * 2, height: dotR * 2)
            ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
            ctx.fillEllipse(in: dr)
            ctx.setStrokeColor(red: 0, green: 0, blue: 0, alpha: 0.85)
            ctx.setLineWidth(1.0)
            ctx.strokeEllipse(in: dr)
        }

        // Calibrated length pill
        let text: String = {
            if let explicit = explicitLabel, !explicit.trimmingCharacters(in: .whitespaces).isEmpty {
                return explicit
            }
            let rawDx = Double(end.x - start.x)
            let rawDy = Double(end.y - start.y)
            let pxDist = hypot(rawDx, rawDy)
            var parts: [String] = []
            if let sx = physicalSizeXUm, sx > 0 {
                let sy = (physicalSizeYUm ?? sx)
                let um = hypot(rawDx * sx, rawDy * sy)
                parts.append(um >= 100 ? String(format: "%.1f µm", um) : String(format: "%.2f µm", um))
            }
            parts.append(String(format: "%.1f px", pxDist))
            if widthPx > 1 { parts.append("w=\(widthPx)") }
            return parts.joined(separator: " · ")
        }()

        let fontSize = max(9.0, (m.badgeFont * 0.86).rounded())
        let font = CTFontCreateWithName("Menlo-Bold" as CFString, fontSize, nil)
        let attr = NSAttributedString(string: text, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0.97, alpha: 1)
        ])
        let ctLine = CTLineCreateWithAttributedString(attr)
        var asc: CGFloat = 0, desc: CGFloat = 0
        let tw = CGFloat(CTLineGetTypographicBounds(ctLine, &asc, &desc, nil))
        let padX = max(5.0, (fontSize * 0.48).rounded())
        let pillW = tw + padX * 2.0
        let pillH = (asc + desc + fontSize * 0.52).rounded()
        let midX = (a.x + b.x) * 0.5
        let midY = (a.y + b.y) * 0.5
        let px = max(canvasRect.minX + m.margin, min(midX + nx * (tickLen + 8) - pillW * 0.5, canvasRect.maxX - pillW - m.margin))
        let py = max(canvasRect.minY + m.margin, min(midY + ny * (tickLen + 8) - pillH * 0.5, canvasRect.maxY - pillH - m.margin))
        let pill = CGRect(x: px.rounded(), y: py.rounded(), width: pillW.rounded(), height: pillH)
        let pillPath = CGPath(roundedRect: pill, cornerWidth: pillH * 0.45, cornerHeight: pillH * 0.45, transform: nil)
        ctx.setFillColor(red: 0.03, green: 0.045, blue: 0.068, alpha: 0.84)
        ctx.addPath(pillPath)
        ctx.fillPath()
        ctx.setStrokeColor(red: 1.0, green: 0.78, blue: 0.22, alpha: 0.65)
        ctx.setLineWidth(1.0)
        ctx.addPath(pillPath)
        ctx.strokePath()
        ctx.textPosition = CGPoint(x: pill.minX + padX, y: (pill.midY - (asc - desc) * 0.5).rounded())
        CTLineDraw(ctLine, ctx)

        ctx.restoreGState()
    }

    private static func drawSpotiflowRings(
        ctx: CGContext,
        sf: SpotiflowDataset,
        bundle: ChannelBundle,
        channelFilter: LoadedChannel?,
        canvasRect: CGRect,
        pxScale: Double,
        config: ExportConfiguration
    ) {
        let m = ExportOverlayMetrics(width: canvasRect.width, height: canvasRect.height, labelSize: config.labelSize)
        let radius = m.spotRingRadius
        let lw = max(1.1, radius * 0.32)
        var tintByNm: [Int: ChannelTint] = [:]
        for ch in bundle.channels {
            if let nm = ch.wavelengthNm { tintByNm[nm] = ch.display.tint }
        }
        let s = CGFloat(pxScale)
        ctx.saveGState()
        ctx.clip(to: canvasRect)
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
            let cx = canvasRect.minX + CGFloat(spot.xPx + 0.5) * s
            let cy = canvasRect.maxY - CGFloat(spot.yPx + 0.5) * s
            let matchedCh = bundle.channels.first(where: { SpotiflowReader.spotMatchesChannel(spot, channel: $0) })
            let rgb: (CGFloat, CGFloat, CGFloat) = matchedCh.map { $0.display.representativeRGB() }
                ?? (spot.wavelengthNm.flatMap { tintByNm[$0] }.map { (CGFloat($0.r), CGFloat($0.g), CGFloat($0.b)) })
                ?? (CGFloat(ChannelTint.yellow.r), CGFloat(ChannelTint.yellow.g), CGFloat(ChannelTint.yellow.b))
            let rect = CGRect(x: cx - radius, y: cy - radius, width: radius * 2, height: radius * 2)
            ctx.setStrokeColor(red: rgb.0, green: rgb.1, blue: rgb.2, alpha: 0.92)
            ctx.strokeEllipse(in: rect)
        }
        ctx.restoreGState()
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
        let isCropped = activeCrop.map { !$0.coversFullImage(width: bundle.width, height: bundle.height) } ?? false
        let cropOrigin = isCropped ? CGPoint(x: activeCrop!.x, y: activeCrop!.y) : .zero
        let cropped = isCropped ? cropBundle(bundle, to: activeCrop!) : bundle

        if config.format == .rawTIFF16 {
            let chosenPairs: [(Int, LoadedChannel)] = {
                if config.raw16PreserveAllChannels {
                    return Array(cropped.channels.enumerated())
                }
                let vis = cropped.channels.enumerated().filter { $0.element.display.isVisible }
                return vis.isEmpty ? Array(cropped.channels.enumerated()) : vis
            }()
            if config.layout == .individualChannels && chosenPairs.count > 1 {
                let baseDir = outputURL.deletingLastPathComponent()
                let stem = outputURL.deletingPathExtension().lastPathComponent
                try FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
                for (origIdx, ch) in chosenPairs {
                    let custom = config.customChannelNames[origIdx]?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let displayLabel = (custom?.isEmpty == false ? custom! : ch.label)
                    let safeName = FilenameSlugifier.slug(from: displayLabel, fallback: "ch")
                    let fileURL = baseDir.appendingPathComponent("\(stem)_C\(origIdx + 1)_\(safeName).tif")
                    var single = cropped
                    single.channels = [ch]
                    try writeRaw16BitTIFF(
                        bundle: single,
                        to: fileURL,
                        showRaw: config.showRaw,
                        preserveAllChannels: true,
                        customChannelNames: config.customChannelNames
                    )
                    written.append(fileURL)
                }
            } else {
                try writeRaw16BitTIFF(
                    bundle: cropped,
                    to: outputURL,
                    showRaw: config.showRaw,
                    preserveAllChannels: config.raw16PreserveAllChannels,
                    customChannelNames: config.customChannelNames
                )
                written.append(outputURL)
            }
        } else if config.layout == .individualChannels && cropped.channels.count > 1 && !cropped.isLabelMask {
            let baseDir = outputURL.deletingLastPathComponent()
            let stem = outputURL.deletingPathExtension().lastPathComponent
            let ext = config.format.fileExtension
            try FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)

            let chosenIndices: [Int] = {
                if config.splitGridVisibleOnly {
                    let vis = cropped.channels.indices.filter { cropped.channels[$0].display.isVisible }
                    if !vis.isEmpty { return vis }
                }
                return Array(cropped.channels.indices)
            }()
            let croppedThreshold = adjustThresholdSpec(config.thresholdOverlay, to: isCropped ? activeCrop : nil)

            for idx in chosenIndices {
                let ch = cropped.channels[idx]
                var single = cropped
                for j in single.channels.indices { single.channels[j].display.isVisible = (j == idx) }
                let chThreshold: ExportThresholdSpec? = (croppedThreshold?.channelIndex == idx) ? croppedThreshold : nil
                let rawImg = try renderCGImage(
                    bundle: single, showRaw: config.showRaw,
                    showClipOverlay: config.showClipOverlay, showMasks: false, showScaleBar: false,
                    maskLayers: [], thresholdOverlay: chThreshold, labelSize: config.labelSize
                )
                let scaled = applyOutputScaling(rawImg, outputScale: config.outputScale, maxEdge: config.maxOutputEdge)
                let effScale = Double(scaled.width) / Double(max(1, single.width))
                let dec = try decorateImage(
                    scaled, bundle: single, spotChannelFilter: ch,
                    config: config, drawBar: config.showScaleBar,
                    pxScale: effScale, cropOrigin: cropOrigin,
                    allowLegend: config.showChannelLegend
                )
                let custom = config.customChannelNames[idx]?.trimmingCharacters(in: .whitespacesAndNewlines)
                let displayLabel = (custom?.isEmpty == false ? custom! : ch.label)
                let safeName = FilenameSlugifier.slug(from: displayLabel, fallback: "ch")
                let chURL = baseDir.appendingPathComponent("\(stem)_C\(idx + 1)_\(safeName).\(ext)")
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

    /// Writes a lossless, 100% ImageJ/Fiji-native uncompressed 16-bit grayscale multi-page TIFF containing
    /// exact unmodified `uint16` sample values, true X and Y `µm/px` resolution tags, `IFD[0]` first,
    /// `ImageDescription` strictly on `IFD[0]`, and native `IJMetadata` (`50838`/`50839`) embedding
    /// publication channel labels (`labl`), display ranges (`rang`), and gamma-folded 768-byte LUTs (`luts`).
    public static func writeRaw16BitTIFF(
        bundle: ChannelBundle,
        to outputURL: URL,
        showRaw: Bool = false,
        preserveAllChannels: Bool = false,
        customChannelNames: [Int: String] = [:]
    ) throws {
        let channelsToWrite: [LoadedChannel] = {
            if preserveAllChannels { return bundle.channels }
            let visible = bundle.channels.filter(\.display.isVisible)
            return visible.isEmpty ? bundle.channels : visible
        }()
        guard !channelsToWrite.isEmpty else { throw FieldglassError.emptyInput }
        let width = bundle.width
        let height = bundle.height
        let planeBytes = width * height * 2
        let numPages = channelsToWrite.count
        let totalPixelBytes = UInt64(planeBytes) * UInt64(numPages)
        guard width > 0, height > 0, totalPixelBytes < 3_900_000_000 else {
            throw FieldglassError.exportFailed("16-bit TIFF exceeds 4 GB classic TIFF limit; crop a smaller ROI or export per-channel.")
        }

        try FileManager.default.createDirectory(at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        var descLines = [
            "ImageJ=1.54p",
            "images=\(numPages)",
        ]
        if numPages > 1 {
            descLines.append("channels=\(numPages)")
            descLines.append("slices=1")
            descLines.append("frames=1")
            descLines.append("hyperstack=true")
            let visibleChs = channelsToWrite.filter(\.display.isVisible)
            if visibleChs.count == 1 {
                let sole = visibleChs[0].display
                if sole.customLUTName == nil && sole.lut == .grayscale {
                    descLines.append("mode=gray")
                } else {
                    descLines.append("mode=color")
                }
            } else {
                descLines.append("mode=composite")
            }
        } else if let sole = channelsToWrite.first {
            let lo = Double(sole.display.blackPoint)
            let hi = Double(max(sole.display.whitePoint, sole.display.blackPoint &+ 1))
            descLines.append(String(format: "min=%.1f", lo))
            descLines.append(String(format: "max=%.1f", hi))
        }
        if let um = bundle.physicalSizeXUm, um.isFinite, um > 0 {
            descLines.append("unit=um")
        }
        let descBytes = Array((descLines.joined(separator: "\n") + "\n\0").utf8)
        let softwareBytes = Array("Fieldglass\0".utf8)

        var ijMeta = Data()
        var ijCounts: [UInt32] = []
        func appendLE32(_ v: UInt32, to d: inout Data) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
        }
        func appendLE16(_ v: UInt16, to d: inout Data) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
        }
        func appendLE64(_ v: Double, to d: inout Data) {
            var le = v.bitPattern.littleEndian
            withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
        }

        let headerBytesCount: UInt32 = 4 + 3 * 8 // 28 bytes
        ijCounts.append(headerBytesCount)
        appendLE32(0x494A494A, to: &ijMeta) // "IJIJ" magic in TIFF byte order
        appendLE32(0x6C61626C, to: &ijMeta) // "labl"
        appendLE32(UInt32(numPages), to: &ijMeta)
        appendLE32(0x72616E67, to: &ijMeta) // "rang"
        appendLE32(1, to: &ijMeta)
        appendLE32(0x6C757473, to: &ijMeta) // "luts"
        appendLE32(UInt32(numPages), to: &ijMeta)

        // 1. Slice / Channel labels (honoring publication customChannelNames when provided!)
        for ch in channelsToWrite {
            let custom = customChannelNames[ch.index]?.trimmingCharacters(in: .whitespacesAndNewlines)
            let label = (custom?.isEmpty == false ? custom! : ch.label)
            let units = Array(label.utf16)
            ijCounts.append(UInt32(units.count * 2))
            for u in units { appendLE16(u, to: &ijMeta) }
        }
        // 2. Per-channel display ranges (2 * C doubles: black_c, white_c)
        ijCounts.append(UInt32(numPages * 2 * 8))
        for ch in channelsToWrite {
            appendLE64(Double(ch.display.blackPoint), to: &ijMeta)
            appendLE64(Double(max(ch.display.whitePoint, ch.display.blackPoint &+ 1)), to: &ijMeta)
        }
        // 3. Per-channel 768-byte ImageJ LUTs (256 R, 256 G, 256 B) with display gamma folded cleanly into the LUT!
        for ch in channelsToWrite {
            let lut768 = Self.imageJLUT768(for: ch.display)
            ijCounts.append(768)
            ijMeta.append(contentsOf: lut768)
        }

        // True X & Y resolution rationals (pixels per µm when calibrated, else 1/1)
        func resolutionRational(for umOpt: Double?) -> (num: UInt32, den: UInt32) {
            if let um = umOpt, um.isFinite, um > 0 {
                let den: UInt32 = 1_000_000
                let num = UInt32(min(Double(UInt32.max - 1), max(1.0, (Double(den) / um).rounded())))
                return (num, den)
            }
            return (1, 1)
        }
        let xRes = resolutionRational(for: bundle.physicalSizeXUm)
        let yRes = resolutionRational(for: bundle.effectivePhysicalSizeYUm ?? bundle.physicalSizeXUm)

        let ifd0Offset: UInt32 = 8
        let ifd0TagCount = 17
        let ifd0Size = UInt32(2 + ifd0TagCount * 12 + 4)
        let extraTagCount = 12
        let extraIFDSize = UInt32(2 + extraTagCount * 12 + 4)

        let descOffset = ifd0Offset + ifd0Size
        let xResOffset = descOffset + UInt32(descBytes.count)
        let yResOffset = xResOffset + 8
        let softwareOffset = yResOffset + 8
        let ijCountsOffset = softwareOffset + UInt32(softwareBytes.count)
        let ijCountsBytes = UInt32(ijCounts.count * 4)
        let ijMetaOffset = ijCountsOffset + ijCountsBytes
        let rawPixelStart = ijMetaOffset + UInt32(ijMeta.count)
        let pixelStart = (rawPixelStart + 1) & ~UInt32(1)
        let padBeforePixels = Int(pixelStart - rawPixelStart)
        let afterPixels = pixelStart + UInt32(planeBytes * numPages)
        let ifd1Offset: UInt32 = numPages > 1 ? afterPixels : 0

        var data = Data()
        data.reserveCapacity(Int(afterPixels) + Int(extraIFDSize) * max(0, numPages - 1))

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

        // 1. Header ("II", 42, IFD[0] at offset 8)
        data.append(contentsOf: [0x49, 0x49])
        appendU16(42)
        appendU32(ifd0Offset)

        // 2. IFD[0] (tags strictly ascending per TIFF 6.0!)
        appendU16(UInt16(ifd0TagCount))
        appendTag(256, type: 4, count: 1, value: UInt32(width))                               // ImageWidth
        appendTag(257, type: 4, count: 1, value: UInt32(height))                              // ImageLength
        appendTag(258, type: 3, count: 1, value: 16)                                          // BitsPerSample = 16
        appendTag(259, type: 3, count: 1, value: 1)                                           // Compression = None
        appendTag(262, type: 3, count: 1, value: 1)                                           // Photometric = BlackIsZero
        appendTag(270, type: 2, count: UInt32(descBytes.count), value: descOffset)            // ImageDescription (IFD[0] ONLY!)
        appendTag(273, type: 4, count: 1, value: pixelStart)                                  // StripOffsets
        appendTag(277, type: 3, count: 1, value: 1)                                           // SamplesPerPixel = 1
        appendTag(278, type: 4, count: 1, value: UInt32(height))                              // RowsPerStrip
        appendTag(279, type: 4, count: 1, value: UInt32(planeBytes))                          // StripByteCounts
        appendTag(282, type: 5, count: 1, value: xResOffset)                                  // XResolution
        appendTag(283, type: 5, count: 1, value: yResOffset)                                  // YResolution
        appendTag(296, type: 3, count: 1, value: 1)                                           // ResolutionUnit = None (ImageJ um)
        appendTag(305, type: 2, count: UInt32(softwareBytes.count), value: softwareOffset)    // Software
        appendTag(339, type: 3, count: 1, value: 1)                                           // SampleFormat = Unsigned Int
        appendTag(50838, type: 4, count: UInt32(ijCounts.count), value: ijCountsOffset)       // IJMetadataByteCounts
        appendTag(50839, type: 1, count: UInt32(ijMeta.count), value: ijMetaOffset)           // IJMetadata
        appendU32(ifd1Offset)

        // 3. Metadata payloads
        data.append(contentsOf: descBytes)
        appendU32(xRes.num); appendU32(xRes.den)
        appendU32(yRes.num); appendU32(yRes.den)
        data.append(contentsOf: softwareBytes)
        for c in ijCounts { appendU32(c) }
        data.append(ijMeta)
        if padBeforePixels > 0 { data.append(0) }

        // 4. Contiguous uncompressed uint16 pixel planes
        for ch in channelsToWrite {
            let plane = (showRaw ? ch.rawPlane : nil) ?? ch.plane
            guard plane.pixels.count == width * height else {
                throw FieldglassError.exportFailed("Plane buffer size mismatch for \(ch.label).")
            }
            plane.pixels.withUnsafeBytes { raw in
                data.append(contentsOf: raw)
            }
        }

        // 5. Secondary IFDs [1..<numPages] — standard TIFF directory tags ONLY (no duplicate ImageDescription!)
        for page in 1..<numPages {
            let stripOffset = pixelStart + UInt32(page * planeBytes)
            let nextIFD: UInt32 = (page + 1 < numPages) ? (afterPixels + UInt32(page) * extraIFDSize) : 0
            appendU16(UInt16(extraTagCount))
            appendTag(256, type: 4, count: 1, value: UInt32(width))
            appendTag(257, type: 4, count: 1, value: UInt32(height))
            appendTag(258, type: 3, count: 1, value: 16)
            appendTag(259, type: 3, count: 1, value: 1)
            appendTag(262, type: 3, count: 1, value: 1)
            appendTag(273, type: 4, count: 1, value: stripOffset)
            appendTag(277, type: 3, count: 1, value: 1)
            appendTag(278, type: 4, count: 1, value: UInt32(height))
            appendTag(279, type: 4, count: 1, value: UInt32(planeBytes))
            appendTag(282, type: 5, count: 1, value: xResOffset)
            appendTag(283, type: 5, count: 1, value: yResOffset)
            appendTag(296, type: 3, count: 1, value: 1)
            appendU32(nextIFD)
        }

        try data.write(to: outputURL, options: .atomic)
    }

    /// Generates an exact 768-byte ImageJ LUT (`256 R + 256 G + 256 B`) from Fieldglass channel display settings,
    /// folding `pow(t, display.gamma)` into the LUT so Fiji matches Fieldglass's gamma rendering while keeping uint16 pixels lossless.
    private static func imageJLUT768(for display: ChannelDisplaySettings) -> [UInt8] {
        var lut = [UInt8](repeating: 0, count: 768)
        let custom = FijiLUTLibrary.lookup(name: display.customLUTName, path: display.customLUTPath)
        let linear = abs(display.gamma - 1.0) < 0.0001
        let gamma = max(0.05, display.gamma)
        for i in 0..<256 {
            let t = Float(i) / 255.0
            let g = linear ? t : pow(t, gamma)
            let rgb: SIMD3<Float>
            if let custom {
                rgb = custom.sample(g)
            } else {
                switch display.lut {
                case .tint: rgb = SIMD3(display.tint.r * g, display.tint.g * g, display.tint.b * g)
                case .grayscale: rgb = SIMD3(repeating: g)
                case .invertedGray: rgb = SIMD3(repeating: 1.0 - g)
                case .fire: rgb = ChannelLUT.evaluateFire(g)
                case .viridis: rgb = ChannelLUT.evaluateViridis(g)
                case .cyanHot: rgb = ChannelLUT.evaluateCyanHot(g)
                }
            }
            lut[i] = UInt8(min(255, max(0, Int((rgb.x * 255.0).rounded()))))
            lut[256 + i] = UInt8(min(255, max(0, Int((rgb.y * 255.0).rounded()))))
            lut[512 + i] = UInt8(min(255, max(0, Int((rgb.z * 255.0).rounded()))))
        }
        return lut
    }
}
